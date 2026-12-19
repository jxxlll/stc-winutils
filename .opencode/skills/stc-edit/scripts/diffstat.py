#!/usr/bin/env python3
"""Compact diff for review: git working tree or a snapshot backup directory.

Usage:
  diffstat.py [--max-lines N] [paths...]        # git diff of changed files
  diffstat.py --backup backups/pre-x-<ts> [paths...]

Prints one stat line per file plus capped hunks, so a review costs ~30 lines
instead of a full diff.
"""

from __future__ import annotations

import argparse
import difflib
import subprocess
import sys
from pathlib import Path


def find_root() -> Path:
    here = Path(__file__).resolve()
    for candidate in (here.parent, *here.parents):
        if (candidate / "appstore.py").is_file():
            return candidate
    return Path.cwd()


ROOT = find_root()


def git(*args: str) -> str:
    proc = subprocess.run(
        ["git", "-C", str(ROOT), *args],
        capture_output=True,
        text=True,
        errors="replace",
    )
    return proc.stdout


def git_changed() -> list[str]:
    paths = []
    for line in git("status", "--porcelain").splitlines():
        if not line.strip():
            continue
        name = line[3:]
        if " -> " in name:
            name = name.split(" -> ", 1)[1]
        paths.append(name.strip('"'))
    return paths


def snapshot_diff(backup: Path, paths: list[str], budget: int) -> list[str]:
    out: list[str] = []
    used = 0
    for rel in paths:
        old_path, new_path = backup / rel, ROOT / rel
        if not new_path.exists():
            out.append(f"D {rel}")
            continue
        if not old_path.exists():
            out.append(f"A {rel}")
            continue
        old = old_path.read_text(encoding="utf-8-sig", errors="replace").splitlines()
        new = new_path.read_text(encoding="utf-8-sig", errors="replace").splitlines()
        diff = list(
            difflib.unified_diff(old, new, fromfile=f"a/{rel}", tofile=f"b/{rel}", n=2, lineterm="")
        )
        added = sum(1 for line in diff if line.startswith("+") and not line.startswith("+++"))
        removed = sum(1 for line in diff if line.startswith("-") and not line.startswith("---"))
        if not added and not removed:
            continue
        out.append(f"M {rel} +{added}/-{removed}")
        for line in diff:
            if line.startswith(("---", "+++")):
                continue
            if used >= budget:
                out.append(f"... truncated at {budget} lines; see {backup}")
                return out
            out.append(line)
            used += 1
    return out


def git_diff(paths: list[str], budget: int) -> list[str]:
    stat = git("diff", "--stat", "--", *paths).strip()
    out = [stat] if stat else []
    diff = git("diff", "-U2", "--", *paths).splitlines()
    kept = 0
    for line in diff:
        if line.startswith("diff --git"):
            out.append(line.replace("diff --git a/", "M ").split(" b/")[0])
            continue
        if line.startswith(("index ", "---", "+++")):
            continue
        if kept >= budget:
            out.append(f"... truncated at {budget} lines")
            break
        out.append(line)
        kept += 1
    untracked = [line[3:] for line in git("status", "--porcelain").splitlines() if line.startswith("??")]
    if untracked:
        out.append("untracked: " + ", ".join(untracked[:10]))
    return out


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="compact diff")
    parser.add_argument("--backup", help="snapshot directory to compare against")
    parser.add_argument("--max-lines", type=int, default=40, help="hunk budget (default 40)")
    parser.add_argument("paths", nargs="*", help="repo-relative paths")
    args = parser.parse_args(argv)

    paths = args.paths
    if args.backup:
        backup = Path(args.backup)
        if not backup.is_absolute():
            backup = ROOT / backup
        if not backup.is_dir():
            print(f"diffstat: no such backup {backup}", file=sys.stderr)
            return 2
        manifest = backup / "manifest.txt"
        if not paths and manifest.is_file():
            paths = [line.split("  ", 1)[1] for line in manifest.read_text().splitlines() if "  " in line]
        if not paths:
            print("diffstat: no paths", file=sys.stderr)
            return 2
        lines = snapshot_diff(backup, paths, args.max_lines)
    else:
        if not (ROOT / ".git").is_dir():
            print("diffstat: no git repo; use --backup <dir>", file=sys.stderr)
            return 2
        if not paths:
            paths = git_changed()
        if not paths:
            print("diffstat: no changes")
            return 0
        lines = git_diff(paths, args.max_lines)

    print("\n".join(lines) if lines else "diffstat: no changes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
