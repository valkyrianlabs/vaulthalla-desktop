#!/usr/bin/env bash
# Link the same archive that the framework uses and check its configuration at runtime.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
prefix="$("$here/openssl.sh")"
work="$(mktemp -d /tmp/vh-openssl-probe.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT

cat > "$work/config.cnf" <<'CONF'
openssl_conf = initialization
[initialization]
alg_section = algorithm_properties
[algorithm_properties]
default_properties = provider=missing-provider
CONF

cat > "$work/probe.c" <<'C'
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <stdio.h>
#include <string.h>

#ifndef OPENSSL_NO_DSO
#error External OpenSSL modules must be disabled
#endif

int main(void) {
    const char *config_dir = OPENSSL_info(OPENSSL_INFO_CONFIG_DIR);
    if (config_dir == NULL || strcmp(config_dir, "/opt/vaulthalla/desktop-openssl/ssl") != 0) {
        fputs("Unexpected compiled-in OpenSSL configuration directory\n", stderr);
        return 1;
    }

    EVP_MD *digest = EVP_MD_fetch(NULL, "SHA256", NULL);
    if (digest == NULL) {
        fputs("OpenSSL did not fetch SHA256 from the built-in provider\n", stderr);
        return 1;
    }
    EVP_MD_free(digest);
    printf("%s uses its built-in provider with OPENSSL_CONF and OPENSSL_MODULES set\n",
           OpenSSL_version(OPENSSL_VERSION));
    return 0;
}
C

xcrun --sdk macosx clang -Wall -Wextra -Werror -I"$prefix/include" "$work/probe.c" \
    "$prefix/lib/libcrypto.a" -o "$work/probe"
OPENSSL_CONF="$work/config.cnf" OPENSSL_MODULES="$work" "$work/probe"
