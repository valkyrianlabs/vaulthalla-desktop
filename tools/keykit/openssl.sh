#!/usr/bin/env bash
# Homebrew's openssl@3 at exactly the version pinned in tools/keykit/openssl.pin, the one OpenSSL the frameworks build
# against.
#
#   tools/keykit/openssl.sh                    print the openssl@3 prefix if its headers and libcrypto.a are the pin
#   tools/keykit/openssl.sh --install          CI: install or upgrade openssl@3 when it isn't the pin, then check
#   tools/keykit/openssl.sh --archive LIB.a    check that a built archive carries the pinned libcrypto and no other
#
# Fails, saying why, when the version found is not the pin or the pin is not on the 3.5 line. Locally, bring Homebrew to
# the pin with `brew upgrade openssl@3`; Homebrew can't install an older formula version.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=openssl.pin
source "$root/tools/keykit/openssl.pin"
want="$OPENSSL_VERSION"

die() { echo "openssl.sh: $*" >&2; exit 1; }

[[ "$want" =~ ^3\.5\.[0-9]+$ ]] || die "tools/keykit/openssl.pin: OPENSSL_VERSION must be a 3.5.x release, not '$want'"

prefix() { brew --prefix openssl@3 2> /dev/null || true; }

# The release a prefix's headers declare (OPENSSL_VERSION_STR in opensslv.h), or nothing.
header_version() {
    local h="$1/include/openssl/opensslv.h"
    [[ -f "$h" ]] || return 0
    sed -n 's/^# *define OPENSSL_VERSION_STR "\(.*\)"$/\1/p' "$h"
}

# Every distinct OpenSSL version text ("OpenSSL 3.5.10 1 Dec 2026") compiled into an archive, one per line.
archive_versions() {
    { LC_ALL=C grep -a -o -E 'OpenSSL [0-9]+\.[0-9]+\.[0-9]+[-a-z0-9.]* [0-9]{1,2} [A-Z][a-z]{2} [0-9]{4}' "$1" || true; } \
        | awk '{print $2}' | sort -u
}

# The archive holds the pinned libcrypto and no other OpenSSL.
check_archive() {
    [[ -f "$1" ]] || die "$1 is missing"
    local found shown
    found="$(archive_versions "$1")"
    shown="${found//$'\n'/, }"
    [[ "$found" == "$want" ]] || die "$1 carries OpenSSL ${shown:-(none)}, tools/keykit/openssl.pin says $want"
}

# The prefix, if its headers and libcrypto.a are the pinned release.
check_prefix() {
    local p have
    p="$(prefix)"
    [[ -n "$p" && -f "$p/lib/libcrypto.a" && -d "$p/lib/pkgconfig" ]] ||
        die "Homebrew's openssl@3 is missing (brew install openssl@3); tools/keykit/openssl.pin wants $want"
    have="$(header_version "$p")"
    [[ "$have" == "$want" ]] || die "Homebrew's openssl@3 is ${have:-unknown}, tools/keykit/openssl.pin says $want: $(advice "$have")"
    check_archive "$p/lib/libcrypto.a"
    echo "$p"
}

advice() {
    if [[ -n "$1" && "$(printf '%s\n%s\n' "$1" "$want" | sort -V | tail -1)" == "$1" ]]; then
        echo "review OpenSSL $1 and bump the pin (Homebrew can't install an older openssl@3)"
    else
        echo "brew upgrade openssl@3"
    fi
}

case "${1:-}" in
    "")
        [[ $# -eq 0 ]] || die "usage: $0 [--install | --archive LIB.a]"
        check_prefix
        ;;
    --install)
        [[ $# -eq 1 ]] || die "usage: $0 [--install | --archive LIB.a]"
        have="$(header_version "$(prefix)")"
        # A runner image's formula data can be older than the pin: refresh it and install or upgrade. Homebrew can't go
        # back to an older version, so a newer one fails below and the pin has to be reviewed and bumped.
        if [[ "$have" != "$want" && ( -z "$have" || "$(printf '%s\n%s\n' "$have" "$want" | sort -V | head -1)" == "$have" ) ]]; then
            brew update --quiet
            if brew list --formula openssl@3 > /dev/null 2>&1; then
                HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1 brew upgrade --quiet openssl@3
            else
                HOMEBREW_NO_AUTO_UPDATE=1 brew install --quiet openssl@3
            fi
        fi
        p="$(check_prefix)"
        echo "OpenSSL $want (tools/keykit/openssl.pin) at $p"
        ;;
    --archive)
        [[ $# -eq 2 ]] || die "usage: $0 --archive LIB.a"
        check_archive "$2"
        ;;
    *) die "usage: $0 [--install | --archive LIB.a]" ;;
esac
