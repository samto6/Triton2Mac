#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$ROOT_DIR/build/Triton2Mac.app"
CONTENTS_DIR="$APP_DIR/Contents"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
HELPERS_DIR="$CONTENTS_DIR/Helpers"
DAEMON="$ROOT_DIR/build/bin/triton2mac"
HELPER_APP="$HELPERS_DIR/Triton2MacDaemon.app"
XCODE_PROJECT="$ROOT_DIR/build/xcode/Triton2Mac.xcodeproj"
BUILD_CONFIGURATION="${CONFIGURATION:-Release}"
ALLOW_ANY_USERCLIENT_ACCESS="${TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS:-0}"
DRIVERKIT_DEPLOYMENT_TARGET="${TRITON2MAC_DRIVERKIT_DEPLOYMENT_TARGET:-22.0}"
XCODE_BUILT_APP="$ROOT_DIR/build/xcode/$BUILD_CONFIGURATION/Triton2Mac.app"
XCODE_BUILT_HELPER="$ROOT_DIR/build/xcode/$BUILD_CONFIGURATION/Triton2MacDaemon.app"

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

DRIVER_VERSION_STATE="$ROOT_DIR/build/.driver_cfversion_counter"
DRIVER_BUILD_DATE="$(date +%Y%m%d)"
DRIVER_VERSION_BASE="$(date +%Y.%m.%d)"
DRIVER_BUILD_COUNTER=1
if [ -f "$DRIVER_VERSION_STATE" ]; then
    read -r PREVIOUS_DATE PREVIOUS_COUNTER < "$DRIVER_VERSION_STATE" || true
    if [ "${PREVIOUS_DATE:-}" = "$DRIVER_BUILD_DATE" ] && [[ "${PREVIOUS_COUNTER:-}" =~ ^[0-9]+$ ]]; then
        DRIVER_BUILD_COUNTER=$((PREVIOUS_COUNTER + 1))
    fi
fi
if [ "$DRIVER_BUILD_COUNTER" -gt 255 ]; then
    echo "DriverKit CFBundleVersion daily build counter exceeded 255." >&2
    exit 1
fi
mkdir -p "$ROOT_DIR/build"
printf "%s %s\n" "$DRIVER_BUILD_DATE" "$DRIVER_BUILD_COUNTER" > "$DRIVER_VERSION_STATE"
DRIVER_CF_BUNDLE_VERSION="${DRIVER_VERSION_BASE}d${DRIVER_BUILD_COUNTER}"

echo "Using code signing identity: $SIGN_IDENTITY"
echo "Using development team: $DEVELOPMENT_TEAM"
echo "Using build configuration: $BUILD_CONFIGURATION"
echo "Using DriverKit build version: $DRIVER_CF_BUNDLE_VERSION"
echo "Using DriverKit deployment target: $DRIVERKIT_DEPLOYMENT_TARGET"
if [ "$ALLOW_ANY_USERCLIENT_ACCESS" = "1" ]; then
    echo "WARNING: TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1 is enabled." >&2
    echo "WARNING: The DriverKit extension will allow any local process to open its user client." >&2
    echo "WARNING: Use this only for local development." >&2
fi

# -----------------------------------------------------------------------------
# Step 1 — Build the daemon binary via cmake's Makefile generator.
# -----------------------------------------------------------------------------

echo "Building Triton2Mac daemon..."
cmake -S "$ROOT_DIR" -B "$ROOT_DIR/build" -DCMAKE_BUILD_TYPE="$BUILD_CONFIGURATION" \
    -DDEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
    -DDRIVER_CF_BUNDLE_VERSION="$DRIVER_CF_BUNDLE_VERSION" \
    -DTRITON2MAC_DRIVERKIT_DEPLOYMENT_TARGET="$DRIVERKIT_DEPLOYMENT_TARGET" \
    -DTRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS="$ALLOW_ANY_USERCLIENT_ACCESS"
cmake --build "$ROOT_DIR/build" --target triton2mac --config "$BUILD_CONFIGURATION" --parallel "$(sysctl -n hw.ncpu)"

if [ ! -x "$DAEMON" ]; then
    echo "Expected daemon not found at $DAEMON" >&2
    exit 1
fi

echo "Signing standalone Triton2Mac daemon without DriverKit client entitlement..."
codesign -s "$SIGN_IDENTITY" -f --generate-entitlement-der "$DAEMON" >/dev/null

# -----------------------------------------------------------------------------
# Step 1.5 — Self-bootstrap the DriverKit-aware Xcode project on first run
# (and re-run iig when the .iig source is newer than its generated output).
#
# The dext target in CMakeLists.txt depends on build/generated/VirtualTritonDriver.iig.cpp,
# which the DriverKit iig tool produces from VirtualTritonDriver.iig. Without
# this file, `cmake -G Xcode` fails with "No SOURCES given to target".
# The generated header is also #include'd via <local.triton2mac.driver/...>
# paths from the iig-emitted .iig.cpp, so the persona-subdir copies have to
# exist alongside it.
# -----------------------------------------------------------------------------

