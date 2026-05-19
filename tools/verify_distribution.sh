#!/bin/bash
# Verify that build/Triton2Mac.app is shaped correctly for a notarized
# Developer ID release. This checks signatures, signed entitlements, embedded
# provisioning profiles, and the DriverKit app/helper/dext entitlement link.
#
# Usage:
#   tools/verify_distribution.sh [path/to/Triton2Mac.app]

set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_PATH="${1:-$ROOT_DIR/build/Triton2Mac.app}"
APP_BUNDLE_ID="${TRITON2MAC_APP_BUNDLE_ID:-com.samto6.Triton2Mac}"
DAEMON_BUNDLE_ID="${TRITON2MAC_DAEMON_BUNDLE_ID:-com.samto6.Triton2Mac.daemon}"
DRIVER_BUNDLE_ID="${TRITON2MAC_DRIVER_BUNDLE_ID:-com.samto6.Triton2Mac.driver}"
EXPECTED_TEAM_ID="${DEVELOPMENT_TEAM:-}"
DEXT_PATH="$APP_PATH/Contents/Library/SystemExtensions/${DRIVER_BUNDLE_ID}.dext"
HELPER_APP="$APP_PATH/Contents/Helpers/Triton2MacDaemon.app"
PLISTBUDDY="/usr/libexec/PlistBuddy"

FAILURES=0
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/triton2mac-verify.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

ok()   { printf "  \033[32mOK\033[0m   %s\n" "$1"; }
fail() { printf "  \033[31mFAIL\033[0m %s\n" "$1"; FAILURES=$((FAILURES + 1)); }
note() { printf "  \033[33mNOTE\033[0m %s\n" "$1"; }

plist_value() {
    "$PLISTBUDDY" -c "Print :$2" "$1" 2>/dev/null
}

plist_bool_true() {
    local value
    value="$(plist_value "$1" "$2" || true)"
    [ "$value" = "true" ] || [ "$value" = "1" ]
}

plist_has_key() {
    plist_value "$1" "$2" >/dev/null 2>&1
}

plist_array_contains() {
    plist_value "$1" "$2" 2>/dev/null | grep -F -q "$3"
}

extract_entitlements() {
    local target="$1"
    local out="$2"
    if ! codesign -d --entitlements :- "$target" >"$out" 2>/dev/null; then
        return 1
    fi
    plutil -lint "$out" >/dev/null 2>&1
}

decode_profile() {
    local profile="$1"
    local out="$2"
    security cms -D -i "$profile" >"$out" 2>/dev/null
}

profile_path_for_bundle() {
    local bundle="$1"
    local candidate
    for candidate in \
        "$bundle/Contents/embedded.provisionprofile" \
        "$bundle/embedded.provisionprofile"; do
        if [ -f "$candidate" ]; then
            printf "%s\n" "$candidate"
            return 0
        fi
    done
    return 1
}

require_bool_entitlement() {
    local entitlements="$1"
    local key="$2"
    local label="$3"
    if plist_bool_true "$entitlements" "$key"; then
        ok "$label has $key"
    else
        fail "$label missing $key=true"
    fi
}

require_profile_bool_entitlement() {
    local profile="$1"
    local key="$2"
    local label="$3"
    if plist_bool_true "$profile" "Entitlements:$key"; then
        ok "$label profile grants $key"
    else
        fail "$label profile does not grant $key"
    fi
}

forbid_entitlement() {
    local entitlements="$1"
    local key="$2"
    local label="$3"
    if plist_has_key "$entitlements" "$key"; then
        fail "$label must not carry $key"
    else
        ok "$label does not carry $key"
    fi
}

require_profile_application_identifier() {
    local profile="$1"
    local expected_bundle_id="$2"
    local label="$3"
    local app_id
    local prefix
    local suffix
    app_id="$(plist_value "$profile" "Entitlements:application-identifier" || true)"
    prefix="${app_id%%.*}"
    suffix="${app_id#*.}"
    if [ -n "$app_id" ] && [ "$suffix" = "$expected_bundle_id" ]; then
        ok "$label profile application-identifier matches $expected_bundle_id"
    else
        fail "$label profile application-identifier is ${app_id:-missing}; expected *.$expected_bundle_id"
    fi
    if [ -n "$EXPECTED_TEAM_ID" ]; then
        if [ "$prefix" = "$EXPECTED_TEAM_ID" ]; then
            ok "$label profile team is $EXPECTED_TEAM_ID"
        else
            fail "$label profile team is ${prefix:-missing}; expected $EXPECTED_TEAM_ID"
        fi
    fi
}

