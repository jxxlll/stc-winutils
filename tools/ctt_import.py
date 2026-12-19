#!/usr/bin/env python3
"""Build the STC WinUtils app catalog from the CTT WinUtil catalog.

The CTT catalog (ChrisTitusTech/winutil, MIT) provides names, categories,
descriptions, homepages and winget package IDs for ~239 Windows applications.
It does not provide installer URLs.  This tool merges that metadata with:

  * hand-tuned entries already in ``html/applications.json`` (the 26 apps with
    verified direct-download URLs), and
  * winget installer manifests for the curated local-repo subset.

Output is written to both web roots only with ``--write``.  Without it the tool
is a dry run that prints a coverage report and leaves the catalog untouched.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

BASE_DIR = Path(__file__).resolve().parent.parent
if str(BASE_DIR) not in sys.path:
    sys.path.insert(0, str(BASE_DIR))
CATALOG_DIR = BASE_DIR / "catalog"
CTT_SNAPSHOT = CATALOG_DIR / "ctt-applications.json"
CTT_META = CATALOG_DIR / "ctt-meta.json"
CURATED_PATH = CATALOG_DIR / "curated.json"
LIVE_CATALOGS = (
    BASE_DIR / "html" / "applications.json",
    BASE_DIR / "stcwinutils-remote" / "applications.json",
)
REPORT_PATH = BASE_DIR / "logs" / "ctt-import-report.json"
CTT_URL = "https://raw.githubusercontent.com/ChrisTitusTech/winutil/main/config/applications.json"
CTT_COMMIT_URL = "https://api.github.com/repos/ChrisTitusTech/winutil/commits/main"
USER_AGENT = "stcwinutils-catalog-builder/1.0"

CATEGORY_MAP = {
    "Browsers": "Browsers",
    "Document": "Documents",
    "Documents": "Documents",
    "Communications": "Communication",
    "Communication": "Communication",
    "Multimedia Tools": "Media",
    "Media": "Media",
    "Utilities": "Utilities",
    "Pro Tools": "Diagnostics",
    "Diagnostics": "Diagnostics",
    "Development": "Development",
    "Microsoft Tools": "Microsoft",
    "Microsoft": "Microsoft",
    "Selfhosted Tools": "Self-hosted",
    "Self-hosted": "Self-hosted",
    "Games": "Gaming",
    "Gaming": "Gaming",
}

CATEGORY_ORDER = [
    "Browsers",
    "Documents",
    "Communication",
    "Media",
    "Utilities",
    "Diagnostics",
    "Development",
    "Microsoft",
    "Self-hosted",
    "Gaming",
]

# Existing hand-tuned catalog entries.  Keys are the stable File names; values
# are the CTT keys whose metadata should be merged into them.  These entries
# keep their verified direct URLs, signatures and detection rules.
LEGACY_BY_FILE = {
    "AcrobatReader.exe": "adobe",
    "LibreOffice.msi": "libreoffice",
    "Chrome.exe": "chrome",
    "Firefox.exe": "firefox",
    "Brave.exe": "brave",
    "Edge.msi": "edge",
    "Discord.exe": "discord",
    "Slack.exe": "slack",
    "Telegram.exe": "telegram",
    "Zoom.exe": "zoom",
    "VSCode.exe": "vscode",
    "Git.exe": "git",
    "NodeJS.msi": "nodejslts",
    "Python.exe": "python3",
    "7Zip.exe": "7zip",
    "WinRAR.exe": "winrar",
    "Notepad++.exe": "notepadplus",
    "PowerToys.exe": "powertoys",
    "Rufus.exe": "rufus",
    "VLC.msi": "vlc",
    "OBS.exe": "obs",
    "Handbrake.exe": "handbrake",
    "Steam.exe": "steam",
    "EpicGames.msi": "epicgames",
    "GOG.exe": "gog",
}

# Apps that are not in CTT but are already maintained locally.
EXTRA_APPS = [
    {
        "Name": "Spotify",
        "File": "Spotify.exe",
        "Type": "exe",
        "Args": "/silent",
        "Url": "https://download.scdn.co/SpotifySetup.exe",
        "Latest": {"Kind": "static"},
        "Verify": {"Signature": "required", "Publisher": "Spotify AB"},
        "AutoUpdate": True,
        "Category": "Media",
        "Source": "local",
        "Cache": True,
        "Homepage": "https://www.spotify.com/download/windows/",
        "Description": "Spotify is a digital music, podcast and video streaming service.",
        "Foss": False,
        "License": "Proprietary",
    }
]


def utc_now() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def load_json(path: Path) -> Any:
    with path.open("r", encoding="utf-8") as handle:
        return json.load(handle)


def write_json_atomic(path: Path, payload: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    with tmp.open("w", encoding="utf-8") as handle:
        json.dump(payload, handle, indent=2, ensure_ascii=False)
        handle.write("\n")
    tmp.replace(path)


def fetch_text(url: str, timeout: int = 30) -> str:
    request = urllib.request.Request(
        url,
        headers={
            "User-Agent": USER_AGENT,
            "Accept": "application/json,text/plain,*/*",
        },
    )
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return response.read().decode("utf-8", "replace")


def load_ctt(refresh: bool) -> tuple[dict[str, Any], dict[str, Any]]:
    """Load CTT metadata, preferring the pinned snapshot unless refreshed."""

    meta: dict[str, Any] = {}
    if CTT_META.exists():
        try:
            meta = load_json(CTT_META)
        except (OSError, ValueError):
            meta = {}

    if CTT_SNAPSHOT.exists() and not refresh:
        return load_json(CTT_SNAPSHOT), meta

    try:
        text = fetch_text(CTT_URL)
        data = json.loads(text)
        if not isinstance(data, dict) or not data:
            raise ValueError("CTT catalog is not a non-empty object")
    except Exception as exc:  # noqa: BLE001 - fall back to the snapshot
        if CTT_SNAPSHOT.exists():
            print(f"WARN: could not refresh CTT catalog ({exc}); using snapshot", file=sys.stderr)
            return load_json(CTT_SNAPSHOT), meta
        raise SystemExit(f"cannot download CTT catalog: {exc}") from exc

    meta = {
        "source_url": CTT_URL,
        "fetched_at": utc_now(),
        "app_count": len(data),
    }
    try:
        commit = json.loads(fetch_text(CTT_COMMIT_URL, timeout=15))
        meta["commit"] = commit.get("sha")
        meta["commit_date"] = (commit.get("commit") or {}).get("committer", {}).get("date")
    except Exception:  # noqa: BLE001 - commit pin is informational
        pass
    return data, meta


def load_curated() -> tuple[set[str], dict[str, dict[str, Any]]]:
    if not CURATED_PATH.exists():
        return set(), {}
    data = load_json(CURATED_PATH)
    cache = {str(item) for item in data.get("cache") or [] if str(item).strip()}
    overrides = data.get("overrides") or {}
    if not isinstance(overrides, dict):
        overrides = {}
    return cache, overrides


def legacy_entries() -> dict[str, dict[str, Any]]:
    """Return CTT-key -> existing catalog entry."""

    result: dict[str, dict[str, Any]] = {}
    existing: dict[str, dict[str, Any]] = {}
    for path in LIVE_CATALOGS:
        if not path.exists():
            continue
        catalog = load_json(path)
        for category, apps in catalog.items():
            if not isinstance(apps, list):
                continue
            for app in apps:
                if isinstance(app, dict) and app.get("File"):
                    existing.setdefault(app["File"], dict(app))
        break

    missing = []
    for filename, ctt_key in LEGACY_BY_FILE.items():
        app = existing.get(filename)
        if app is None:
            missing.append(filename)
            continue
        result[ctt_key] = app
    if missing:
        print(f"WARN: legacy files not found in catalog: {', '.join(missing)}", file=sys.stderr)
    return result


def safe_filename(name: str, extension: str, used: set[str]) -> str:
    """Create a stable, collision-free filename for a cached installer."""

    extension = extension if extension.startswith(".") else f".{extension}"
    stem = re.sub(r"[^A-Za-z0-9._+-]+", "", name or "app").strip("._+-")
    if not stem:
        stem = "app"
    candidate = f"{stem}{extension}"
    index = 2
    while candidate.casefold() in used:
        candidate = f"{stem}-{index}{extension}"
        index += 1
    used.add(candidate.casefold())
    return candidate


def normalize_legacy(app: dict[str, Any], ctt: dict[str, Any], category: str) -> dict[str, Any]:
    entry = dict(app)
    entry["Name"] = app.get("Name") or ctt.get("content") or ctt.get("Name")
    entry["Category"] = category
    entry["CttId"] = ctt.get("_ctt_id")
    entry["WingetId"] = ctt.get("winget")
    entry["Homepage"] = app.get("Homepage") or ctt.get("link") or ""
    entry["Description"] = app.get("Description") or ctt.get("description") or ""
    entry["Foss"] = bool(ctt.get("foss"))
    entry["License"] = app.get("License") or ("Open source" if entry["Foss"] else "Proprietary")
    entry["Source"] = "local"
    entry["Cache"] = True
    entry.setdefault("AutoUpdate", True)
    return entry


def detection_for(resolved: dict[str, Any] | None) -> dict[str, Any] | None:
    if not resolved:
        return None
    installer = resolved.get("installer") or {}
    product_code = installer.get("product_code")
    display_name = installer.get("display_name")
    detect: dict[str, Any] = {"Mode": "any"}
    if isinstance(product_code, str) and product_code.startswith("{"):
        detect["Registry"] = [
            f"HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{product_code}",
            f"HKLM:\\SOFTWARE\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{product_code}",
        ]
    if isinstance(display_name, str) and display_name.strip():
        detect["DisplayName"] = [display_name.strip()]
    if len(detect) == 1:
        return None
    detect["VersionValue"] = "DisplayVersion"
    return detect


def build_cached_entry(
    ctt: dict[str, Any],
    category: str,
    resolved: dict[str, Any],
    override: dict[str, Any],
    used_files: set[str],
) -> dict[str, Any]:
    installer = resolved.get("installer") or {}
    extension = override.get("Extension") or resolved.get("file_ext") or ".exe"
    if override.get("File"):
        filename = str(override["File"])
        used_files.add(filename.casefold())
    else:
        filename = safe_filename(ctt.get("content", "app"), extension, used_files)

    name = ctt.get("content") or ctt.get("Name") or filename
    entry: dict[str, Any] = {
        "Name": name,
        "Category": category,
        "CttId": ctt.get("_ctt_id"),
        "WingetId": ctt.get("winget"),
        "File": filename,
        "Type": resolved.get("type") or "exe",
        "Args": resolved.get("args") or "",
        "Url": installer.get("url") or "",
        "Latest": override.get("Latest")
        or {
            "Kind": "winget",
            "Id": ctt.get("winget"),
            "Arch": "x64",
        },
        "Verify": override.get("Verify")
        or (
            {"Signature": "none"}
            if resolved.get("type") in ("zip", "msix")
            else {"Signature": "required"}
        ),
        "AutoUpdate": True,
        "Source": "local",
        "Cache": True,
        "Homepage": ctt.get("link") or "",
        "Description": ctt.get("description") or "",
        "Foss": bool(ctt.get("foss")),
        "License": "Open source" if ctt.get("foss") else "Proprietary",
    }

    detect = override.get("Detect") or detection_for(resolved)
    if detect:
        entry["Detect"] = detect
    if override.get("Wait") is False or resolved.get("portable"):
        entry["Wait"] = False
    for key in ("StopProcesses", "License", "AutoUpdate"):
        if key in override:
            entry[key] = override[key]
    return entry


def build_winget_entry(
    ctt: dict[str, Any],
    category: str,
    override: dict[str, Any],
    used_files: set[str],
) -> dict[str, Any]:
    if override.get("File"):
        filename = str(override["File"])
        used_files.add(filename.casefold())
    else:
        filename = safe_filename(
            ctt.get("content", "app"), override.get("Extension") or ".exe", used_files
        )
    name = ctt.get("content") or ctt.get("Name") or filename
    return {
        "Name": name,
        "Category": category,
        "CttId": ctt.get("_ctt_id"),
        "WingetId": ctt.get("winget"),
        "File": filename,
        "Type": "winget",
        "Args": "",
        "Source": "winget",
        "Cache": False,
        "AutoUpdate": False,
        "Homepage": ctt.get("link") or "",
        "Description": ctt.get("description") or "",
        "Foss": bool(ctt.get("foss")),
        "License": "Open source" if ctt.get("foss") else "Proprietary",
    }


def category_for(ctt: dict[str, Any]) -> str:
    raw = str(ctt.get("category") or "").strip()
    return CATEGORY_MAP.get(raw, "Utilities")


def validate_catalog(catalog: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    seen_ids: dict[str, str] = {}
    for category, apps in catalog.items():
        if not isinstance(apps, list):
            errors.append(f"{category}: not a list")
            continue
        files: set[str] = set()
        for app in apps:
            name = app.get("Name")
            filename = app.get("File")
            if not name:
                errors.append(f"{category}: app without Name")
            if not filename:
                errors.append(f"{category}/{name}: missing File")
                continue
            if filename.casefold() in files:
                errors.append(f"{category}: duplicate File {filename}")
            files.add(filename.casefold())
            winget = app.get("WingetId")
            if winget:
                if winget in seen_ids:
                    errors.append(
                        f"duplicate WingetId {winget}: {seen_ids[winget]} and {name}"
                    )
                else:
                    seen_ids[winget] = str(name)
            if app.get("Cache"):
                for field in ("Url", "Type", "Latest"):
                    if not app.get(field):
                        errors.append(f"{category}/{name}: cached app missing {field}")
    return errors


def backup_catalogs() -> Path | None:
    if not any(path.exists() for path in LIVE_CATALOGS):
        return None
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    backup = BASE_DIR / "backups" / f"catalog-{stamp}"
    backup.mkdir(parents=True, exist_ok=True)
    for path in LIVE_CATALOGS:
        if path.exists():
            shutil.copy2(path, backup / path.name)
    return backup


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--write", action="store_true", help="write the merged catalog")
    parser.add_argument(
        "--out",
        metavar="PATH",
        help="write the merged catalog to PATH instead of the live catalogs "
        "(implies --write; live catalogs are left untouched)",
    )
    parser.add_argument("--refresh", action="store_true", help="bypass caches and re-fetch CTT/manifests")
    parser.add_argument("--no-resolve", action="store_true", help="skip winget manifest resolution")
    parser.add_argument(
        "--only",
        action="append",
        default=[],
        metavar="ID",
        help="resolve only this winget ID (repeatable; catalog still includes everything)",
    )
    parser.add_argument("--report", default=str(REPORT_PATH), help="coverage report path")
    args = parser.parse_args()

    ctt, ctt_meta = load_ctt(refresh=args.refresh)
    for key, value in ctt.items():
        if isinstance(value, dict):
            value["_ctt_id"] = key

    cache_ids, overrides = load_curated()
    legacy = legacy_entries()
    only = {item.casefold() for item in args.only}

    resolved_cache: dict[str, dict[str, Any]] = {}
    resolve_errors: list[dict[str, str]] = []

    # Resolve only the apps that are actually going into the local repo.
    if not args.no_resolve:
        try:
            from winget_resolver import ResolveError, resolve_installer
        except ImportError as exc:  # pragma: no cover - normal repo layout
            print(f"ERROR: cannot import winget_resolver: {exc}", file=sys.stderr)
            return 2

        for winget_id in sorted(cache_ids):
            if only and winget_id.casefold() not in only:
                continue
            if winget_id in {app.get("WingetId") for app in legacy.values()}:
                continue
            try:
                resolved_cache[winget_id] = resolve_installer(
                    winget_id,
                    arch="x64",
                    refresh=args.refresh,
                )
                print(f"resolved {winget_id} -> {resolved_cache[winget_id]['version']}")
            except ResolveError as exc:
                resolve_errors.append({"winget_id": winget_id, "error": str(exc)})
                print(f"WARN: {winget_id}: {exc}", file=sys.stderr)
            time.sleep(0.05)

    grouped: dict[str, list[dict[str, Any]]] = {category: [] for category in CATEGORY_ORDER}
    used_files: dict[str, set[str]] = {category: set() for category in CATEGORY_ORDER}
    # Reserve the hand-tuned filenames in their real categories before any
    # generated app can pick the same name.
    for ctt_key, app in legacy.items():
        category = category_for(ctt.get(ctt_key) or {})
        used_files.setdefault(category, set()).add(str(app.get("File", "")).casefold())

    # Extras keep their original filenames reserved too.
    for app in EXTRA_APPS:
        used_files.setdefault(app["Category"], set()).add(str(app["File"]).casefold())

    for ctt_key, ctt_app in ctt.items():
        if not isinstance(ctt_app, dict):
            continue
        winget_id = str(ctt_app.get("winget") or "").strip()
        category = category_for(ctt_app)

        if ctt_key in legacy:
            entry = normalize_legacy(legacy[ctt_key], ctt_app, category)
            grouped[category].append(entry)
            continue

        override = overrides.get(winget_id) or {}
        if winget_id in cache_ids and winget_id in resolved_cache:
            entry = build_cached_entry(
                ctt_app, category, resolved_cache[winget_id], override, used_files[category]
            )
        else:
            entry = build_winget_entry(ctt_app, category, override, used_files[category])
        grouped[category].append(entry)

    for extra in EXTRA_APPS:
        grouped.setdefault(extra["Category"], []).append(dict(extra))

    catalog: dict[str, Any] = {}
    for category in CATEGORY_ORDER:
        apps = grouped.get(category) or []
        if not apps:
            continue
        apps.sort(key=lambda app: str(app.get("Name", "")).casefold())
        catalog[category] = apps

    errors = validate_catalog(catalog)
    cache_count = sum(1 for apps in catalog.values() for app in apps if app.get("Cache"))
    winget_count = sum(1 for apps in catalog.values() for app in apps if not app.get("Cache"))
    total = sum(len(apps) for apps in catalog.values())
    category_counts = {category: len(apps) for category, apps in catalog.items()}
    unresolved = [
        app.get("WingetId")
        for apps in catalog.values()
        for app in apps
        if app.get("Source") == "winget" and app.get("WingetId") in cache_ids
    ]

    report = {
        "generated_at": utc_now(),
        "ctt_source": CTT_URL,
        "ctt_meta": ctt_meta,
        "ctt_apps": len(ctt),
        "catalog_apps": total,
        "categories": category_counts,
        "cached": cache_count,
        "winget_only": winget_count,
        "resolved": len(resolved_cache),
        "resolve_errors": resolve_errors,
        "curated_unresolved": sorted(set(unresolved)),
        "validation_errors": errors,
        "legacy_matched": sorted(legacy),
    }
    write_json_atomic(Path(args.report), report)

    print()
    print(f"CTT apps:       {len(ctt)}")
    print(f"Catalog apps:   {total}")
    print(f"Cached locally: {cache_count}")
    print(f"Winget only:    {winget_count}")
    print(f"Resolved now:   {len(resolved_cache)}")
    print()
    for category, count in category_counts.items():
        print(f"  {category:14} {count:3}")
    if resolve_errors:
        print()
        print(f"Resolver errors: {len(resolve_errors)} (see {args.report})")
    if unresolved:
        print(f"Curated but not resolved: {', '.join(sorted(set(unresolved)))}")
    if errors:
        print()
        print("VALIDATION ERRORS:")
        for error in errors:
            print(f"  - {error}")
        print("Catalog was NOT written.")
        return 1

    print()
    print(f"Report: {args.report}")
    if not args.write and not args.out:
        print("Dry run: live catalog unchanged. Re-run with --write to apply.")
        return 0

    if args.out:
        write_json_atomic(Path(args.out), catalog)
        print(f"Wrote draft {args.out} (live catalogs unchanged)")
        return 0

    backup = backup_catalogs()
    if backup:
        print(f"Catalog backup: {backup}")
    write_json_atomic(CTT_SNAPSHOT, ctt)
    write_json_atomic(CTT_META, ctt_meta)
    for path in LIVE_CATALOGS:
        write_json_atomic(path, catalog)
        print(f"Wrote {path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
