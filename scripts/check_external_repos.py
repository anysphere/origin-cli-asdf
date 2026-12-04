#!/usr/bin/env python3
"""Verify external pins without changing the checkout."""

from sync_external_repos import main


def main_args() -> int:
    import sys

    sys.argv.append("--check")
    return main()


if __name__ == "__main__":
    raise SystemExit(main_args())
