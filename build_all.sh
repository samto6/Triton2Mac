#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [ -z "${DEVELOPMENT_TEAM:-}" ]; then
    echo "DEVELOPMENT_TEAM is not set in the environment." >&2
    echo "Run: export DEVELOPMENT_TEAM=YOURTEAMID before invoking this script." >&2
    exit 1
fi
BUILD_CONFIGURATION="${CONFIGURATION:-Release}"
ALLOW_ANY_USERCLIENT_ACCESS="${TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS:-0}"
DISTRIBUTION_MODE=0
APP_BUNDLE_ID="${TRITON2MAC_APP_BUNDLE_ID:-com.samto6.Triton2Mac}"
DAEMON_BUNDLE_ID="${TRITON2MAC_DAEMON_BUNDLE_ID:-com.samto6.Triton2Mac.daemon}"
DRIVER_BUNDLE_ID="${TRITON2MAC_DRIVER_BUNDLE_ID:-com.samto6.Triton2Mac.driver}"
APP_PROFILE_SPECIFIER="${TRITON2MAC_APP_PROFILE_SPECIFIER:-}"
DAEMON_PROFILE_SPECIFIER="${TRITON2MAC_DAEMON_PROFILE_SPECIFIER:-}"
DRIVER_PROFILE_SPECIFIER="${TRITON2MAC_DRIVER_PROFILE_SPECIFIER:-}"

if [ "$APP_BUNDLE_ID" != "com.samto6.Triton2Mac" ] \
    || [ "$DAEMON_BUNDLE_ID" != "com.samto6.Triton2Mac.daemon" ] \
    || [ "$DRIVER_BUNDLE_ID" != "com.samto6.Triton2Mac.driver" ]; then
    echo "Custom TRITON2MAC_*_BUNDLE_ID values are not supported yet." >&2
    echo "The Info.plists and runtime DriverKit gates still contain fixed com.samto6.Triton2Mac identifiers." >&2
    exit 1
fi

# Distribution-signing path. Activated by setting DISTRIBUTION_SIGN_IDENTITY
# to a "Developer ID Application" identity (SHA-1 or full name) and providing
# explicit distribution profile specifiers for the app, helper, and dext.
if [ -n "${DISTRIBUTION_SIGN_IDENTITY:-}" ]; then
    DISTRIBUTION_MODE=1
    if [ "$ALLOW_ANY_USERCLIENT_ACCESS" = "1" ]; then
        echo "Refusing to build: TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1 must not be" >&2
        echo "set in distribution mode. The broad DriverKit user-client entitlement" >&2
        echo "is development-only and must never appear in a distributed artifact." >&2
        exit 1
    fi
    for required_var in \
        TRITON2MAC_APP_PROFILE_SPECIFIER \
        TRITON2MAC_DAEMON_PROFILE_SPECIFIER \
        TRITON2MAC_DRIVER_PROFILE_SPECIFIER; do
        if [ -z "${!required_var:-}" ]; then
            echo "$required_var is required in distribution mode." >&2
            exit 1
        fi
    done
    if ! security find-identity -v -p codesigning | grep -F -- "$DISTRIBUTION_SIGN_IDENTITY" >/dev/null; then
        echo "DISTRIBUTION_SIGN_IDENTITY does not match an identity in this keychain." >&2
        echo "Run: security find-identity -v -p codesigning" >&2
        exit 1
    fi
    if ! security find-identity -v -p codesigning \
        | grep -F -- "$DISTRIBUTION_SIGN_IDENTITY" \
        | grep -F -- "Developer ID Application" >/dev/null; then
        echo "DISTRIBUTION_SIGN_IDENTITY does not look like a Developer ID Application" >&2
        echo "certificate. Notarization will reject a build signed with any other" >&2
        echo "identity (e.g. Apple Development or Mac Installer)." >&2
        exit 1
    fi
    SIGN_IDENTITY="$DISTRIBUTION_SIGN_IDENTITY"
    export CODE_SIGN_IDENTITY="$DISTRIBUTION_SIGN_IDENTITY"
else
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
fi

echo "Using development team: $DEVELOPMENT_TEAM"
if [ "$DISTRIBUTION_MODE" = "1" ]; then
    echo "Signing mode: DISTRIBUTION (Developer ID Application — notarization-ready)"
    echo "Using distribution identity: $SIGN_IDENTITY"
    echo "Using app profile: $APP_PROFILE_SPECIFIER"
    echo "Using helper profile: $DAEMON_PROFILE_SPECIFIER"
    echo "Using dext profile: $DRIVER_PROFILE_SPECIFIER"
else
    echo "Signing mode: development"
    echo "Using code signing identity: $SIGN_IDENTITY"
fi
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
DEXT_NAME="${DRIVER_BUNDLE_ID}.dext"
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
    local tmp_dir
    local app_entitlements
    if [ ! -d "$source" ]; then
        return 1
    fi
    if [ ! -d "$ROOT_DIR/build/Triton2Mac.app" ]; then
        return 1
    fi
    tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/triton2mac-resign.XXXXXX")"
    app_entitlements="$tmp_dir/app-entitlements.plist"
    trap 'rm -rf "$tmp_dir"' RETURN
    if ! codesign -d --entitlements :- "$ROOT_DIR/build/Triton2Mac.app" >"$app_entitlements" 2>/dev/null; then
        echo "Could not extract Xcode-signed app entitlements before dext embed." >&2
        return 1
    fi
    if ! plutil -lint "$app_entitlements" >/dev/null 2>&1; then
        echo "Extracted app entitlements are not a valid plist." >&2
        return 1
    fi
    mkdir -p "$SYSTEM_EXTENSIONS_DIR"
    # Remove any previous naming variants so we never ship with two side-by-
    # side bundles that could confuse sysextd.
    /bin/rm -rf "$SYSTEM_EXTENSIONS_DIR/VirtualTritonDriver.dext"
    /bin/rm -rf "$SYSTEM_EXTENSIONS_DIR/$DEXT_NAME"
    cp -R "$source" "$SYSTEM_EXTENSIONS_DIR/$DEXT_NAME"
    # Nested code is already signed with its own entitlements and provisioning
    # profiles by Xcode. Re-sign only the outer app after embedding the dext,
    # preserving the profile-backed entitlement set Xcode actually produced.
    codesign_args=(-s "$SIGN_IDENTITY" -f -o runtime --generate-entitlement-der)
    if [ "$DISTRIBUTION_MODE" = "1" ]; then
        codesign_args+=(--timestamp)
    fi
    codesign "${codesign_args[@]}" \
        --entitlements "$app_entitlements" \
        "$ROOT_DIR/build/Triton2Mac.app" >/dev/null
}

if embed_dext "$BUILT_DEXT"; then
    echo "Embedded Xcode-built DriverKit extension from: $BUILT_DEXT"
else
    echo "Expected DriverKit extension not found at $BUILT_DEXT" >&2
    echo "build_gui.sh should produce the dext for the current $BUILD_CONFIGURATION configuration." >&2
    exit 1
fi
