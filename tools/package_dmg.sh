#!/bin/bash
# Package a signed Triton2Mac.app into a signed DMG for direct distribution.
#
# Usage:
#   DISTRIBUTION_SIGN_IDENTITY="Developer ID Application: ..." \
#     tools/package_dmg.sh [path/to/Triton2Mac.app]

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_PATH="${1:-$ROOT_DIR/build/Triton2Mac.app}"
SIGN_IDENTITY="${DISTRIBUTION_SIGN_IDENTITY:-${CODE_SIGN_IDENTITY:-}}"
DIST_DIR="$ROOT_DIR/dist"
PLISTBUDDY="/usr/libexec/PlistBuddy"

if [ ! -d "$APP_PATH" ]; then
    echo "App not found at $APP_PATH" >&2
    exit 1
fi
if [ -z "$SIGN_IDENTITY" ]; then
    echo "DISTRIBUTION_SIGN_IDENTITY is required to sign the DMG." >&2
    exit 1
fi
if ! security find-identity -v -p codesigning \
    | grep -F -- "$SIGN_IDENTITY" \
    | grep -F -- "Developer ID Application" >/dev/null; then
    echo "Signing identity does not look like a Developer ID Application certificate." >&2
    exit 1
fi

VERSION="$("$PLISTBUDDY" -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)"
BUILD="$("$PLISTBUDDY" -c 'Print :CFBundleVersion' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)"
if [ -z "$VERSION" ] || [ "$VERSION" = '$(MARKETING_VERSION)' ]; then
    VERSION="dev"
fi
if [ -n "$BUILD" ] && [ "$BUILD" != '$(CURRENT_PROJECT_VERSION)' ]; then
    VERSION="${VERSION}-${BUILD}"
fi

mkdir -p "$DIST_DIR"
STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/triton2mac-dmg.XXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT

# The .app may already carry a stapled notarization ticket when this script
# runs as phase 2 of tools/notarize_release.sh. cp -R preserves the ticket.
cp -R "$APP_PATH" "$STAGING_DIR/Triton2Mac.app"
ln -s /Applications "$STAGING_DIR/Applications"

DMG_PATH="$DIST_DIR/Triton2Mac-${VERSION}.dmg"
/bin/rm -f "$DMG_PATH"

hdiutil create \
    -volname "Triton2Mac" \
    -srcfolder "$STAGING_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH" >/dev/null

codesign -s "$SIGN_IDENTITY" -f --timestamp "$DMG_PATH" >/dev/null

echo "Packaged and signed: $DMG_PATH"