require_bundle_id() {
    local info_plist="$1"
    local expected="$2"
    local label="$3"
    local actual
    actual="$(plist_value "$info_plist" "CFBundleIdentifier" || true)"
    if [ "$actual" = "$expected" ]; then
        ok "$label bundle id is $expected"
    else
        fail "$label bundle id is ${actual:-missing}; expected $expected"
    fi
}

if [ ! -d "$APP_PATH" ]; then
    echo "App not found at $APP_PATH" >&2
    exit 1
fi
if [ ! -d "$DEXT_PATH" ]; then
    echo "Dext not found at $DEXT_PATH" >&2
    echo "(Expected the dext to match TRITON2MAC_DRIVER_BUNDLE_ID=$DRIVER_BUNDLE_ID)" >&2
    exit 1
fi
if [ ! -d "$HELPER_APP" ]; then
    echo "Helper not found at $HELPER_APP" >&2
    exit 1
fi

APP_ENT="$TMP_DIR/app-entitlements.plist"
HELPER_ENT="$TMP_DIR/helper-entitlements.plist"
DEXT_ENT="$TMP_DIR/dext-entitlements.plist"
APP_PROFILE_PLIST="$TMP_DIR/app-profile.plist"
HELPER_PROFILE_PLIST="$TMP_DIR/helper-profile.plist"
DEXT_PROFILE_PLIST="$TMP_DIR/dext-profile.plist"

echo "Verifying $APP_PATH"
echo ""

echo "[bundle identifiers]"
require_bundle_id "$APP_PATH/Contents/Info.plist" "$APP_BUNDLE_ID" "app"
require_bundle_id "$HELPER_APP/Contents/Info.plist" "$DAEMON_BUNDLE_ID" "helper"
if [ -f "$DEXT_PATH/Contents/Info.plist" ]; then
    DEXT_INFO_PLIST="$DEXT_PATH/Contents/Info.plist"
else
    DEXT_INFO_PLIST="$DEXT_PATH/Info.plist"
fi
require_bundle_id "$DEXT_INFO_PLIST" "$DRIVER_BUNDLE_ID" "dext"

echo ""
echo "[signed entitlements]"
if extract_entitlements "$APP_PATH" "$APP_ENT"; then
    require_bool_entitlement "$APP_ENT" "com.apple.developer.system-extension.install" "app"
else
    fail "could not extract app entitlements"
fi
if extract_entitlements "$HELPER_APP" "$HELPER_ENT"; then
    if plist_array_contains "$HELPER_ENT" "com.apple.developer.driverkit.userclient-access" "$DRIVER_BUNDLE_ID"; then
        ok "helper userclient-access lists $DRIVER_BUNDLE_ID"
    else
        fail "helper userclient-access does not list $DRIVER_BUNDLE_ID"
    fi
else
    fail "could not extract helper entitlements"
fi
if extract_entitlements "$DEXT_PATH" "$DEXT_ENT"; then
    for key in \
        "com.apple.developer.driverkit" \
        "com.apple.developer.driverkit.family.hid.device" \
        "com.apple.developer.driverkit.family.hid.virtual.device" \
        "com.apple.developer.driverkit.transport.hid"; do
        require_bool_entitlement "$DEXT_ENT" "$key" "dext"
    done
    forbid_entitlement "$DEXT_ENT" "com.apple.developer.driverkit.allow-any-userclient-access" "dext"
else
    fail "could not extract dext entitlements"
fi

echo ""
echo "[no get-task-allow]"
for item in "app:$APP_ENT" "helper:$HELPER_ENT" "dext:$DEXT_ENT"; do
    label="${item%%:*}"
    entitlements="${item#*:}"
    if [ -f "$entitlements" ] && plist_bool_true "$entitlements" "com.apple.security.get-task-allow"; then
        fail "$label has get-task-allow=true"
    else
        ok "$label"
    fi
done

