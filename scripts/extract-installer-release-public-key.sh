#!/usr/bin/env bash
# Print the release signing public key that install.sh embeds in its
# write_checksum_public_key() heredoc, and nothing else.
#
# install.sh also mentions "-----BEGIN PUBLIC KEY-----" in code (a grep that
# checks a written key file) and embeds a second key (the acceptance key), so
# a match on the first line containing the marker is wrong. This reads only
# the body of write_checksum_public_key(), takes the single PEM block whose
# BEGIN/END lines stand alone on their lines, requires base64-only lines in
# between, and has OpenSSL parse it as a P-256 public key. Any other shape
# fails closed with a message on stderr and nothing on stdout.
#
# usage: scripts/extract-installer-release-public-key.sh [install.sh]
#   OPENSSL_BIN  OpenSSL used to parse the key (default: openssl)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALL_SH="${1:-$REPO_ROOT/phase3-binary/dist/install.sh}"
OPENSSL_BIN="${OPENSSL_BIN:-openssl}"

die() { printf '[installer-release-public-key] ERROR: %s\n' "$*" >&2; exit 1; }

[ "$#" -le 1 ] || die "usage: $0 [install.sh]"
[ -f "$INSTALL_SH" ] || die "install.sh not found: $INSTALL_SH"

pem="$(awk '
  BEGIN { state = "outside"; blocks = 0; bad = 0 }
  state == "outside" && $0 == "write_checksum_public_key() {" { state = "function"; functions++; next }
  state == "function" && $0 == "}" { state = "after"; next }
  state == "function" && $0 == "-----BEGIN PUBLIC KEY-----" { state = "key"; blocks++; print; next }
  state == "key" && $0 == "-----END PUBLIC KEY-----" { state = "function"; ended++; print; next }
  state == "key" {
    if ($0 ~ /REPLACE_WITH_MACPROVIDER/) placeholder = 1
    else if ($0 !~ /^[A-Za-z0-9+\/=]+$/) bad = 1
    print
    next
  }
  state == "after" && $0 == "write_checksum_public_key() {" { functions++ }
  END {
    if (functions != 1) { print "write_checksum_public_key() is defined " functions + 0 " times" > "/dev/stderr"; exit 2 }
    if (state != "after") { print "write_checksum_public_key() has no closing brace at column 1" > "/dev/stderr"; exit 2 }
    if (blocks != 1 || ended != 1) { print "write_checksum_public_key() must hold exactly one complete PEM block" > "/dev/stderr"; exit 2 }
    if (placeholder) { exit 3 }
    if (bad) { print "PEM block holds a non-base64 line" > "/dev/stderr"; exit 2 }
  }
' "$INSTALL_SH")" || {
  [ "$?" -ne 3 ] || die "release signing public key is not configured in $INSTALL_SH"
  die "release signing public key is not a single PEM block in write_checksum_public_key() of $INSTALL_SH"
}

key_text="$(printf '%s\n' "$pem" | "$OPENSSL_BIN" pkey -pubin -noout -text 2>/dev/null)" ||
  die "release signing public key in $INSTALL_SH does not parse as a public key"
case "$key_text" in
  *prime256v1*|*P-256*) ;;
  *) die "release signing public key in $INSTALL_SH is not a P-256 key" ;;
esac

printf '%s\n' "$pem"
