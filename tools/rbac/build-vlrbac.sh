#!/usr/bin/env bash
# Builds VLRbac.xcframework (vl-rbac's C API, vl_rbac.h, as the Swift module VLRbac: Vaulthalla's vault permission
# rules, which decide what an AI app may do in a vault this Mac holds; design/lite-node.md, "Access: one owner") from
# the source pinned in tools/rbac/vlrbac.pin, into build/vlrbac/ (git-ignored), where Package.swift's binary target finds
# it. The binary is never committed: like VLKeykit and VLVaultfmt, it is built from pinned source on every machine.
#
#   tools/rbac/build-vlrbac.sh           build unless build/vlrbac already holds this pin's framework
#   tools/rbac/build-vlrbac.sh --force   build again
#
# Environment:
#   VLRBAC_REPO   a local clone to take a git pin's commit from instead of the pinned URL (the commit must be in it)
#
# The library's own scripts/build-xcframework.sh does the build: it uses only the dependencies committed in vl-rbac
# (fmt and nlohmann/json headers), prelinks everything into one object whose only external symbols are vl_rbac_*, and
# refuses an archive that needs a file, network, process or dynamic-loading function. This script pins the source,
# builds the arm64 slice the app ships, and checks the result again.
#
# Needs Xcode's command line tools and meson, ninja and pkg-config (the same Homebrew tools as build-vlkeykit.sh).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=vlrbac.pin
source "$root/tools/rbac/vlrbac.pin"
out="$root/build/vlrbac"
force=0
for arg in "$@"; do
    case "$arg" in
        --force) force=1 ;;
        *) echo "usage: $0 [--force]" >&2; exit 2 ;;
    esac
done

archs=arm64
stamp="source=$VLRBAC_SOURCE version=$VLRBAC_VERSION archs=$archs"
if [[ $force == 0 && -f "$out/STAMP" && "$(cat "$out/STAMP")" == "$stamp" && -d "$out/VLRbac.xcframework" ]]; then
    echo "VLRbac.xcframework is current ($VLRBAC_VERSION, $VLRBAC_SOURCE)"
    exit 0
fi

src="$out/src"
rm -rf "$src" "$out/work" "$out/VLRbac.xcframework" "$out/STAMP"
mkdir -p "$out"

case "$VLRBAC_SOURCE" in
    file:*)
        spec="${VLRBAC_SOURCE#file:}"
        path="$root/${spec%%#*}"
        want="${spec##*#sha256=}"
        [[ "$want" =~ ^[0-9a-f]{64}$ ]] || { echo "a file pin ends in #sha256=<64 hex digits>: $VLRBAC_SOURCE" >&2; exit 1; }
        [[ -f "$path" ]] || { echo "$path is missing" >&2; exit 1; }
        have="$(shasum -a 256 "$path" | cut -d' ' -f1)"
        [[ "$have" == "$want" ]] || { echo "$path: SHA-256 is $have, the pin says $want" >&2; exit 1; }
        mkdir -p "$src"
        tar -xf "$path" -C "$src" --strip-components 1
        ;;
    git+*)
        spec="${VLRBAC_SOURCE#git+}"
        rev="${spec##*#}"
        [[ "$rev" =~ ^[0-9a-f]{40}$ ]] || { echo "vlrbac.pin: a git pin names a full commit" >&2; exit 1; }
        git clone --quiet --no-checkout "${VLRBAC_REPO:-${spec%%#*}}" "$src"
        git -C "$src" -c advice.detachedHead=false checkout --quiet "$rev"
        [[ "$(git -C "$src" rev-parse HEAD)" == "$rev" ]] || { echo "checked out the wrong commit" >&2; exit 1; }
        ;;
    *) echo "vlrbac.pin: VLRBAC_SOURCE is file:<path>#sha256=<hex> or git+<url>#<commit>" >&2; exit 1 ;;
esac
grep -q "version: '$VLRBAC_VERSION'" "$src/meson.build" || {
    echo "the pinned source isn't vl-rbac $VLRBAC_VERSION (meson.build)" >&2
    exit 1
}
[[ -x "$src/scripts/build-xcframework.sh" ]] || { echo "the pinned source has no scripts/build-xcframework.sh" >&2; exit 1; }

# Desktop's platform and architecture; the library's script is hermetic otherwise.
ARCHS="$archs" MACOSX_DEPLOYMENT_TARGET=27.0 "$src/scripts/build-xcframework.sh" "$out/work" > "$out/build.log" 2>&1 || {
    cat "$out/build.log" >&2
    exit 1
}

# Checked again here: one arm64 macOS slice, the header the Swift module reads, and no external symbol but the C API's.
xcf="$out/work/VLRbac.xcframework"
lib="$xcf/macos-arm64/libVLRbac.a"
[[ -f "$lib" && -f "$xcf/macos-arm64/Headers/VLRbac/vl_rbac.h" && -f "$xcf/macos-arm64/Headers/VLRbac/module.modulemap" ]] || {
    echo "build-vlrbac.sh: the framework isn't laid out as expected (macos-arm64, Headers/VLRbac)" >&2
    exit 1
}
[[ "$(lipo -archs "$lib")" == arm64 ]] || { echo "build-vlrbac.sh: $lib isn't arm64 alone" >&2; exit 1; }
if nm -gUj "$lib" | grep -v ':$' | grep -v '^$' | grep -vE '^_vl_rbac_'; then
    echo "build-vlrbac.sh: libVLRbac.a exports symbols other than vl_rbac_* (above)" >&2
    exit 1
fi
mv "$xcf" "$out/VLRbac.xcframework"
rm -rf "$src" "$out/work"
echo "$stamp" > "$out/STAMP"
echo "built $out/VLRbac.xcframework (vl-rbac $VLRBAC_VERSION)"