echo ""
echo "[embedded provisioning profiles]"
APP_PROFILE="$(profile_path_for_bundle "$APP_PATH" || true)"
HELPER_PROFILE="$(profile_path_for_bundle "$HELPER_APP" || true)"
DEXT_PROFILE="$(profile_path_for_bundle "$DEXT_PATH" || true)"
if [ -n "$APP_PROFILE" ] && decode_profile "$APP_PROFILE" "$APP_PROFILE_PLIST"; then
    require_profile_application_identifier "$APP_PROFILE_PLIST" "$APP_BUNDLE_ID" "app"
    require_profile_bool_entitlement "$APP_PROFILE_PLIST" "com.apple.developer.system-extension.install" "app"
else
    fail "app is missing a decodable embedded provisioning profile"
fi
if [ -n "$HELPER_PROFILE" ] && decode_profile "$HELPER_PROFILE" "$HELPER_PROFILE_PLIST"; then
    require_profile_application_identifier "$HELPER_PROFILE_PLIST" "$DAEMON_BUNDLE_ID" "helper"
    if plist_array_contains "$HELPER_PROFILE_PLIST" "Entitlements:com.apple.developer.driverkit.userclient-access" "$DRIVER_BUNDLE_ID"; then
        ok "helper profile grants userclient-access to $DRIVER_BUNDLE_ID"
    else
        fail "helper profile does not grant userclient-access to $DRIVER_BUNDLE_ID"
    fi
else
    fail "helper is missing a decodable embedded provisioning profile"
fi
if [ -n "$DEXT_PROFILE" ] && decode_profile "$DEXT_PROFILE" "$DEXT_PROFILE_PLIST"; then
    require_profile_application_identifier "$DEXT_PROFILE_PLIST" "$DRIVER_BUNDLE_ID" "dext"
    for key in \
        "com.apple.developer.driverkit" \
        "com.apple.developer.driverkit.family.hid.device" \
        "com.apple.developer.driverkit.family.hid.virtual.device" \
        "com.apple.developer.driverkit.transport.hid"; do
        require_profile_bool_entitlement "$DEXT_PROFILE_PLIST" "$key" "dext"
    done
    forbid_entitlement "$DEXT_PROFILE_PLIST" "Entitlements:com.apple.developer.driverkit.allow-any-userclient-access" "dext profile"
else
    fail "dext is missing a decodable embedded provisioning profile"
fi

echo ""
echo "[hardened runtime and timestamp]"
for target in "$APP_PATH" "$HELPER_APP" "$DEXT_PATH"; do
    sign_info="$(codesign -dvvv "$target" 2>&1)"
    flags_hex="$(printf "%s\n" "$sign_info" | sed -n 's/.*flags=0x\([0-9a-fA-F][0-9a-fA-F]*\).*/\1/p' | head -1)"
    if [ -n "$flags_hex" ] && (( (16#$flags_hex & 0x10000) != 0 )); then
        ok "$target has hardened runtime (flags=0x$flags_hex)"
    else
        fail "$target lacks hardened runtime (${flags_hex:+flags=0x$flags_hex})"
    fi
    if printf "%s\n" "$sign_info" | grep -q '^Timestamp='; then
        ok "$target has a secure timestamp"
    else
        fail "$target is missing a secure timestamp"
    fi
done

echo ""
echo "[Developer ID Application authority]"
for target in "$APP_PATH" "$HELPER_APP" "$DEXT_PATH"; do
    auth="$(codesign -dvvv "$target" 2>&1 | grep '^Authority=' | head -1)"
    if printf "%s\n" "$auth" | grep -q "Developer ID Application"; then
        ok "$target - $auth"
    elif printf "%s\n" "$auth" | grep -q "Apple Development"; then
        fail "$target signed with Apple Development"
    else
        fail "$target unexpected authority: ${auth:-none}"
    fi
done

echo ""
echo "[codesign --verify --deep --strict]"
if codesign --verify --deep --strict --verbose=4 "$APP_PATH" >/dev/null 2>&1; then
    ok "$APP_PATH"
else
    fail "codesign --verify failed; re-run with --verbose=4 for detail"
fi

echo ""
echo "[spctl --assess]"
spctl_out="$(spctl --assess -t exec -vv "$APP_PATH" 2>&1 || true)"
if printf "%s\n" "$spctl_out" | grep -q 'accepted'; then
    ok "spctl accepts the bundle"
else
    note "spctl does not accept the bundle yet:"
    printf "        %s\n" "$spctl_out"
fi

echo ""
if [ "$FAILURES" -gt 0 ]; then
    echo "FAILED ($FAILURES check(s))" >&2
    exit 1
fi
echo "All distribution checks passed."
