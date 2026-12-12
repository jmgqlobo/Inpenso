#!/bin/bash
# Rebuilds Inpenso and reinstalls it on your iPhone before the free 7-day signature runs out.
#
#   bash reinstall.sh install     renew once now, then check automatically four times a day
#   bash reinstall.sh now         renew right away
#   bash reinstall.sh status      show the expiry date and the latest log lines
#   bash reinstall.sh uninstall   remove the schedule (the app stays on your iPhone)

set -u -o pipefail

LABEL="com.josemiguellobo.inpenso-reinstall"
RENEW_WHEN_DAYS_LEFT=3

SCRIPT="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
PROJECT_DIR="$(cd "$(dirname "$SCRIPT")/.." && pwd)"
STATE_DIR="$HOME/Library/Application Support/InpensoReinstall"
LOG="$HOME/Library/Logs/InpensoReinstall.log"
BUILD_LOG="$STATE_DIR/xcodebuild.log"
DERIVED="$STATE_DIR/build"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
PROFILE_DIRS=(
    "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
    "$HOME/Library/MobileDevice/Provisioning Profiles"
)

mkdir -p "$STATE_DIR" "$(dirname "$LOG")"

copy_logs() {
    cp "$BUILD_LOG" "$(dirname "$SCRIPT")/last-build.log" 2>/dev/null
    cp "$LOG" "$(dirname "$SCRIPT")/last-run.log" 2>/dev/null
    return 0
}

say() { echo "$(date '+%Y-%m-%d %H:%M') $*" | tee -a "$LOG"; }

notify() { osascript -e "display notification \"$1\" with title \"Inpenso\"" >/dev/null 2>&1 || true; }

days_left() {
    local expiry
    expiry="$(cat "$STATE_DIR/expiry" 2>/dev/null)" || return 1
    echo $(( (expiry - $(date +%s)) / 86400 ))
}

is_due() {
    local expiry
    expiry="$(cat "$STATE_DIR/expiry" 2>/dev/null)" || return 0
    [ $(( expiry - $(date +%s) )) -lt $(( RENEW_WHEN_DAYS_LEFT * 86400 )) ]
}

fail() {
    say "FAILED: $1"
    local left
    left="$(days_left)" || left=0
    if [ "$left" -lt 2 ]; then
        notify "Could not renew the app. Unlock your iPhone near this Mac, or check the log."
    fi
    exit 1
}

# Prints one value from a provisioning profile: "appid" or "expiry" (seconds since 1970).
profile_value() {
    security cms -D -i "$1" 2>/dev/null | /usr/bin/python3 -I -c '
import calendar, plistlib, sys
profile = plistlib.loads(sys.stdin.buffer.read())
if sys.argv[1] == "appid":
    print(profile["Entitlements"]["application-identifier"])
else:
    print(calendar.timegm(profile["ExpirationDate"].timetuple()))
' "$2" 2>/dev/null
}

find_iphone() {
    if [ -s "$STATE_DIR/device" ]; then
        cat "$STATE_DIR/device"
        return 0
    fi
    local json="$STATE_DIR/devices.json"
    xcrun devicectl list devices --json-output "$json" >/dev/null 2>&1 || return 1
    /usr/bin/python3 -I -c '
import json, sys
found = []
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    hardware = d.get("hardwareProperties", {})
    link = d.get("connectionProperties", {})
    if hardware.get("deviceType") == "iPhone" and link.get("pairingState") == "paired":
        found.append((link.get("tunnelState") == "unavailable", hardware["udid"]))
if not found:
    sys.exit(1)
print(sorted(found)[0][1])
' "$json"
}

