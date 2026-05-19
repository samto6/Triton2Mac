#!/bin/bash
set -u

APP_PATH="${1:-/Applications/Triton2Mac.app}"
DEXT_ID="${TRITON2MAC_DRIVER_BUNDLE_ID:-com.samto6.Triton2Mac.driver}"
DAEMON_ID="${TRITON2MAC_DAEMON_BUNDLE_ID:-com.samto6.Triton2Mac.daemon}"
DEXT_PATH="$APP_PATH/Contents/Library/SystemExtensions/$DEXT_ID.dext"
HELPER_APP="$APP_PATH/Contents/Helpers/Triton2MacDaemon.app"
DAEMON="$HELPER_APP/Contents/MacOS/triton2mac"
OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/triton2mac-diagnose.XXXXXX")"
DAEMON_JSON="$OUT_DIR/daemon.jsonl"
CONTROL_JSON="$OUT_DIR/control.jsonl"
DAEMON_LOG="$OUT_DIR/triton2macd.log"
AMFI_LOG="$OUT_DIR/amfi.log"
HELPER_ENTITLEMENTS="$OUT_DIR/helper-entitlements.plist"
DEXT_ENTITLEMENTS="$OUT_DIR/dext-entitlements.plist"
SYSTEM_EXTENSIONS_LIST="$OUT_DIR/systemextensionsctl-list.txt"
RUNNING_PROCESSES="$OUT_DIR/processes.txt"
APP_DEXT_MARKETING_VERSION=""
APP_DEXT_BUILD_VERSION=""

section() {
    printf '\n== %s ==\n' "$1"
}

run() {
    printf '$ %s\n' "$*"
    "$@"
    local status=$?
    printf '[exit %d]\n' "$status"
    return "$status"
}

print_file() {
    local path="$1"
    if [ -s "$path" ]; then
        sed -n '1,160p' "$path"
    else
        echo "(empty or missing: $path)"
    fi
}

section "Paths"
echo "App:        $APP_PATH"
echo "Dext:       $DEXT_PATH"
echo "Helper app: $HELPER_APP"
echo "Daemon:     $DAEMON"
echo "Output dir: $OUT_DIR"

section "Bundle Presence"
for path in "$APP_PATH" "$DEXT_PATH" "$HELPER_APP" "$DAEMON"; do
    if [ -e "$path" ]; then
        ls -ld "$path"
    else
        echo "MISSING: $path"
    fi
done

section "Info.plist Identifiers"
if [ -e "$APP_PATH/Contents/Info.plist" ]; then
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true
fi
if [ -e "$DEXT_PATH/Info.plist" ]; then
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$DEXT_PATH/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$DEXT_PATH/Info.plist" 2>/dev/null || true
    APP_DEXT_MARKETING_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$DEXT_PATH/Info.plist" 2>/dev/null || true)"
    APP_DEXT_BUILD_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$DEXT_PATH/Info.plist" 2>/dev/null || true)"
fi
if [ -e "$HELPER_APP/Contents/Info.plist" ]; then
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$HELPER_APP/Contents/Info.plist" 2>/dev/null || true
fi

section "Code Sign Verify"
run codesign --verify --deep --strict --verbose=4 "$APP_PATH"
run codesign --verify --deep --strict --verbose=4 "$DEXT_PATH"
run codesign --verify --deep --strict --verbose=4 "$HELPER_APP"

section "Team Identifiers"
codesign -dvvv "$APP_PATH" 2>&1 | grep -E 'Identifier=|TeamIdentifier=' || true
codesign -dvvv "$DEXT_PATH" 2>&1 | grep -E 'Identifier=|TeamIdentifier=' || true
codesign -dvvv "$HELPER_APP" 2>&1 | grep -E 'Identifier=|TeamIdentifier=' || true

section "Entitlements"
echo "-- app --"
codesign -d --entitlements - "$APP_PATH" 2>&1 || true
echo
echo "-- dext --"
codesign -d --entitlements - "$DEXT_PATH" 2>&1 || true
echo
echo "-- helper --"
codesign -d --entitlements - "$HELPER_APP" 2>&1 || true

section "Embedded Provisioning Profiles"
for label_path in \
    "app:$APP_PATH/Contents/embedded.provisionprofile" \
    "dext:$DEXT_PATH/embedded.provisionprofile" \
    "helper:$HELPER_APP/Contents/embedded.provisionprofile"; do
    label="${label_path%%:*}"
    profile="${label_path#*:}"
    if [ -f "$profile" ]; then
        echo "-- $label profile present: $profile"
        security cms -D -i "$profile" 2>/dev/null | \
            plutil -extract Entitlements xml1 -o - - 2>/dev/null | \
            sed -n '1,120p' || echo "(could not decode profile entitlements)"
    else
        echo "-- $label profile missing: $profile"
    fi
done

section "System Extension State"
systemextensionsctl list 2>&1 | tee "$SYSTEM_EXTENSIONS_LIST" | grep -E "$DEXT_ID|com.apple.system_extension.driver_extension|enabled[[:space:]]+active" || true

section "Running Processes"
pgrep -fl "Triton2Mac|triton2mac|$DEXT_ID" 2>&1 | tee "$RUNNING_PROCESSES" || true

section "IORegistry Dext Service"
ioreg -r -c VirtualTritonDriver -l 2>&1 | sed -n '1,120p' || true

