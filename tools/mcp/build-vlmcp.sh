#!/usr/bin/env bash
# Builds VLMcp.xcframework (vl-mcp's C API, vl_mcp.h, as the Swift module VLMcp: the file tools AI apps get over MCP,
# their definitions, argument checks, flow and result shapes, shared with vaulthalla-server; design/lite-node.md, "This Mac is
# a node to AI apps") from
# the source pinned in tools/mcp/vlmcp.pin, into build/vlmcp/ (git-ignored), where Package.swift's binary target finds
# it, with the library's conformance table (build/vlmcp/conformance/fs_flow.json, which the tests run). The binary is
# never committed: like VLKeykit and VLVaultfmt, it is built from pinned source on every machine.
#
#   tools/mcp/build-vlmcp.sh           build unless build/vlmcp already holds this pin's framework
#   tools/mcp/build-vlmcp.sh --force   build again
#
# Environment:
#   VLMCP_REPO   a local clone to take a git pin's commit from instead of the pinned URL (the commit must be in it)
#
# The library's own scripts/build-xcframework.sh does the build: it uses only the dependency committed in vl-mcp
# (the nlohmann/json headers), prelinks everything into one object whose only external symbols are vl_mcp_*, and
# refuses an archive that needs a file, network, process or dynamic-loading function. This script pins the source,
# builds the arm64 slice the app ships, and checks the result again.
#
# Needs Xcode's command line tools and meson, ninja and pkg-config (the same Homebrew tools as build-vlkeykit.sh).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=vlmcp.pin
source "$root/tools/mcp/vlmcp.pin"
out="$root/build/vlmcp"
force=0
for arg in "$@"; do
    case "$arg" in
        --force) force=1 ;;
        *) echo "usage: $0 [--force]" >&2; exit 2 ;;
    esac
done

archs=arm64
stamp="source=$VLMCP_SOURCE version=$VLMCP_VERSION archs=$archs"
if [[ $force == 0 && -f "$out/STAMP" && "$(cat "$out/STAMP")" == "$stamp" && -d "$out/VLMcp.xcframework" \
      && -f "$out/conformance/fs_flow.json" ]]; then
    echo "VLMcp.xcframework is current ($VLMCP_VERSION, $VLMCP_SOURCE)"
    exit 0
fi

src="$out/src"
rm -rf "$src" "$out/work" "$out/VLMcp.xcframework" "$out/conformance" "$out/STAMP"
mkdir -p "$out"

case "$VLMCP_SOURCE" in
    file:*)
        spec="${VLMCP_SOURCE#file:}"
        path="$root/${spec%%#*}"
        want="${spec##*#sha256=}"
        [[ "$want" =~ ^[0-9a-f]{64}$ ]] || { echo "a file pin ends in #sha256=<64 hex digits>: $VLMCP_SOURCE" >&2; exit 1; }
        [[ -f "$path" ]] || { echo "$path is missing" >&2; exit 1; }
        have="$(shasum -a 256 "$path" | cut -d' ' -f1)"
        [[ "$have" == "$want" ]] || { echo "$path: SHA-256 is $have, the pin says $want" >&2; exit 1; }
        mkdir -p "$src"
        tar -xf "$path" -C "$src" --strip-components 1
        ;;
    git+*)
        spec="${VLMCP_SOURCE#git+}"
        rev="${spec##*#}"
        [[ "$rev" =~ ^[0-9a-f]{40}$ ]] || { echo "vlmcp.pin: a git pin names a full commit" >&2; exit 1; }
        git clone --quiet --no-checkout "${VLMCP_REPO:-${spec%%#*}}" "$src"
        git -C "$src" -c advice.detachedHead=false checkout --quiet "$rev"
        [[ "$(git -C "$src" rev-parse HEAD)" == "$rev" ]] || { echo "checked out the wrong commit" >&2; exit 1; }
        ;;
    *) echo "vlmcp.pin: VLMCP_SOURCE is file:<path>#sha256=<hex> or git+<url>#<commit>" >&2; exit 1 ;;
esac
grep -q "version: '$VLMCP_VERSION'" "$src/meson.build" || {
    echo "the pinned source isn't vl-mcp $VLMCP_VERSION (meson.build)" >&2
    exit 1
}
[[ -x "$src/scripts/build-xcframework.sh" ]] || { echo "the pinned source has no scripts/build-xcframework.sh" >&2; exit 1; }

# Desktop's platform and architecture; the library's script is hermetic otherwise.
ARCHS="$archs" MACOSX_DEPLOYMENT_TARGET=27.0 "$src/scripts/build-xcframework.sh" "$out/work" > "$out/build.log" 2>&1 || {
    cat "$out/build.log" >&2
    exit 1
}

# Checked again here: one arm64 macOS slice, the header the Swift module reads, and no external symbol but the C API's.
xcf="$out/work/VLMcp.xcframework"
lib="$xcf/macos-arm64/libVLMcp.a"
[[ -f "$lib" && -f "$xcf/macos-arm64/Headers/VLMcp/vl_mcp.h" && -f "$xcf/macos-arm64/Headers/VLMcp/module.modulemap" ]] || {
    echo "build-vlmcp.sh: the framework isn't laid out as expected (macos-arm64, Headers/VLMcp)" >&2
    exit 1
}
[[ "$(lipo -archs "$lib")" == arm64 ]] || { echo "build-vlmcp.sh: $lib isn't arm64 alone" >&2; exit 1; }
if nm -gUj "$lib" | grep -v ':$' | grep -v '^$' | grep -vE '^_vl_mcp_'; then
    echo "build-vlmcp.sh: libVLMcp.a exports symbols other than vl_mcp_* (above)" >&2
    exit 1
fi
mv "$xcf" "$out/VLMcp.xcframework"
# The library's conformance table, which VHVaultAgentsTests runs through ThisMacTools: the pinned source's, never a copy.
[[ -f "$src/conformance/fs_flow.json" ]] || { echo "the pinned source has no conformance/fs_flow.json" >&2; exit 1; }
mkdir -p "$out/conformance"
cp "$src/conformance/fs_flow.json" "$out/conformance/fs_flow.json"
rm -rf "$src" "$out/work"
echo "$stamp" > "$out/STAMP"
echo "built $out/VLMcp.xcframework (vl-mcp $VLMCP_VERSION)"
