#!/usr/bin/env bash
set -euo pipefail

# Notarizes dist/<AppName>.app, staples it, packages Sparkle .zip + appcast.xml
# (when enabled), builds + notarizes + verifies a compressed .dmg, and writes
# dist/updates/SHA256SUMS and dist/updates/release.json.

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$KIT_DIR/scripts/lib/release-lib.sh"

PROJECT_DIR="${MRK_PROJECT_DIR:-$PWD}"
APP_NAME="${MRK_APP_NAME:?MRK_APP_NAME is required}"
BUNDLE_ID="${MRK_BUNDLE_ID:?MRK_BUNDLE_ID is required}"
REPOSITORY="${MRK_GITHUB_REPOSITORY:?MRK_GITHUB_REPOSITORY is required}"
ARCHITECTURES="${MRK_ARCHITECTURES:-arm64 x86_64}"
ENABLE_SPARKLE="${MRK_ENABLE_SPARKLE:-1}"
PREPARE_ONLY="${MRK_PREPARE_ONLY:-0}"
DERIVED_DATA="${MRK_DERIVED_DATA:-${RUNNER_TEMP:-$HOME/Library/Developer/Xcode/DerivedData}/mrk-$APP_NAME}"

APP="$PROJECT_DIR/dist/$APP_NAME.app"
UPDATES_DIR="$PROJECT_DIR/dist/updates"
NOTARY_DIR="$PROJECT_DIR/dist/notarization"

SIGNING_IDENTITY="${MRK_CODESIGN_IDENTITY:-$(mrk_find_developer_id_identity)}"
[[ -n "$SIGNING_IDENTITY" ]] || mrk_fail "no Developer ID Application signing identity available"

mrk_assert_release_app "$APP" "$BUNDLE_ID" "${MRK_DEVELOPMENT_TEAM:-}" "$ARCHITECTURES"

VERSION="$(mrk_plist_value CFBundleShortVersionString "$APP/Contents/Info.plist")"
BUILD="$(mrk_plist_value CFBundleVersion "$APP/Contents/Info.plist")"
BASE_NAME="$APP_NAME-$VERSION-$BUILD"

if [[ -n "${MRK_RELEASE_TAG:-}" && "${MRK_RELEASE_TAG}" != "v$VERSION" ]]; then
  mrk_fail "release tag $MRK_RELEASE_TAG does not match CFBundleShortVersionString $VERSION"
fi

/bin/mkdir -p "$UPDATES_DIR" "$NOTARY_DIR"

# 1. Notarize & staple the .app bundle
APP_NOTARY_ZIP="$NOTARY_DIR/$BASE_NAME-notarization.zip"
APP_SUBMISSION_JSON="$NOTARY_DIR/notary-submit-app-$VERSION-$BUILD.json"
APP_LOG_JSON="$NOTARY_DIR/notary-log-app-$VERSION-$BUILD.json"

/bin/rm -f "$APP_NOTARY_ZIP" "$APP_SUBMISSION_JSON" "$APP_LOG_JSON"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$APP_NOTARY_ZIP"

if [[ "$PREPARE_ONLY" != "1" ]]; then
  mrk_note "Submitting $APP_NAME.app to Apple notarization"
  mrk_submit_notarization "$APP_NOTARY_ZIP" "$APP_SUBMISSION_JSON" "$APP_LOG_JSON"
  /usr/bin/xcrun stapler staple "$APP"
  mrk_assert_release_app "$APP" "$BUNDLE_ID" "${MRK_DEVELOPMENT_TEAM:-}" "$ARCHITECTURES"
  mrk_assert_notarized_app "$APP"
fi

# 2. Package Sparkle update ZIP + generate appcast.xml (optional)
UPDATE_ZIP="$UPDATES_DIR/$BASE_NAME.zip"
/bin/rm -f "$UPDATE_ZIP"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$UPDATE_ZIP"
/usr/bin/unzip -tqq "$UPDATE_ZIP" || mrk_fail "update archive is unreadable: $UPDATE_ZIP"

if [[ -n "${MRK_RELEASE_NOTES_FILE:-}" && -f "$PROJECT_DIR/$MRK_RELEASE_NOTES_FILE" ]]; then
  /bin/cp "$PROJECT_DIR/$MRK_RELEASE_NOTES_FILE" "$UPDATES_DIR/$BASE_NAME.md"
fi

