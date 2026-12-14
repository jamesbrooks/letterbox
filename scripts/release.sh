#!/bin/bash
# Builds a Release Letterbox and installs it in /Applications, or with --notarize a notarized zip and disk image. See README "Release".
set -euo pipefail

TEAM=Y5FXS63W8V
PROFILE=letterbox-notary
SCHEME=LetterboxMac

usage() {
    cat <<USAGE
Usage: scripts/release.sh [--notarize | --adhoc] [--no-install]

  (no options)  Sign with the Apple Development identity for team $TEAM and install
                the app in /Applications. Runs on this Mac only.
  --notarize    Sign with Developer ID, notarize and staple, and write a zip and a
                disk image to build/release/ for running on another Mac.
  --adhoc       Sign ad hoc instead of with the Apple Development identity.
  --no-install  Leave the app in build/release/ instead of /Applications.
USAGE
}

local_only=true
adhoc=false
install=true
for arg in "$@"; do
    case "$arg" in
        --notarize) local_only=false ;;
        --adhoc) adhoc=true ;;
        --no-install) install=false ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
if $adhoc && ! $local_only; then
    echo "error: --adhoc and --notarize don't go together (an ad hoc build can't be notarized)." >&2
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

setting() {
    sed -n "s/^ *$1: *\"\{0,1\}\([^\"]*\)\"\{0,1\} *$/\1/p" project.yml | head -n 1
}

# Prints the SHA-1 of the first valid identity whose name starts with $1 and whose certificate belongs to $TEAM.
identity_for_team() {
    local prefix=$1 hash name
    while read -r hash name; do
        [[ "$name" == "\"$prefix"* ]] || continue
        if security find-certificate -a -Z -p | awk -v h="$hash" '
            /^SHA-1 hash:/ { keep = ($3 == h) }
            keep' | openssl x509 -noout -subject 2>/dev/null | grep -q "OU *= *$TEAM"; then
            echo "$hash"
            return 0
        fi
    done < <(security find-identity -v -p codesigning | awk '/^ *[0-9]+\)/ { $1 = ""; sub(/^ /, ""); print }')
    return 1
}

version=$(setting MARKETING_VERSION)
build=$(setting CURRENT_PROJECT_VERSION)
[[ -n "$version" && -n "$build" ]] || fail "couldn't read MARKETING_VERSION and CURRENT_PROJECT_VERSION from project.yml."
name="Letterbox-$version-$build"

echo "==> Letterbox $version ($build)"

# Checks first, so nothing is built when something only James can fix is missing.
local_config=Config/Local.xcconfig
[[ -f "$local_config" ]] || fail "$local_config is missing." \
    "Copy Config/Local.xcconfig.example to $local_config and set GOOGLE_CLIENT_ID (see docs/setup/google-cloud.md)."
client_id=$(sed -n 's/^ *GOOGLE_CLIENT_ID *= *\([^ ]*\) *$/\1/p' "$local_config" | tail -n 1)
if [[ -z "$client_id" || "$client_id" == YOUR_CLIENT_ID* || "$client_id" != *.apps.googleusercontent.com ]]; then
    fail "GOOGLE_CLIENT_ID in $local_config is empty or still the placeholder." \
        "Set it to the iOS OAuth client ID from the letterbox-personal Google Cloud project."
fi
command -v mise >/dev/null || fail "mise isn't installed; it provides XcodeGen (see .tool-versions)."

if $adhoc; then
    identity=-
    signing="ad hoc"
elif $local_only; then
    identity=$(identity_for_team "Apple Development") || fail "no Apple Development identity for team $TEAM in the keychain." \
        "Xcode > Settings > Accounts > your team > Manage Certificates > + > Apple Development."
    signing="Apple Development ($identity)"
else
    identity=$(identity_for_team "Developer ID Application") || fail "no Developer ID Application certificate for team $TEAM in the keychain." \
        "Xcode > Settings > Accounts > select the Apple ID > your team (Y5FXS63W8V) > Manage Certificates > + > Developer ID Application." \
        "Only the team's Account Holder can create one; if the menu item is greyed out, create it at developer.apple.com/account/resources/certificates." \
        "Check with: security find-identity -v -p codesigning | grep 'Developer ID Application'" \
        "Without --notarize, the script builds for this Mac with the Apple Development identity."
    xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 || fail "no notarytool keychain profile named $PROFILE." \
        "Create an app-specific password at account.apple.com > Sign-In and Security > App-Specific Passwords, then run:" \
        "xcrun notarytool store-credentials $PROFILE --apple-id <your Apple ID email> --team-id $TEAM" \
        "and paste the app-specific password when asked."
    signing="Developer ID Application ($identity)"
