#!/usr/bin/env bash
# Build the pinned OpenSSL from authenticated upstream source and print its prefix.
# --archive LIB.a verifies the OpenSSL version in the archive that will be linked.
# --build-id identifies the pin and build recipe for the framework stamps.
# --check-reproducible compares two clean builds made with the same SDK and compiler.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=openssl.pin
source "$here/openssl.pin"

die() { echo "openssl.sh: $*" >&2; exit 1; }

[[ "$OPENSSL_VERSION" =~ ^3\.5\.[0-9]+$ ]] || die "openssl.pin must name a 3.5.x release"
[[ "$OPENSSL_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "openssl.pin must contain a SHA-256 digest"
[[ "$OPENSSL_SOURCE_DATE_EPOCH" =~ ^[0-9]+$ ]] || die "openssl.pin must contain the release date as a Unix timestamp"
[[ "$OPENSSL_RELEASE_FINGERPRINT" =~ ^[0-9A-F]{40}$ ]] || die "openssl.pin must contain a release certificate fingerprint"

certificate="$here/openssl-release.asc"
build_id="$(cat "$here/openssl.pin" "$here/openssl.sh" "$certificate" | shasum -a 256 | cut -d' ' -f1)"
runtime_prefix=/opt/vaulthalla/desktop-openssl
config_dir="$runtime_prefix/ssl"
download="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"

check_archive() {
    local found
    [[ -f "$1" ]] || die "$1 is missing"
    found="$({ LC_ALL=C grep -a -o -E 'OpenSSL [0-9]+\.[0-9]+\.[0-9]+[-a-z0-9.]* [0-9]{1,2} [A-Z][a-z]{2} [0-9]{4}' "$1" || true; } |
        awk '{print $2}' | LC_ALL=C sort -u)"
    [[ "$found" == "$OPENSSL_VERSION" ]] ||
        die "$1 carries OpenSSL ${found//$'\n'/, } (expected only $OPENSSL_VERSION)"
}

verify_source() {
    local work="$1" digest status
    digest="$(shasum -a 256 "$work/source.tar.gz" | cut -d' ' -f1)"
    [[ "$digest" == "$OPENSSL_SHA256" ]] || die "OpenSSL source SHA-256 is $digest (expected $OPENSSL_SHA256)"
    local verifier=(gpg --batch --no-options --homedir "$gpg_home" --no-autostart)
    "${verifier[@]}" --dearmor --output "$gpg_home/openssl.gpg" "$certificate" ||
        die "cannot read OpenSSL's public verification certificate"
    status="$("${verifier[@]}" --no-default-keyring --keyring "$gpg_home/openssl.gpg" \
        --no-auto-key-retrieve --trust-model always --status-fd 1 \
        --verify "$work/source.asc" "$work/source.tar.gz" 2> "$work/gpg.log")" ||
        { cat "$work/gpg.log" >&2; die "invalid OpenSSL source signature"; }
    awk -v anchor="$OPENSSL_RELEASE_FINGERPRINT" '
        $1 == "[GNUPG:]" && $2 == "VALIDSIG" { valid++; if ($12 == anchor) pinned++ }
        $1 == "[GNUPG:]" && $2 ~ /^(BADSIG|ERRSIG|EXPSIG|EXPKEYSIG|REVKEYSIG|NO_PUBKEY)$/ { bad++ }
        END { exit !(valid == 1 && pinned == 1 && bad == 0) }
    ' <<< "$status" || die "OpenSSL source signature must verify under the pinned release certificate"
    echo "Verified upstream OpenSSL $OPENSSL_VERSION with SHA-256 and OpenPGP" >&2
}

build_libcrypto() {
    local work="$1"
    local source="$work/source" stage="$work/stage"
    mkdir -p "$source"
    tar -xzf "$source_archive" -C "$source" --strip-components 1
    (
        cd "$source" || exit
        unset CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH CPPFLAGS CFLAGS CXXFLAGS LDFLAGS CC CXX
        export LC_ALL=C TZ=UTC ZERO_AR_DATE=1 SOURCE_DATE_EPOCH="$OPENSSL_SOURCE_DATE_EPOCH"
        export MACOSX_DEPLOYMENT_TARGET=27.0
        SDKROOT="$(xcrun --sdk macosx --show-sdk-path)" || exit
        export SDKROOT
        ./Configure darwin64-arm64-cc --prefix="$runtime_prefix" --openssldir="$config_dir" --libdir=lib \
            no-shared no-apps no-autoload-config no-module no-dso no-engine || exit
        local jobs
        jobs="$(sysctl -n hw.logicalcpu)" || exit
        make -j "$jobs" build_generated || exit
        make -j "$jobs" libcrypto.a libcrypto.pc || exit
        mkdir -p "$stage/include/openssl" "$stage/lib/pkgconfig" || exit
        cp include/openssl/*.h "$stage/include/openssl/" || exit
        cp libcrypto.a "$stage/lib/" || exit
        # Meson reads the staged headers. The prefix compiled into the library stays fixed.
        # shellcheck disable=SC2016
        sed 's|^prefix=.*|prefix=${pcfiledir}/../..|' libcrypto.pc > "$stage/lib/pkgconfig/libcrypto.pc"
    ) > "$work/build.log" 2>&1 || { tail -100 "$work/build.log" >&2; die "OpenSSL build failed"; }
    check_archive "$stage/lib/libcrypto.a"
}

build() {
    local mode="$1" out="$here/../../build/openssl"
    local installed="$out/$build_id"
    if [[ "$mode" == install && -d "$installed" ]]; then
        check_archive "$installed/lib/libcrypto.a"
        printf '%s\n' "$installed"
        return
    fi

    for tool in gpg curl xcrun make python3; do
        command -v "$tool" > /dev/null || die "$tool is required to build OpenSSL (brew install gnupg for gpg)"
    done
    mkdir -p "$out"
    local scratch gpg_home=""
    scratch="$(mktemp -d "$out/.build.XXXXXXXX")"
    trap 'rm -rf "$scratch" "$gpg_home"' EXIT
    # GnuPG's Unix socket paths must fit even when the checkout path is long.
    gpg_home="$(mktemp -d /tmp/vh-openssl-gpg.XXXXXXXX)"
    local source_archive="$scratch/source.tar.gz"
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 3 --max-time 180 \
        "$download" -o "$source_archive"
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 3 --max-time 60 \
        "$download.asc" -o "$scratch/source.asc"
    verify_source "$scratch"

    build_libcrypto "$scratch/first"
    if [[ "$mode" == check ]]; then
        build_libcrypto "$scratch/second"
        local first="$scratch/first/stage/lib/libcrypto.a" second="$scratch/second/stage/lib/libcrypto.a"
        if ! cmp -s "$first" "$second"; then
            shasum -a 256 "$first" "$second" >&2
            die "the two clean builds produced different libcrypto archives"
        fi
        echo "OpenSSL $OPENSSL_VERSION libcrypto builds are byte-identical ($(shasum -a 256 "$first" | cut -d' ' -f1))"
    fi

    # Publish a complete prefix at once. Another build may have published the same input while we built.
    python3 - "$scratch/first/stage" "$installed" <<'PY'
import errno
import os
import sys

source, destination = sys.argv[1:]
try:
    os.rename(source, destination)
except OSError as error:
    if error.errno not in (errno.EEXIST, errno.ENOTEMPTY) or not os.path.isdir(destination):
        raise
PY
    check_archive "$installed/lib/libcrypto.a"
    if [[ "$mode" == install ]]; then
        printf '%s\n' "$installed"
    fi
    rm -rf "$scratch" "$gpg_home"
    trap - EXIT
}

case "${1:-}" in
    "" | --install) [[ $# -le 1 ]] || die "unexpected arguments"; build install ;;
    --archive) [[ $# -eq 2 ]] || die "--archive needs a static library"; check_archive "$2" ;;
    --build-id) [[ $# -eq 1 ]] || die "unexpected arguments"; printf '%s\n' "$build_id" ;;
    --check-reproducible) [[ $# -eq 1 ]] || die "unexpected arguments"; build check ;;
    *) die "usage: $0 [--archive LIB.a | --build-id | --check-reproducible]" ;;
esac
