#!/usr/bin/env bash
# The app and its extensions must use the archive bundled in the frameworks.
set -euo pipefail
app="${1:?usage: check-app-linkage.sh <Vaulthalla.app>}"
if [[ ! -f "$app/Contents/MacOS/Vaulthalla" ]]; then
    echo "Missing Vaulthalla executable in $app" >&2
    exit 1
fi

find "$app/Contents" -type f -print0 | while IFS= read -r -d '' file; do
    description="$(file -b "$file")"
    [[ "$description" == *Mach-O* ]] || continue
    libraries="$(xcrun otool -L "$file")"
    if grep -E '^[[:space:]].*lib(crypto|ssl)([.][^/[:space:]]+)?[.]dylib[[:space:]]' <<< "$libraries"; then
        echo "Unexpected dynamic OpenSSL dependency in $file" >&2
        exit 1
    fi
done
echo "Verified the app and embedded executables have no dynamic OpenSSL dependency"
