#!/usr/bin/env python3
"""Compact, read-only state snapshot for the STC WinUtils repository.

Usage:
  probe.py            human summary (<= 12 lines)
  probe.py --json     machine-readable snapshot
  probe.py --fast     skip docker/HTTP checks
  probe.py index      write .cache/ai/index.txt (symbol index for grepping)
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

LIB = Path(__file__).resolve().parents[3] / "lib"
if not LIB.is_dir():
    raise SystemExit(f"probe.py: shared library not found at {LIB}")
sys.path.insert(0, str(LIB))

import stc_repo as repo  # noqa: E402


def _line(label: str, text: str) -> str:
    return f"{label:<9} {text}"


def human(snapshot: dict) -> str:
    git = snapshot["git"]
    catalog = snapshot["catalog"]
    trees = snapshot["trees"]
    manifest = snapshot["manifest"]
    services = snapshot["services"]
    updater = snapshot["updater"]
    code = snapshot["code"]

    head = f"STC WinUtils  {snapshot['root']}"
    head += f"  git={git['branch']} dirty={git['dirty']}" if git["repo"] else "  git=none"

    schema = "ok" if catalog["ok"] else "FAIL"
    catalog_line = (
        f"{catalog['apps']} apps / {catalog['categories']} categories  "
        f"schema={schema} dup={len(catalog['duplicate_keys'])}"
    )
    if not catalog["ok"]:
        catalog_line += (
            f" missing-url={len(catalog['missing_url'])}"
            f" missing-required={len(catalog['missing_required'])}"
        )

    identical_ok = sum(1 for item in trees["identical"] if item["ok"])
    endpoint_ok = sum(1 for item in trees["endpoint"] if item["ok"])
    trees_line = (
        f"sync={'ok' if trees['ok'] else 'DRIFT'}  "
        f"(identical {identical_ok}/{len(trees['identical'])}, "
        f"endpoint {endpoint_ok}/{len(trees['endpoint'])})"
    )

    live = "n/a" if manifest["live"] is None else f"{manifest['live']}/{manifest['entries']}"
    manifest_line = f"{manifest['entries']} entries  live={live}"
    if not manifest["ok"]:
        manifest_line += f"  bad={len(manifest['missing']) + len(manifest['size_mismatch']) + len(manifest['invalid'])}"

    containers = services["containers"]
    short = {
        "stcwinutils-nginx": "nginx",
        "stcwinutils-nginx-remote": "remote",
        "iventoy": "iventoy",
    }
    states = []
    for name, label in short.items():
        status = containers.get(name, "absent")
        states.append(f"{label}={'up' if status.startswith('Up') else 'down'}")
    http = "/".join(str(services["http"].get(port, "?")) for port in (8088, 8089))
    services_line = " ".join(states) + f"  http={http}"

    if updater["ok"] is None:
        updater_line = "no status file"
    else:
        updater_line = (
            f"{'ok' if updater['ok'] else 'FAIL'} "
            f"updated={updater['summary'].get('updated', '?')} "
            f"failed={updater['summary'].get('failed', '?')}"
        )
        if updater["age_days"] is not None:
            updater_line += f"  {updater['age_days']}d ago"

    code_line = (
        f"appstore={code['appstore']}L ps1={code['ps1']}L "
        f"modules={code['modules']}L catalog={code['catalog']}L"
    )

    lines = [
        head,
        _line("catalog", catalog_line),
        _line("trees", trees_line),
        _line("manifest", manifest_line),
        _line("services", services_line),
        _line("updater", updater_line),
        _line("code", code_line),
    ]
    for entry in trees["drift"][:4]:
        lines.append(f"  ! {entry['file']}: {entry['detail']}")
    for key in catalog["duplicate_keys"][:2]:
        lines.append(f"  ! dup {key}")
    for key in catalog["missing_url"][:2]:
        lines.append(f"  ! no url {key}")
    if len(lines) > 12:
        lines = lines[:11] + [f"  ... {len(lines) - 11} more"]
    return "\n".join(lines)


SYMBOL_PATTERNS = (
    (re.compile(r"^(def|class)\s+(\w+)"), "py"),
    (re.compile(r"^function\s+([\w-]+)"), "ps1"),
    (re.compile(r"^# -{3,}\s*(.+?)\s*-{3,}$"), "section"),
)


def build_index(root: Path) -> tuple[int, int]:
    targets = [
        root / "appstore.py",
        root / "winget_resolver.py",
        root / "html" / "stcwinutils.ps1",
        root / "html" / "launcher.ps1",
        root / "html" / "win",
    ]
    targets.extend(sorted((root / "tools").glob("*.py")))
    targets.extend(sorted((root / "html" / "modules").glob("*.ps1")))
    out_path = root / ".cache" / "ai" / "index.txt"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    rows: list[str] = []
    for path in targets:
        if not path.is_file():
            continue
        rel = path.relative_to(root)
        for number, line in enumerate(
            path.read_text(encoding="utf-8-sig").splitlines(), start=1
        ):
            for pattern, kind in SYMBOL_PATTERNS:
                match = pattern.search(line)
                if match:
                    name = match.group(1)
                    rows.append(f"{rel}:{number}:{kind}:{name}")
                    break
    out_path.write_text("\n".join(rows) + "\n", encoding="utf-8")
    return len(rows), len(targets)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="STC WinUtils project probe")
    parser.add_argument("action", nargs="?", choices=("snapshot", "index"), default="snapshot")
    parser.add_argument("--json", action="store_true", help="machine-readable output")
    parser.add_argument("--fast", action="store_true", help="skip docker/HTTP checks")
    args = parser.parse_args(argv)

    if args.action == "index":
        count, files = build_index(repo.ROOT)
        print(f"index: {count} symbols from {files} files -> .cache/ai/index.txt")
        return 0

    snapshot = repo.probe(repo.ROOT)
    if args.fast:
        snapshot["services"] = {
            "docker": False,
            "containers": {},
            "http": {},
            "ok": True,
            "skipped": True,
        }
    if args.json:
        print(json.dumps(snapshot, indent=2, sort_keys=True))
    else:
        print(human(snapshot))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
