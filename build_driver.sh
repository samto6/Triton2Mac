#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT_DIR/build/xcode"
GENERATED_DIR="$ROOT_DIR/build/generated"
DRIVERKIT_SDK="$(xcrun --sdk driverkit --show-sdk-path)"
DRIVER_BUNDLE_ID="${TRITON2MAC_DRIVER_BUNDLE_ID:-com.samto6.Triton2Mac.driver}"
DEXT_NAME="${DRIVER_BUNDLE_ID}.dext"
DEXT_DIR="$BUILD_DIR/Release/$DEXT_NAME"
ALLOW_ANY_USERCLIENT_ACCESS="${TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS:-0}"
DRIVERKIT_DEPLOYMENT_TARGET="${TRITON2MAC_DRIVERKIT_DEPLOYMENT_TARGET:-22.0}"

if [ "$DRIVER_BUNDLE_ID" != "com.samto6.Triton2Mac.driver" ]; then
    echo "Custom TRITON2MAC_DRIVER_BUNDLE_ID values are not supported yet." >&2
    echo "The Info.plist and runtime DriverKit gates still contain fixed com.samto6.Triton2Mac.driver identifiers." >&2
    exit 1
fi

echo "╔════════════════════════════════════════════════════════╗"
echo "║         Building DriverKit Extension via CMake         ║"
echo "╚════════════════════════════════════════════════════════╝"
echo ""

if [ "${TRITON2MAC_ALLOW_UNSIGNED_DRIVER:-}" = "1" ]; then
    SIGN_MODE="unsigned"
    echo "Building unsigned developer-only dext."
    echo "This path is only for SIP-disabled Macs with system extension developer mode enabled."
else
    SIGN_MODE="signed"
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
    echo "Using development team: $DEVELOPMENT_TEAM"
    echo "Using code signing identity: $CODE_SIGN_IDENTITY"
    if ! security find-identity -v -p codesigning | grep -F -- "$CODE_SIGN_IDENTITY" >/dev/null; then
        echo "CODE_SIGN_IDENTITY does not match a valid code-signing identity in this keychain." >&2
        echo "Run: security find-identity -v -p codesigning" >&2
        echo "Then export CODE_SIGN_IDENTITY to a listed SHA-1 or identity name." >&2
        exit 1
    fi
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
echo "Using DriverKit build version: $DRIVER_CF_BUNDLE_VERSION"
echo "Using DriverKit deployment target: $DRIVERKIT_DEPLOYMENT_TARGET"
if [ "$ALLOW_ANY_USERCLIENT_ACCESS" = "1" ]; then
    echo "WARNING: TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1 is enabled." >&2
    echo "WARNING: The DriverKit extension will allow any local process to open its user client." >&2
    echo "WARNING: Use this only for local development." >&2
fi

echo "Step 0: Generating DriverKit IIG sources..."
mkdir -p "$GENERATED_DIR"
xcrun --sdk driverkit iig \
    --def "$ROOT_DIR/VirtualTritonDriver/VirtualTritonDriver.iig" \
    --header "$GENERATED_DIR/VirtualTritonDriver.h" \
    --impl "$GENERATED_DIR/VirtualTritonDriver.iig.cpp" \
    --framework-name "$DRIVER_BUNDLE_ID" \
    --deployment-target "$DRIVERKIT_DEPLOYMENT_TARGET" \
    -- -x c++ -std=c++17 -D__IIG=1 -isysroot "$DRIVERKIT_SDK"

if [ ! -f "$GENERATED_DIR/VirtualTritonDriver.iig.cpp" ]; then
    echo "iig did not produce expected output at $GENERATED_DIR/VirtualTritonDriver.iig.cpp" >&2
    exit 1
fi

mkdir -p "$GENERATED_DIR/$DRIVER_BUNDLE_ID"
for h in VirtualTritonDriver VirtualTritonDualSenseDevice VirtualTritonUserClient; do
    cp "$GENERATED_DIR/VirtualTritonDriver.h" "$GENERATED_DIR/$DRIVER_BUNDLE_ID/$h.h"
done

echo "Step 1: Regenerating Xcode project..."
CMAKE_ARGS=(
    -B "$BUILD_DIR"
    -G Xcode
    -S "$ROOT_DIR"
    -DDRIVER_CF_BUNDLE_VERSION="$DRIVER_CF_BUNDLE_VERSION"
    -DTRITON2MAC_DRIVERKIT_DEPLOYMENT_TARGET="$DRIVERKIT_DEPLOYMENT_TARGET"
    -DTRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS="$ALLOW_ANY_USERCLIENT_ACCESS"
    -DTRITON2MAC_DRIVER_BUNDLE_ID="$DRIVER_BUNDLE_ID"
)
if [ "$SIGN_MODE" = "signed" ]; then
    CMAKE_ARGS+=( -DDEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" )
fi
cmake "${CMAKE_ARGS[@]}"

echo "Step 2: Compiling driver..."
XCODEBUILD_ARGS=(
    -project "$BUILD_DIR/Triton2Mac.xcodeproj"
    -target VirtualTritonDriver
    -configuration Release
)
if [ "$SIGN_MODE" = "signed" ]; then
    XCODEBUILD_ARGS+=(
        DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM"
        CODE_SIGN_IDENTITY="$CODE_SIGN_IDENTITY"
        CODE_SIGN_STYLE=Automatic
    )
else
    XCODEBUILD_ARGS+=(
        CODE_SIGN_IDENTITY=""
        CODE_SIGNING_REQUIRED=NO
        CODE_SIGNING_ALLOWED=NO
    )
fi
xcodebuild "${XCODEBUILD_ARGS[@]}" build

if [ ! -d "$DEXT_DIR" ]; then
    echo "Expected DriverKit extension not found at $DEXT_DIR" >&2
    exit 1
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  DriverKit Extension Built Successfully!"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "Location: $DEXT_DIR"
if [ "$SIGN_MODE" = "unsigned" ]; then
    echo ""
    echo "Developer-only load path:"
    echo "  sudo cp -R $DEXT_DIR /Library/SystemExtensions/"
    echo "  sudo kmutil load -p /Library/SystemExtensions/$DEXT_NAME"
fi
echo ""
