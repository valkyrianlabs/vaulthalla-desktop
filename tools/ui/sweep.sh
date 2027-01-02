#!/bin/bash
# Renders every section of a DEBUG build with preview data at the minimum, a medium and a large window size, and
# fails if any render crashes or leaves out a picture it is meant to make: the window's, and a sheet's, popover's or palette's own
# where there is one. It catches AppKit layout loops (for example a Table's column
# minimums fighting an inspector) that unit tests and fixed-size previews miss.
#
#   tools/ui/sweep.sh [path/to/Vaulthalla.app] [output dir] [window sizes, "980x640 1100x700 1600x1000"] [names, as a regular expression]
set -u
app="${1:-build/DerivedData.noindex/Build/Products/Debug/Vaulthalla.app}/Contents/MacOS/Vaulthalla"
out="${2:-$(mktemp -d "${TMPDIR:-/tmp}/vh-sweep.XXXXXX")}"
mkdir -p "$out"
only="${4:-.}"
sections="all allKeys 1:overview 1:overview:runtime 1:overview:filesystem 1:overview:storage 1:overview:database 1:overview:activity 1:files 1:vaults 1:mirroredVaults 1:credentials 1:shares 1:lockboxes 1:access 1:syncConflicts 1:cost 1:s3Gateway 1:recoveryKeys 1:devices 1:audit 0:overview"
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
# shoot <name> <other pictures it must leave, such as "sheet", or what must be in view: "shown=failure", or "table" for
# every column of its table, or the state the keys leave: "state=all=true,node=1"> <flags...>
shoot() {
    local name="$1" others="$2" png="$out/$size-$1.png" missing="" status kind said
    [[ $1 =~ $only ]] || return 0
    shift 2
    for kind in "" sheet. sheet2. popover. palette.; do rm -f "${png%png}${kind}png"; done
    # Without saved state: after a crash macOS asks whether to reopen the windows, and every later render would wait there.
    # macOS has no timeout(1); perl's alarm bounds a hung render.
    said="$(perl -e 'alarm 90; exec @ARGV' "$app" -ApplePersistenceIgnoreState YES -VHDebugPreviewData YES "$@" \
        -VHDebugWindowSize "$size" -VHDebugSnapshot "$png" 2>/dev/null)"
    status=$?
    for kind in "" $others; do
        if [[ $kind == table ]]; then
            grep -a '^VHDebugTable ' <<<"$said" | grep -q . && ! grep -aq '^VHDebugTable past=[1-9]' <<<"$said" || missing+=" columns"
        elif [[ $kind == state=* ]]; then
            kind="${kind#state=}"
            [[ "$(grep -a '^VHDebugFocus after' <<<"$said" | tail -1 | tr -d '\r') " == *" ${kind//,/ } "* ]] || missing+=" $kind"
        elif [[ $kind == shown=* ]]; then
            [ "$(grep -a "^VHDebugShown ${kind#shown=}=" <<<"$said" | tail -1)" = "VHDebugShown ${kind#shown=}=true" ] || missing+=" ${kind#shown=}"
        else
            [ -s "${png%png}${kind:+$kind.}png" ] || missing+=" ${kind:-window}"
        fi
    done
    # A table hangs out of the window only once its columns are as narrow as they may get.
    while read -r _ past give; do
        [ "${past#past=}" -gt 0 ] && [ "${give#give=}" -gt 8 ] && missing+=" whole table ($past, $give)"
    done < <(grep -a '^VHDebugTable ' <<<"$said")
    if [ -n "$missing" ]; then
        echo "FAIL $size $name: missing$missing (exit $status)"
        failures=$((failures + 1))
    fi
}
for size in ${3:-980x640 1100x700 1600x1000}; do
    for home in "${homes[@]}"; do
        read -ra flags <<<"${home#*:}"
        # Long enough for the camera and the links to come to rest.
        shoot "home-${home%%:*}" "" -VHDebugSelect home "${flags[@]}" -VHDebugSnapshotDelay 6
    done
    for section in $sections; do
        # Every table fits the smallest window.
        case "$section" in
            allKeys | 1:lockboxes | 1:syncConflicts | 1:s3Gateway | 1:recoveryKeys | 1:vaults | 1:mirroredVaults | 1:credentials | 1:shares | \
                1:access | 1:devices) whole=table ;;
            *) whole="" ;;
        esac
        shoot "${section//:/-}" "$whole" -VHDebugSelect "$section"
    done
    # Tables in another tab or scope, and scrolled: whole too, and without a grey band above their header.
    for state in "access-users:-VHDebugSelect 1:access -VHDebugAccessTab users" "devices-all:-VHDebugSelect 1:devices -VHDebugDevicesScope all" \
        "devices-down:-VHDebugSelect 1:devices -VHDebugScroll 700" "mirrors-down:-VHDebugSelect 1:mirroredVaults -VHDebugScroll 700" \
        "gateway-keys:-VHDebugSelect 1:s3Gateway -VHDebugGatewayTab keys" "gateway-buckets:-VHDebugSelect 1:s3Gateway -VHDebugGatewayTab buckets"; do
        read -ra flags <<<"${state#*:}"
        shoot "table-${state%%:*}" table "${flags[@]}"
    done
    # A health page's own states: the header that stays, the gap and the crosshair in the trends, a restored server, and the
    # first page's answer once its header has scrolled away.
    for state in "activity-failures:-VHDebugSelect 1:overview:activity -VHDebugHealth failures" \
        "trends:-VHDebugSelect 1:overview:/health/activity#trends -VHDebugTrendHours 24 -VHDebugTrendGap YES -VHDebugCrosshair 0.27" \
        "storage-restored:-VHDebugSelect 1:overview:storage -VHDebugHealth restored" \
        "database-quiet:-VHDebugSelect 1:overview:database -VHDebugHealth quiet" "database-many:-VHDebugSelect 1:overview:database -VHDebugHealth many" \
        "database-down:-VHDebugSelect 1:overview:database -VHDebugHealth quiet -VHDebugScroll 400" \
        "summary-down:-VHDebugSelect 1:overview -VHDebugScroll 500" "denied:-VHDebugSelect 3:overview" \
        "all-down:-VHDebugSelect all -VHDebugScroll 400"; do
        read -ra flags <<<"${state#*:}"
        shoot "page-${state%%:*}" "" "${flags[@]}"
    done
    # The sidebar: a server entered, its switcher open, with something typed and with another server unfolded in it; the list of
    # servers with one of them looked at, from Home and from All Nodes with another server the current one.
    for state in "closed::-VHDebugSelect 1:overview" "open:popover:-VHDebugSelect 1:overview -VHDebugSwitcher ." \
        "found:popover:-VHDebugSelect 1:overview -VHDebugSwitcher studio" "none:popover:-VHDebugSelect 1:overview -VHDebugSwitcher zzqx" \
        "browsed:popover:-VHDebugSelect 1:overview -VHDebugSwitcher . -VHDebugSwitcherBrowse 3" \
        "list::-VHDebugSelect home -VHDebugBrowse 1" \
        "list-other:state=all=true,node=1,browsed=3:-VHDebugSelect 1:vaults -VHDebugKeys cmd+0 -VHDebugBrowse 3"; do
        rest="${state#*:}"
        read -ra flags <<<"${rest#*:}"
        shoot "switcher-${state%%:*}" "${rest%%:*}" "${flags[@]}"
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
        read -ra flags <<<"${state#*:}"
        shoot "$name" "$([[ $name == sheet-* ]] && echo sheet)" "${flags[@]}"
    done
    # The states of a server's health (`HealthScene`).
    for scene in quiet one many inspector older resolved unreachable loading run cleared failures failure failureOlder; do
        # The run opens beside its event, and the failed operation a finding leads to is scrolled to.
        case "$scene" in run) others=popover ;; failure | failureOlder) others=shown=failure ;; *) others="" ;; esac
        shoot "health-$scene" "$others" -VHDebugSelect 1:overview -VHDebugHealth "$scene"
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
        read -ra flags <<<"${page#*:}"
        # Opening the trends is remembered, so it is said each time.
        [[ $page == trends-* ]] && open=YES || open=NO
        shoot "vault-${page%%:*}" "" -VHDebugSelect 1:vaults -vaultTrendsOpen "$open" -VHDebugVaultPage "${flags[@]}"
    done
    # A server's audit trail: each state, and an entry open.
    for state in "entry:full -VHDebugAuditSelect 12426" empty nothing search intact broken checking denied older loading failed lost stuck "unpaired:full -VHDebugSelect 0:audit"; do
        name="${state%%:*}"
        [[ $state == "$name" ]] && rest="$name" || rest="${state#*:}"
        [[ $rest == *-VHDebugSelect* ]] || rest="$rest -VHDebugSelect 1:audit"
        read -ra flags <<<"$rest"
        shoot "audit-$name" "" -VHDebugAudit "${flags[@]}"
    done
    # A vault's recorded sync runs: as a strip, one of them open, none on record, and a server that doesn't list them.
    for runs in "strip:-VHDebugVault 3" "open:-VHDebugVault 3 -VHDebugRun 897" "none:-VHDebugVault 4" "older:-VHDebugVault 3 -VHDebugHealth older"; do
        read -ra flags <<<"${runs#*:}"
        shoot "runs-${runs%%:*}" "" -VHDebugSelect 1:vaults "${flags[@]}" -VHDebugScroll 700
    done
    # The command palette: nothing typed, each kind it finds, a long list further down, nothing found, no server, none connected, locked.
    # It is a window of its own, with a picture of its own.
    for palette in "idle:." "vault:doc" "finding:fuse" "trend:cache hit" "person:mara" "action:new" "page:gateway" "forgiving:stngs" \
        "down:a -VHDebugPaletteDown 14" "nothing:zzqx" "none:. -VHDebugPaletteServers none" "away:. -VHDebugPaletteServers away" \
        "locked:. -VHDebugLockScreen YES"; do
        typed="${palette#*:}"
        read -ra flags <<<"$([[ $typed == *" -VH"* ]] && echo "-VH${typed#* -VH}")"
        shoot "palette-${palette%%:*}" palette -VHDebugSelect 1:overview -VHDebugPalette "${typed%% -VH*}" ${flags[@]+"${flags[@]}"}
    done
done
echo "renders in $out"
[ "$failures" -eq 0 ]
