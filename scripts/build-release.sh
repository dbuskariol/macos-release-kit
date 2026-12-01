#!/usr/bin/env bash
set -euo pipefail

# Builds a universal Release .app bundle using Xcode / XcodeGen and exports
# dSYMs into dist/symbols/.
#
# Required env:
#   MRK_APP_NAME       Display / bundle name (e.g. Reccy)
#   MRK_SCHEME         Xcode scheme name
#   MRK_BUNDLE_ID      Expected CFBundleIdentifier
#
# Optional env:
#   MRK_PROJECT_DIR    Repo root (default: $PWD)
#   MRK_XCODEPROJ      Path to .xcodeproj relative to MRK_PROJECT_DIR (auto-detected)
#   MRK_ARCHITECTURES  Space-separated archs (default: "arm64 x86_64")
#   MRK_DEVELOPMENT_TEAM
#   MRK_CODESIGN_IDENTITY
#   MRK_DERIVED_DATA   Build output path (default: $RUNNER_TEMP/DerivedData or ~/Library/Developer/Xcode/DerivedData/$MRK_APP_NAME)
#   MRK_UNSIGNED       Set to 1 for CI verification without Developer ID signing

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$KIT_DIR/scripts/lib/release-lib.sh"

PROJECT_DIR="${MRK_PROJECT_DIR:-$PWD}"
APP_NAME="${MRK_APP_NAME:?MRK_APP_NAME is required}"
SCHEME="${MRK_SCHEME:?MRK_SCHEME is required}"
BUNDLE_ID="${MRK_BUNDLE_ID:?MRK_BUNDLE_ID is required}"
ARCHITECTURES="${MRK_ARCHITECTURES:-arm64 x86_64}"
UNSIGNED="${MRK_UNSIGNED:-0}"
DERIVED_DATA="${MRK_DERIVED_DATA:-${RUNNER_TEMP:-$HOME/Library/Developer/Xcode/DerivedData}/mrk-$APP_NAME}"
DIST_DIR="$PROJECT_DIR/dist"
ARCHIVE_PATH="$DERIVED_DATA/$APP_NAME.xcarchive"

cd "$PROJECT_DIR"

if [[ -f "$PROJECT_DIR/project.yml" ]]; then
  mrk_require_tool xcodegen
  mrk_note "Generating Xcode project from project.yml"
  xcodegen generate --spec "$PROJECT_DIR/project.yml"
fi

XCODEPROJ="${MRK_XCODEPROJ:-}"
if [[ -z "$XCODEPROJ" ]]; then
  XCODEPROJ="$(/usr/bin/find "$PROJECT_DIR" -maxdepth 1 -name '*.xcodeproj' -print -quit)"
fi
[[ -n "$XCODEPROJ" && -d "$XCODEPROJ" ]] || mrk_fail "no .xcodeproj found in $PROJECT_DIR"

/bin/rm -rf "$DIST_DIR" "$ARCHIVE_PATH"
/bin/mkdir -p "$DIST_DIR/symbols" "$DERIVED_DATA"

BUILD_ARGS=(
  -project "$XCODEPROJ"
  -scheme "$SCHEME"
  -configuration Release
  -derivedDataPath "$DERIVED_DATA"
  -archivePath "$ARCHIVE_PATH"
  "ARCHS=$ARCHITECTURES"
  ONLY_ACTIVE_ARCH=NO
)

if [[ "$UNSIGNED" == "1" ]]; then
  mrk_note "Building unsigned Release universal app ($APP_NAME)"
  BUILD_ARGS+=(
    CODE_SIGNING_ALLOWED=NO
    CODE_SIGNING_REQUIRED=NO
    CODE_SIGN_IDENTITY=""
  )
else
  SIGNING_IDENTITY="${MRK_CODESIGN_IDENTITY:-$(mrk_find_developer_id_identity)}"
  [[ -n "$SIGNING_IDENTITY" ]] || mrk_fail "no Developer ID Application signing identity available"
  mrk_note "Archiving signed Release universal app ($APP_NAME)"
  if [[ "${MRK_ALLOW_PROVISIONING_UPDATES:-0}" == "1" ]]; then
    BUILD_ARGS+=(
      -allowProvisioningUpdates
      CODE_SIGN_STYLE=Automatic
      ENABLE_HARDENED_RUNTIME=YES
      "OTHER_CODE_SIGN_FLAGS=--timestamp"
    )
    if [[ -n "${MRK_NOTARY_KEY_PATH:-}" && -f "${MRK_NOTARY_KEY_PATH:-}" ]]; then
      BUILD_ARGS+=(
        -authenticationKeyPath "$MRK_NOTARY_KEY_PATH"
        -authenticationKeyID "${MRK_NOTARY_KEY_ID:?MRK_NOTARY_KEY_ID required for provisioning updates}"
        -authenticationKeyIssuerID "${MRK_NOTARY_ISSUER_ID:?MRK_NOTARY_ISSUER_ID required for provisioning updates}"
      )
    fi
  else
    BUILD_ARGS+=(
      CODE_SIGN_STYLE=Manual
      "CODE_SIGN_IDENTITY=$SIGNING_IDENTITY"
      ENABLE_HARDENED_RUNTIME=YES
      "OTHER_CODE_SIGN_FLAGS=--timestamp"
    )
  fi
  if [[ -n "${MRK_DEVELOPMENT_TEAM:-}" ]]; then
    BUILD_ARGS+=("DEVELOPMENT_TEAM=$MRK_DEVELOPMENT_TEAM")
  fi
