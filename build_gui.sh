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
APP_BUNDLE_ID="${TRITON2MAC_APP_BUNDLE_ID:-com.samto6.Triton2Mac}"
DAEMON_BUNDLE_ID="${TRITON2MAC_DAEMON_BUNDLE_ID:-com.samto6.Triton2Mac.daemon}"
DRIVER_BUNDLE_ID="${TRITON2MAC_DRIVER_BUNDLE_ID:-com.samto6.Triton2Mac.driver}"
APP_PROFILE_SPECIFIER="${TRITON2MAC_APP_PROFILE_SPECIFIER:-}"
DAEMON_PROFILE_SPECIFIER="${TRITON2MAC_DAEMON_PROFILE_SPECIFIER:-}"
DRIVER_PROFILE_SPECIFIER="${TRITON2MAC_DRIVER_PROFILE_SPECIFIER:-}"
DISTRIBUTION_MODE=0
XCODE_BUILT_APP="$ROOT_DIR/build/xcode/$BUILD_CONFIGURATION/Triton2Mac.app"
XCODE_BUILT_HELPER="$ROOT_DIR/build/xcode/$BUILD_CONFIGURATION/Triton2MacDaemon.app"

if [ -z "${DEVELOPMENT_TEAM:-}" ]; then
    echo "DEVELOPMENT_TEAM is not set in the environment." >&2
    echo "Run: export DEVELOPMENT_TEAM=YOURTEAMID before invoking this script." >&2
    exit 1
fi
if [ "$APP_BUNDLE_ID" != "com.samto6.Triton2Mac" ] \
    || [ "$DAEMON_BUNDLE_ID" != "com.samto6.Triton2Mac.daemon" ] \
    || [ "$DRIVER_BUNDLE_ID" != "com.samto6.Triton2Mac.driver" ]; then
    echo "Custom TRITON2MAC_*_BUNDLE_ID values are not supported yet." >&2
    echo "The Info.plists and runtime DriverKit gates still contain fixed com.samto6.Triton2Mac identifiers." >&2
    exit 1
fi

if [ -n "${DISTRIBUTION_SIGN_IDENTITY:-}" ]; then
    DISTRIBUTION_MODE=1
    if [ "$ALLOW_ANY_USERCLIENT_ACCESS" = "1" ]; then
        echo "Refusing to build: TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1 must not be set in distribution mode." >&2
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
    SIGN_IDENTITY="$DISTRIBUTION_SIGN_IDENTITY"
    export CODE_SIGN_IDENTITY="$DISTRIBUTION_SIGN_IDENTITY"
elif [ -n "${CODE_SIGN_IDENTITY:-}" ]; then
    SIGN_IDENTITY="$CODE_SIGN_IDENTITY"
else
    echo "CODE_SIGN_IDENTITY is not set in the environment." >&2
    echo "Run: export CODE_SIGN_IDENTITY=YOURCERTSHA1 before invoking this script." >&2
    exit 1
fi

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

if [ "$DISTRIBUTION_MODE" = "1" ]; then
    if ! security find-identity -v -p codesigning \
        | grep -F -- "$SIGN_IDENTITY" \
        | grep -F -- "Developer ID Application" >/dev/null; then
        echo "DISTRIBUTION_SIGN_IDENTITY does not look like a Developer ID Application certificate." >&2
        exit 1
    fi
    echo "Signing mode: DISTRIBUTION (Developer ID Application)"
    echo "Using distribution identity: $SIGN_IDENTITY"
    echo "Using app profile: $APP_PROFILE_SPECIFIER"
    echo "Using helper profile: $DAEMON_PROFILE_SPECIFIER"
    echo "Using dext profile: $DRIVER_PROFILE_SPECIFIER"
else
    echo "Signing mode: development"
    echo "Using code signing identity: $SIGN_IDENTITY"
