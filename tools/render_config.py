#!/usr/bin/env python3
"""Render deployment-specific files from the templates.

The generated files are intentionally not tracked in git:

  * ``html/settings.json``
  * ``stcwinutils-remote/settings.json``
  * ``html/win``
  * ``stcwinutils-remote/win``

Run ``./setup.sh`` (or ``python3 tools/render_config.py``) after changing the
``.env`` file.  ``--check`` is used by CI and ``verify.py`` and never writes.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import stc_config  # noqa: E402

TEMPLATE = ROOT / "templates" / "win.template"
TREE_NOTE = {
    "lan": "# This tree is the LAN deployment, so LAN mirrors are preferred.",
    "remote": "# This tree is the Tailscale deployment, so Tailscale mirrors are preferred.",
}


def settings_payload(config: stc_config.Config, tree: str) -> str:
    data = config.settings(tree)
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


def deployment_lines(config: stc_config.Config, tree: str) -> str:
    lines = []
    for item in config.deployments(tree):
        preferred = "$true" if item["Preferred"] else "$false"
        lines.append(
            '    @{ Base = "%s"; Fallback = "%s"; Preferred = %s }'
            % (item["Base"], item["Fallback"], preferred)
        )
    return ",\n".join(lines)


def win_payload(config: stc_config.Config, tree: str) -> str:
    template = TEMPLATE.read_text(encoding="utf-8")
    text = template.replace("@@TREE_NOTE@@", TREE_NOTE[tree])
    text = text.replace("@@DEPLOYMENTS@@", deployment_lines(config, tree))
    return text


def targets(config: stc_config.Config, tree: str) -> list[tuple[Path, str, str]]:
    """Return (path, payload, encoding) for each generated file."""
    items: list[tuple[Path, str, str]] = []
    if tree in ("lan", "both"):
        items.append((config.base_dir / "html" / "settings.json", settings_payload(config, "lan"), "utf-8-sig"))
        items.append((config.base_dir / "html" / "win", win_payload(config, "lan"), "utf-8"))
    if tree in ("remote", "both"):
        if not config.remote_enabled:
            if tree == "remote":
                raise SystemExit("remote tree is disabled (STC_REMOTE_ENABLED=false)")
        else:
            items.append(
                (
                    config.base_dir / "stcwinutils-remote" / "settings.json",
                    settings_payload(config, "remote"),
                    "utf-8-sig",
                )
            )
            items.append(
                (
                    config.base_dir / "stcwinutils-remote" / "win",
                    win_payload(config, "remote"),
                    "utf-8",
                )
            )
    return items


def write_text(path: Path, text: str, encoding: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".new")
    with tmp.open("w", encoding=encoding, newline="\n") as handle:
        handle.write(text)
    tmp.replace(path)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--env-file", help="alternate .env file")
    parser.add_argument("--tree", choices=("lan", "remote", "both"), default="both")
    parser.add_argument("--check", action="store_true", help="verify generated files are current")
    parser.add_argument("--dry-run", action="store_true", help="print target paths only")
    parser.add_argument("--json", action="store_true", help="machine-readable result")
    args = parser.parse_args()

    config = stc_config.load(args.env_file)
    changed: list[str] = []
    missing: list[str] = []

    for path, text, encoding in targets(config, args.tree):
        rel = path.relative_to(config.base_dir).as_posix()
        if args.dry_run:
            print(rel)
            continue
        if args.check:
            try:
                current = path.read_bytes()
            except OSError:
                missing.append(rel)
                continue
            expected = text.encode(encoding)
            if current != expected:
                changed.append(rel)
            continue
        write_text(path, text, encoding)
        print("rendered " + rel)

    if args.check:
        result = {"ok": not changed and not missing, "changed": changed, "missing": missing}
        if args.json:
            print(json.dumps(result, indent=2))
        else:
            for rel in missing:
                print("missing " + rel)
            for rel in changed:
                print("stale " + rel)
            if result["ok"]:
                print("generated config is current")
        return 0 if result["ok"] else 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
