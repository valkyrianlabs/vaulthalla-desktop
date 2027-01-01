#!/usr/bin/env bash
# Compiles VHFlow's Metal source (Sources/VHFlow/FlowShaders.swift) into Sources/VHFlow/Shaders/vhflow-<fingerprint>.metallib,
# which the package copies into its bundle, so the first frame doesn't wait for the shader compiler. Run it before the
# package is built. Without the Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`) it says so and succeeds:
# the app then compiles the same source when it first needs it. The fingerprint is of the source, so a library left over
# from other source is never loaded.
#
#   tools/flow/build-shaders.sh             build, or skip without the toolchain
#   tools/flow/build-shaders.sh --require   fail without the toolchain
#   tools/flow/build-shaders.sh --name      print the file name this source gives, build nothing
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
out="$repo/Sources/VHFlow/Shaders"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The source as Swift sees it: the raw string literals in order, without their indentation, joined with nothing between.
name="$(python3 -I - "$repo/Sources/VHFlow/FlowShaders.swift" "$work/vhflow.metal" <<'PY'
import hashlib, re, sys
text = open(sys.argv[1], encoding="utf-8").read()
parts = re.findall(r'#"""\n(.*?)\n    """#', text, re.S)
if len(parts) != 4:
    sys.exit(f"expected 4 shader literals in FlowShaders.swift, found {len(parts)}")
source = "".join("\n".join(line[4:] for line in part.split("\n")) for part in parts)
open(sys.argv[2], "w", encoding="utf-8").write(source)
print("vhflow-" + hashlib.sha256(source.encode()).hexdigest()[:16] + ".metallib")
PY
)"
if [ "${1:-}" = "--name" ]; then echo "$name"; exit 0; fi

rm -f "$out"/*.metallib
if ! xcrun metal --version >/dev/null 2>&1; then
  echo "build-shaders: no Metal toolchain here; the shaders will be compiled at first use"
  [ "${1:-}" != "--require" ]
  exit
fi
if ! xcrun -sdk macosx metal -mmacosx-version-min=27.0 -O2 -o "$work/$name" "$work/vhflow.metal"; then
  # Never a reason to stop a release: the app compiles them itself.
  echo "build-shaders: the shaders didn't compile here; the app will compile them at first use" >&2
  [ "${1:-}" != "--require" ]
  exit
fi
mv "$work/$name" "$out/$name"
echo "build-shaders: $out/$name"