fi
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
CMAKE_COMMON_ARGS=(
    -DDEVELOPMENT_TEAM="$DEVELOPMENT_TEAM"
    -DDRIVER_CF_BUNDLE_VERSION="$DRIVER_CF_BUNDLE_VERSION"
    -DTRITON2MAC_DRIVERKIT_DEPLOYMENT_TARGET="$DRIVERKIT_DEPLOYMENT_TARGET"
    -DTRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS="$ALLOW_ANY_USERCLIENT_ACCESS"
    -DTRITON2MAC_APP_BUNDLE_ID="$APP_BUNDLE_ID"
    -DTRITON2MAC_DAEMON_BUNDLE_ID="$DAEMON_BUNDLE_ID"
    -DTRITON2MAC_DRIVER_BUNDLE_ID="$DRIVER_BUNDLE_ID"
)
if [ "$DISTRIBUTION_MODE" = "1" ]; then
    CMAKE_COMMON_ARGS+=(
        -DTRITON2MAC_DISTRIBUTION_SIGNING=ON
        -DTRITON2MAC_DISTRIBUTION_CODE_SIGN_IDENTITY="$SIGN_IDENTITY"
        -DTRITON2MAC_APP_PROFILE_SPECIFIER="$APP_PROFILE_SPECIFIER"
        -DTRITON2MAC_DAEMON_PROFILE_SPECIFIER="$DAEMON_PROFILE_SPECIFIER"
        -DTRITON2MAC_DRIVER_PROFILE_SPECIFIER="$DRIVER_PROFILE_SPECIFIER"
    )
fi

cmake -S "$ROOT_DIR" -B "$ROOT_DIR/build" -DCMAKE_BUILD_TYPE="$BUILD_CONFIGURATION" \
    "${CMAKE_COMMON_ARGS[@]}"
cmake --build "$ROOT_DIR/build" --target triton2mac --config "$BUILD_CONFIGURATION" --parallel "$(sysctl -n hw.ncpu)"

if [ ! -x "$DAEMON" ]; then
    echo "Expected daemon not found at $DAEMON" >&2
    exit 1
fi

echo "Signing standalone Triton2Mac daemon without DriverKit client entitlement..."
codesign_args=(-s "$SIGN_IDENTITY" -f -o runtime --generate-entitlement-der)
if [ "$DISTRIBUTION_MODE" = "1" ]; then
    codesign_args+=(--timestamp)
fi
codesign "${codesign_args[@]}" "$DAEMON" >/dev/null

# -----------------------------------------------------------------------------
# Step 1.5 — Self-bootstrap the DriverKit-aware Xcode project on first run
# (and re-run iig when the .iig source is newer than its generated output).
#
# The dext target in CMakeLists.txt depends on build/generated/VirtualTritonDriver.iig.cpp,
# which the DriverKit iig tool produces from VirtualTritonDriver.iig. Without
# this file, `cmake -G Xcode` fails with "No SOURCES given to target".
# The generated header is also #include'd via <$DRIVER_BUNDLE_ID/...>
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
        --framework-name "$DRIVER_BUNDLE_ID" \
        --deployment-target "$DRIVERKIT_DEPLOYMENT_TARGET" \
        -- -x c++ -std=c++17 -D__IIG=1 -isysroot "$DRIVERKIT_SDK"
    # iig exits 0 even on output-write failures, so verify the file actually landed.
    if [ ! -f "$IIG_OUTPUT" ]; then
        echo "iig did not produce expected output at $IIG_OUTPUT" >&2
        exit 1
    fi
    mkdir -p "$GENERATED_DIR/$DRIVER_BUNDLE_ID"
    for h in VirtualTritonDriver VirtualTritonDualSenseDevice VirtualTritonUserClient; do
        cp "$GENERATED_DIR/VirtualTritonDriver.h" \
           "$GENERATED_DIR/$DRIVER_BUNDLE_ID/$h.h"
    done
fi

echo "Generating Xcode project..."
cmake -B "$ROOT_DIR/build/xcode" -G Xcode -S "$ROOT_DIR" \
    "${CMAKE_COMMON_ARGS[@]}"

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
if [ "$DISTRIBUTION_MODE" = "1" ]; then
    XCODEBUILD_ARGS+=(CODE_SIGN_IDENTITY="$SIGN_IDENTITY")
fi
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
