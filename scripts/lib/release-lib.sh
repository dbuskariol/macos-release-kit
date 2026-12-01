#!/usr/bin/env bash

# Shared, fail-closed macOS release invariants for dbuskariol native apps.
# Parameterized via MRK_* environment variables so every app uses the exact
# same signing, notarization, Gatekeeper, and Sparkle verification contract.

if [[ -n "${MRK_RELEASE_LIB_LOADED:-}" ]]; then
  return 0
fi
readonly MRK_RELEASE_LIB_LOADED=1

mrk_fail() {
  printf 'macos-release-kit error: %s\n' "$1" >&2
  exit 1
}

mrk_note() {
  printf '==> %s\n' "$1"
}

mrk_require_tool() {
  /usr/bin/command -v "$1" >/dev/null 2>&1 || mrk_fail "required tool is unavailable: $1"
}

mrk_plist_value() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$2" 2>/dev/null || true
}

mrk_codesign_details() {
  /usr/bin/codesign -dvvv --verbose=4 "$1" 2>&1
}

mrk_find_developer_id_identity() {
  /usr/bin/security find-identity -v -p codesigning 2>/dev/null \
    | /usr/bin/awk -F\" '/Developer ID Application/ { print $2; exit }'
}

mrk_assert_developer_id_signature() {
  local signed_path="$1"
  local expected_team="${2:-}"
  local require_hardened_runtime="${3:-0}"
  local signing_details team

  /usr/bin/codesign --verify --strict --verbose=2 "$signed_path" \
    || mrk_fail "invalid code signature: $signed_path"
  signing_details="$(mrk_codesign_details "$signed_path")"
  /usr/bin/grep -q '^Authority=Developer ID Application:' <<<"$signing_details" \
    || mrk_fail "Developer ID Application did not sign: $signed_path"
  /usr/bin/grep -Eq '^Timestamp=.+$' <<<"$signing_details" \
    || mrk_fail "signature missing trusted timestamp: $signed_path"
  if [[ "$require_hardened_runtime" == "1" ]]; then
    /usr/bin/grep -Eq '^CodeDirectory .*flags=.*\(runtime\)' <<<"$signing_details" \
      || mrk_fail "hardened runtime is not enabled: $signed_path"
  fi
  team="$(/usr/bin/awk -F= '/^TeamIdentifier=/{print $2; exit}' <<<"$signing_details")"
  [[ -n "$team" && "$team" != "not set" ]] \
    || mrk_fail "signature missing team identifier: $signed_path"
  if [[ -n "$expected_team" && "$team" != "$expected_team" ]]; then
    mrk_fail "signature team $team does not match expected team $expected_team: $signed_path"
  fi
}

mrk_assert_release_app() {
  local app="$1"
  local expected_bundle_id="${2:-}"
  local expected_team="${3:-}"
  local expected_archs="${4:-arm64 x86_64}"
  local info="$app/Contents/Info.plist"
  local exec_name exec_path bundle_id arch

  [[ -d "$app" ]] || mrk_fail "app bundle not found: $app"
  [[ -f "$info" ]] || mrk_fail "Info.plist not found in $app"

  if [[ -n "$expected_bundle_id" ]]; then
    bundle_id="$(mrk_plist_value CFBundleIdentifier "$info")"
    [[ "$bundle_id" == "$expected_bundle_id" ]] \
      || mrk_fail "CFBundleIdentifier '$bundle_id' does not match expected '$expected_bundle_id'"
  fi

  exec_name="$(mrk_plist_value CFBundleExecutable "$info")"
  exec_path="$app/Contents/MacOS/$exec_name"
  [[ -x "$exec_path" ]] || mrk_fail "app executable not found: $exec_path"

  for arch in $expected_archs; do
    /usr/bin/lipo -archs "$exec_path" | /usr/bin/grep -qw "$arch" \
      || mrk_fail "executable $exec_path is missing required architecture: $arch"
  done

  /usr/bin/codesign --verify --deep --strict --verbose=2 "$app" \
    || mrk_fail "deep codesign verification failed: $app"
  mrk_assert_developer_id_signature "$app" "$expected_team" 1
}

mrk_assert_notarized_app() {
  local app="$1"
  /usr/bin/xcrun stapler validate "$app" \
    || mrk_fail "stapled notarization ticket invalid for $app"
  /usr/sbin/spctl --assess --type execute --verbose=4 "$app" \
    || mrk_fail "Gatekeeper rejected $app"
}

mrk_assert_signed_dmg() {
  local dmg="$1"
  local expected_team="${2:-}"
  mrk_assert_developer_id_signature "$dmg" "$expected_team" 0
}

mrk_assert_notarized_dmg() {
  local dmg="$1"
  local expected_team="${2:-}"
  mrk_assert_signed_dmg "$dmg" "$expected_team"
  /usr/bin/xcrun stapler validate "$dmg" \
    || mrk_fail "stapled notarization ticket invalid for $dmg"
  /usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=4 "$dmg" \
    || mrk_fail "Gatekeeper rejected $dmg"
}

mrk_submit_notarization() {
  local artifact="$1"
  local submission_json="$2"
  local log_json="$3"
  local key_path="${MRK_NOTARY_KEY_PATH:-}"
  local key_id="${MRK_NOTARY_KEY_ID:-}"
  local issuer_id="${MRK_NOTARY_ISSUER_ID:-}"
  local submission_id status

  [[ -f "$key_path" ]] || mrk_fail "notarization API key not found: ${key_path:-unset}"
  [[ -n "$key_id" ]] || mrk_fail "MRK_NOTARY_KEY_ID is required"
  [[ -n "$issuer_id" ]] || mrk_fail "MRK_NOTARY_ISSUER_ID is required"

  /usr/bin/xcrun notarytool submit "$artifact" \
    --key "$key_path" \
    --key-id "$key_id" \
    --issuer "$issuer_id" \
    --wait \
    --output-format json > "$submission_json" \
    || mrk_fail "notarytool submit failed for $artifact"

  submission_id="$(/usr/bin/plutil -extract id raw -o - "$submission_json" 2>/dev/null || true)"
  status="$(/usr/bin/plutil -extract status raw -o - "$submission_json" 2>/dev/null || true)"

  if [[ -n "$submission_id" ]]; then
    /usr/bin/xcrun notarytool log "$submission_id" \
      --key "$key_path" \
      --key-id "$key_id" \
      --issuer "$issuer_id" > "$log_json" 2>/dev/null || true
  fi

  if [[ "$status" != "Accepted" ]]; then
    if [[ -f "$log_json" ]]; then
      printf '--- Apple notarization log ---\n' >&2
      /bin/cat "$log_json" >&2
      printf '\n------------------------------\n' >&2
    fi
    mrk_fail "notarization rejected ($status) for $artifact — see $log_json"
  fi
}

mrk_resolve_sparkle_tool() {
  local derived_data="$1"
  local tool_name="$2"
  local found

  found="$(/usr/bin/find "$derived_data" -type f -name "$tool_name" -perm +111 -print -quit 2>/dev/null || true)"
  if [[ -z "$found" ]] && /usr/bin/command -v "$tool_name" >/dev/null 2>&1; then
    found="$(/usr/bin/command -v "$tool_name")"
  fi
  [[ -n "$found" ]] || mrk_fail "Sparkle tool '$tool_name' not found in $derived_data or PATH"
  printf '%s\n' "$found"
}
