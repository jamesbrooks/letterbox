#!/bin/bash
# Builds the letterbox command and installs it in ~/.local/bin. See README "Command line".
set -euo pipefail

source "$(dirname "$0")/signing.sh"
IDENTIFIER=net.jamesbrooks.letterbox.cli
target="$HOME/.local/bin/letterbox"

cd "$(dirname "$0")/.."

fail() {
    echo "error: $1" >&2
    exit 1
}

if [[ -e "$target" || -L "$target" ]]; then
    signature=$(codesign -dv "$target" 2>&1 || true)
    grep -qx "Identifier=$IDENTIFIER" <<<"$signature" || fail "$target is something else; move it away first."
fi
# "Always Allow" in the Keychain follows the signature, so an ad hoc build would ask again after every rebuild.
identity=$(identity_for_team "Apple Development") || fail "no Apple Development identity for team $TEAM in the keychain."

echo "==> Building the letterbox command"
build=(swift build --package-path Packages/LetterboxCore -c release --product letterbox)
"${build[@]}"
binary="$("${build[@]}" --show-bin-path)/letterbox"

mkdir -p "$(dirname "$target")"
staged=$(mktemp "$target.XXXXXX")
trap 'rm -f "$staged"' EXIT
cp "$binary" "$staged"
chmod 755 "$staged"
codesign --force --sign "$identity" --options runtime --identifier "$IDENTIFIER" "$staged"
codesign --verify --strict "$staged"
mv -f "$staged" "$target"
echo "==> Done: $target"
