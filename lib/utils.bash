# Shared helpers for the `co` (Origin CLI) asdf plugin.
#
# This intentionally mirrors packages/origin-cli/install.sh: same CDN, same
# platform keys, same "verify SHA256 before trusting the bytes" flow — so
# `mise use co@<version>` lands the exact binary install.sh would. The plugin
# only adds the asdf/mise lifecycle glue (list-all / latest-stable / download /
# install) on top of that shared install logic.

# CDN root. Overridable for tests (mirrors install.sh's CO_INSTALL_MANIFEST_URL
# escape hatch, but here we only need to redirect the base).
CO_CDN_BASE="${CO_INSTALL_CDN_BASE:-https://downloads.cursor.com}"

co_fail() {
  echo "co asdf plugin: $1" >&2
  exit 1
}

# Detect the platform key the release pipeline publishes. Kept byte-for-byte in
# step with install.sh's detection (Rosetta-aware macOS, glibc-only Linux).
co_platform() {
  local os
  os="$(uname -s)"
  case "$os" in
  Darwin)
    # sysctl, not `uname -m`: under Rosetta `uname -m` reports x86_64 on arm64.
    if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = "1" ]; then
      echo "darwin-arm64"
    else
      echo "darwin-x64"
    fi
    ;;
  Linux)
    if ldd --version 2>&1 | grep -qi musl; then
      co_fail "musl libc is not supported yet (glibc only)."
    fi
    case "$(uname -m)" in
    x86_64 | amd64) echo "linux-x64" ;;
    aarch64 | arm64) echo "linux-arm64" ;;
    *) co_fail "unsupported architecture: $(uname -m)" ;;
    esac
    ;;
  *) co_fail "unsupported OS: $os (mac and linux only)" ;;
  esac
}

# Resolve a "ref" to a manifest URL. A channel name (latest/stable) points at
# the mutable channel pointer; anything else is treated as an immutable version
# under co/<version>/manifest.json.
co_manifest_url() {
  local ref="$1"
  case "$ref" in
  latest | stable) echo "${CO_CDN_BASE}/co/channels/${ref}/manifest.json" ;;
  *) echo "${CO_CDN_BASE}/co/${ref}/manifest.json" ;;
  esac
}

co_curl() {
  command -v curl >/dev/null 2>&1 || co_fail "curl is required."
  curl -fsSL "$@"
}

# Fetch the manifest body for a ref onto stdout, or fail loudly.
co_fetch_manifest() {
  local url
  url="$(co_manifest_url "$1")"
  co_curl "$url" || co_fail "could not fetch manifest from $url"
}

# Extract a field from a manifest JSON blob on stdin. $1 is a python expression
# over the parsed dict `d`. python3 (not jq) to match install.sh's dependency
# set — co already assumes python3 is present.
co_json_field() {
  command -v python3 >/dev/null 2>&1 || co_fail "python3 is required to parse the manifest."
  python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"
}

# Verify $2 (a file) against expected sha256 $1, using whichever tool exists.
# Same two-tool fallback as install.sh.
co_verify_sha() {
  local expected="$1" file="$2"
  if command -v sha256sum >/dev/null 2>&1; then
    echo "$expected  $file" | sha256sum -c - >/dev/null 2>&1 || co_fail "SHA256 mismatch (expected $expected)"
  elif command -v shasum >/dev/null 2>&1; then
    echo "$expected  $file" | shasum -a 256 -c - >/dev/null 2>&1 || co_fail "SHA256 mismatch (expected $expected)"
  else
    co_fail "no sha256sum/shasum available to verify the download."
  fi
}

# Print the concrete version a channel currently points at (empty if the channel
# is unpublished / unreachable — used by list-all/latest-stable which tolerate a
# missing channel).
co_channel_version() {
  local manifest
  manifest="$(co_curl "$(co_manifest_url "$1")" 2>/dev/null)" || return 1
  printf '%s' "$manifest" | co_json_field "d['version'].strip() if isinstance(d['version'], str) else ''" 2>/dev/null
}

