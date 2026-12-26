#!/usr/bin/env bash
# Run with bash tests/download.bash. No network or release binary is needed.
set -euo pipefail
cd "$(dirname "$0")/.."
source lib/utils.bash

root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
mkdir "$root/dual" "$root/legacy" "$root/origin-only"
printf 'current\n' > "$root/dual/origin"
ln "$root/dual/origin" "$root/dual/co"
printf 'previous\n' > "$root/legacy/co"
printf 'future\n' > "$root/origin-only/origin"
tar -czf "$root/dual.tgz" -C "$root/dual" origin co
tar -czf "$root/legacy.tgz" -C "$root/legacy" co
tar -czf "$root/origin-only.tgz" -C "$root/origin-only" origin

# Stub the platform and CDN. Exercise the real checksum and archive handling.
co_platform() { echo darwin-arm64; }
co_fetch_manifest() {
  local sha
  sha="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$root/$1.tgz")"
  printf '{"platforms":{"darwin-arm64":{"url":"https://downloads.cursor.com/%s.tgz","sha256":"%s"}}}' "$1" "$sha"
}
co_curl() { cp "$root/${1##*/}" "$3"; }

check_release() {
  co_fetch_co_binary "$1" "$root/cache"
  co_install_binaries "$root/cache" "$root/bin"
  for file in cache/origin cache/co bin/origin bin/co; do
    cmp "$root/$2" "$root/$file"
    test -x "$root/$file"
  done
}

check_release dual dual/origin
# A channel can roll back to a co-only release in the same download directory.
check_release legacy legacy/co
check_release origin-only origin-only/origin
check_release dual dual/origin
