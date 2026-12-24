# Sourced by the scripts that sign with the team's identities.
TEAM=Y5FXS63W8V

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
