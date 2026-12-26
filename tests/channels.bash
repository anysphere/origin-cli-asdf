#!/usr/bin/env bash
# Exercise both discovery hooks with local channel manifests.
set -euo pipefail

plugin="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
export CO_INSTALL_CDN_BASE="file://$root"
channels="$root/co/channels"
mkdir -p "$channels/stable" "$channels/latest"

printf '%s\n' '{"version":"2.0.0"}' >"$channels/latest/manifest.json"
check_hook() {
  local actual
  actual="$("$plugin/bin/$1")"
  if [ "$actual" != "$2" ]; then
    echo "$1: expected '$2', got '$actual'" >&2
    exit 1
  fi
}

for value in null false '""' '"  "'; do
  printf '{"version":%s}\n' "$value" >"$channels/stable/manifest.json"
  check_hook latest-stable "2.0.0"
  check_hook list-all "2.0.0"
done

printf '%s\n' '{"version":"1.0.0"}' >"$channels/stable/manifest.json"
check_hook latest-stable "1.0.0"
check_hook list-all "1.0.0 2.0.0"

printf '%s\n' '{"version":null}' >"$channels/stable/manifest.json"
printf '%s\n' '{"version":null}' >"$channels/latest/manifest.json"
if "$plugin/bin/latest-stable" 2>/dev/null; then
  echo "Expected resolution to fail without a usable version" >&2
  exit 1
fi
check_hook list-all ""