section "Direct Daemon Launch"
if [ ! -x "$DAEMON" ]; then
    echo "Cannot run daemon; executable is missing or not executable."
else
    rm -f "$DAEMON_JSON" "$CONTROL_JSON" "$DAEMON_LOG"
    "$DAEMON" \
        --json \
        --json-file "$DAEMON_JSON" \
        --control-file "$CONTROL_JSON" \
        --log-file "$DAEMON_LOG" &
    daemon_pid=$!
    echo "Started daemon pid=$daemon_pid"
    sleep 2
    if kill -0 "$daemon_pid" 2>/dev/null; then
        echo "daemon_result=still_running"
        kill "$daemon_pid" 2>/dev/null || true
        wait "$daemon_pid" 2>/dev/null || true
    else
        wait "$daemon_pid"
        daemon_status=$?
        echo "daemon_result=exited status=$daemon_status"
        if [ "$daemon_status" -eq 137 ]; then
            echo "hint=process was SIGKILLed, commonly AMFI/code-signing enforcement"
        fi
    fi
fi

section "Recent AMFI / taskgated Logs"
log show --style compact --last 3m \
    --predicate "process == 'amfid' OR process == 'taskgated-helper' OR eventMessage CONTAINS[c] 'triton2mac' OR eventMessage CONTAINS[c] '$DAEMON_ID' OR eventMessage CONTAINS[c] 'No matching profile' OR eventMessage CONTAINS[c] 'restricted entitlements'" \
    2>/dev/null | tail -n 160 > "$AMFI_LOG"
print_file "$AMFI_LOG"

section "Captured Daemon stderr Log"
print_file "$DAEMON_LOG"

section "Captured Daemon JSON IPC"
print_file "$DAEMON_JSON"

section "Summary Hints"
if ! codesign --verify --deep --strict "$APP_PATH" >/dev/null 2>&1 ||
   ! codesign --verify --deep --strict "$DEXT_PATH" >/dev/null 2>&1 ||
   ! codesign --verify --deep --strict "$HELPER_APP" >/dev/null 2>&1; then
    echo "- One or more bundles failed codesign verification."
fi
codesign -d --entitlements - "$DEXT_PATH" > "$DEXT_ENTITLEMENTS" 2>/dev/null || true
codesign -d --entitlements - "$HELPER_APP" > "$HELPER_ENTITLEMENTS" 2>/dev/null || true
if grep -q 'com.apple.developer.driverkit.allow-any-userclient-access' "$DEXT_ENTITLEMENTS"; then
    echo "- Dext allows any local process to open the DriverKit user client."
elif grep -q 'com.apple.developer.driverkit.userclient-access' "$HELPER_ENTITLEMENTS"; then
    if [ ! -f "$HELPER_APP/Contents/embedded.provisionprofile" ]; then
        echo "- Helper has DriverKit user-client entitlement but no embedded provisioning profile; AMFI may kill it."
    fi
else
    echo "- Neither dext allow-any nor helper userclient-access entitlement is present; IOServiceOpen will likely return kIOReturnNotPermitted."
fi
if ! systemextensionsctl list 2>/dev/null | grep -q "$DEXT_ID"; then
    echo "- System extension is not listed by systemextensionsctl."
fi
if grep -qE "$DEXT_ID.*\\[(terminating for upgrade via delegate|terminated waiting to uninstall on reboot)" "$SYSTEM_EXTENSIONS_LIST"; then
    echo "- One or more old dext versions are waiting for macOS to finish replacement; reboot to clear stale DriverKit state."
fi
if [ -n "$APP_DEXT_MARKETING_VERSION" ] && [ -n "$APP_DEXT_BUILD_VERSION" ]; then
    expected_version="$APP_DEXT_MARKETING_VERSION/$APP_DEXT_BUILD_VERSION"
    if ! systemextensionsctl list 2>/dev/null | grep "$DEXT_ID" | grep -q "$expected_version.*\\[activated enabled\\]"; then
        echo "- Installed app contains dext $expected_version, but that exact version is not the active enabled system extension."
    fi
fi
if [ -n "$APP_DEXT_BUILD_VERSION" ] &&
   grep -q "/Library/SystemExtensions/.*/$DEXT_ID.dext/$DEXT_ID" "$RUNNING_PROCESSES" &&
   grep -qE "$DEXT_ID.*\\[terminating for upgrade via delegate\\]" "$SYSTEM_EXTENSIONS_LIST"; then
    echo "- A stale DriverKit process is still serving IORegistry while the new dext is active on paper; reboot before further daemon testing."
fi
if [ -s "$AMFI_LOG" ] && grep -q 'No matching profile' "$AMFI_LOG"; then
    echo "- AMFI/taskgated reports 'No matching profile'; rebuild helper through Xcode automatic signing."
fi
if [ -s "$DAEMON_LOG" ] && grep -q 'DriverKitClient start failed' "$DAEMON_LOG"; then
    echo "- Daemon started but could not open the DriverKit user client."
fi
if [ -s "$DAEMON_LOG" ] && grep -q 'TritonTransport start failed' "$DAEMON_LOG"; then
    echo "- Daemon opened the dext but failed HID transport startup."
fi
echo "- Full diagnostic output directory: $OUT_DIR"
