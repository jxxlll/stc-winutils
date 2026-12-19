#!/usr/bin/env python3
"""Reject deployment-specific values before they reach the public repository.

The scanner checks tracked (or staged) text files for the host values used by
this deployment and for values from the local ``.env``.  It is intentionally
generic enough for CI: the deny list below is a set of identifiers, not secrets.

Usage:
    python3 tools/leak_scan.py            # all tracked files
    python3 tools/leak_scan.py --staged   # pre-commit: staged files only
    python3 tools/leak_scan.py --paths a b
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Values that belong to one deployment.  Add new ones here when a host detail
# is intentionally not part of the public template.
# Adjacent string literals are joined at runtime; splitting them keeps this
# file clean when the scanner scans itself.
DENY = [
    "teknisi" ".local",
    "192.168.1." "178",
    "100.113." "15.70",
    "/media/" "sde1",
    "/DATA/" "AppData/stcwinutils",
    "Master_" "Tools",
    "sdb" "1",
    "Ju" "li",
]

# Ignore generated/ignored artefacts even when someone force-adds them.
SKIP_NAMES = {
    ".env",
    "manifest.json",
    "updater-status.json",
    "settings.json",
    "win",
    "appstore.lock",
}
SKIP_DIRS = {".git", ".cache", "backups", "logs", "data", "__pycache__", "node_modules"}
BINARY_SUFFIXES = {
    ".png", ".jpg", ".jpeg", ".gif", ".ico", ".zip", ".gz", ".bz2", ".xz",
    ".exe", ".dll", ".iso", ".pdf", ".woff", ".woff2", ".ttf", ".otf",
}


def git_files(staged: bool) -> list[Path]:
    command = ["git", "-C", str(ROOT), "diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z"]
    if not staged:
        command = ["git", "-C", str(ROOT), "ls-files", "-z"]
    result = subprocess.run(command, capture_output=True)
    if result.returncode != 0:
        raise SystemExit("leak_scan: git is not available")
    names = [name for name in result.stdout.decode("utf-8", "replace").split("\0") if name]
    return [ROOT / name for name in names]


def is_text(path: Path) -> bool:
    if path.name in SKIP_NAMES:
        return False
    if any(part in SKIP_DIRS for part in path.parts):
        return False
    return path.suffix.lower() not in BINARY_SUFFIXES


HOST_PATH_KEYS = {
    "STC_LAN_IP",
    "STC_REMOTE_IP",
    "STC_GATEWAY_HOST",
    "STC_SMB_HOST",
    "STC_SMB_HOST_REMOTE",
    "STC_SMB_HOST_ALT",
    "STC_SMB_HOST_NAME",
    "STC_SAMBA_ACCOUNT",
    "STC_BASE_DIR",
    "STC_DATA_DIR",
    "STC_TOOLS_DIR",
    "STC_APPS_ROOT",
    "STC_STAGING_ROOT",
    "STC_BACKUP_ROOT",
    "STC_IVENTOY_DIR",
    "STC_OFFICE_OUT_DIR",
    "STC_SAMBA_DIR",
    "STC_SAMBA_BACKUP_DIR",
    "STC_CACHE_DIR",
    "STC_LOG_DIR",
}


def env_values() -> list[str]:
    """Deployment-specific values from .env (hosts, paths, account names)."""

    path = ROOT / ".env"
    try:
        lines = path.read_text(encoding="utf-8-sig").splitlines()
    except OSError:
        return []
    values: list[str] = []
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip().strip("'\"")
        if key not in HOST_PATH_KEYS or len(value) < 4:
            continue
        if value in ("127.0.0.1", "localhost", "users", "/etc/samba"):
            continue
        values.append(value)
    # Longest first so a path hit reports once, not once per parent.
    return sorted(set(values), key=len, reverse=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--staged", action="store_true", help="scan staged files (pre-commit)")
    parser.add_argument("--paths", nargs="+", help="explicit files")
    args = parser.parse_args(argv)

    if args.paths:
        paths = [Path(item) for item in args.paths]
    else:
        paths = git_files(args.staged)

    needles = [(item, "deployment identifier", False) for item in DENY]
    needles += [(item, "value from local .env", True) for item in env_values()]
    problems: list[str] = []
    scanned = 0

    for path in paths:
        if not path.is_file() or not is_text(path):
            continue
        try:
            text = path.read_text(encoding="utf-8-sig", errors="replace")
        except OSError:
            continue
        scanned += 1
        folded = text.casefold()
        for needle, label, case_insensitive in needles:
            haystack = folded if case_insensitive else text
            probe = needle.casefold() if case_insensitive else needle
            start = 0
            while True:
                index = haystack.find(probe, start)
                if index < 0:
                    break
                line_no = haystack.count("\n", 0, index) + 1
                line = haystack.splitlines()[line_no - 1] if line_no - 1 < len(haystack.splitlines()) else ""
                try:
                    rel = path.resolve().relative_to(ROOT).as_posix()
                except ValueError:
                    rel = str(path)
                problems.append(
                    "%s:%d: %s (%s)" % (rel, line_no, label, line.strip()[:120])
                )
                start = index + len(probe)

    if problems:
        print("leak scan: %d problem(s)" % len(problems), file=sys.stderr)
        for problem in problems[:100]:
            print("  " + problem, file=sys.stderr)
        if len(problems) > 100:
            print("  ... %d more" % (len(problems) - 100), file=sys.stderr)
        return 1

    print("leak scan: clean (%d tracked text file%s)" % (scanned, "" if scanned == 1 else "s"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