# Core install step shared by bin/download and bin/install: fetch the manifest
# for $1 (version or channel), pick this platform's build, download + verify +
# extract into directory $2. Leaves executables $2/origin and $2/co
# (hard-linked when possible; older releases get origin linked from co).
co_fetch_co_binary() {
  local ref="$1" dest_dir="$2"
  local platform manifest url sha tmp tarball
  platform="$(co_platform)"
  manifest="$(co_fetch_manifest "$ref")"
  url="$(printf '%s' "$manifest" | co_json_field "d['platforms']['$platform']['url']")" ||
    co_fail "manifest has no $platform build"
  sha="$(printf '%s' "$manifest" | co_json_field "d['platforms']['$platform']['sha256']")" ||
    co_fail "manifest has no $platform sha256"
  [ -n "$url" ] && [ -n "$sha" ] || co_fail "manifest is missing fields for $platform"

  # Harden the CO_INSTALL_CDN_BASE override against a hostile manifest, same as
  # install.sh: the download host must be the real CDN.
  case "$url" in
  https://downloads.cursor.com/*) ;;
  *) co_fail "manifest download host is not downloads.cursor.com: $url" ;;
  esac

  tmp="$(mktemp -d)" || co_fail "could not create a temp dir."
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  tarball="$tmp/co.tar.gz"
  echo "Downloading co ($platform) from $url ..." >&2
  co_curl "$url" -o "$tarball" || co_fail "download failed: $url"
  co_verify_sha "$sha" "$tarball"

  mkdir -p "$dest_dir"
  # --no-same-owner: extract as the invoking user, never honor archived uid/gid.
  tar --no-same-owner -xzf "$tarball" -C "$dest_dir"
  # Dual-name releases ship `origin` (primary) + `co` (hard link). Older
  # releases only have `co`. Ensure both names exist so mise shims work for
  # either command after the rename.
  if [ -f "$dest_dir/origin" ] && [ ! -f "$dest_dir/co" ]; then
    ln "$dest_dir/origin" "$dest_dir/co" || cp -f "$dest_dir/origin" "$dest_dir/co"
  elif [ -f "$dest_dir/co" ] && [ ! -f "$dest_dir/origin" ]; then
    ln "$dest_dir/co" "$dest_dir/origin" || cp -f "$dest_dir/co" "$dest_dir/origin"
  fi
  [ -f "$dest_dir/origin" ] || [ -f "$dest_dir/co" ] ||
    co_fail "archive contained neither 'origin' nor 'co'"
  [ -f "$dest_dir/origin" ] && [ -f "$dest_dir/co" ] ||
    co_fail "failed to materialize both origin and co names"
  chmod +x "$dest_dir/origin" "$dest_dir/co"
}

# Copy (or hard-link when possible) both CLI names into an install bin dir.
# Prefer hard link so we don't double the ~60–100MB binary on disk.
co_install_binaries() {
  local src_dir="$1" bin_dir="$2"
  mkdir -p "$bin_dir"
  # install(1) always copies; use ln first when src and dest are same FS.
  if [ -f "$src_dir/origin" ]; then
    rm -f "$bin_dir/origin" "$bin_dir/co"
    if ln "$src_dir/origin" "$bin_dir/origin" 2>/dev/null; then
      ln "$bin_dir/origin" "$bin_dir/co" || cp -f "$bin_dir/origin" "$bin_dir/co"
    else
      install -m 0755 "$src_dir/origin" "$bin_dir/origin"
      ln "$bin_dir/origin" "$bin_dir/co" 2>/dev/null || cp -f "$bin_dir/origin" "$bin_dir/co"
    fi
  else
    rm -f "$bin_dir/origin" "$bin_dir/co"
    if ln "$src_dir/co" "$bin_dir/co" 2>/dev/null; then
      ln "$bin_dir/co" "$bin_dir/origin" || cp -f "$bin_dir/co" "$bin_dir/origin"
    else
      install -m 0755 "$src_dir/co" "$bin_dir/co"
      ln "$bin_dir/co" "$bin_dir/origin" 2>/dev/null || cp -f "$bin_dir/co" "$bin_dir/origin"
    fi
  fi
  chmod +x "$bin_dir/origin" "$bin_dir/co"
}
