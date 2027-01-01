#!/bin/bash
# Renders every section of a DEBUG build with preview data at the minimum, a medium and a large window size, and
# fails if any render crashes or produces nothing. It catches AppKit layout loops (for example a Table's column
# minimums fighting an inspector) that unit tests and fixed-size previews miss.
#
#   tools/ui/sweep.sh [path/to/Vaulthalla.app] [output dir]
set -u
app="${1:-build/DerivedData.noindex/Build/Products/Debug/Vaulthalla.app}/Contents/MacOS/Vaulthalla"
out="${2:-$(mktemp -d "${TMPDIR:-/tmp}/vh-sweep.XXXXXX")}"
mkdir -p "$out"
sections="all allKeys 1:overview 1:overview:runtime 1:overview:filesystem 1:overview:storage 1:overview:activity 1:files 1:vaults 1:mirroredVaults 1:credentials 1:shares 1:lockboxes 1:access 1:syncConflicts 1:cost 1:s3Gateway 1:recoveryKeys 1:devices 1:audit 0:overview"
# Home's map and list (HomePreviewData): what follows the colon goes to the app as it is.
homes=(
    "quiet:-VHDebugHome quiet"
    "busy:-VHDebugHome busy"
    "trouble:-VHDebugHome trouble"
    "selected:-VHDebugHome busy -VHDebugHomeSelect node|northstar"
    "selected-atlas:-VHDebugHome busy -VHDebugHomeSelect node|atlas"
    "selected-vault:-VHDebugHome busy -VHDebugHomeSelect vault|northstar|1"
    "two-ways:-VHDebugHome twoWays"
    "started:-VHDebugHome started -VHDebugHomeEventHold 0.7"
    "finished:-VHDebugHome finished -VHDebugHomeEventHold 1.4"
    "failed:-VHDebugHome failed -VHDebugHomeEventHold 0.9"
    "stalled:-VHDebugHome stalled -VHDebugHomeEventHold 0.9"
    "warned:-VHDebugHome warned -VHDebugHomeEventHold 0.45"
    "alarmed:-VHDebugHome alarmed -VHDebugHomeEventHold 0.45"
    "cleared:-VHDebugHome cleared -VHDebugHomeEventHold 0.45"
    "lost:-VHDebugHome lost -VHDebugHomeEventHold 0.45"
    "found:-VHDebugHome found -VHDebugHomeEventHold 0.45"
    "storm:-VHDebugHome storm -VHDebugHomeEventHold 0.6"
    "empty:-VHDebugHome empty"
    "list:-VHDebugHome trouble -homePresentation list"
    "models:-homePresentation map"
)
failures=0
for size in 980x640 1100x700 1600x1000; do
    for home in "${homes[@]}"; do
        png="$out/$size-home-${home%%:*}.png"
        read -ra flags <<<"${home#*:}"
        # Long enough for the camera and the links to come to rest.
        perl -e 'alarm 90; exec @ARGV' "$app" -ApplePersistenceIgnoreState YES -VHDebugPreviewData YES -VHDebugSelect home "${flags[@]}" -VHDebugSnapshotDelay 6 \
            -VHDebugWindowSize "$size" -VHDebugSnapshot "$png" >/dev/null 2>&1
        status=$?
        if [ ! -s "$png" ]; then
            echo "FAIL $size home ${home%%:*} (exit $status)"
            failures=$((failures + 1))
        fi
    done
    for section in $sections; do
        png="$out/$size-${section//:/-}.png"
        # Without saved state: after a crash macOS asks whether to reopen the windows, and every later render would wait there.
        # macOS has no timeout(1); perl's alarm bounds a hung render.
        perl -e 'alarm 90; exec @ARGV' "$app" -ApplePersistenceIgnoreState YES -VHDebugPreviewData YES -VHDebugSelect "$section" \
            -VHDebugWindowSize "$size" -VHDebugSnapshot "$png" >/dev/null 2>&1
        status=$?
        if [ ! -s "$png" ]; then
            echo "FAIL $size $section (exit $status)"
            failures=$((failures + 1))
        fi
    done
    # This Mac's own vaults, tables with their inspector open, and the tallest sheets. A `sheet-` one must
    # leave the sheet's own picture too.
    for state in "thisMac:-VHDebugSelect thisMac -VHDebugThisMac full" "thisMac-empty:-VHDebugSelect thisMac -VHDebugThisMac empty" \
        "thisMac-problem:-VHDebugSelect thisMac -VHDebugThisMac problem" \
        "inspector-vault:-VHDebugSelect 1:vaults -VHDebugVault 1" "inspector-user:-VHDebugSelect 1:access -VHDebugAccessSelect 11" \
        "inspector-conflict:-VHDebugSelect 1:syncConflicts -VHDebugConflict 101" \
        "inspector-key:-VHDebugSelect 1:s3Gateway -VHDebugGatewayKey 1" \
        "sheet-new:-VHDebugSelect thisMac -VHDebugThisMac full -VHDebugThisMacSheet new" \
        "sheet-browse:-VHDebugSelect thisMac -VHDebugThisMac full -VHDebugThisMacSheet browse" \
        "sheet-apps:-VHDebugSelect thisMac -VHDebugThisMac full -VHDebugThisMacSheet apps" \
        "sheet-vault:-VHDebugSelect 1:vaults -VHDebugNewVault s3" \
        "sheet-settings:-VHDebugSelect 1:vaults -VHDebugVault 3 -VHDebugBuckets filling" \
        "sheet-bucket:-VHDebugSelect 1:vaults -VHDebugVault 1 -VHDebugBuckets ready -VHDebugBucketSheet first-review" \
        "sheet-mirror:-VHDebugSelect 1:mirroredVaults -VHDebugMirrorSheet settings-confirm" \
        "sheet-key:-VHDebugSelect 1:s3Gateway -VHDebugGatewayCreate YES"; do
        name="${state%%:*}"
        png="$out/$size-$name.png"
        read -ra flags <<<"${state#*:}"
        perl -e 'alarm 90; exec @ARGV' "$app" -ApplePersistenceIgnoreState YES -VHDebugPreviewData YES "${flags[@]}" \
            -VHDebugWindowSize "$size" -VHDebugSnapshot "$png" >/dev/null 2>&1
        status=$?
        if [ ! -s "$png" ] || { [[ $name == sheet-* ]] && [ ! -s "${png%.png}.sheet.png" ]; }; then
            echo "FAIL $size $name (exit $status)"
            failures=$((failures + 1))
        fi
    done
    # The states of a server's health (`HealthScene`).
    for scene in quiet one many inspector older resolved unreachable loading run cleared failures failure failureOlder; do
        png="$out/$size-health-$scene.png"
        perl -e 'alarm 90; exec @ARGV' "$app" -ApplePersistenceIgnoreState YES -VHDebugPreviewData YES -VHDebugSelect 1:overview -VHDebugHealth "$scene" \
            -VHDebugWindowSize "$size" -VHDebugSnapshot "$png" >/dev/null 2>&1
        status=$?
        if [ ! -s "$png" ]; then
            echo "FAIL $size health $scene (exit $status)"
            failures=$((failures + 1))
        fi
    done
    # A vault's page: well, without a bucket, with conflicts, failing, empty, inactive; for a role that sees none or part of it, on an
    # older server, loading and out of reach; each row's detail, the finding, and the trends.
    for page in "well:4 -VHDebugHealth quiet" "local:1 -VHDebugHealth quiet" "conflicts:3" "failing:3 -VHDebugHealth vault" \
        "new:4 -VHDebugHealth quiet -VHDebugVaultScene new" "inactive:5 -VHDebugHealth quiet" "denied:4 -VHDebugVaultScene denied" \
        "part:4 -VHDebugHealth quiet -VHDebugVaultScene part" "older:4 -VHDebugVaultScene older" "loading:4 -VHDebugHealth loading" \
        "unreachable:4 -VHDebugHealth unreachable" "sync:3 -VHDebugHealth vault -VHDebugVaultCheck sync" \
        "sync-none:1 -VHDebugHealth quiet -VHDebugVaultCheck sync" "storage:4 -VHDebugHealth quiet -VHDebugVaultCheck storage" \
        "activity:3 -VHDebugHealth vault -VHDebugVaultCheck activity" "protection:3 -VHDebugVaultCheck protection" \
        "shares:4 -VHDebugHealth quiet -VHDebugVaultCheck shares" "cost:4 -VHDebugHealth quiet -VHDebugVaultCheck cost" \
        "finding:3 -VHDebugHealth vault -VHDebugVaultCheck finding" "trends-24:4 -VHDebugHealth quiet -VHDebugVaultTrends 24 -VHDebugScroll 500" \
        "trends-720:3 -VHDebugHealth vault -VHDebugVaultTrends 720 -VHDebugScroll 500"; do
        png="$out/$size-vault-${page%%:*}.png"
        read -ra flags <<<"${page#*:}"
        # Opening the trends is remembered, so it is said each time.
        [[ $page == trends-* ]] && open=YES || open=NO
        perl -e 'alarm 90; exec @ARGV' "$app" -ApplePersistenceIgnoreState YES -VHDebugPreviewData YES -VHDebugSelect 1:vaults \
            -vaultTrendsOpen "$open" -VHDebugVaultPage "${flags[@]}" -VHDebugWindowSize "$size" -VHDebugSnapshot "$png" >/dev/null 2>&1
        status=$?
        if [ ! -s "$png" ]; then
            echo "FAIL $size vault ${page%%:*} (exit $status)"
            failures=$((failures + 1))
        fi
    done
    # A server's audit trail: each state, and an entry open.
    for state in "entry:full -VHDebugAuditSelect 12426" empty nothing search intact broken checking denied older loading failed lost stuck "unpaired:full -VHDebugSelect 0:audit"; do
        name="${state%%:*}"
        png="$out/$size-audit-$name.png"
        [[ $state == "$name" ]] && rest="$name" || rest="${state#*:}"
        [[ $rest == *-VHDebugSelect* ]] || rest="$rest -VHDebugSelect 1:audit"
        read -ra flags <<<"$rest"
        perl -e 'alarm 90; exec @ARGV' "$app" -ApplePersistenceIgnoreState YES -VHDebugPreviewData YES -VHDebugAudit "${flags[@]}" \
            -VHDebugWindowSize "$size" -VHDebugSnapshot "$png" >/dev/null 2>&1
        status=$?
        if [ ! -s "$png" ]; then
            echo "FAIL $size audit $name (exit $status)"
            failures=$((failures + 1))
        fi
    done
    # A vault's recorded sync runs: as a strip, one of them open, none on record, and a server that doesn't list them.
    for runs in "strip:-VHDebugVault 3" "open:-VHDebugVault 3 -VHDebugRun 897" "none:-VHDebugVault 4" "older:-VHDebugVault 3 -VHDebugHealth older"; do
        png="$out/$size-runs-${runs%%:*}.png"
        read -ra flags <<<"${runs#*:}"
        perl -e 'alarm 90; exec @ARGV' "$app" -ApplePersistenceIgnoreState YES -VHDebugPreviewData YES -VHDebugSelect 1:vaults "${flags[@]}" \
            -VHDebugScroll 700 -VHDebugWindowSize "$size" -VHDebugSnapshot "$png" >/dev/null 2>&1
        status=$?
        if [ ! -s "$png" ]; then
            echo "FAIL $size runs ${runs%%:*} (exit $status)"
            failures=$((failures + 1))
        fi
    done
    # The command palette: nothing typed, each kind it finds, a long list further down, nothing found, no server, none connected, locked.
    # It is a window of its own, with a picture of its own.
    for palette in "idle:." "vault:doc" "finding:fuse" "trend:cache hit" "person:mara" "action:new" "page:gateway" "forgiving:stngs" \
        "down:a -VHDebugPaletteDown 14" "nothing:zzqx" "none:. -VHDebugPaletteServers none" "away:. -VHDebugPaletteServers away" \
        "locked:. -VHDebugLockScreen YES"; do
        png="$out/$size-palette-${palette%%:*}.png"
        typed="${palette#*:}"
        read -ra flags <<<"$([[ $typed == *" -VH"* ]] && echo "-VH${typed#* -VH}")"
        perl -e 'alarm 90; exec @ARGV' "$app" -ApplePersistenceIgnoreState YES -VHDebugPreviewData YES -VHDebugSelect 1:overview \
            -VHDebugPalette "${typed%% -VH*}" ${flags[@]+"${flags[@]}"} -VHDebugWindowSize "$size" -VHDebugSnapshot "$png" >/dev/null 2>&1
        status=$?
        if [ ! -s "$png" ] || [ ! -s "${png%.png}.palette.png" ]; then
            echo "FAIL $size palette ${palette%%:*} (exit $status)"
            failures=$((failures + 1))
        fi
    done
done
echo "renders in $out"
[ "$failures" -eq 0 ]
