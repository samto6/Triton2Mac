#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [ -z "${DEVELOPMENT_TEAM:-}" ]; then
    echo "DEVELOPMENT_TEAM is not set in the environment." >&2
    echo "Run: export DEVELOPMENT_TEAM=YOURTEAMID before invoking this script." >&2
    exit 1
fi
if [ -z "${CODE_SIGN_IDENTITY:-}" ]; then
    echo "CODE_SIGN_IDENTITY is not set in the environment." >&2
    echo "Run: export CODE_SIGN_IDENTITY=YOURCERTSHA1 before invoking this script." >&2
    exit 1
fi

SIGN_IDENTITY="$CODE_SIGN_IDENTITY"

if ! security find-identity -v -p codesigning | grep -F -- "$SIGN_IDENTITY" >/dev/null; then
    echo "CODE_SIGN_IDENTITY does not match a valid code-signing identity in this keychain." >&2
    echo "Run: security find-identity -v -p codesigning" >&2
    echo "Then export CODE_SIGN_IDENTITY to a listed SHA-1 or identity name." >&2
    exit 1
fi

BUILD_CONFIGURATION="${CONFIGURATION:-Release}"
ALLOW_ANY_USERCLIENT_ACCESS="${TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS:-0}"
echo "Using development team: $DEVELOPMENT_TEAM"
echo "Using code signing identity: $SIGN_IDENTITY"
echo "Using build configuration: $BUILD_CONFIGURATION"
if [ "$ALLOW_ANY_USERCLIENT_ACCESS" = "1" ]; then
    echo "WARNING: TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1 is enabled." >&2
    echo "WARNING: The DriverKit extension will allow any local process to open its user client." >&2
    echo "WARNING: Use this only for local development." >&2
fi

# Apple requires the dext filename to equal its CFBundleIdentifier. sysextd
# walks Contents/Library/SystemExtensions/ and pattern-matches the bundle id
# against the file name, not against the Info.plist. Mismatches fail
# activation with "Extension not found in App bundle" even if the bundle
# itself is fine.
DEXT_NAME="local.triton2mac.driver.dext"
SYSTEM_EXTENSIONS_DIR="$ROOT_DIR/build/Triton2Mac.app/Contents/Library/SystemExtensions"
BUILT_DEXT="$ROOT_DIR/build/xcode/$BUILD_CONFIGURATION/$DEXT_NAME"

# Build the daemon + GUI first. build_gui.sh self-bootstraps the Xcode
# project + iig sources on a fresh clone, and xcodebuild on the Triton2Mac
# app target pulls in the VirtualTritonDriver dext as a build dependency
# (see add_dependencies in CMakeLists.txt). After this completes, the dext
# bundle lands under build/xcode/{Debug,Release}/.
"$ROOT_DIR/build_gui.sh"

embed_dext() {
    local source="$1"
    if [ ! -d "$source" ]; then
        return 1
    fi
    if [ ! -d "$ROOT_DIR/build/Triton2Mac.app" ]; then
        return 1
    fi
    mkdir -p "$SYSTEM_EXTENSIONS_DIR"
    # Remove any previous naming variants so we never ship with two side-by-
    # side bundles that could confuse sysextd.
    /bin/rm -rf "$SYSTEM_EXTENSIONS_DIR/VirtualTritonDriver.dext"
    /bin/rm -rf "$SYSTEM_EXTENSIONS_DIR/$DEXT_NAME"
    cp -R "$source" "$SYSTEM_EXTENSIONS_DIR/$DEXT_NAME"
    # Nested code is already signed with its own entitlements and provisioning
    # profiles by Xcode. Sign only the outer app so the helper's DriverKit
    # user-client entitlement remains profile-backed.
    codesign -s "$SIGN_IDENTITY" -f --generate-entitlement-der \
        --entitlements "$ROOT_DIR/Triton2MacApp/Triton2Mac.entitlements" \
        "$ROOT_DIR/build/Triton2Mac.app" >/dev/null
}

if embed_dext "$BUILT_DEXT"; then
    echo "Embedded Xcode-built DriverKit extension from: $BUILT_DEXT"
else
    echo "Expected DriverKit extension not found at $BUILT_DEXT" >&2
    echo "build_gui.sh should produce the dext for the current $BUILD_CONFIGURATION configuration." >&2
    exit 1
fi
