#!/usr/bin/env python3
"""Hydrate pinned, read-only reference worktrees from one shared cache."""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import stat
import subprocess
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "config" / "external_repos.json"
CACHE_ROOT = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "ehanc69" / "external-repos"
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
SHA_RE = re.compile(r"^[0-9a-f]{40}$")


class ExternalRepoError(RuntimeError):
    pass


def git(*args: str, cwd: Path | None = None, check: bool = True) -> str:
    result = subprocess.run(["git", *args], cwd=cwd, text=True, capture_output=True)
    if check and result.returncode:
        detail = result.stderr.strip() or result.stdout.strip()
        raise ExternalRepoError(f"git {' '.join(args)} failed: {detail}")
    return result.stdout.strip()


def load_repositories() -> list[dict[str, str]]:
    try:
        data: Any = json.loads(MANIFEST.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        raise ExternalRepoError(f"cannot read {MANIFEST}: {exc}") from exc
    repositories = data.get("repos") if isinstance(data, dict) else None
    if not isinstance(repositories, list):
        raise ExternalRepoError("manifest repos must be a list")
    seen: set[str] = set()
    valid: list[dict[str, str]] = []
    for entry in repositories:
        if not isinstance(entry, dict):
            raise ExternalRepoError("manifest entries must be objects")
        required = {"name", "url", "pin_sha", "mode"}
        if set(entry) != required:
            raise ExternalRepoError(f"manifest entry keys must be exactly {sorted(required)}")
        name, url, pin, mode = (entry[key] for key in ("name", "url", "pin_sha", "mode"))
        if not all(isinstance(value, str) for value in (name, url, pin, mode)):
            raise ExternalRepoError("manifest entry values must be strings")
        if not NAME_RE.fullmatch(name) or name in seen:
            raise ExternalRepoError(f"invalid or duplicate repository name: {name}")
        if not url.startswith("https://") or not SHA_RE.fullmatch(pin) or mode != "read-only":
            raise ExternalRepoError(f"invalid manifest entry for {name}")
        seen.add(name)
        valid.append({"name": name, "url": url, "pin_sha": pin, "mode": mode})
    return valid


def cache_path(name: str) -> Path:
    return CACHE_ROOT / name


def ensure_cache(entry: dict[str, str]) -> Path:
    path = cache_path(entry["name"])
    CACHE_ROOT.mkdir(parents=True, exist_ok=True)
    if not path.exists():
        git("clone", "--bare", "--filter=blob:none", "--no-tags", entry["url"], str(path))
    remote = git("config", "--get", "remote.origin.url", cwd=path)
    if remote != entry["url"]:
        raise ExternalRepoError(f"cache URL drift for {entry['name']}: {remote}")
    git("fetch", "--no-tags", "origin", entry["pin_sha"], cwd=path)
    try:
        resolved = git("rev-parse", f"{entry['pin_sha']}^{{commit}}", cwd=path)
    except ExternalRepoError as exc:
        raise ExternalRepoError(f"pin missing from cache for {entry['name']}: {entry['pin_sha']}") from exc
    if resolved != entry["pin_sha"]:
        raise ExternalRepoError(f"pin drift for {entry['name']}: resolved {resolved}")
    return path


def worktree_head(path: Path) -> str | None:
    if not path.exists():
        return None
    try:
        return git("rev-parse", "HEAD", cwd=path)
    except ExternalRepoError as exc:
        raise ExternalRepoError(f"external path is not a git worktree: {path}") from exc


def has_content_changes(path: Path) -> bool:
    status = git("status", "--porcelain", "--untracked-files=all", cwd=path, check=False)
    if any(line.startswith("??") for line in status.splitlines()):
        return True
    diff = git("diff", "--numstat", cwd=path, check=False)
    return any(line and line.split()[:2] != ["0", "0"] for line in diff.splitlines())


def make_read_only(path: Path) -> None:
    for current, dirs, files in os.walk(path):
        os.chmod(current, stat.S_IRUSR | stat.S_IXUSR | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)
        for name in files:
            file_path = Path(current) / name
            file_path.chmod(stat.S_IRUSR | stat.S_IRGRP | stat.S_IROTH)
        for name in dirs:
            (Path(current) / name).chmod(stat.S_IRUSR | stat.S_IXUSR | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)


def make_writable(path: Path) -> None:
    for current, dirs, files in os.walk(path):
        os.chmod(current, stat.S_IRWXU)
        for name in files:
            (Path(current) / name).chmod(stat.S_IRUSR | stat.S_IWUSR)
        for name in dirs:
            (Path(current) / name).chmod(stat.S_IRWXU)


def sync_entry(entry: dict[str, str]) -> None:
    cache = ensure_cache(entry)
    destination = ROOT / "external" / entry["name"]
    head = worktree_head(destination)
    if head == entry["pin_sha"]:
        remote = git("remote", "get-url", "origin", cwd=destination, check=False)
        if remote not in {entry["url"], str(cache)}:
            raise ExternalRepoError(f"destination origin drift for {entry['name']}")
        if has_content_changes(destination):
            raise ExternalRepoError(f"refusing to use dirty external worktree: {destination}")
        make_read_only(destination)
        return
    if destination.exists():
        remote = git("remote", "get-url", "origin", cwd=destination, check=False)
        if remote not in {entry["url"], str(cache)}:
            raise ExternalRepoError(f"destination origin drift for {entry['name']}")
        if has_content_changes(destination):
            raise ExternalRepoError(f"refusing to replace dirty external worktree: {destination}")
        make_writable(destination)
        git("worktree", "remove", "--force", str(destination), cwd=cache)
    destination.parent.mkdir(parents=True, exist_ok=True)
    git("worktree", "add", "--detach", str(destination), entry["pin_sha"], cwd=cache)
    make_read_only(destination)


def check_entry(entry: dict[str, str]) -> None:
    cache = cache_path(entry["name"])
    if cache.exists():
        ensure_cache(entry)
    else:
        local = Path.home() / "clones" / entry["name"]
        if local.exists() and git("remote", "get-url", "origin", cwd=local, check=False) == entry["url"]:
            resolved = git("rev-parse", f"{entry['pin_sha']}^{{commit}}", cwd=local, check=False)
            if resolved != entry["pin_sha"]:
                raise ExternalRepoError(f"pin missing from local source for {entry['name']}: {entry['pin_sha']}")
        else:
            ensure_cache(entry)
    destination = ROOT / "external" / entry["name"]
    head = worktree_head(destination)
    if head is None:
        raise ExternalRepoError(f"missing mounted external repository: {entry['name']}")
    if head != entry["pin_sha"]:
        raise ExternalRepoError(f"mounted pin drift for {entry['name']}: {head}")
    remote = git("remote", "get-url", "origin", cwd=destination, check=False)
    if remote not in {entry["url"], str(cache)}:
        raise ExternalRepoError(f"mounted origin drift for {entry['name']}")
    if has_content_changes(destination):
        raise ExternalRepoError(f"mounted external repository is dirty: {destination}")
    if any((Path(current) / name).stat().st_mode & stat.S_IWUSR for current, _, files in os.walk(destination) for name in files):
        raise ExternalRepoError(f"mounted external repository is writable: {destination}")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true", help="validate pins without mounting worktrees")
    args = parser.parse_args()
    try:
        entries = load_repositories()
        for entry in entries:
            check_entry(entry) if args.check else sync_entry(entry)
    except ExternalRepoError as exc:
        print(f"external-repos: FAIL: {exc}", file=sys.stderr)
        return 1
    print(f"external-repos: PASS ({len(entries)} pinned repositories)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
