#!/bin/bash
# Builds a development-signed Release Letterbox for iPhone and installs it on a paired phone. See README "Build".
set -euo pipefail

TEAM=Y5FXS63W8V
SCHEME=LetterboxiOS
BUNDLE_ID=net.jamesbrooks.letterbox.ios

usage() {
    cat <<USAGE
Usage: scripts/install-ios.sh [--device NAME|UDID] [--launch] [--no-install]

  (no options)  Build the iPhone app (Release, signed with the Apple Development identity
                for team $TEAM) and install it on the paired iPhone, over cable or Wi-Fi.
                Installing replaces the app and keeps its data and sign-ins.
  --device X    Install on this phone (name, UDID or devicectl identifier). The
                LETTERBOX_DEVICE environment variable does the same. Without either, the
                script uses the only paired iPhone, or the only reachable one that
                already has Letterbox; a first install on one of several needs --device.
  --launch      Open Letterbox on the phone after installing.
  --no-install  Build and check the app, but don't look for a phone or install.
USAGE
}

device_arg=${LETTERBOX_DEVICE:-}
launch=false
install=true
while (($#)); do
    case "$1" in
        --device)
            [[ $# -ge 2 ]] || { usage >&2; exit 2; }
            device_arg=$2; shift ;;
        --device=*) device_arg=${1#--device=} ;;
        --launch) launch=true ;;
        --no-install) install=false ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done
if $launch && ! $install; then
    echo "error: --launch and --no-install don't go together." >&2
    exit 2
fi

cd "$(dirname "$0")/.."
root=$(pwd)

fail() {
    echo "error: $1" >&2
    shift
    for line in "$@"; do echo "  $line" >&2; done
    exit 1
}

# Checks first, so nothing is built when something only the owner can fix is missing.
local_config=Config/Local.xcconfig
[[ -f "$local_config" ]] || fail "$local_config is missing." \
    "Copy Config/Local.xcconfig.example to $local_config and set GOOGLE_IOS_CLIENT_ID (see SETUP.md)."
client_id=$(sed -n 's/^ *GOOGLE_IOS_CLIENT_ID *= *\([^ ]*\) *$/\1/p' "$local_config" | tail -n 1)
if [[ -z "$client_id" || "$client_id" == YOUR_* || "$client_id" != *.apps.googleusercontent.com ]]; then
    fail "GOOGLE_IOS_CLIENT_ID in $local_config is empty or still the placeholder." \
        "Set it to the iPhone app's iOS OAuth client ID from the letterbox-personal Google Cloud project."
fi
command -v mise >/dev/null || fail "mise isn't installed; it provides XcodeGen (see .tool-versions)."
security find-identity -v -p codesigning | grep -q "\"Apple Development: .*" \
    || fail "no Apple Development identity in the keychain." \
        "Xcode > Settings > Accounts > your team ($TEAM) > Manage Certificates > + > Apple Development."

scratch=$(mktemp -d "${TMPDIR:-/tmp}/letterbox-ios.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

# Reads a value from a devicectl JSON file; prints nothing if the key is missing.
json() { plutil -extract "$2" raw -o - "$1" 2>/dev/null || true; }

has_letterbox() {
    xcrun devicectl device info apps --device "$1" --bundle-id "$BUNDLE_ID" --json-output "$scratch/apps.json" >/dev/null 2>&1 || return 1
    [[ "$(json "$scratch/apps.json" result.apps)" =~ ^[1-9] ]]
}

device_id=""
device_name=""
if $install; then
    echo "==> Looking for the iPhone"
    xcrun devicectl list devices --json-output "$scratch/devices.json" >/dev/null 2>&1 \
        || fail "devicectl couldn't list devices." "Check Xcode is installed and selected: xcode-select -p"
    ids=() names=() udids=() modes=() reachable=() listing=()
    count=$(json "$scratch/devices.json" result.devices)
    for ((i = 0; i < ${count:-0}; i++)); do
        d="result.devices.$i"
        [[ "$(json "$scratch/devices.json" "$d.hardwareProperties.reality")" == physical ]] || continue
        [[ "$(json "$scratch/devices.json" "$d.hardwareProperties.deviceType")" == iPhone ]] || continue
        [[ "$(json "$scratch/devices.json" "$d.connectionProperties.pairingState")" == paired ]] || continue
        name=$(json "$scratch/devices.json" "$d.deviceProperties.name")
        udid=$(json "$scratch/devices.json" "$d.hardwareProperties.udid")
        tunnel=$(json "$scratch/devices.json" "$d.connectionProperties.tunnelState")
        ids+=("$(json "$scratch/devices.json" "$d.identifier")")
        names+=("$name")
        udids+=("$udid")
        modes+=("$(json "$scratch/devices.json" "$d.deviceProperties.developerModeStatus")")
        if [[ "$tunnel" == unavailable || -z "$tunnel" ]]; then
            reachable+=(false)
            listing+=("$name ($udid), not reachable")
        else
            reachable+=(true)
            listing+=("$name ($udid), reachable")
        fi
    done
    ((${#ids[@]})) || fail "no paired iPhone." \
        "Connect the phone with a cable, unlock it and tap Trust, then open Xcode > Window > Devices and Simulators once." \
        "After that the phone can install over Wi-Fi when it's on the same network as this Mac."

    pick=-1
    if [[ -n "$device_arg" ]]; then
        for i in "${!ids[@]}"; do
            [[ "$device_arg" == "${ids[i]}" || "$device_arg" == "${udids[i]}" || "$device_arg" == "${names[i]}" ]] && pick=$i
        done
        ((pick >= 0)) || fail "no paired iPhone matches \"$device_arg\". Paired iPhones:" "${listing[@]}"
    else
        candidates=()
        for i in "${!ids[@]}"; do [[ ${reachable[i]} == true ]] && candidates+=("$i"); done
        ((${#candidates[@]})) || fail "no iPhone is reachable. Paired iPhones:" "${listing[@]}" \
            "Unlock the phone and connect it with a cable, or put it on the same Wi-Fi as this Mac."
        if ((${#ids[@]} == 1)); then
            pick=0
        else
            # With several paired phones, never pick one that doesn't have Letterbox yet.
            with_app=()
            for i in "${candidates[@]}"; do has_letterbox "${ids[i]}" && with_app+=("$i"); done
            ((${#with_app[@]} == 1)) || fail "$( ((${#with_app[@]})) && echo "more than one reachable iPhone has" || echo "no reachable iPhone has") Letterbox; pick one with --device:" "${listing[@]}"
            pick=${with_app[0]}
        fi
    fi
    device_id=${ids[pick]}
    device_name=${names[pick]}
    [[ ${reachable[pick]} == true ]] || fail "$device_name isn't reachable." \
        "Unlock it and connect it with a cable, or put it on the same Wi-Fi as this Mac."
    [[ "${modes[pick]}" == disabled ]] && fail "Developer Mode is off on $device_name." \
        "On the phone: Settings > Privacy & Security > Developer Mode, turn it on and restart when asked."
    echo "==> Phone: $device_name"
fi

echo "==> Generating the Xcode project"
mise exec -- xcodegen generate --quiet

# A plain build reuses build/dd-ios, so small changes take seconds.
echo "==> Building (Release, development-signed)"
log="$scratch/build.log"
if ! xcodebuild build -project Letterbox.xcodeproj -scheme "$SCHEME" -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath build/dd-ios -allowProvisioningUpdates -quiet DEVELOPMENT_TEAM=$TEAM >"$log" 2>&1; then
    grep -E "error:" "$log" | sort -u | head -n 20 >&2 || true
    if grep -qiE "provisioning profile|signing certificate|code ?sign|No Account|Signing for" "$log"; then
        fail "signing failed." \
            "Open Letterbox.xcodeproj in Xcode, select the LetterboxiOS target > Signing & Capabilities, and fix what it reports" \
            "(usually: sign in under Xcode > Settings > Accounts, or register the phone by running the app on it once)."
    fi
    fail "the build failed; the full log is above."
fi
app=build/dd-ios/Build/Products/Release-iphoneos/Letterbox.app
[[ -d "$app" ]] || fail "the build didn't produce $app."

echo "==> Checking the app"
if strings "$app/Letterbox" | grep -qE 'DemoMail|FakeGmailServer|FakePubSubServer|Starting in demo mode|\(Demo\)'; then
    fail "demo code is in the Release binary; it must stay behind #if DEBUG."
fi
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Info.plist" 2>/dev/null || true; }
[[ "$(plist CFBundleIdentifier)" == "$BUNDLE_ID" ]] || fail "the app's bundle ID is $(plist CFBundleIdentifier), not $BUNDLE_ID."
[[ "$(plist LBGoogleClientID)" == "$client_id" ]] || fail "the app's LBGoogleClientID doesn't match $local_config."
entitlements=$(codesign -d --entitlements - --xml "$app" 2>/dev/null || true)
grep -q '<key>aps-environment</key><string>development</string>' <<<"$entitlements" \
    || fail "the app's aps-environment isn't development, so the badge wouldn't reach it through the APNs sandbox."
version="$(plist CFBundleShortVersionString) ($(plist CFBundleVersion))"

if ! $install; then
    echo "==> Done: $root/$app ($version)"
    exit 0
fi

echo "==> Installing on $device_name"
install_app() { xcrun devicectl device install app --device "$device_id" "$app" >"$log" 2>&1; }
installed=true
install_app || installed=false
# A Wi-Fi connection sometimes drops on the first try.
if ! $installed && grep -qiE "connection (invalid|interrupted)|IXRemoteErrorDomain error 6" "$log"; then
    echo "==> The connection dropped; retrying"
    sleep 2
    install_app && installed=true
fi
if ! $installed; then
    cat "$log" >&2
    if grep -qi "developer mode" "$log"; then
        fail "Developer Mode is off on $device_name." \
            "On the phone: Settings > Privacy & Security > Developer Mode, turn it on and restart when asked."
    elif grep -qiE "locked|passcode" "$log"; then
        fail "$device_name is locked. Unlock it and run the script again."
    elif grep -qiE "provisioning|not been explicitly trusted|signature|0xe8008" "$log"; then
        fail "$device_name refused the app's signature." \
            "If the phone is new to this team, run the app on it once from Xcode so the profile includes it." \
            "If it says the developer isn't trusted: Settings > General > VPN & Device Management > trust the developer."
    fi
    fail "installing on $device_name failed; devicectl's output is above."
fi

if $launch; then
    echo "==> Opening Letterbox on $device_name"
    if ! xcrun devicectl device process launch --device "$device_id" --terminate-existing "$BUNDLE_ID" >"$log" 2>&1; then
        echo "warning: couldn't open Letterbox on the phone (it may be locked); it's installed, so open it by hand." >&2
    fi
fi

echo "==> Done: Letterbox $version on $device_name"
