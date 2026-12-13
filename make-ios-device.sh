#!/bin/sh
# Build Rustga for a paired iPhone over Wi-Fi, then install and launch it.
#
#   ./make-ios-device.sh              # first paired iPhone on the local network
#   ./make-ios-device.sh <udid>       # a specific phone
#
# The Rust core, the Swift app and signing all use the project as it is. The
# signing team comes from the provisioning profile that already lists the phone
# for com.example.rustga, so no new team is created.
set -eu
cd "$(dirname "$0")"

# The old name, com.example.rustga, is held by another free team and can no
# longer be registered. This name is the one the phone now holds.
BUNDLE_ID=com.example.rustga.reader
PROFILE_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
DERIVED="$PWD/apple/.build/ios-device"
TEAM_CACHE="$PWD/apple/.build/ios-device-team"

devices=$(mktemp -t rustga-devices)
answer=$(mktemp -t rustga-answer)
build_log=$(mktemp -t rustga-build)
trap 'rm -f "$devices" "$answer" "$build_log"' EXIT

xcrun devicectl list devices --json-output "$devices" >/dev/null

# 1. Pick the phone: a physical device, paired, reachable over the local network.
UDID=${1:-}
if [ -z "$UDID" ]; then
    python3 - "$devices" >"$answer" <<'PY'
import json, sys

for device in json.load(open(sys.argv[1]))["result"]["devices"]:
    hw = device.get("hardwareProperties", {})
    con = device.get("connectionProperties", {})
    if hw.get("reality") != "physical" or not hw.get("udid"):
        continue
    if con.get("pairingState") == "paired" and con.get("transportType") == "localNetwork":
        print(hw["udid"])
        break
PY
    UDID=$(cat "$answer")
fi

if [ -z "$UDID" ]; then
    echo "No paired iPhone found on the local network." >&2
    echo "Unlock the phone, keep the screen on, and connect it to the same Wi-Fi as this Mac." >&2
    exit 1
fi

# 2. Start with the team of a profile that covers this phone and bundle id.
TEAM=${DEVELOPMENT_TEAM:-$(cat "$TEAM_CACHE" 2>/dev/null || true)}
if [ -z "$TEAM" ]; then
    python3 - "$PROFILE_DIR" "$BUNDLE_ID" "$UDID" >"$answer" <<'PY'
import glob, os, plistlib, subprocess, sys

profile_dir, bundle_id, udid = sys.argv[1:4]
for path in sorted(glob.glob(os.path.join(profile_dir, "*.mobileprovision"))):
    dump = subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True)
    try:
        profile = plistlib.loads(dump.stdout)
    except Exception:
        continue
    app_id = profile.get("Entitlements", {}).get("application-identifier", "")
    team = (profile.get("TeamIdentifier") or [""])[0]
    if team and app_id.endswith("." + bundle_id) and udid in (profile.get("ProvisionedDevices") or []):
        print(team)
        break
PY
    TEAM=$(cat "$answer")
fi

if [ -z "$TEAM" ]; then
    echo "No provisioning profile covers $BUNDLE_ID on $UDID." >&2
    echo "Open apple/Rustga.xcodeproj once and let Xcode register the phone." >&2
    exit 1
fi

APP="$DERIVED/Build/Products/Debug-iphoneos/Rustga.app"

build_app() {
    echo "Building for $UDID with team $TEAM."
    xcodebuild \
        -project apple/Rustga.xcodeproj \
        -scheme Rustga \
        -configuration Debug \
        -destination "id=$UDID" \
        -derivedDataPath "$DERIVED" \
        -allowProvisioningUpdates \
        DEVELOPMENT_TEAM="$TEAM" \
        PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
        CODE_SIGN_STYLE=Automatic \
        build >"$build_log" 2>&1 || {
        cat "$build_log" >&2
        exit 1
    }
    grep -E "BUILD SUCCEEDED" "$build_log" || {
        cat "$build_log" >&2
        exit 1
    }
}

# 3. Build the Rust core and the app for the phone, then install it.
build_app
install_out=$(xcrun devicectl device install app --device "$UDID" "$APP" 2>&1) || {
    # The phone may hold a build from another team. Reuse that team; keep the app data.
    host_team=$(printf '%s\n' "$install_out" |
        sed -n "s/.*installed application's application-identifier string (\([A-Z0-9]*\)\..*/\1/p" |
        head -1)
    if [ -z "$host_team" ] || [ "$host_team" = "$TEAM" ]; then
        printf '%s\n' "$install_out" >&2
        exit 1
    fi
    echo "The phone holds the app from team $host_team. Rebuilding with it to keep the app data."
    TEAM=$host_team
    mkdir -p apple/.build
    printf '%s\n' "$host_team" >"$TEAM_CACHE"
    build_app
    xcrun devicectl device install app --device "$UDID" "$APP"
}

# 4. Start it.
xcrun devicectl device process launch --device "$UDID" --terminate-existing "$BUNDLE_ID"

echo "Rustga is on the phone and running."
