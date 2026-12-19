"""Shared read-only model for the STC WinUtils automation scripts.

Used by stc-project/scripts/probe.py and stc-verify/scripts/verify.py.
Standard library only; never writes to the repository except the caller's log.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import urllib.error
import urllib.request
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

_DEFAULT_APPS = Path(__file__).resolve().parents[2] / "data" / "tools" / "Apps"
APPS_ROOT = Path(os.environ.get("STC_APPS_ROOT", str(_DEFAULT_APPS)))
TREES = ("html", "stcwinutils-remote")

# Byte-identical across both web roots.
IDENTICAL = [
    "applications.json",
    "default.conf",
    "tweaks.json",
    "tweak-presets.json",
    "packages.json",
    "inputXML.xaml",
    "StcAppItem.dll",
    "modules/install-common.ps1",
    "modules/tweaks-engine.ps1",
]
# Allowed to differ only in endpoints/comments between LAN and Tailscale.
ENDPOINT = [
    "settings.json",
    "stcwinutils.ps1",
    "win",
    "launcher.ps1",
    "modules/installers.ps1",
    "modules/menu.ps1",
    "modules/tweaks.ps1",
]
GENERATED = ["updater-status.json"]

BOM_REQUIRED = {
    "html/settings.json",
    "html/tweaks.json",
    "html/tweak-presets.json",
    "html/stcwinutils.ps1",
    "stcwinutils-remote/settings.json",
    "stcwinutils-remote/tweaks.json",
    "stcwinutils-remote/tweak-presets.json",
    "stcwinutils-remote/stcwinutils.ps1",
}
# Servable text files that must stay BOM-free.
TEXT_SUFFIXES = (".ps1", ".json", ".conf", ".xaml")

HOST_URL = re.compile(
    r"https?://(?:[A-Za-z0-9.-]+\.local|\d{1,3}(?:\.\d{1,3}){3})(?::\d+)?", re.I
)
BARE_IP = re.compile(r"\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b")
BARE_HOST = re.compile(r"\b[A-Za-z0-9.-]+\.local\b", re.I)


def find_root(start: str | Path | None = None) -> Path:
    path = Path(start or __file__).resolve()
    if path.is_file():
        path = path.parent
    for candidate in (path, *path.parents):
        if (candidate / "appstore.py").is_file() and (
            candidate / "html" / "applications.json"
        ).is_file():
            return candidate
    return Path.cwd()


ROOT = find_root()


def run(cmd, timeout=20, cwd=None):
    try:
        proc = subprocess.run(
            cmd,
            cwd=str(cwd or ROOT),
            capture_output=True,
            text=True,
            errors="replace",
            timeout=timeout,
        )
        return proc.returncode, proc.stdout.strip(), proc.stderr.strip()
    except FileNotFoundError:
        return 127, "", f"not found: {cmd[0]}"
    except subprocess.TimeoutExpired:
        return 124, "", f"timeout after {timeout}s: {' '.join(cmd)}"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8-sig")


def normalize_endpoint(text: str) -> list[str]:
    """Code lines with comments, endpoints, hosts and ports masked."""
    out: list[str] = []
    in_block = False
    for line in text.replace("\r\n", "\n").split("\n"):
        stripped = line.strip()
        if stripped.startswith("<#"):
            in_block = True
        if in_block:
            if stripped.endswith("#>"):
                in_block = False
            continue
        if stripped.startswith("#") or not stripped:
            continue
        line = HOST_URL.sub("<url>", line)
        line = BARE_IP.sub("<ip>", line)
        line = BARE_HOST.sub("<host>", line)
        out.append(line.rstrip())
    return out


def tree_sync(root: Path = ROOT) -> dict:
    result = {"ok": True, "identical": [], "endpoint": [], "drift": []}
    for name in IDENTICAL:
        left, right = root / "html" / name, root / TREES[1] / name
        entry = {"file": name, "mode": "identical", "ok": True}
        if not left.is_file() or not right.is_file():
            entry.update(ok=False, detail="missing in " + ("html" if not left.is_file() else TREES[1]))
        elif sha256_file(left) != sha256_file(right):
            entry.update(ok=False, detail="bytes differ")
        result["identical"].append(entry)
        if not entry["ok"]:
            result["ok"] = False
            result["drift"].append(entry)
    for name in ENDPOINT:
        left, right = root / "html" / name, root / TREES[1] / name
        entry = {"file": name, "mode": "endpoint", "ok": True}
        if not left.is_file() or not right.is_file():
            entry.update(ok=False, detail="missing in " + ("html" if not left.is_file() else TREES[1]))
        else:
            left_lines = Counter(normalize_endpoint(read_text(left)))
            right_lines = Counter(normalize_endpoint(read_text(right)))
            delta = left_lines - right_lines
            extra = right_lines - left_lines
            if delta or extra:
                sample = ""
                if delta:
                    sample = "html only: " + next(iter(delta)).strip()[:110]
                elif extra:
                    sample = TREES[1] + " only: " + next(iter(extra)).strip()[:110]
                entry.update(ok=False, detail=sample)
        result["endpoint"].append(entry)
        if not entry["ok"]:
            result["ok"] = False
            result["drift"].append(entry)
    return result


def catalog_stats(root: Path = ROOT) -> dict:
    path = root / "html" / "applications.json"
    stats = {
        "path": str(path.relative_to(root)),
        "ok": True,
        "apps": 0,
        "categories": 0,
        "types": {},
        "missing_required": [],
        "missing_url": [],
        "duplicate_keys": [],
        "duplicate_names": [],
        "category_mismatch": [],
    }
    try:
        catalog = json.loads(read_text(path))
    except (OSError, json.JSONDecodeError) as exc:
        stats.update(ok=False, error=f"{path}: {exc}")
        return stats
    if not isinstance(catalog, dict):
        stats.update(ok=False, error="catalog root is not an object")
        return stats
    stats["categories"] = len(catalog)
    types: Counter = Counter()
    keys: Counter = Counter()
    names: Counter = Counter()
    for category, apps in catalog.items():
        if not isinstance(apps, list):
            stats["missing_required"].append(f"{category}: entry is not a list")
            continue
        for app in apps:
            stats["apps"] += 1
            key = f"{category}/{app.get('File') or '?'}"
            keys[key] += 1
            names[f"{category}/{app.get('Name') or '?'}"] += 1
            types[str(app.get("Type", "?"))] += 1
            for field in ("Name", "File", "Type"):
                if not app.get(field):
                    stats["missing_required"].append(f"{key}: no {field}")
            kind = (app.get("Latest") or {}).get("Kind", "")
            needs_url = app.get("Type") != "winget" and kind != "manual"
            if needs_url and not app.get("Url"):
                stats["missing_url"].append(key)
            if app.get("Category") and app["Category"] != category:
                stats["category_mismatch"].append(
                    f"{key}: Category={app['Category']} under {category}"
                )
    stats["types"] = dict(sorted(types.items()))
    stats["duplicate_keys"] = sorted(k for k, n in keys.items() if n > 1)
    stats["duplicate_names"] = sorted(k for k, n in names.items() if n > 1)
    stats["ok"] = not (
        stats["missing_required"]
        or stats["missing_url"]
        or stats["duplicate_keys"]
        or stats["duplicate_names"]
        or stats["category_mismatch"]
    )
    return stats


def manifest_stats(root: Path = ROOT) -> dict:
    path = root / "manifest.json"
    stats = {
        "path": "manifest.json",
        "ok": True,
        "entries": 0,
        "live": None,
        "missing": [],
        "size_mismatch": [],
        "invalid": [],
    }
    try:
        manifest = json.loads(read_text(path))
    except (OSError, json.JSONDecodeError) as exc:
        stats.update(ok=False, error=f"{path}: {exc}")
        return stats
    apps = manifest.get("apps") or {}
    if not isinstance(apps, dict):
        stats.update(ok=False, error="manifest.apps is not an object")
        return stats
    stats["entries"] = len(apps)
    for key, entry in apps.items():
        if "/" not in key or entry.get("file") != key:
            stats["invalid"].append(f"{key}: file field mismatch")
        digest = entry.get("sha256") or ""
        if len(digest) != 64:
            stats["invalid"].append(f"{key}: sha256 not 64 hex chars")
    if APPS_ROOT.is_dir():
        live = 0
        for key, entry in apps.items():
            target = APPS_ROOT / key
            if not target.is_file():
                stats["missing"].append(key)
                continue
            live += 1
            size = entry.get("size")
            if isinstance(size, int) and target.stat().st_size != size:
                stats["size_mismatch"].append(key)
        stats["live"] = live
    stats["ok"] = not (stats["invalid"] or stats["missing"] or stats["size_mismatch"])
    return stats


def service_stats() -> dict:
    stats = {"docker": False, "containers": {}, "http": {}, "ok": True}
    if shutil.which("docker"):
        code, out, _ = run(["docker", "ps", "--format", "{{.Names}}|{{.Status}}"], timeout=8)
        if code == 0:
            stats["docker"] = True
            for line in out.splitlines():
                name, _, status = line.partition("|")
                stats["containers"][name] = status
    for port in (8088, 8089):
        try:
            with urllib.request.urlopen(
                f"http://127.0.0.1:{port}/", timeout=1.5
            ) as response:
                stats["http"][port] = response.status
        except (urllib.error.URLError, OSError, ValueError) as exc:
            stats["http"][port] = f"ERR {type(exc).__name__}"
    for name in ("stcwinutils-nginx", "stcwinutils-nginx-remote", "iventoy"):
        status = stats["containers"].get(name, "absent")
        stats["containers"][name] = status
    stats["ok"] = all(
        str(code) == "200" for code in stats["http"].values()
    ) and all("Up" in status for status in stats["containers"].values())
    return stats


def updater_stats(root: Path = ROOT) -> dict:
    path = root / "html" / "updater-status.json"
    stats = {"ok": None, "finished_at": None, "age_days": None, "summary": {}}
    try:
        data = json.loads(read_text(path))
    except (OSError, json.JSONDecodeError) as exc:
        stats["error"] = f"{path}: {exc}"
        return stats
    stats["ok"] = bool(data.get("ok"))
    stats["summary"] = data.get("summary") or {}
    finished = data.get("finished_at")
    stats["finished_at"] = finished
    if finished:
        try:
            when = datetime.fromisoformat(finished.replace("Z", "+00:00"))
            stats["age_days"] = round(
                (datetime.now(timezone.utc) - when).total_seconds() / 86400, 1
            )
        except ValueError:
            pass
    return stats


def git_stats(root: Path = ROOT) -> dict:
    stats = {"repo": (root / ".git").is_dir(), "branch": None, "dirty": 0, "untracked": 0}
    if not stats["repo"]:
        return stats
    code, out, _ = run(["git", "-C", str(root), "rev-parse", "--abbrev-ref", "HEAD"], 5)
    if code == 0:
        stats["branch"] = out
    code, out, _ = run(["git", "-C", str(root), "status", "--porcelain"], 10)
    if code == 0:
        lines = [line for line in out.splitlines() if line.strip()]
        stats["dirty"] = len(lines)
        stats["untracked"] = sum(1 for line in lines if line.startswith("??"))
    return stats


def code_stats(root: Path = ROOT) -> dict:
    files = {
        "appstore": root / "appstore.py",
        "winget_resolver": root / "winget_resolver.py",
        "ps1": root / "html" / "stcwinutils.ps1",
        "launcher": root / "html" / "launcher.ps1",
        "catalog": root / "html" / "applications.json",
    }
    modules = sum(
        len(path.read_text(encoding="utf-8-sig").splitlines())
        for path in (root / "html" / "modules").glob("*.ps1")
    )
    result = {"modules": modules}
    for name, path in files.items():
        try:
            result[name] = len(path.read_text(encoding="utf-8-sig").splitlines())
        except OSError:
            result[name] = 0
    return result


def probe(root: Path = ROOT) -> dict:
    return {
        "root": str(root),
        "git": git_stats(root),
        "catalog": catalog_stats(root),
        "trees": tree_sync(root),
        "manifest": manifest_stats(root),
        "services": service_stats(),
        "updater": updater_stats(root),
        "code": code_stats(root),
    }