GENERATED_DIR="$ROOT_DIR/build/generated"
IIG_SOURCE="$ROOT_DIR/VirtualTritonDriver/VirtualTritonDriver.iig"
IIG_OUTPUT="$GENERATED_DIR/VirtualTritonDriver.iig.cpp"

if [ ! -f "$IIG_OUTPUT" ] || [ "$IIG_SOURCE" -nt "$IIG_OUTPUT" ]; then
    echo "Regenerating DriverKit iig sources..."
    DRIVERKIT_SDK="$(xcrun --sdk driverkit --show-sdk-path)"
    mkdir -p "$GENERATED_DIR"
    xcrun --sdk driverkit iig \
        --def "$IIG_SOURCE" \
        --header "$GENERATED_DIR/VirtualTritonDriver.h" \
        --impl "$IIG_OUTPUT" \
        --framework-name local.triton2mac.driver \
        --deployment-target "$DRIVERKIT_DEPLOYMENT_TARGET" \
        -- -x c++ -std=c++17 -D__IIG=1 -isysroot "$DRIVERKIT_SDK"
    # iig exits 0 even on output-write failures, so verify the file actually landed.
    if [ ! -f "$IIG_OUTPUT" ]; then
        echo "iig did not produce expected output at $IIG_OUTPUT" >&2
        exit 1
    fi
    mkdir -p "$GENERATED_DIR/local.triton2mac.driver"
    for h in VirtualTritonDriver VirtualTritonDualSenseDevice VirtualTritonUserClient; do
        cp "$GENERATED_DIR/VirtualTritonDriver.h" \
           "$GENERATED_DIR/local.triton2mac.driver/$h.h"
    done
fi

echo "Generating Xcode project..."
cmake -B "$ROOT_DIR/build/xcode" -G Xcode -S "$ROOT_DIR" \
    -DDEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
    -DDRIVER_CF_BUNDLE_VERSION="$DRIVER_CF_BUNDLE_VERSION" \
    -DTRITON2MAC_DRIVERKIT_DEPLOYMENT_TARGET="$DRIVERKIT_DEPLOYMENT_TARGET" \
    -DTRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS="$ALLOW_ANY_USERCLIENT_ACCESS"

# -----------------------------------------------------------------------------
# Step 2 — Build the SwiftUI app via xcodebuild.
#
# We can't use swiftc directly because the app claims the restricted
# entitlement com.apple.developer.system-extension.install, which AMFI
# rejects at launch unless backed by a provisioning profile. xcodebuild
# with automatic signing creates and embeds the profile.
# -----------------------------------------------------------------------------

echo "Building Triton2Mac.app and Triton2MacDaemon.app via xcodebuild..."
XCODEBUILD_ARGS=(
    -project "$XCODE_PROJECT"
    -target Triton2Mac
    -target Triton2MacDaemon
    -configuration "$BUILD_CONFIGURATION"
    -allowProvisioningUpdates
    DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM"
)
xcodebuild "${XCODEBUILD_ARGS[@]}" build

if [ ! -d "$XCODE_BUILT_APP" ]; then
    echo "Expected Xcode-built app not found at $XCODE_BUILT_APP" >&2
    echo "If xcodebuild succeeded but no .app appeared, check the Triton2Mac" >&2
    echo "target's Signing & Capabilities in Xcode — the team needs to be set." >&2
    exit 1
fi
if [ ! -d "$XCODE_BUILT_HELPER" ]; then
    echo "Expected Xcode-built helper not found at $XCODE_BUILT_HELPER" >&2
    echo "The helper must be built by Xcode so any restricted capabilities" >&2
    echo "are backed by a matching embedded provisioning profile." >&2
    exit 1
fi

# -----------------------------------------------------------------------------
# Step 3 — Copy the Xcode-built .app to the working location, then embed
# the Xcode-built daemon helper app.
# -----------------------------------------------------------------------------

echo "Assembling Triton2Mac.app at $APP_DIR..."
/bin/rm -rf "$APP_DIR"
cp -R "$XCODE_BUILT_APP" "$APP_DIR"

mkdir -p "$HELPERS_DIR"
/bin/rm -rf "$HELPER_APP"
cp -R "$XCODE_BUILT_HELPER" "$HELPER_APP"

# Note: the outer .app re-sign happens in build_all.sh after the dext is
# embedded. Doing it here would just be undone by that later re-sign.
echo "Built: $APP_DIR (outer signature pending dext embed)"