# Xcode reuses a cached profile, with its old expiry date, until it has expired.
# Moving ours aside makes it request a new one.
set_aside_profiles() {
    local bundle_id="$1" dir file appid expiry n=0
    rm -rf "$STATE_DIR/old-profiles"
    mkdir -p "$STATE_DIR/old-profiles"
    for dir in "${PROFILE_DIRS[@]}"; do
        for file in "$dir"/*.mobileprovision; do
            [ -f "$file" ] || continue
            appid="$(profile_value "$file" appid)" || continue
            appid="${appid#*.}"   # drop the team prefix
            case "$appid" in
                "$bundle_id" | "$bundle_id".*)
                    # Leave a profile issued in the last day where it is.
                    expiry="$(profile_value "$file" expiry)" || expiry=0
                    [ $(( expiry - $(date +%s) )) -gt $(( 6 * 86400 )) ] && continue
                    n=$((n + 1))
                    mv "$file" "$STATE_DIR/old-profiles/$n.mobileprovision"
                    echo "$file" > "$STATE_DIR/old-profiles/$n.from"
                    ;;
            esac
        done
    done
    say "Set aside $n old signing profile(s)."
}

restore_profiles() {
    local from
    for from in "$STATE_DIR/old-profiles"/*.from; do
        [ -f "$from" ] || continue
        mv "${from%.from}.mobileprovision" "$(cat "$from")"
    done
}

renew() {
    local bundle_id udid app expiry

    # Use the full Xcode even if the command line tools are selected.
    case "$(xcode-select -p 2>/dev/null)" in
        *.app/*) ;;
        *) export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer" ;;
    esac

    bundle_id="$(sed -n 's/^INPENSO_BUNDLE_ID *= *\([^ ]*\).*/\1/p' "$PROJECT_DIR/Config/Signing.local.xcconfig")"
    [ -n "$bundle_id" ] || fail "no bundle ID in Config/Signing.local.xcconfig"

    udid="$(find_iphone)" || fail "no paired iPhone found"

    say "Building for iPhone $udid"
    set_aside_profiles "$bundle_id"
    rm -rf "$DERIVED"
    local attempt=1
    until xcodebuild -project "$PROJECT_DIR/Inpenso.xcodeproj" -scheme Inpenso -configuration Release \
            -destination "id=$udid" -derivedDataPath "$DERIVED" \
            -allowProvisioningUpdates -allowProvisioningDeviceRegistration build >"$BUILD_LOG" 2>&1; do
        if [ "$attempt" -ge 3 ] || ! grep -q "Build input file cannot be found: .*mobileprovision" "$BUILD_LOG"; then
            restore_profiles
            fail "build did not succeed, details in auto-reinstall/last-build.log"
        fi
        attempt=$((attempt + 1))
        say "The signing profile changed during the build, trying again ($attempt of 3)."
    done

    app="$DERIVED/Build/Products/Release-iphoneos/Inpenso.app"
    expiry="$(profile_value "$app/embedded.mobileprovision" expiry)" || fail "could not read the new expiry date"

    xcrun devicectl device install app --device "$udid" "$app" >>"$BUILD_LOG" 2>&1 \
        || fail "could not install on the iPhone, details in auto-reinstall/last-build.log"

    echo "$udid" > "$STATE_DIR/device"
    echo "$expiry" > "$STATE_DIR/expiry"
    say "Installed. Valid for $(days_left) more full days."
    if [ $(( expiry - $(date +%s) )) -lt $(( 6 * 86400 )) ]; then
        say "WARNING: Xcode did not issue a fresh 7-day profile."
        notify "Reinstalled, but the expiry date did not move forward. Check the log."
    fi
}

# Never let a scheduled run and a manual run overlap.
lock() {
    shlock -f "$STATE_DIR/lock" -p $$ || { echo "A renewal is already running."; exit 0; }
    trap 'rm -f "$STATE_DIR/lock"; copy_logs' EXIT
}

install_schedule() {
    mkdir -p "$(dirname "$PLIST")"
    {
        cat <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array><string>/bin/bash</string><string>$SCRIPT</string><string>run</string></array>
    <key>RunAtLoad</key><true/>
    <key>StartCalendarInterval</key>
    <array>
XML
        for hour in 9 13 18 22; do
            echo "        <dict><key>Hour</key><integer>$hour</integer><key>Minute</key><integer>17</integer></dict>"
        done
        cat <<XML
    </array>
    <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
XML
    } > "$PLIST"
    launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$(id -u)" "$PLIST" || fail "could not load the schedule"
    say "Schedule installed."
}

case "${1:-}" in
    run)
        is_due || exit 0
        lock
        renew
        ;;
    now)
        lock
        renew
        ;;
    install)
        lock
        rm -f "$STATE_DIR/device"   # pick the iPhone again
        renew
        rm -f "$STATE_DIR/lock"     # the schedule starts a run as soon as it loads
        install_schedule
        ;;
    status)
        if left="$(days_left)"; then echo "Full days left: $left"; else echo "Never renewed by this script."; fi
        if [ -f "$PLIST" ]; then echo "Schedule: installed"; else echo "Schedule: not installed"; fi
        tail -n 8 "$LOG" 2>/dev/null
        ;;
    uninstall)
        launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
        rm -f "$PLIST"
        say "Schedule removed."
        ;;
    *)
        echo "Usage: bash $0 install | now | status | uninstall"
        exit 2
        ;;
esac
