#!/bin/bash
# Types into the filter or search field of every page that has one, in a DEBUG build with preview data, by keyboard alone: first
# Cmd-F, a few letters, and Escape twice, which clears the field and then gives the keyboard back to the list; then Tab until
# the focus is in the field, the letters one by one, each deleted again, then the letters once more for the picture. Fails on a
# page that ends the app, where Cmd-F or Tab doesn't reach the field or Escape doesn't lead back, where the letters don't arrive, or
# where they narrow nothing. A row that leaves a table is built once more without the window's environment, which renders
# (sweep.sh) never see. Then the server switcher: letters and Return lead to the server they name.
#
#   tools/ui/typing.sh [path/to/Vaulthalla.app] [output dir] [window size]
#
# Recovery Keys, All Nodes, Cost, Email, Sync and the Overview have no such field.
set -u
app="${1:-build/DerivedData.noindex/Build/Products/Debug/Vaulthalla.app}/Contents/MacOS/Vaulthalla"
out="${2:-$(mktemp -d "${TMPDIR:-/tmp}/vh-typing.XXXXXX")}"
size="${3:-1280x800}"
mkdir -p "$out"
# <name>:<letters>:<flags>. The letters leave some rows and take others away.
pages=(
    "access-users:may:-VHDebugSelect 1:access -VHDebugAccessTab users"
    # With a row selected that the filter takes away, and its inspector open.
    "access-user-open:may:-VHDebugSelect 1:access -VHDebugAccessTab users -VHDebugAccessSelect 11"
    "access-groups:crew:-VHDebugSelect 1:access -VHDebugAccessTab groups"
    "access-admin-roles:cur:-VHDebugSelect 1:access -VHDebugAccessTab roles -VHDebugAccessRoleKind admin"
    "access-vault-roles:alb:-VHDebugSelect 1:access -VHDebugAccessTab roles -VHDebugAccessRoleKind vault"
    "access-add-members:pri:-VHDebugSelect 1:access -VHDebugAccessTab groups -VHDebugAccessSelect 1 -VHDebugAccessSheet addMembers"
    "vaults:pho:-VHDebugSelect 1:vaults"
    "vault-open:pho:-VHDebugSelect 1:vaults -VHDebugVault 3"
    "shares:wed:-VHDebugSelect 1:shares"
    "credentials:bac:-VHDebugSelect 1:credentials"
    "lockboxes:rou:-VHDebugSelect 1:lockboxes"
    "sync-conflicts:tod:-VHDebugSelect 1:syncConflicts"
    "devices:ima:-VHDebugSelect 1:devices"
    "audit:may:-VHDebugSelect 1:audit"
    "files:not:-VHDebugSelect 1:files"
    "s3-gateway:rcl:-VHDebugSelect 1:s3Gateway -VHDebugGatewayTab keys"
    "mirrored-vaults:pho:-VHDebugSelect 1:mirroredVaults"
    "this-mac:tax:-VHDebugSelect thisMac -VHDebugThisMac full -VHDebugThisMacSheet browse"
)
failures=0
fail() {
    echo "FAIL $name: $1"
    failures=$((failures + 1))
}
rows() { sed -n 's/.* rows=\([0-9a-z]*\).*/\1/p' <<<"$1"; }
for page in "${pages[@]}"; do
    name="${page%%:*}"
    rest="${page#*:}"
    letters="${rest%%:*}"
    read -ra flags <<<"${rest#*:}"
    keys="cmd+f;type:$letters;esc;esc;tofield"
    for ((i = 0; i < ${#letters}; i++)); do keys+=";type:${letters:i:1}"; done
    for ((i = 0; i < ${#letters}; i++)); do keys+=";delete"; done
    keys+=";type:$letters"
    log="$out/$name.txt"
    png="$out/$name.png"
    rm -f "$log" "$png"
    # In a terminal of its own (script): what the app says just before it dies is lost in a pipe.
    script -q "$log" perl -e 'alarm 90; exec @ARGV' "$app" -ApplePersistenceIgnoreState YES -VHDebugPreviewData YES "${flags[@]}" \
        -VHDebugWindowSize "$size" -VHDebugSnapshotDelay 1 -VHDebugKeys "$keys" -VHDebugSnapshot "$png" >/dev/null 2>&1 </dev/null
    status=$?
    field="$(grep -a '^VHDebugField after' "$log" | tr -d '\r')"
    found="$(grep -a '^VHDebugFocus after cmd+f' "$log" | tr -d '\r')"
    filtered="$(grep -a "^VHDebugFocus after type:$letters" "$log" | tr -d '\r' | head -1)"
    emptied="$(grep -a '^VHDebugFocus after esc' "$log" | tr -d '\r' | head -1)"
    back="$(grep -a '^VHDebugFocus after esc' "$log" | tr -d '\r' | tail -1)"
    typed="$(grep -a '^VHDebugFocus after' "$log" | tr -d '\r' | tail -1)"
    cleared="$(grep -a '^VHDebugFocus after delete' "$log" | tr -d '\r' | tail -1)"
    if grep -aq 'Fatal' "$log"; then
        fail "$(grep -a 'Fatal' "$log" | head -1 | cut -c1-160)"
    elif [ "$status" -ne 0 ] || [ ! -s "$png" ]; then
        fail "exit $status"
    elif [[ $found != *AXTextField* ]]; then
        fail "Cmd-F didn't reach the field: $found"
    elif [[ $filtered != *"AXTextField =$letters "* ]]; then
        fail "the letters didn't arrive after Cmd-F: $filtered"
    elif [[ $emptied != *"AXTextField = "* ]] || [ "$(rows "$emptied")" != "$(rows "$found")" ]; then
        fail "Escape didn't clear the field: $emptied"
    # The sidebar is a list too, at the window's edge.
    elif [[ $back == *": AXOutline (-1,"* ]] || ! [[ $back =~ responder=[A-Za-z_]*(Table|Outline|Collection|Grid|Column|Filmstrip) ]]; then
        fail "Escape in the empty field didn't lead back to the list: $back"
    elif [ -z "$field" ]; then
        fail "Tab never reached the field"
    elif [[ $typed != *"AXTextField =$letters "* ]]; then
        fail "the letters didn't arrive: $typed"
    elif [[ $cleared != *"AXTextField = "* ]] || [ "$(rows "$cleared")" != "$(rows "$field")" ]; then
        fail "not as before once cleared: $cleared"
    elif ! [ "$(rows "$typed")" -gt 0 ] 2>/dev/null || ! [ "$(rows "$typed")" -lt "$(rows "$field")" ]; then
        fail "'$letters' shows $(rows "$typed") of $(rows "$field") rows"
    else
        echo "ok   $name: '$letters' shows $(rows "$typed") of $(rows "$field") rows, $(sed 's/.*after \([0-9]*\) tabs.*/\1/' <<<"$field") tabs"
    fi
done
# The switcher closes on what was chosen, so its state tells, not its rows.
name=switcher
log="$out/$name.txt"
rm -f "$log"
script -q "$log" perl -e 'alarm 90; exec @ARGV' "$app" -ApplePersistenceIgnoreState YES -VHDebugPreviewData YES -VHDebugSelect 1:overview \
    -VHDebugSwitcher . -VHDebugWindowSize "$size" -VHDebugSnapshotDelay 1 -VHDebugKeys "type:studio;return" \
    -VHDebugSnapshot "$out/$name.png" >/dev/null 2>&1 </dev/null
status=$?
last="$(grep -a '^VHDebugFocus after return' "$log" | tr -d '\r' | tail -1)"
if [ "$status" -ne 0 ]; then
    fail "exit $status"
elif [[ $last != *" node=3 "*" switcher=false "* ]] || [[ $last != *": AXOutline "* ]]; then
    fail "'studio' and Return didn't lead to that server and back to the sidebar: $last"
else
    echo "ok   $name: 'studio' and Return open that server"
fi
echo "pictures and logs in $out"
[ "$failures" -eq 0 ]