fi
echo "==> Signing: $signing"

out=build/release
archive="$out/$name.xcarchive"
export_dir="$out/$name-export"
rm -rf "$archive" "$export_dir" "$out/$name.zip" "$out/$name.dmg" "$out/ExportOptions-skip.plist"
mkdir -p "$out"

echo "==> Generating the Xcode project"
mise exec -- xcodegen generate --quiet

echo "==> Archiving (Release)"
sign_flags=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$identity" DEVELOPMENT_TEAM=$TEAM)
$adhoc || sign_flags+=("OTHER_CODE_SIGN_FLAGS=--timestamp")
xcodebuild archive -project Letterbox.xcodeproj -scheme "$SCHEME" -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath build/dd -archivePath "$archive" -quiet "${sign_flags[@]}"

echo "==> Exporting"
if $local_only; then
    # A local build keeps the archive's Apple Development signature.
    options="$out/ExportOptions-skip.plist"
    cp scripts/ExportOptions.plist "$options"
    plutil -replace method -string mac-application "$options"
    plutil -remove signingCertificate "$options"
    plutil -remove signingStyle "$options"
else
    options=scripts/ExportOptions.plist
fi
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$export_dir" -exportOptionsPlist "$options" -quiet
app="$export_dir/Letterbox.app"
[[ -d "$app" ]] || fail "the export didn't produce $app."

echo "==> Checking the app"
binary="$app/Contents/MacOS/Letterbox"
if strings "$binary" | grep -qE 'DemoMail|FakeGmailServer|FakePubSubServer|Starting in demo mode|\(Demo\)|LETTERBOX_CONFIG_FOLDER'; then
    fail "demo code is in the Release binary; it must stay behind #if DEBUG."
fi
if codesign -d --entitlements - --xml "$app" 2>/dev/null | grep -q get-task-allow; then
    fail "the app has the get-task-allow entitlement, which notarization rejects."
fi
plist_client=$(/usr/libexec/PlistBuddy -c "Print :LBGoogleClientID" "$app/Contents/Info.plist" 2>/dev/null || true)
[[ "$plist_client" == "$client_id" ]] || fail "the app's LBGoogleClientID doesn't match $local_config."

if $local_only; then
    echo "==> Verifying"
    codesign --verify --deep --strict --verbose=2 "$app"
    if $install; then
        if pgrep -fq "^/Applications/Letterbox.app/Contents/MacOS/Letterbox"; then
            fail "Letterbox is running from /Applications. Quit it and run the script again." "The new build is in $root/$app."
        fi
        echo "==> Installing in /Applications"
        rm -rf /Applications/Letterbox.app
        ditto "$app" /Applications/Letterbox.app
        echo "==> Done: /Applications/Letterbox.app ($version, build $build)"
    else
        echo "==> Done: $root/$app"
    fi
    exit 0
fi

notarize() {
    local file=$1 result
    result=$(xcrun notarytool submit "$file" --keychain-profile "$PROFILE" --wait 2>&1) || true
    echo "$result"
    if ! grep -q "status: Accepted" <<<"$result"; then
        local id
        id=$(sed -n 's/^ *id: *\([0-9a-f-]*\)$/\1/p' <<<"$result" | head -n 1)
        fail "notarization of $(basename "$file") wasn't accepted." \
            ${id:+"See why with: xcrun notarytool log $id --keychain-profile $PROFILE"}
    fi
}

echo "==> Notarizing the app"
ditto -c -k --keepParent "$app" "$out/$name-notarize.zip"
notarize "$out/$name-notarize.zip"
rm -f "$out/$name-notarize.zip"
xcrun stapler staple "$app"

echo "==> Packaging"
ditto -c -k --keepParent "$app" "$out/$name.zip"
staging=$(mktemp -d "${TMPDIR:-/tmp}/letterbox-dmg.XXXXXX")
trap 'rm -rf "$staging"' EXIT
ditto "$app" "$staging/Letterbox.app"
ln -s /Applications "$staging/Applications"
hdiutil create -quiet -volname "Letterbox $version" -srcfolder "$staging" -format UDZO -ov "$out/$name.dmg"
codesign --sign "$identity" --timestamp "$out/$name.dmg"
echo "==> Notarizing the disk image"
notarize "$out/$name.dmg"
xcrun stapler staple "$out/$name.dmg"

echo "==> Verifying"
codesign --verify --deep --strict --verbose=2 "$app"
spctl -a -vv -t exec "$app"
spctl -a -vv -t open --context context:primary-signature "$out/$name.dmg"
xcrun stapler validate "$app"

echo "==> Done"
echo "    $root/$out/$name.zip"
echo "    $root/$out/$name.dmg"