fi

/usr/bin/xcodebuild "${BUILD_ARGS[@]}" archive

BUILT_APP="$ARCHIVE_PATH/Products/Applications/$APP_NAME.app"
[[ -d "$BUILT_APP" ]] || mrk_fail "archived app not found at $BUILT_APP"

if [[ "$UNSIGNED" == "1" ]]; then
  /usr/bin/ditto "$BUILT_APP" "$DIST_DIR/$APP_NAME.app"
else
  # Exporting is a required distribution step: Xcode re-signs every nested
  # framework and Sparkle helper in the correct inside-out order with the
  # Developer ID identity, Hardened Runtime, and secure timestamp.
  EXPORT_PATH="$DERIVED_DATA/Export"
  EXPORT_OPTIONS_PLIST="$DERIVED_DATA/ExportOptions.plist"
  EXPORT_TEAM="${MRK_DEVELOPMENT_TEAM:-$(/usr/bin/awk -F= '/^TeamIdentifier=/{print $2; exit}' <<<"$(mrk_codesign_details "$BUILT_APP")")}"
  [[ -n "$EXPORT_TEAM" && "$EXPORT_TEAM" != "not set" ]] || mrk_fail "unable to determine Team ID for Developer ID export"

  /bin/rm -rf "$EXPORT_PATH" "$EXPORT_OPTIONS_PLIST"
  /usr/bin/plutil -create xml1 "$EXPORT_OPTIONS_PLIST"
  /usr/bin/plutil -insert method -string developer-id "$EXPORT_OPTIONS_PLIST"
  if [[ -n "${MRK_PROVISIONING_PROFILE_NAME:-}" && -n "${MRK_PROVISIONING_PROFILE_BUNDLE_ID:-}" ]]; then
    /usr/bin/plutil -insert signingStyle -string manual "$EXPORT_OPTIONS_PLIST"
    /usr/bin/plutil -insert provisioningProfiles -dictionary "$EXPORT_OPTIONS_PLIST"
    /usr/libexec/PlistBuddy -c "Add :provisioningProfiles:${MRK_PROVISIONING_PROFILE_BUNDLE_ID} string ${MRK_PROVISIONING_PROFILE_NAME}" "$EXPORT_OPTIONS_PLIST"
  elif [[ "${MRK_ALLOW_PROVISIONING_UPDATES:-0}" == "1" ]]; then
    /usr/bin/plutil -insert signingStyle -string automatic "$EXPORT_OPTIONS_PLIST"
  else
    /usr/bin/plutil -insert signingStyle -string manual "$EXPORT_OPTIONS_PLIST"
  fi
  /usr/bin/plutil -insert teamID -string "$EXPORT_TEAM" "$EXPORT_OPTIONS_PLIST"
  /usr/bin/plutil -insert signingCertificate -string "$SIGNING_IDENTITY" "$EXPORT_OPTIONS_PLIST"

  EXPORT_ARGS=(
    -exportArchive
    -archivePath "$ARCHIVE_PATH"
    -exportPath "$EXPORT_PATH"
    -exportOptionsPlist "$EXPORT_OPTIONS_PLIST"
  )
  if [[ -z "${MRK_PROVISIONING_PROFILE_NAME:-}" && "${MRK_ALLOW_PROVISIONING_UPDATES:-0}" == "1" ]]; then
    EXPORT_ARGS+=(-allowProvisioningUpdates)
    if [[ -n "${MRK_NOTARY_KEY_PATH:-}" && -f "${MRK_NOTARY_KEY_PATH:-}" ]]; then
      EXPORT_ARGS+=(
        -authenticationKeyPath "$MRK_NOTARY_KEY_PATH"
        -authenticationKeyID "$MRK_NOTARY_KEY_ID"
        -authenticationKeyIssuerID "$MRK_NOTARY_ISSUER_ID"
      )
    fi
  fi

  mrk_note "Exporting Developer ID signed app ($APP_NAME)"
  /usr/bin/xcodebuild "${EXPORT_ARGS[@]}"

  EXPORTED_APP="$EXPORT_PATH/$APP_NAME.app"
  [[ -d "$EXPORTED_APP" ]] || mrk_fail "Developer ID export did not produce $EXPORTED_APP"
  /usr/bin/ditto "$EXPORTED_APP" "$DIST_DIR/$APP_NAME.app"
fi

if [[ -d "$ARCHIVE_PATH/dSYMs" ]]; then
  SHORT_VERSION="$(mrk_plist_value CFBundleShortVersionString "$DIST_DIR/$APP_NAME.app/Contents/Info.plist")"
  BUILD_VERSION="$(mrk_plist_value CFBundleVersion "$DIST_DIR/$APP_NAME.app/Contents/Info.plist")"
  /usr/bin/ditto -c -k --keepParent "$ARCHIVE_PATH/dSYMs" \
    "$DIST_DIR/symbols/$APP_NAME-$SHORT_VERSION-$BUILD_VERSION-dSYMs.zip"
fi

if [[ "$UNSIGNED" != "1" ]]; then
  mrk_assert_release_app "$DIST_DIR/$APP_NAME.app" "$BUNDLE_ID" "${MRK_DEVELOPMENT_TEAM:-}" "$ARCHITECTURES"
fi

mrk_note "Built $DIST_DIR/$APP_NAME.app"
