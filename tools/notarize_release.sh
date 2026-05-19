#!/bin/bash
# End-to-end notarization pipeline for a signed Triton2Mac.app.
#
# Phase 1: submit a zip of the .app to Apple's notary service, staple the
# accepted ticket onto the .app.
# Phase 2: call tools/package_dmg.sh to wrap the stapled .app in a signed
# DMG, then notarize and staple the DMG too.
#
# Both artifacts end up with their own ticket so first-launch works whether
# the user mounts the DMG or drag-copies the .app out.
#
# Usage:
#   NOTARYTOOL_PROFILE=Triton2Mac-notary tools/notarize_release.sh [path/to/Triton2Mac.app]
#
# Defaults to build/Triton2Mac.app.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_PATH="${1:-$ROOT_DIR/build/Triton2Mac.app}"
NOTARY_PROFILE="${NOTARYTOOL_PROFILE:-}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/triton2mac-notary.XXXXXX")"
APP_ZIP="$TMP_DIR/Triton2Mac.zip"
APP_SUBMIT_JSON="$TMP_DIR/app-submit.json"
APP_LOG_JSON="$TMP_DIR/app-log.json"
DMG_SUBMIT_JSON="$TMP_DIR/dmg-submit.json"
DMG_LOG_JSON="$TMP_DIR/dmg-log.json"
trap 'rm -rf "$TMP_DIR"' EXIT

if [ ! -d "$APP_PATH" ]; then
    echo "App not found at $APP_PATH" >&2
    exit 1
fi
if [ -z "$NOTARY_PROFILE" ]; then
    echo "NOTARYTOOL_PROFILE is required." >&2
    echo "Create one with: xcrun notarytool store-credentials NOTARYTOOL_PROFILE" >&2
    exit 1
fi

submit_and_check() {
    # $1 = artifact path, $2 = submit-json output path, $3 = log-json fallback
    local artifact="$1"
    local submit_json="$2"
    local log_json="$3"
    local submit_status
    local notary_status
    local submission_id

    set +e
    xcrun notarytool submit "$artifact" \
        --keychain-profile "$NOTARY_PROFILE" \
        --wait \
        --output-format json >"$submit_json"
    submit_status=$?
    set -e

    submission_id="$(plutil -extract id raw -o - "$submit_json" 2>/dev/null || true)"
    notary_status="$(plutil -extract status raw -o - "$submit_json" 2>/dev/null || true)"

    if [ "$submit_status" -ne 0 ] || [ "$notary_status" != "Accepted" ]; then
        echo "Notarization failed for $artifact with status: ${notary_status:-unknown}" >&2
        if [ -n "$submission_id" ]; then
            echo "Fetching notary log for submission $submission_id..." >&2
            xcrun notarytool log "$submission_id" \
                --keychain-profile "$NOTARY_PROFILE" \
                --output-format json >"$log_json" || true
            cat "$log_json" >&2
        else
            cat "$submit_json" >&2
        fi
        exit 1
    fi

    echo "Notarization accepted: $submission_id"
}

# -----------------------------------------------------------------------------
# Phase 1 — notarize and staple the .app
# -----------------------------------------------------------------------------

echo "Phase 1: zipping $APP_PATH..."
/usr/bin/ditto -c -k --keepParent "$APP_PATH" "$APP_ZIP"

echo "Phase 1: submitting app for notarization..."
submit_and_check "$APP_ZIP" "$APP_SUBMIT_JSON" "$APP_LOG_JSON"

echo "Phase 1: stapling ticket onto $APP_PATH..."
xcrun stapler staple "$APP_PATH"
xcrun stapler validate "$APP_PATH"

# -----------------------------------------------------------------------------
# Phase 2 — wrap the stapled app in a DMG, notarize and staple the DMG
# -----------------------------------------------------------------------------

echo "Phase 2: building DMG around the stapled app..."
"$ROOT_DIR/tools/package_dmg.sh" "$APP_PATH"

DMG_PATH="$(ls -t "$ROOT_DIR"/dist/Triton2Mac-*.dmg 2>/dev/null | head -1 || true)"
if [ -z "$DMG_PATH" ] || [ ! -f "$DMG_PATH" ]; then
    echo "Could not locate freshly-built DMG under $ROOT_DIR/dist/." >&2
    exit 1
fi

echo "Phase 2: submitting $DMG_PATH for notarization..."
submit_and_check "$DMG_PATH" "$DMG_SUBMIT_JSON" "$DMG_LOG_JSON"

echo "Phase 2: stapling ticket onto $DMG_PATH..."
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

# -----------------------------------------------------------------------------
# Final Gatekeeper validation
# -----------------------------------------------------------------------------

echo "Running Gatekeeper assessment on app..."
spctl --assess -t exec -vv "$APP_PATH"

echo "Running Gatekeeper assessment on DMG..."
spctl --assess -t open --context context:primary-signature -vv "$DMG_PATH"

echo "Notarized and stapled:"
echo "  $APP_PATH"
echo "  $DMG_PATH"
