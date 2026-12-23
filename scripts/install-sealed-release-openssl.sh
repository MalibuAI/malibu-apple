#!/bin/bash
set -euo pipefail

readonly expected_arch="x86_64"
readonly expected_macos_major="15"
readonly expected_openssl_version="3.6.3"
readonly expected_bottle_rebuild="1"
readonly expected_bottle_tag="sequoia"
readonly expected_bottle_sha256="5477285c4ebec45713873ae4002affece39e427c5f1b655c6a3df49c6b90f924"
# Homebrew no longer publishes x86_64 macOS bottles for openssl@3 (as of the
# macos-15-intel image 20261215.0925 its formula is 3.5.10 with arm64/Linux
# bottles only), so the runner's formula API can no longer name this bottle. Fetch the same reviewed 3.6.3 sequoia bottle
# by its content digest from Homebrew's own GHCR namespace and pour that file.
readonly reviewed_bottle_url="https://ghcr.io/v2/homebrew/core/openssl/3/blobs/sha256:$expected_bottle_sha256"
# Digest of the formula text embedded in that bottle (.brew/openssl@3.rb),
# which brew loads when it pours a local bottle file. The bottle digest already
# pins it; this is a second, explicit check.
readonly expected_embedded_formula_sha256="204067e3af016bba4246c64454f8a1a8d56916dd2f6d021b7bf5dcd13166374b"

if [ "$#" -ne 1 ]; then
  echo "usage: $0 /private/var/macprovider-openssl-<name>" >&2
  exit 2
fi

sealed_root="$1"
if [[ ! "$sealed_root" =~ ^/private/var/macprovider-openssl-[A-Za-z0-9._-]+$ ]]; then
  echo "sealed OpenSSL root must be a direct /private/var/macprovider-openssl-* path" >&2
  exit 2
fi

actual_arch="$(uname -m)"
actual_macos_major="$(sw_vers -productVersion | cut -d. -f1)"
if [ "$actual_arch" != "$expected_arch" ] ||
  [ "$actual_macos_major" != "$expected_macos_major" ]; then
  echo "sealed OpenSSL requires the reviewed macos-15 x86_64 runner" >&2
  exit 2
fi

work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/reviewed-openssl.XXXXXX")"
trap 'rm -rf "$work"' EXIT
bottle_name="openssl@3--$expected_openssl_version.$expected_bottle_tag.bottle.$expected_bottle_rebuild.tar.gz"
bottle_path="$work/$bottle_name"
/usr/bin/curl -q --fail --silent --show-error --location --proto '=https' \
  --proto-redir '=https' --tlsv1.2 --retry 3 --retry-connrefused --max-time 600 \
  -H 'Authorization: Bearer QQ==' -o "$bottle_path" "$reviewed_bottle_url"
test -f "$bottle_path"
test ! -L "$bottle_path"
actual_bottle_sha256="$(/usr/bin/shasum -a 256 "$bottle_path" | /usr/bin/awk '{print $1}')"
if [ "$actual_bottle_sha256" != "$expected_bottle_sha256" ]; then
  echo "reviewed OpenSSL bottle digest drifted" >&2
  exit 2
fi

embedded_formula_member="openssl@3/$expected_openssl_version/.brew/openssl@3.rb"
embedded_formula_root="$work/embedded-formula"
mkdir "$embedded_formula_root"
/usr/bin/tar -xzf "$bottle_path" -C "$embedded_formula_root" "$embedded_formula_member"
embedded_formula="$embedded_formula_root/$embedded_formula_member"
test -f "$embedded_formula"
test ! -L "$embedded_formula"
actual_embedded_formula_sha256="$(/usr/bin/shasum -a 256 "$embedded_formula" | /usr/bin/awk '{print $1}')"
if [ "$actual_embedded_formula_sha256" != "$expected_embedded_formula_sha256" ]; then
  echo "reviewed OpenSSL embedded formula digest drifted" >&2
  exit 2
fi

# Remove any preinstalled keg so the reviewed bottle file is what gets poured.
# --ignore-dependencies keeps brew from upgrading or downloading dependencies.
# The bottle's only runtime dependency, ca-certificates, is not used by the
# sealed closure; if its post-install link fails, brew exits non-zero.
if HOMEBREW_NO_AUTO_UPDATE=1 brew list --versions openssl@3 >/dev/null 2>&1; then
  HOMEBREW_NO_AUTO_UPDATE=1 brew uninstall --force --ignore-dependencies openssl@3 >&2