if [[ "$ENABLE_SPARKLE" == "1" ]]; then
  mrk_note "Generating Sparkle 2 appcast.xml"
  GENERATE_APPCAST="$(mrk_resolve_sparkle_tool "$DERIVED_DATA" generate_appcast)"
  DOWNLOAD_PREFIX="https://github.com/$REPOSITORY/releases/latest/download/"
  APPCAST_STAGE="$(/usr/bin/mktemp -d -t mrk-appcast.XXXXXX)"
  trap '/bin/rm -rf "$APPCAST_STAGE"' EXIT

  /bin/cp "$UPDATE_ZIP" "$APPCAST_STAGE/"
  [[ -f "$UPDATES_DIR/$BASE_NAME.md" ]] && /bin/cp "$UPDATES_DIR/$BASE_NAME.md" "$APPCAST_STAGE/"

  SIGNING_ARGS=(--account "${MRK_SPARKLE_KEY_ACCOUNT:-ed25519}")
  if [[ -n "${MRK_SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then
    SIGNING_ARGS=(--ed-key-file "$MRK_SPARKLE_PRIVATE_KEY_FILE")
  fi

  "$GENERATE_APPCAST" \
    "${SIGNING_ARGS[@]}" \
    --download-url-prefix "$DOWNLOAD_PREFIX" \
    --release-notes-url-prefix "$DOWNLOAD_PREFIX" \
    --maximum-versions 5 \
    --maximum-deltas 4 \
    --delta-compression lzfse \
    "$APPCAST_STAGE"

  [[ -f "$APPCAST_STAGE/appcast.xml" ]] || mrk_fail "Sparkle did not generate appcast.xml"
  /bin/cp "$APPCAST_STAGE/appcast.xml" "$UPDATES_DIR/appcast.xml"
  /bin/rm -rf "$APPCAST_STAGE"
  trap - EXIT
fi

# 3. Build, sign, notarize, and mount-verify the .dmg
DMG_PATH="$UPDATES_DIR/$BASE_NAME.dmg"
DMG_SUBMISSION_JSON="$NOTARY_DIR/notary-submit-dmg-$VERSION-$BUILD.json"
DMG_LOG_JSON="$NOTARY_DIR/notary-log-dmg-$VERSION-$BUILD.json"
DMG_STAGE="$(/usr/bin/mktemp -d -t mrk-dmg-stage.XXXXXX)"
DMG_MOUNT="$(/usr/bin/mktemp -d -t mrk-dmg-mount.XXXXXX)"
IS_MOUNTED=0

cleanup_dmg() {
  if [[ "$IS_MOUNTED" == "1" ]]; then
    /usr/bin/hdiutil detach "$DMG_MOUNT" -quiet || true
  fi
  /bin/rm -rf "$DMG_STAGE" "$DMG_MOUNT"
}
trap cleanup_dmg EXIT INT TERM

/usr/bin/ditto "$APP" "$DMG_STAGE/$APP_NAME.app"
/bin/ln -s /Applications "$DMG_STAGE/Applications"
/bin/rm -f "$DMG_PATH" "$DMG_SUBMISSION_JSON" "$DMG_LOG_JSON"

mrk_note "Creating signed disk image $DMG_PATH"
/usr/bin/hdiutil create \
  -quiet -ov -fs HFS+ -format UDZO -imagekey zlib-level=9 \
  -volname "$APP_NAME $VERSION" \
  -srcfolder "$DMG_STAGE" \
  "$DMG_PATH"

/usr/bin/codesign --sign "$SIGNING_IDENTITY" --timestamp "$DMG_PATH"
mrk_assert_signed_dmg "$DMG_PATH" "${MRK_DEVELOPMENT_TEAM:-}"

if [[ "$PREPARE_ONLY" != "1" ]]; then
  mrk_note "Submitting $DMG_PATH to Apple notarization"
  mrk_submit_notarization "$DMG_PATH" "$DMG_SUBMISSION_JSON" "$DMG_LOG_JSON"
  /usr/bin/xcrun stapler staple "$DMG_PATH"
  mrk_assert_notarized_dmg "$DMG_PATH" "${MRK_DEVELOPMENT_TEAM:-}"
fi

/usr/bin/hdiutil attach -quiet -readonly -nobrowse -mountpoint "$DMG_MOUNT" "$DMG_PATH"
IS_MOUNTED=1
[[ -d "$DMG_MOUNT/$APP_NAME.app" ]] || mrk_fail "DMG missing $APP_NAME.app"
[[ "$(/usr/bin/readlink "$DMG_MOUNT/Applications")" == "/Applications" ]] \
  || mrk_fail "DMG missing /Applications symlink"

EXEC_NAME="$(mrk_plist_value CFBundleExecutable "$APP/Contents/Info.plist")"
SRC_HASH="$(/usr/bin/shasum -a 256 "$APP/Contents/MacOS/$EXEC_NAME" | /usr/bin/awk '{print $1}')"
MNT_HASH="$(/usr/bin/shasum -a 256 "$DMG_MOUNT/$APP_NAME.app/Contents/MacOS/$EXEC_NAME" | /usr/bin/awk '{print $1}')"
[[ "$SRC_HASH" == "$MNT_HASH" ]] || mrk_fail "mounted DMG executable hash differs from signed app"

/usr/bin/hdiutil detach "$DMG_MOUNT" -quiet
IS_MOUNTED=0
cleanup_dmg
trap - EXIT INT TERM

# 4. Generate SHA256SUMS and release.json manifest
mrk_note "Writing SHA256SUMS and release.json"
(
  cd "$UPDATES_DIR"
  /bin/rm -f SHA256SUMS release.json
  /usr/bin/shasum -a 256 "$BASE_NAME.dmg" "$BASE_NAME.zip" > SHA256SUMS
  if [[ -f appcast.xml ]]; then
    /usr/bin/shasum -a 256 appcast.xml >> SHA256SUMS
  fi
)

COMMIT_SHA="$(/usr/bin/git -C "$PROJECT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
/bin/cat <<EOF > "$UPDATES_DIR/release.json"
{
  "app": "$APP_NAME",
  "bundleId": "$BUNDLE_ID",
  "version": "$VERSION",
  "build": "$BUILD",
  "commit": "$COMMIT_SHA",
  "repository": "$REPOSITORY",
  "sparkleEnabled": $( [[ "$ENABLE_SPARKLE" == "1" ]] && echo true || echo false ),
  "preparedOnly": $( [[ "$PREPARE_ONLY" == "1" ]] && echo true || echo false )
}
EOF

mrk_note "Release artifacts ready in $UPDATES_DIR"