fi
if [ -e "/usr/local/Cellar/openssl@3/$expected_openssl_version" ]; then
  echo "reviewed OpenSSL keg survived removal" >&2
  exit 2
fi
HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1 \
  HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1 \
  brew install --ignore-dependencies --force-bottle "$bottle_path" >&2

source_root="$(cd "$(brew --prefix openssl@3)" && pwd -P)"
expected_source_root="/usr/local/Cellar/openssl@3/$expected_openssl_version"
if [ "$source_root" != "$expected_source_root" ]; then
  echo "reviewed OpenSSL cellar path drifted: $source_root" >&2
  exit 2
fi
config_root="$source_root/.bottle/etc/openssl@3"
receipt="$source_root/INSTALL_RECEIPT.json"
python3 - "$receipt" "$expected_openssl_version" <<'PY'
import json
import pathlib
import sys

receipt_path, expected_version = sys.argv[1:]
receipt = json.loads(pathlib.Path(receipt_path).read_text(encoding="utf-8"))
if receipt.get("poured_from_bottle") is not True:
    raise SystemExit("reviewed OpenSSL was not poured from its pinned bottle")
if receipt.get("built_as_bottle") is not True:
    raise SystemExit("reviewed OpenSSL receipt does not identify a bottle build")
actual_version = receipt.get("source", {}).get("versions", {}).get("stable")
if actual_version != expected_version:
    raise SystemExit(
        f"reviewed OpenSSL receipt version drifted: {actual_version!r}"
    )
PY

for reviewed_file in \
  "$source_root/bin/openssl" \
  "$source_root/lib/libssl.3.dylib" \
  "$source_root/lib/libcrypto.3.dylib" \
  "$source_root/lib/ossl-modules/legacy.dylib" \
  "$config_root/openssl.cnf"; do
  test -f "$reviewed_file"
  test ! -L "$reviewed_file"
done
"$source_root/bin/openssl" version |
  grep -F "OpenSSL $expected_openssl_version " >/dev/null

script_root="$(cd "$(dirname "$0")" && pwd -P)"
wrapper="$sealed_root/openssl"

sudo test ! -e "$sealed_root"
sudo install -d -o root -g wheel -m 0755 \
  "$sealed_root/bin" "$sealed_root/lib/ossl-modules" "$sealed_root/etc"
sudo install -o root -g wheel -m 0555 \
  "$source_root/bin/openssl" "$sealed_root/bin/openssl"
sudo install -o root -g wheel -m 0444 \
  "$source_root/lib/libssl.3.dylib" "$sealed_root/lib/libssl.3.dylib"
sudo install -o root -g wheel -m 0444 \
  "$source_root/lib/libcrypto.3.dylib" "$sealed_root/lib/libcrypto.3.dylib"
sudo install -o root -g wheel -m 0444 \
  "$source_root/lib/ossl-modules/legacy.dylib" \
  "$sealed_root/lib/ossl-modules/legacy.dylib"
sudo install -o root -g wheel -m 0444 \
  "$config_root/openssl.cnf" "$sealed_root/etc/openssl.cnf"
sudo install -o root -g wheel -m 0555 \
  "$script_root/sealed-release-openssl-wrapper.sh" "$wrapper"

python3 - "$sealed_root" <<'PY'
import pathlib
import stat
import sys

root = pathlib.Path(sys.argv[1])
paths = [root, *root.rglob("*")]
ancestors = [parent for parent in root.parents if parent != pathlib.Path(".")]
for path in [*paths, *ancestors]:
    metadata = path.lstat()
    if stat.S_ISLNK(metadata.st_mode):
        raise SystemExit(f"sealed OpenSSL path must not be a symlink: {path}")
    if metadata.st_uid != 0 or stat.S_IMODE(metadata.st_mode) & 0o022:
        raise SystemExit(f"sealed OpenSSL path is not root-trusted: {path}")
PY

"$wrapper" version | grep -E '^OpenSSL 3\.' >/dev/null
printf '%s\n' "$wrapper"
