#!/usr/bin/env python3
"""STC WinUtils installer store manager.

Keeps the Windows installer depot current on a weekly schedule:

  * resolves the latest stable release of each catalogued application,
  * downloads only when the upstream artefact actually changed,
  * verifies the Authenticode signature (and timestamp) in a pinned,
    network-isolated Docker container,
  * backs up the previous installer and atomically promotes the new one,
  * writes a machine-readable status document to both web roots.

Only the Python standard library and the local Docker image
``stc-osslsigncode:latest`` are required.

The script intentionally does *not* rewrite PowerShell code.  It updates
``applications.json``, the installer binaries, and ``manifest.json`` only.
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import logging
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from collections import Counter
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timezone
from logging.handlers import RotatingFileHandler
from pathlib import Path
from typing import Any, Iterable

import stc_config

APPSTORE_VERSION = "1.0.0"

CONFIG = stc_config.load()
BASE_DIR = CONFIG.base_dir
CATALOG_MASTER = BASE_DIR / "html" / "applications.json"
CURATED_PATH = BASE_DIR / "catalog" / "curated.json"
CATALOG_PATHS = (
    BASE_DIR / "html" / "applications.json",
    BASE_DIR / "stcwinutils-remote" / "applications.json",
)
STATUS_PATHS = (
    BASE_DIR / "html" / "updater-status.json",
    BASE_DIR / "stcwinutils-remote" / "updater-status.json",
)
MANIFEST_PATH = BASE_DIR / "manifest.json"
CACHE_DIR = CONFIG.cache_dir
LOG_DIR = CONFIG.log_dir
LOCK_PATH = BASE_DIR / "appstore.lock"

APPS_ROOT = CONFIG.apps_root
STAGING_ROOT = CONFIG.staging_root
BACKUP_ROOT = CONFIG.backup_root

SIGNATURE_IMAGE = CONFIG.signature_image
MIN_INSTALLER_SIZE = 1024
KEEP_BACKUPS = 3
HISTORY_LIMIT = 3

USER_AGENT = f"stcwinutils-appstore/{APPSTORE_VERSION}"
GITHUB_HEADERS = {
    "Accept": "application/vnd.github+json",
    "X-GitHub-Api-Version": "2022-11-28",
}
EDGE_PRODUCTS_URL = "https://edgeupdates.microsoft.com/api/products?view=enterprise"
NODE_INDEX_URL = "https://nodejs.org/dist/index.json"
PYTHON_RELEASES_URL = (
    "https://www.python.org/api/v2/downloads/release/"
    "?is_published=true&pre_release=false"
)
SEVENZIP_PAGE = "https://www.7-zip.org/download.html"
WINRAR_DOWNLOAD_PAGE = "https://www.rarlab.com/download.htm"
VLC_LAST_WIN64 = "https://get.videolan.org/vlc/last/win64/"
LIBREOFFICE_STABLE_INDEX = "https://download.documentfoundation.org/libreoffice/stable/"
SLACK_LATEST_URL = (
    "https://slack.com/api/desktop.latestRelease"
    "?platform=windows&arch=x64&variant=exe"
)

VERSIONED_KINDS = {
    "github",
    "edge",
    "node-lts",
    "python",
    "7zip",
    "winrar",
    "vlc",
    "slack",
    "libreoffice",
    "winget",
}
MUTATING_COMMANDS = {"download", "update", "rollback"}

log = logging.getLogger("appstore")


# ---------------------------------------------------------------------------
# Small utilities
# ---------------------------------------------------------------------------


class AppstoreError(RuntimeError):
    """A fatal, user-facing error."""


def utc_now() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def normalize_space(value: str | None) -> str:
    return re.sub(r"\s+", " ", value or "").strip().casefold()


def format_bytes(value: int | None) -> str:
    if not value:
        return "?"
    size = float(value)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if size < 1024 or unit == "TiB":
            return f"{size:.1f} {unit}" if unit != "B" else f"{int(size)} B"
        size /= 1024
    return f"{int(value)} B"


def version_tuple(value: str | None) -> tuple[int, ...]:
    return tuple(int(part) for part in re.findall(r"\d+", value or ""))


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def atomic_write_json(path: Path, data: Any, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    tmp = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(data, handle, indent=2, ensure_ascii=False)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        if tmp.exists():
            tmp.unlink()


def atomic_write_text(path: Path, text: str, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    tmp = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        if tmp.exists():
            tmp.unlink()


def setup_logging(verbose: bool = False) -> None:
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    root = logging.getLogger()
    root.setLevel(logging.DEBUG if verbose else logging.INFO)
    for handler in list(root.handlers):
        root.removeHandler(handler)

    file_handler = RotatingFileHandler(
        LOG_DIR / "appstore.log",
        maxBytes=5_000_000,
        backupCount=4,
        encoding="utf-8",
    )
    file_handler.setLevel(logging.DEBUG if verbose else logging.INFO)
    file_handler.setFormatter(
        logging.Formatter("%(asctime)s %(levelname)-7s %(message)s")
    )
    root.addHandler(file_handler)

    # Keep stdout clean for tables and JSON; operational logs go to stderr.
    console = logging.StreamHandler(sys.stderr)
    console.setLevel(logging.DEBUG if verbose else logging.INFO)
    console.setFormatter(logging.Formatter("%(message)s"))
    root.addHandler(console)


@contextmanager
def exclusive_lock():
    LOCK_PATH.parent.mkdir(parents=True, exist_ok=True)
    handle = LOCK_PATH.open("w", encoding="utf-8")
    try:
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise AppstoreError("another appstore run is already in progress") from exc
        handle.write(f"{os.getpid()}\n")
        handle.flush()
        yield
    finally:
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        except OSError:
            pass
        handle.close()


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------


class _PreserveHeadRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        new = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new is not None and req.get_method().upper() == "HEAD":
            new.method = "HEAD"
        return new


_OPENER = urllib.request.build_opener(_PreserveHeadRedirect())


def _open_url(
    url: str,
    method: str = "GET",
    headers: dict[str, str] | None = None,
    timeout: int = 90,
):
    request_headers = {"User-Agent": USER_AGENT, "Accept": "*/*"}
    if headers:
        request_headers.update(headers)
    request = urllib.request.Request(url, method=method, headers=request_headers)
    return _OPENER.open(request, timeout=timeout)


def head_url(url: str) -> tuple[str, dict[str, str]]:
    """Return (final URL, lower-cased headers) using HEAD with a GET fallback."""
    last_error: Exception | None = None
    for attempt in range(2):
        try:
            with _open_url(url, method="HEAD", timeout=60) as response:
                return response.geturl(), {
                    key.lower(): value for key, value in response.headers.items()
                }
        except urllib.error.HTTPError as exc:
            last_error = exc
            if exc.code in (403, 405, 501):
                try:
                    with _open_url(
                        url,
                        method="GET",
                        headers={"Range": "bytes=0-0"},
                        timeout=60,
                    ) as response:
                        return response.geturl(), {
                            key.lower(): value
                            for key, value in response.headers.items()
                        }
                except Exception as fallback_error:  # noqa: BLE001 - reported below
                    last_error = fallback_error
            elif exc.code == 429:
                time.sleep(30)
        except Exception as exc:  # noqa: BLE001 - retried and reported below
            last_error = exc
        if attempt == 0:
            time.sleep(2)
    raise AppstoreError(f"HEAD failed for {url}: {last_error}")


def _cache_path(url: str, suffix: str) -> Path:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    return CACHE_DIR / (hashlib.sha256(url.encode()).hexdigest()[:24] + suffix)


def _cache_is_fresh(path: Path, ttl: int) -> bool:
    try:
        return path.exists() and (time.time() - path.stat().st_mtime) <= ttl
    except OSError:
        return False


def fetch_json(
    url: str,
    ttl: int = 3600,
    headers: dict[str, str] | None = None,
    refresh: bool = False,
) -> Any:
    path = _cache_path(url, ".json")
    if not refresh and _cache_is_fresh(path, ttl):
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            pass
    try:
        with _open_url(url, headers=headers, timeout=120) as response:
            raw = response.read()
        data = json.loads(raw)
        atomic_write_json(path, data)
        return data
    except Exception as exc:  # noqa: BLE001 - stale cache is a valid fallback
        if path.exists():
            log.warning("using stale cached JSON for %s (%s)", url, exc)
            try:
                return json.loads(path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                pass
        raise


def fetch_text(url: str, ttl: int = 3600, refresh: bool = False) -> str:
    path = _cache_path(url, ".txt")
    if not refresh and _cache_is_fresh(path, ttl):
        try:
            return path.read_text(encoding="utf-8")
        except OSError:
            pass
    try:
        with _open_url(url, timeout=120) as response:
            text = response.read().decode("utf-8", errors="replace")
        atomic_write_text(path, text)
        return text
    except Exception as exc:  # noqa: BLE001 - stale cache is a valid fallback
        if path.exists():
            log.warning("using stale cached text for %s (%s)", url, exc)
            try:
                return path.read_text(encoding="utf-8")
            except OSError:
                pass
        raise


# ---------------------------------------------------------------------------
# Catalog / manifest
# ---------------------------------------------------------------------------


@dataclass
class Resolution:
    kind: str
    url: str = ""
    version: str | None = None
    final_url: str | None = None
    etag: str | None = None
    last_modified: str | None = None
    size: int | None = None
    sha256: str | None = None
    installer_type: str | None = None
    args: str | None = None
    portable: bool | None = None
    error: str | None = None


@dataclass
class VerifyResult:
    ok: bool
    publisher: str | None = None
    subject: str | None = None
    error: str | None = None
    unsigned: bool = False
    output: str = ""


@dataclass
class Evaluation:
    status: str
    update_available: bool
    detail: str
    resolution: Resolution | None = None


def load_catalog() -> dict[str, list[dict[str, Any]]]:
    if not CATALOG_MASTER.exists():
        raise AppstoreError(f"catalog not found: {CATALOG_MASTER}")
    try:
        catalog = json.loads(CATALOG_MASTER.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise AppstoreError(f"cannot read {CATALOG_MASTER}: {exc}") from exc
    if not isinstance(catalog, dict):
        raise AppstoreError(f"{CATALOG_MASTER} must contain a JSON object")
    return catalog


def load_manifest() -> dict[str, Any]:
    if not MANIFEST_PATH.exists():
        return {"schema": 1, "apps": {}}
    try:
        manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        broken = MANIFEST_PATH.with_name(
            f"{MANIFEST_PATH.name}.corrupt-{datetime.now(timezone.utc):%Y%m%dT%H%M%SZ}"
        )
        try:
            MANIFEST_PATH.rename(broken)
        except OSError:
            pass
        log.warning("manifest was unreadable (%s); moved to %s", exc, broken)
        return {"schema": 1, "apps": {}}
    if not isinstance(manifest, dict) or not isinstance(manifest.get("apps"), dict):
        return {"schema": 1, "apps": {}}
    return manifest


def save_manifest(manifest: dict[str, Any]) -> None:
    manifest["schema"] = 1
    manifest["updated_at"] = utc_now()
    atomic_write_json(MANIFEST_PATH, manifest)


def save_catalogs(catalog: dict[str, list[dict[str, Any]]]) -> None:
    for path in CATALOG_PATHS:
        atomic_write_json(path, catalog)


def iter_apps(catalog):
    for category, apps in catalog.items():
        if not isinstance(apps, list):
            continue
        for app in apps:
            yield category, app


def app_key(category: str, app: dict[str, Any]) -> str:
    return f"{category}/{app['File']}"


CACHE_PROFILES = ("curated", "winget", "full-offline")
TOOLKIT_CACHE_IDS = frozenset(
    {
        "TechPowerUp.GPU-Z",
        "GlennDelahoy.SnappyDriverInstallerOrigin",
    }
)


def curated_ids() -> set[str]:
    """Winget IDs explicitly selected for local caching."""

    try:
        data = json.loads(CURATED_PATH.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return set(TOOLKIT_CACHE_IDS)
    cache = data.get("cache") or []
    return {str(item) for item in cache if str(item).strip()} | set(TOOLKIT_CACHE_IDS)


def is_mirrored(app: dict[str, Any]) -> bool:
    """True when the app is downloaded into the local installer depot.

    Catalog-only apps carry ``Cache: false`` and are installed through winget
    on the client.  Older catalogs have no flag, so they default to mirrored.
    """

    return bool(app.get("Cache", True))


def set_cache_profile(catalog: dict[str, list[dict[str, Any]]], profile: str) -> None:
    """Rewrite the ``Cache`` flags for one of the supported profiles.

    curated     - hand-tuned apps plus the catalog/curated.json winget subset.
    winget      - no local installers; every app is installed through winget.
    full-offline- every app with a mirrorable installer is cached locally;
                  msstore and unresolved entries stay winget-only.
    """

    normalized = profile.strip().casefold()
    if normalized not in CACHE_PROFILES:
        raise AppstoreError(
            "unknown cache profile %r (choose from %s)"
            % (profile, ", ".join(CACHE_PROFILES))
        )

    selected = curated_ids()
    for category, app in iter_apps(catalog):
        winget_id = str(app.get("WingetId") or "")
        is_store = winget_id.casefold().startswith("msstore:")

        if normalized == "curated":
            app["Cache"] = app.get("Source") != "winget" or winget_id in selected
            continue

        if normalized == "winget":
            app["Cache"] = False
            continue

        # full-offline: give catalog-only entries the winget resolver metadata
        # they need, then cache everything that can produce a download URL.
        if not app.get("Latest") and winget_id and not is_store:
            app["Latest"] = {"Kind": "winget", "Id": winget_id}
        resolvable = bool(app.get("Latest")) and not is_store
        app["Cache"] = resolvable


def reconcile_cache(catalog: dict[str, list[dict[str, Any]]], profile: str) -> dict[str, int]:
    """After a download, keep ``Cache`` only for files that actually exist.

    The curated selection is derived from ``Source`` and ``curated.json``, so a
    failed download can safely clear ``Cache``; running the curated profile
    again re-arms it for the next attempt.
    """

    normalized = profile.strip().casefold()
    selected = curated_ids()
    present = 0
    missing = 0
    for category, app in iter_apps(catalog):
        winget_id = str(app.get("WingetId") or "")
        if normalized == "winget":
            app["Cache"] = False
            missing += 1
            continue
        if normalized == "curated":
            wanted = app.get("Source") != "winget" or winget_id in selected
        else:
            wanted = bool(app.get("Latest")) and not winget_id.casefold().startswith("msstore:")
        if not wanted:
            app["Cache"] = False
            continue
        key = app_key(category, app)
        live = APPS_ROOT / key
        if live.is_file() and live.stat().st_size >= MIN_INSTALLER_SIZE:
            app["Cache"] = True
            present += 1
        else:
            app["Cache"] = False
            missing += 1
    return {"present": present, "missing": missing}


def find_app(catalog, needle: str) -> tuple[str, dict[str, Any]]:
    folded = needle.casefold()
    matches: list[tuple[str, dict[str, Any]]] = []
    for category, app in iter_apps(catalog):
        key = app_key(category, app)
        candidates = {
            key.casefold(),
            app["File"].casefold(),
            app["Name"].casefold(),
            Path(app["File"]).stem.casefold(),
        }
        if folded in candidates:
            matches.append((key, app))
    if not matches:
        raise AppstoreError(f"application not found: {needle}")
    if len(matches) > 1:
        names = ", ".join(key for key, _ in matches)
        raise AppstoreError(f"ambiguous application {needle!r}: {names}")
    return matches[0]


def _split_values(values: Iterable[str] | None) -> set[str]:
    result: set[str] = set()
    for value in values or []:
        for part in value.split(","):
            part = part.strip()
            if part:
                result.add(part.casefold())
    return result


def select_apps(
    catalog,
    only: Iterable[str] | None = None,
    apps: Iterable[str] | None = None,
) -> list[tuple[str, dict[str, Any]]]:
    only_set = _split_values(only)
    app_set = _split_values(apps)
    selected: list[tuple[str, dict[str, Any]]] = []
    for category, app in iter_apps(catalog):
        key = app_key(category, app)
        if only_set and category.casefold() not in only_set:
            continue
        if app_set:
            candidates = {
                key.casefold(),
                app["File"].casefold(),
                app["Name"].casefold(),
                Path(app["File"]).stem.casefold(),
            }
            if not (candidates & app_set):
                continue
        selected.append((category, app))
    if app_set and not selected:
        raise AppstoreError(f"no applications matched: {', '.join(sorted(app_set))}")
    if only_set and not selected:
        raise AppstoreError(f"no categories matched: {', '.join(sorted(only_set))}")
    return selected


def version_from_url(app: dict[str, Any]) -> str | None:
    kind = (app.get("Latest") or {}).get("Kind", "static")
    url = app.get("Url") or ""
    match = None
    if kind == "github":
        match = re.search(r"/download/([^/]+)/", url)
    elif kind == "node-lts":
        match = re.search(r"/dist/v([\d.]+)/", url)
    elif kind == "python":
        match = re.search(r"/python/([\d.]+)/", url)
    elif kind == "7zip":
        match = re.search(r"7z(\d+)-x64", url)
        if match:
            digits = match.group(1)
            return f"{digits[:2]}.{digits[2:]}" if len(digits) == 4 else digits
    elif kind == "winrar":
        match = re.search(r"winrar-x64-(\d+)\.exe", url)
        if match:
            digits = match.group(1)
            return f"{digits[0]}.{digits[1:]}" if len(digits) > 1 else digits
    elif kind == "vlc":
        match = re.search(r"vlc-([\d.]+)-win64", url)
    elif kind == "slack":
        match = re.search(r"/x64/([\d.]+)/", url)
    elif kind == "libreoffice":
        match = re.search(r"LibreOffice_([\d.]+)_Win", url)
    elif kind == "static":
        pattern = (app.get("Latest") or {}).get("VersionRegex")
        if pattern:
            match = re.search(pattern, url)
    if match:
        return match.group(1)
    return None


# ---------------------------------------------------------------------------
# Version resolvers
# ---------------------------------------------------------------------------


def resolve_app(app: dict[str, Any], refresh: bool = False) -> Resolution:
    latest = app.get("Latest") or {}
    kind = latest.get("Kind")
    if not kind:
        # Catalog entries generated from winget have only WingetId; the
        # full-offline profile may also encounter hand-written entries without
        # a Latest block.
        winget_id = str(app.get("WingetId") or "")
        if app.get("Type") == "manual":
            kind = "manual"
        elif winget_id and not winget_id.casefold().startswith("msstore:"):
            kind = "winget"
        elif app.get("Url"):
            kind = "static"
        else:
            kind = "static"
    try:
        if kind == "static":
            return _resolve_static(app)
        if kind == "github":
            return _resolve_github(app, refresh)
        if kind == "edge":
            return _resolve_edge(app, refresh)
        if kind == "node-lts":
            return _resolve_node(app, refresh)
        if kind == "python":
            return _resolve_python(app, refresh)
        if kind == "7zip":
            return _resolve_7zip(app, refresh)
        if kind == "winrar":
            return _resolve_winrar(app, refresh)
        if kind == "vlc":
            return _resolve_vlc(app, refresh)
        if kind == "slack":
            return _resolve_slack(app, refresh)
        if kind == "libreoffice":
            return _resolve_libreoffice(app, refresh)
        if kind == "hwinfo":
            return _resolve_hwinfo(app, refresh)
        if kind == "winget":
            return _resolve_winget(app, refresh)
        if kind == "manual":
            return Resolution(
                kind="manual",
                url=app.get("Url", ""),
                version=version_from_url(app),
            )
        raise AppstoreError(f"unsupported Latest.Kind {kind!r}")
    except Exception as exc:  # noqa: BLE001 - surfaced in status
        return Resolution(
            kind=kind,
            url=app.get("Url", ""),
            error=str(exc),
        )


def _resolve_static(app: dict[str, Any]) -> Resolution:
    url = app["Url"]
    final_url, headers = head_url(url)
    size_value = headers.get("content-length")
    size = int(size_value) if size_value and size_value.isdigit() else None
    version = None
    pattern = (app.get("Latest") or {}).get("VersionRegex")
    if pattern:
        match = re.search(pattern, final_url)
        if match:
            version = match.group(1)
    return Resolution(
        kind="static",
        url=url,
        final_url=final_url,
        etag=headers.get("etag"),
        last_modified=headers.get("last-modified"),
        size=size,
        version=version,
    )


def _resolve_winget(app: dict[str, Any], refresh: bool) -> Resolution:
    """Resolve a catalog-only app through its winget installer manifest."""

    try:
        from winget_resolver import ResolveError, resolve_installer
    except ImportError as exc:  # pragma: no cover - repo layout problem
        raise AppstoreError(f"winget resolver unavailable: {exc}") from exc

    latest = app.get("Latest") or {}
    package_id = str(latest.get("Id") or app.get("WingetId") or "").strip()
    if not package_id:
        raise AppstoreError("catalog entry has no winget package id")
    if package_id.casefold().startswith("msstore:"):
        raise AppstoreError("msstore packages cannot be mirrored locally")

    try:
        data = resolve_installer(
            package_id,
            arch=str(latest.get("Arch") or "x64"),
            refresh=refresh,
        )
    except ResolveError as exc:
        raise AppstoreError(str(exc)) from exc

    installer = data.get("installer") or {}
    url = str(installer.get("url") or "")
    if not url:
        raise AppstoreError(f"winget manifest for {package_id} has no download URL")
    return Resolution(
        kind="winget",
        url=url,
        version=data.get("version"),
        final_url=url,
        sha256=installer.get("sha256"),
        installer_type=data.get("type"),
        args=data.get("args"),
        portable=bool(data.get("portable")),
    )


def _resolve_github(app: dict[str, Any], refresh: bool) -> Resolution:
    latest = app["Latest"]
    repo = latest["Repo"]
    pattern = re.compile(latest["Asset"])
    headers = dict(GITHUB_HEADERS)
    token = os.environ.get("GITHUB_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = fetch_json(
        f"https://api.github.com/repos/{repo}/releases/latest",
        ttl=3600,
        headers=headers,
        refresh=refresh,
    )
    for asset in data.get("assets") or []:
        name = asset.get("name", "")
        if not pattern.search(name):
            continue
        digest = (asset.get("digest") or "").lower()
        sha = None
        if digest.startswith("sha256:"):
            sha = digest.split(":", 1)[1]
        return Resolution(
            kind="github",
            url=asset["browser_download_url"],
            final_url=asset["browser_download_url"],
            version=data.get("tag_name"),
            size=asset.get("size"),
            sha256=sha,
        )
    raise AppstoreError(
        f"no asset matching {pattern.pattern!r} in {repo} {data.get('tag_name')}"
    )


def _resolve_edge(app: dict[str, Any], refresh: bool) -> Resolution:
    data = fetch_json(EDGE_PRODUCTS_URL, ttl=3600, refresh=refresh)
    candidates: list[tuple[str, dict[str, Any], dict[str, Any]]] = []
    for product in data:
        if product.get("Product") != "Stable":
            continue
        for release in product.get("Releases") or []:
            if release.get("Platform") != "Windows" or release.get("Architecture") != "x64":
                continue
            for artifact in release.get("Artifacts") or []:
                location = artifact.get("Location") or ""
                if (
                    artifact.get("ArtifactName") == "msi"
                    and location.endswith("MicrosoftEdgeEnterpriseX64.msi")
                ):
                    candidates.append(
                        (release.get("PublishedTime") or "", release, artifact)
                    )
    if not candidates:
        raise AppstoreError("Edge enterprise API returned no Windows x64 MSI")
    candidates.sort(key=lambda item: item[0], reverse=True)
    _, release, artifact = candidates[0]
    sha = (artifact.get("Hash") or "").lower() or None
    return Resolution(
        kind="edge",
        url=artifact["Location"],
        final_url=artifact["Location"],
        version=release.get("ProductVersion"),
        size=artifact.get("SizeInBytes"),
        sha256=sha,
    )


def _resolve_node(app: dict[str, Any], refresh: bool) -> Resolution:
    data = fetch_json(NODE_INDEX_URL, ttl=3600, refresh=refresh)
    release = None
    for item in data:
        if item.get("lts") and re.match(r"^v\d+\.\d+\.\d+$", item.get("version", "")):
            release = item
            break
    if release is None:
        raise AppstoreError("no Node.js LTS release found")
    version = release["version"].lstrip("v")
    filename = f"node-v{version}-x64.msi"
    sha = None
    try:
        sums = fetch_text(
            f"https://nodejs.org/dist/v{version}/SHASUMS256.txt",
            ttl=86400,
            refresh=refresh,
        )
        for line in sums.splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[1] == filename:
                if re.fullmatch(r"[0-9a-fA-F]{64}", parts[0]):
                    sha = parts[0].lower()
                break
    except Exception as exc:  # noqa: BLE001 - hash is optional
        log.warning("Node.js checksum unavailable for %s: %s", version, exc)
    return Resolution(
        kind="node-lts",
        url=f"https://nodejs.org/dist/v{version}/{filename}",
        final_url=f"https://nodejs.org/dist/v{version}/{filename}",
        version=version,
        sha256=sha,
    )


def _resolve_python(app: dict[str, Any], refresh: bool) -> Resolution:
    data = fetch_json(PYTHON_RELEASES_URL, ttl=86400, refresh=refresh)
    candidates: list[tuple[tuple[int, ...], str]] = []
    for release in data:
        match = re.match(r"^Python (3\.\d+\.\d+)$", release.get("name", ""))
        if match and release.get("is_latest"):
            candidates.append((version_tuple(match.group(1)), match.group(1)))
    if not candidates:
        for release in data:
            match = re.match(r"^Python (3\.\d+\.\d+)$", release.get("name", ""))
            if match:
                candidates.append((version_tuple(match.group(1)), match.group(1)))
    if not candidates:
        raise AppstoreError("no Python 3 release found")
    version = max(candidates)[1]
    filename = f"python-{version}-amd64.exe"
    return Resolution(
        kind="python",
        url=f"https://www.python.org/ftp/python/{version}/{filename}",
        final_url=f"https://www.python.org/ftp/python/{version}/{filename}",
        version=version,
    )


def _resolve_7zip(app: dict[str, Any], refresh: bool) -> Resolution:
    page = fetch_text(SEVENZIP_PAGE, ttl=3600, refresh=refresh)
    matches = re.findall(r"(7z(\d{4})-x64\.exe)", page)
    if not matches:
        raise AppstoreError("no 7-Zip x64 installer found on download page")
    filename, digits = max(matches, key=lambda item: int(item[1]))
    version = f"{digits[:2]}.{digits[2:]}"
    return Resolution(
        kind="7zip",
        url=f"https://www.7-zip.org/a/{filename}",
        final_url=f"https://www.7-zip.org/a/{filename}",
        version=version,
    )


def _resolve_winrar(app: dict[str, Any], refresh: bool) -> Resolution:
    page = fetch_text(WINRAR_DOWNLOAD_PAGE, ttl=3600, refresh=refresh)
    matches = re.findall(r"(winrar-x64-(\d+)\.exe)", page)
    if not matches:
        raise AppstoreError("no WinRAR x64 installer found on download page")
    filename, digits = max(matches, key=lambda item: int(item[1]))
    version = f"{digits[0]}.{digits[1:]}" if len(digits) > 1 else digits
    return Resolution(
        kind="winrar",
        url=f"https://www.rarlab.com/rar/{filename}",
        final_url=f"https://www.rarlab.com/rar/{filename}",
        version=version,
    )


def _resolve_vlc(app: dict[str, Any], refresh: bool) -> Resolution:
    listing = fetch_text(VLC_LAST_WIN64, ttl=3600, refresh=refresh)
    matches = re.findall(r"(vlc-([\d.]+)-win64\.msi)", listing)
    if not matches:
        raise AppstoreError("no VLC win64 MSI found")
    filename, version = max(matches, key=lambda item: version_tuple(item[1]))
    url = f"{VLC_LAST_WIN64}{filename}"
    sha = None
    try:
        checksum = fetch_text(f"{url}.sha256", ttl=86400, refresh=refresh)
        token = checksum.strip().split()[0] if checksum.strip() else ""
        if re.fullmatch(r"[0-9a-fA-F]{64}", token):
            sha = token.lower()
    except Exception as exc:  # noqa: BLE001 - hash is optional
        log.warning("VLC checksum unavailable for %s: %s", version, exc)
    return Resolution(
        kind="vlc",
        url=url,
        final_url=url,
        version=version,
        sha256=sha,
    )


def _resolve_slack(app: dict[str, Any], refresh: bool) -> Resolution:
    data = fetch_json(SLACK_LATEST_URL, ttl=3600, refresh=refresh)
    if not data.get("ok"):
        raise AppstoreError(f"Slack release API error: {data.get('error', data)}")
    return Resolution(
        kind="slack",
        url=data["download_url"],
        final_url=data["download_url"],
        version=data.get("version"),
    )


def _resolve_libreoffice(app: dict[str, Any], refresh: bool) -> Resolution:
    page = fetch_text(LIBREOFFICE_STABLE_INDEX, ttl=3600, refresh=refresh)
    versions = set(re.findall(r'href="(\d+\.\d+\.\d+)/"', page))
    if not versions:
        raise AppstoreError("no LibreOffice stable release found on mirror index")
    version = max(versions, key=version_tuple)
    filename = f"LibreOffice_{version}_Win_x86-64.msi"
    url = f"{LIBREOFFICE_STABLE_INDEX}{version}/win/x86_64/{filename}"
    sha = None
    try:
        checksum = fetch_text(f"{url}.sha256", ttl=86400, refresh=refresh)
        token = checksum.strip().split()[0] if checksum.strip() else ""
        if re.fullmatch(r"[0-9a-fA-F]{64}", token):
            sha = token.lower()
    except Exception as exc:  # noqa: BLE001 - hash is optional
        log.warning("LibreOffice checksum unavailable for %s: %s", version, exc)
    return Resolution(
        kind="libreoffice",
        url=url,
        final_url=url,
        version=version,
        sha256=sha,
    )


def _resolve_hwinfo(app: dict[str, Any], refresh: bool) -> Resolution:
    """HWiNFO ships a versioned filename and deletes old builds.

    The winget manifest can lag behind the vendor, leaving a 404.  Read the
    official download page and use the highest build number it advertises.
    """

    page = fetch_text("https://www.hwinfo.com/download/", ttl=3600, refresh=refresh)
    builds = {int(value) for value in re.findall(r"hwi64_(\d+)\.exe", page)}
    if not builds:
        raise AppstoreError("no hwi64 build found on the HWiNFO download page")
    build = max(builds)
    major, minor = divmod(build, 100)
    version = f"{major}.{minor:02d}"
    url = f"https://www.hwinfo.com/files/hwi64_{build}.exe"
    return Resolution(kind="hwinfo", url=url, final_url=url, version=version)


# ---------------------------------------------------------------------------
# Signature verification
# ---------------------------------------------------------------------------


def _docker_available() -> bool:
    return shutil.which("docker") is not None


def _image_available() -> bool:
    try:
        result = subprocess.run(
            ["docker", "image", "inspect", SIGNATURE_IMAGE],
            capture_output=True,
            timeout=30,
            check=False,
        )
        return result.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def _dn_unescape(value: str) -> str:
    return re.sub(r"\\(.)", r"\1", value)


def parse_dn(subject: str | None) -> dict[str, str]:
    result: dict[str, str] = {}
    if not subject:
        return result
    for match in re.finditer(r"/([A-Za-z][A-Za-z0-9]*)=((?:\\.|[^/])*)", subject):
        key = match.group(1).upper()
        result.setdefault(key, _dn_unescape(match.group(2)).strip())
    return result


def extract_signer_subject(output: str) -> str | None:
    match = re.search(
        r"Signer's certificate:.*?Subject:\s*([^\r\n]+)",
        output,
        flags=re.DOTALL,
    )
    return match.group(1).strip() if match else None


def publisher_matches(subject: str | None, expected: str | Iterable[str] | None) -> bool:
    if not expected:
        return True
    fields = parse_dn(subject)
    values = [fields.get("O", ""), fields.get("CN", "")]
    if isinstance(expected, str):
        wanted = [expected]
    else:
        wanted = list(expected)
    return any(
        normalize_space(value) == normalize_space(candidate)
        for value in values
        for candidate in wanted
        if value
    )


def verify_file(path: Path, spec: dict[str, Any] | None) -> VerifyResult:
    spec = spec or {}
    mode = (spec.get("Signature") or "required").casefold()
    # Staged downloads keep a ".part" suffix until they are promoted, so look
    # through it when deciding whether this is an archive type.
    suffix = path.suffix.casefold()
    if suffix == ".part":
        suffix = path.with_suffix("").suffix.casefold()
    if mode == "none" and suffix in {
        ".zip",
        ".msix",
        ".msixbundle",
        ".appx",
        ".appxbundle",
        ".iso",
    }:
        # Archives and disc images are not Authenticode-signed.  MSIX carries
        # an AppX signature that Windows enforces at install time; ZIP and ISO
        # integrity is covered by the SHA-256 recorded by the store engine.
        return VerifyResult(
            True,
            unsigned=True,
            output="archive or disc image type; integrity checked by SHA-256",
        )
    if not _docker_available():
        return VerifyResult(False, error="docker is not available")
    if not _image_available():
        return VerifyResult(
            False,
            error=(
                f"signature image {SIGNATURE_IMAGE} is missing; rebuild it with "
                "docker/osslsigncode.Dockerfile"
            ),
        )
    command = [
        "docker",
        "run",
        "--rm",
        "--network",
        "none",
        "-v",
        f"{path}:/data/file:ro",
        SIGNATURE_IMAGE,
        "verify",
        "-in",
        "/data/file",
        "-ignore-crl",
    ]
    try:
        result = subprocess.run(
            command,
            capture_output=True,
            text=True,
            timeout=600,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return VerifyResult(False, error=f"osslsigncode failed to run: {exc}")
    output = (result.stdout or "") + (result.stderr or "")
    unsigned = "No signature found" in output
    subject = extract_signer_subject(output)
    fields = parse_dn(subject)
    publisher = fields.get("O") or fields.get("CN")

    if unsigned:
        if mode == "none":
            return VerifyResult(
                True,
                publisher=None,
                subject=subject,
                unsigned=True,
                output=output,
            )
        return VerifyResult(
            False,
            publisher=None,
            subject=subject,
            error="installer is unsigned",
            unsigned=True,
            output=output,
        )

    signature_ok = result.returncode == 0 and "Signature verification: ok" in output
    timestamp_ok = "Timestamp Server Signature verification: ok" in output
    if not signature_ok:
        tail = "\n".join(output.strip().splitlines()[-8:])
        return VerifyResult(
            False,
            publisher=publisher,
            subject=subject,
            error=f"signature verification failed: {tail}",
            output=output,
        )
    if not timestamp_ok:
        return VerifyResult(
            False,
            publisher=publisher,
            subject=subject,
            error="signature has no verified timestamp",
            output=output,
        )
    if not publisher_matches(subject, spec.get("Publisher")):
        expected = spec.get("Publisher")
        return VerifyResult(
            False,
            publisher=publisher,
            subject=subject,
            error=f"publisher mismatch: expected {expected!r}, got {subject!r}",
            output=output,
        )
    return VerifyResult(
        True,
        publisher=publisher,
        subject=subject,
        output=output,
    )


def audit_live(app: dict[str, Any], key: str, entry: dict[str, Any] | None):
    """Check on-disk hash and signature; returns (ok, sha, verify, error)."""
    live = APPS_ROOT / key
    if not live.exists() or live.stat().st_size < MIN_INSTALLER_SIZE:
        return False, None, None, "installer is missing"
    digest = sha256_file(live)
    if entry and entry.get("sha256") and digest != entry["sha256"]:
        return (
            False,
            digest,
            None,
            f"sha256 mismatch (on disk {digest[:12]}..., manifest {entry['sha256'][:12]}...)",
        )
    verify = verify_file(live, app.get("Verify"))
    if not verify.ok:
        return False, digest, verify, verify.error or "signature verification failed"
    return True, digest, verify, None


# ---------------------------------------------------------------------------
# Evaluation
# ---------------------------------------------------------------------------


def evaluate(app: dict[str, Any], key: str, resolution: Resolution, manifest) -> Evaluation:
    live = APPS_ROOT / key
    if resolution.error:
        return Evaluation("error", False, resolution.error, resolution)
    if not live.exists() or live.stat().st_size < MIN_INSTALLER_SIZE:
        return Evaluation("missing", True, "installer missing or truncated", resolution)

    entry = (manifest.get("apps") or {}).get(key) or {}
    if not entry:
        return Evaluation("update", True, "no manifest entry", resolution)

    if entry.get("size") and live.stat().st_size != entry["size"]:
        return Evaluation(
            "modified",
            True,
            f"local size {live.stat().st_size} != manifest {entry['size']}",
            resolution,
        )

    kind = (app.get("Latest") or {}).get("Kind", "static")
    if kind in VERSIONED_KINDS or kind == "manual":
        if app.get("Url") != resolution.url:
            old = version_from_url(app) or entry.get("version") or "?"
            return Evaluation(
                "update",
                True,
                f"{old} -> {resolution.version or '?'}",
                resolution,
            )
        if (
            resolution.version
            and entry.get("version")
            and resolution.version != entry["version"]
        ):
            return Evaluation(
                "update",
                True,
                f"{entry['version']} -> {resolution.version}",
                resolution,
            )
        if (
            resolution.sha256
            and entry.get("sha256")
            and resolution.sha256.lower() != entry["sha256"].lower()
        ):
            return Evaluation("update", True, "upstream hash changed", resolution)
        return Evaluation("current", False, resolution.version or "current", resolution)

    # Static endpoints: compare redirect target and/or HTTP validators.
    if entry.get("force_check") or entry.get("baseline"):
        return Evaluation("update", True, "first-run hash check", resolution)

    reasons: list[str] = []
    if (
        resolution.final_url
        and entry.get("final_url")
        and resolution.final_url != entry["final_url"]
    ):
        reasons.append("redirect target changed")
    # ETag is the stronger validator; some CDNs (notably Google's Chrome
    # download tag service) alternate Last-Modified values between edge nodes
    # for byte-identical files.  Only fall back to Last-Modified when an ETag
    # is unavailable on either side.
    if resolution.etag and entry.get("etag"):
        if resolution.etag != entry["etag"]:
            reasons.append("ETag changed")
    elif (
        resolution.last_modified
        and entry.get("last_modified")
        and resolution.last_modified != entry["last_modified"]
    ):
        reasons.append("Last-Modified changed")
    if (
        resolution.size
        and entry.get("remote_size")
        and resolution.size != entry["remote_size"]
    ):
        reasons.append("remote size changed")
    if reasons:
        return Evaluation("update", True, ", ".join(reasons), resolution)

    if not any(
        entry.get(name)
        for name in ("etag", "last_modified", "final_url", "remote_size")
    ):
        return Evaluation("update", True, "no remote validators", resolution)
    return Evaluation("current", False, resolution.version or "current", resolution)


def with_manual_status(evaluation: Evaluation, app: dict[str, Any]) -> Evaluation:
    if app.get("AutoUpdate", True):
        return evaluation
    if evaluation.status in ("missing",):
        return Evaluation(
            "missing",
            True,
            evaluation.detail + " (auto-update disabled)",
            evaluation.resolution,
        )
    if evaluation.status in ("error",):
        return evaluation
    if evaluation.update_available:
        return Evaluation(
            "manual",
            True,
            evaluation.detail + " (auto-update disabled)",
            evaluation.resolution,
        )
    return Evaluation(
        "manual",
        False,
        "current (auto-update disabled)",
        evaluation.resolution,
    )


# ---------------------------------------------------------------------------
# Download / promotion
# ---------------------------------------------------------------------------


def magic_ok(path: Path, installer_type: str) -> bool:
    with path.open("rb") as handle:
        head = handle.read(8)
    kind = installer_type.casefold()
    if kind == "msi":
        return head.startswith(b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1")
    if kind in ("zip", "msix", "appx"):
        # MSIX/AppX packages are ZIP containers; accept an empty archive too.
        return head.startswith((b"PK\x03\x04", b"PK\x05\x06", b"PK\x07\x08"))
    if kind in ("iso", "img"):
        # ISO 9660 and UDF volume descriptors live at sector 16 (offset 0x8001).
        with path.open("rb") as handle:
            handle.seek(0x8001)
            marker = handle.read(5)
        return marker in (b"CD001", b"BEA01", b"NSR02", b"NSR03")
    return head.startswith(b"MZ")


def _download_once(
    url: str,
    destination: Path,
    expected_size: int | None,
    expected_sha: str | None,
) -> tuple[Path, str, int]:
    destination.parent.mkdir(parents=True, exist_ok=True)
    tmp = destination.with_name(destination.name + ".part")
    if tmp.exists():
        tmp.unlink()

    digest = hashlib.sha256()
    total = 0
    last_percent = -10
    remote_size: int | None = None
    with _open_url(url, timeout=120) as response:
        length = response.headers.get("Content-Length")
        if length and length.isdigit():
            remote_size = int(length)
        with tmp.open("wb") as handle:
            while True:
                chunk = response.read(256 * 1024)
                if not chunk:
                    break
                handle.write(chunk)
                digest.update(chunk)
                total += len(chunk)
                if remote_size:
                    percent = int(total * 100 / remote_size)
                    if percent >= last_percent + 10:
                        log.info("    %d%% (%s / %s)", percent, format_bytes(total), format_bytes(remote_size))
                        last_percent = percent
            handle.flush()
            os.fsync(handle.fileno())

    sha = digest.hexdigest()
    if expected_size and total != expected_size:
        tmp.unlink(missing_ok=True)
        raise AppstoreError(
            f"size mismatch for {url}: got {total}, expected {expected_size}"
        )
    if expected_sha and sha != expected_sha.lower():
        tmp.unlink(missing_ok=True)
        raise AppstoreError(
            f"sha256 mismatch for {url}: got {sha}, expected {expected_sha}"
        )
    return tmp, sha, total


def download_to_staging(
    app: dict[str, Any],
    key: str,
    resolution: Resolution,
) -> tuple[Path, str, int]:
    if not resolution.url:
        raise AppstoreError("no download URL resolved")
    staged = STAGING_ROOT / key
    free = shutil.disk_usage(
        STAGING_ROOT if STAGING_ROOT.exists() else APPS_ROOT
    ).free
    if resolution.size and free < resolution.size + (512 * 1024 * 1024):
        raise AppstoreError(
            f"not enough free space: {format_bytes(free)} available, "
            f"{format_bytes(resolution.size)} needed"
        )

    last_error: Exception | None = None
    for attempt in range(1, 4):
        try:
            log.info(
                "  downloading %s (%s)",
                resolution.url,
                format_bytes(resolution.size),
            )
            tmp, sha, size = _download_once(
                resolution.url,
                staged,
                resolution.size,
                resolution.sha256,
            )
            if not magic_ok(tmp, app.get("Type", "exe")):
                tmp.unlink(missing_ok=True)
                raise AppstoreError(
                    f"downloaded file does not look like a Windows {app.get('Type', 'exe')}"
                )
            return tmp, sha, size
        except Exception as exc:  # noqa: BLE001 - retried below
            last_error = exc
            log.warning("  download attempt %d/3 failed: %s", attempt, exc)
            if attempt < 3:
                time.sleep(5 * attempt)
    raise AppstoreError(f"download failed after 3 attempts: {last_error}")


def backup_live(live: Path, key: str) -> Path:
    target_dir = BACKUP_ROOT / Path(key).parent
    target_dir.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    old_sha = sha256_file(live)[:8]
    target = target_dir / f"{live.name}.{stamp}.{old_sha}"
    shutil.copy2(live, target)
    os.chmod(target, 0o644)
    prune_backups(key)
    return target


def prune_backups(key: str) -> None:
    target_dir = BACKUP_ROOT / Path(key).parent
    if not target_dir.exists():
        return
    name = Path(key).name
    backups = sorted(
        (item for item in target_dir.glob(f"{name}.*") if item.is_file()),
        key=lambda item: item.stat().st_mtime,
    )
    for item in backups[:-KEEP_BACKUPS]:
        try:
            item.unlink()
        except OSError as exc:
            log.warning("could not prune backup %s: %s", item, exc)


def promote_file(staged: Path, live: Path) -> None:
    live.parent.mkdir(parents=True, exist_ok=True)
    try:
        same_filesystem = staged.stat().st_dev == live.parent.stat().st_dev
    except OSError:
        same_filesystem = False
    if same_filesystem:
        os.replace(staged, live)
    else:
        tmp = live.with_name(live.name + ".new")
        shutil.copy2(staged, tmp)
        os.replace(tmp, live)
        staged.unlink(missing_ok=True)
    os.chmod(live, 0o644)


def push_history(entry: dict[str, Any], old: dict[str, Any]) -> None:
    history = list(entry.get("history") or [])
    if old.get("sha256"):
        history.append(
            {
                "sha256": old.get("sha256"),
                "size": old.get("size"),
                "version": old.get("version"),
                "resolved_url": old.get("resolved_url"),
                "catalog_url": old.get("catalog_url"),
                "backup": old.get("backup"),
                "promoted_at": old.get("promoted_at"),
            }
        )
    entry["history"] = history[-HISTORY_LIMIT:]


def apply_resolution_metadata(
    entry: dict[str, Any],
    app: dict[str, Any],
    resolution: Resolution,
) -> None:
    entry["resolved_url"] = resolution.url
    entry["final_url"] = resolution.final_url or resolution.url
    entry["etag"] = resolution.etag
    entry["last_modified"] = resolution.last_modified
    entry["remote_size"] = resolution.size
    if resolution.version:
        entry["version"] = resolution.version
    entry["checked_at"] = utc_now()
    entry["baseline"] = False
    entry["force_check"] = False


def update_catalog_url(
    catalog,
    app: dict[str, Any],
    resolution: Resolution,
) -> bool:
    kind = (app.get("Latest") or {}).get("Kind", "static")
    changed = False
    if kind == "winget":
        # A winget manifest can change installer format or silent switches
        # between releases (exe -> msi, portable, ...).  Keep the stable local
        # filename, but refresh how the client installs it.
        if resolution.installer_type and app.get("Type") != resolution.installer_type:
            app["Type"] = resolution.installer_type
            changed = True
        if resolution.args is not None and app.get("Args") != resolution.args:
            app["Args"] = resolution.args
            changed = True
        if resolution.portable and app.get("Wait") is not False:
            app["Wait"] = False
            changed = True
    if kind in ("static", "manual"):
        return changed
    new_url = resolution.url
    if not new_url or new_url == app.get("Url"):
        return changed
    app["Url"] = new_url
    return True


def install_app(
    app: dict[str, Any],
    key: str,
    resolution: Resolution,
    manifest: dict[str, Any],
    catalog,
    *,
    force: bool = False,
    dry_run: bool = False,
    reason: str = "update",
) -> dict[str, Any]:
    started = time.monotonic()
    record: dict[str, Any] = {
        "file": key,
        "name": app.get("Name", Path(key).stem),
        "status": "failed",
        "detail": "",
        "old_version": version_from_url(app),
        "new_version": resolution.version,
        "url": resolution.url,
        "signature": "not-checked",
    }

    if resolution.error:
        record["detail"] = f"resolve failed: {resolution.error}"
        return record

    if dry_run:
        record["status"] = "would-update"
        record["detail"] = reason
        record["duration_seconds"] = round(time.monotonic() - started, 2)
        return record

    live = APPS_ROOT / key
    entry = (manifest.get("apps") or {}).get(key) or {}
    old_sha = entry.get("sha256")
    old_size = entry.get("size")
    old_catalog_url = app.get("Url")
    staged: Path | None = None
    try:
        staged, sha, size = download_to_staging(app, key, resolution)
        log.info("  verifying signature for %s", key)
        verify = verify_file(staged, app.get("Verify"))
        record["signature"] = "unsigned" if verify.unsigned else ("ok" if verify.ok else "failed")
        record["publisher"] = verify.publisher
        if not verify.ok:
            raise AppstoreError(verify.error or "signature verification failed")

        if live.exists() and old_sha == sha and not force:
            staged.unlink(missing_ok=True)
            staged = None
            apply_resolution_metadata(entry, app, resolution)
            manifest.setdefault("apps", {})[key] = entry
            save_manifest(manifest)
            if update_catalog_url(catalog, app, resolution):
                save_catalogs(catalog)
            record["status"] = "current"
            record["detail"] = "content unchanged; remote metadata refreshed"
            record["new_sha256"] = sha
            record["size"] = size
            record["duration_seconds"] = round(time.monotonic() - started, 2)
            return record

        if live.exists() and not old_sha:
            old_sha = sha256_file(live)
        if live.exists() and not old_size:
            old_size = live.stat().st_size

        backup = None
        if live.exists():
            log.info("  backing up %s", key)
            backup = backup_live(live, key)

        assert staged is not None
        promote_file(staged, live)
        staged = None

        history_source = {
            "sha256": old_sha,
            "size": old_size,
            "version": entry.get("version") or version_from_url(app),
            "resolved_url": entry.get("resolved_url"),
            "catalog_url": old_catalog_url,
            "backup": str(backup) if backup else None,
            "promoted_at": entry.get("promoted_at"),
        }
        new_entry: dict[str, Any] = {
            "name": app.get("Name", Path(key).stem),
            "file": key,
            "sha256": sha,
            "size": size,
            "version": resolution.version,
            "catalog_url": old_catalog_url,
            "publisher": verify.publisher,
            "signature": "unsigned" if verify.unsigned else "ok",
            "verified_at": utc_now(),
            "promoted_at": utc_now(),
            "baseline": False,
            "force_check": False,
            "history": list(entry.get("history") or []),
        }
        push_history(new_entry, history_source)
        apply_resolution_metadata(new_entry, app, resolution)
        new_entry["catalog_url"] = old_catalog_url
        manifest.setdefault("apps", {})[key] = new_entry
        save_manifest(manifest)
        if update_catalog_url(catalog, app, resolution):
            new_entry["catalog_url"] = app.get("Url")
            save_manifest(manifest)
            save_catalogs(catalog)

        record.update(
            {
                "status": "updated",
                "detail": reason,
                "old_sha256": old_sha,
                "new_sha256": sha,
                "size": size,
                "backup": str(backup) if backup else None,
                "duration_seconds": round(time.monotonic() - started, 2),
            }
        )
        return record
    except Exception as exc:  # noqa: BLE001 - surfaced in status
        if staged is not None:
            try:
                staged.unlink(missing_ok=True)
            except OSError:
                pass
        record["status"] = "failed"
        record["detail"] = str(exc)
        record["duration_seconds"] = round(time.monotonic() - started, 2)
        log.error("  %s failed: %s", key, exc)
        return record


# ---------------------------------------------------------------------------
# Status output
# ---------------------------------------------------------------------------


def make_status(
    command: str,
    records: list[dict[str, Any]],
    ok: bool,
    started_at: str,
    started_monotonic: float,
    error: str | None = None,
) -> dict[str, Any]:
    counts = Counter(record.get("status", "unknown") for record in records)
    summary = {
        "total": len(records),
        "updated": counts.get("updated", 0),
        "current": counts.get("current", 0),
        "manual": counts.get("manual", 0),
        "would_update": counts.get("would-update", 0),
        "missing": counts.get("missing", 0),
        "modified": counts.get("modified", 0),
        "winget": counts.get("winget", 0),
        "failed": counts.get("failed", 0) + counts.get("error", 0),
    }
    return {
        "schema": 1,
        "appstore_version": APPSTORE_VERSION,
        "host": socket.gethostname(),
        "command": command,
        "ok": ok and summary["failed"] == 0,
        "error": error,
        "started_at": started_at,
        "finished_at": utc_now(),
        "duration_seconds": round(time.monotonic() - started_monotonic, 1),
        "signature_image": SIGNATURE_IMAGE,
        "summary": summary,
        "apps": records,
    }


def write_status(status: dict[str, Any]) -> None:
    for path in STATUS_PATHS:
        try:
            atomic_write_json(path, status)
        except OSError as exc:
            log.error("could not write status %s: %s", path, exc)


def emit_json(data: Any) -> None:
    print(json.dumps(data, indent=2, ensure_ascii=False))


def print_table(headers: list[str], rows: list[list[str]]) -> None:
    widths = [len(header) for header in headers]
    for row in rows:
        for index, cell in enumerate(row):
            widths[index] = max(widths[index], len(cell))
    print("  ".join(header.ljust(widths[index]) for index, header in enumerate(headers)))
    for row in rows:
        print("  ".join(cell.ljust(widths[index]) for index, cell in enumerate(row)))


# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------


def cmd_check(args) -> list[dict[str, Any]]:
    catalog = load_catalog()
    manifest = load_manifest()
    selected = select_apps(catalog, args.only, args.app)
    records: list[dict[str, Any]] = []
    rows: list[list[str]] = []

    for category, app in selected:
        key = app_key(category, app)
        if not is_mirrored(app):
            record = {
                "file": key,
                "name": app.get("Name"),
                "status": "winget",
                "update_available": False,
                "auto_update": False,
                "detail": "not mirrored; installed through winget",
                "current_version": None,
                "latest_version": None,
                "url": None,
                "error": None,
            }
            records.append(record)
            rows.append(["WINGET", key, "-", "-", record["detail"]])
            continue
        resolution = resolve_app(app, refresh=args.refresh)
        evaluation = with_manual_status(
            evaluate(app, key, resolution, manifest),
            app,
        )
        record = {
            "file": key,
            "name": app.get("Name"),
            "status": evaluation.status,
            "update_available": evaluation.update_available,
            "auto_update": app.get("AutoUpdate", True),
            "detail": evaluation.detail,
            "current_version": version_from_url(app)
            or ((manifest.get("apps") or {}).get(key) or {}).get("version"),
            "latest_version": resolution.version,
            "url": resolution.url or app.get("Url"),
            "error": resolution.error,
        }
        if args.signatures:
            ok, digest, verify, audit_error = audit_live(
                app,
                key,
                (manifest.get("apps") or {}).get(key),
            )
            record["signature"] = (
                "missing"
                if verify is None and digest is None
                else ("unsigned" if verify and verify.unsigned else ("ok" if ok else "failed"))
            )
            record["publisher"] = verify.publisher if verify else None
            record["signature_error"] = audit_error
            if not ok:
                record["status"] = "error"
                record["detail"] = audit_error or "integrity check failed"
        records.append(record)
        rows.append(
            [
                record["status"],
                key,
                str(record.get("current_version") or "?"),
                str(record.get("latest_version") or "?"),
                record.get("detail") or "",
            ]
        )

    if args.json:
        emit_json(
            {
                "command": "check",
                "host": socket.gethostname(),
                "checked_at": utc_now(),
                "apps": records,
            }
        )
    else:
        print_table(["STATUS", "APP", "CURRENT", "LATEST", "NOTE"], rows)
    return records


def cmd_verify(args) -> list[dict[str, Any]]:
    catalog = load_catalog()
    manifest = load_manifest()
    selected = select_apps(catalog, args.only, args.app)
    records: list[dict[str, Any]] = []
    rows: list[list[str]] = []

    for category, app in selected:
        key = app_key(category, app)
        if not is_mirrored(app):
            record = {
                "file": key,
                "name": app.get("Name"),
                "status": "winget",
                "signature": "not-checked",
                "detail": "not mirrored; installed through winget",
            }
            records.append(record)
            rows.append(["WINGET", key, "-", "installs through winget"])
            continue
        live = APPS_ROOT / key
        entry = (manifest.get("apps") or {}).get(key) or {}
        if not live.exists():
            record = {
                "file": key,
                "name": app.get("Name"),
                "status": "failed",
                "error": "installer is missing",
            }
            records.append(record)
            rows.append(["FAILED", key, "missing", ""])
            continue
        verify = verify_file(live, app.get("Verify"))
        digest = sha256_file(live)
        hash_ok = True
        if args.hashes and entry.get("sha256"):
            hash_ok = digest == entry["sha256"]
        ok = verify.ok and hash_ok
        record = {
            "file": key,
            "name": app.get("Name"),
            "status": "ok" if ok else "failed",
            "signature": "unsigned" if verify.unsigned else ("ok" if verify.ok else "failed"),
            "publisher": verify.publisher,
            "subject": verify.subject,
            "sha256": digest,
            "manifest_sha256": entry.get("sha256"),
            "hash_ok": hash_ok,
            "error": verify.error if not verify.ok else (None if hash_ok else "sha256 mismatch"),
        }
        records.append(record)
        rows.append(
            [
                "OK" if ok else "FAILED",
                key,
                "unsigned" if verify.unsigned else (verify.publisher or "?"),
                record.get("error") or ("hash ok" if args.hashes else ""),
            ]
        )

    if args.json:
        emit_json({"command": "verify", "verified_at": utc_now(), "apps": records})
    else:
        print_table(["RESULT", "APP", "PUBLISHER", "NOTE"], rows)
    return records


def cmd_baseline(args) -> list[dict[str, Any]]:
    catalog = load_catalog()
    manifest = {"schema": 1, "created_at": utc_now(), "apps": {}}
    records: list[dict[str, Any]] = []
    rows: list[list[str]] = []

    for category, app in iter_apps(catalog):
        key = app_key(category, app)
        if not is_mirrored(app):
            records.append(
                {
                    "file": key,
                    "name": app.get("Name"),
                    "status": "winget",
                    "detail": "not mirrored; installed through winget",
                }
            )
            rows.append(["WINGET", key, "not mirrored"])
            continue
        live = APPS_ROOT / key
        record = {
            "file": key,
            "name": app.get("Name"),
            "status": "failed",
            "detail": "",
        }
        if not live.exists() or live.stat().st_size < MIN_INSTALLER_SIZE:
            record["detail"] = "installer missing or truncated"
            records.append(record)
            rows.append(["MISSING", key, record["detail"]])
            continue
        try:
            digest = sha256_file(live)
            size = live.stat().st_size
            verify = (
                VerifyResult(True)
                if args.no_signatures
                else verify_file(live, app.get("Verify"))
            )
            if not verify.ok:
                raise AppstoreError(verify.error or "signature verification failed")
            resolution = None
            if not args.no_network:
                resolution = resolve_app(app, refresh=args.refresh)
            entry = {
                "name": app.get("Name"),
                "file": key,
                "sha256": digest,
                "size": size,
                "version": version_from_url(app),
                "catalog_url": app.get("Url"),
                "resolved_url": None,
                "final_url": None,
                "etag": None,
                "last_modified": None,
                "remote_size": None,
                "publisher": verify.publisher,
                "signature": "unsigned" if verify.unsigned else "ok",
                "verified_at": utc_now(),
                "promoted_at": datetime.fromtimestamp(
                    live.stat().st_mtime, timezone.utc
                ).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
                "baseline": True,
                "force_check": (app.get("Latest") or {}).get("Kind", "static")
                not in VERSIONED_KINDS,
                "history": [],
            }
            manifest["apps"][key] = entry
            record["status"] = "ok"
            record["detail"] = (
                f"{format_bytes(size)}, "
                f"{'unsigned' if verify.unsigned else (verify.publisher or 'signed')}"
            )
            if resolution and resolution.error:
                record["detail"] += f"; resolve warning: {resolution.error}"
            rows.append(["OK", key, record["detail"]])
        except Exception as exc:  # noqa: BLE001 - surfaced in status
            record["detail"] = str(exc)
            rows.append(["FAILED", key, record["detail"]])
        records.append(record)

    save_manifest(manifest)
    if args.json:
        emit_json(manifest)
    else:
        print_table(["RESULT", "APP", "DETAIL"], rows)
        print(f"\nManifest written to {MANIFEST_PATH}")
    return records


def cmd_download(args) -> list[dict[str, Any]]:
    catalog = load_catalog()
    manifest = load_manifest()
    selected = select_apps(catalog, args.only, args.app)
    records: list[dict[str, Any]] = []

    for category, app in selected:
        key = app_key(category, app)
        if not is_mirrored(app):
            records.append(
                {
                    "file": key,
                    "name": app.get("Name"),
                    "status": "winget",
                    "detail": "not mirrored; installed through winget",
                }
            )
            log.info("[WINGET] %s (catalog-only)", key)
            continue
        live = APPS_ROOT / key
        if (
            not args.force
            and live.exists()
            and live.stat().st_size >= MIN_INSTALLER_SIZE
        ):
            records.append(
                {
                    "file": key,
                    "name": app.get("Name"),
                    "status": "current",
                    "detail": "already present",
                }
            )
            log.info("[SKIP] %s (already present)", key)
            continue
        resolution = resolve_app(app, refresh=args.refresh)
        record = install_app(
            app,
            key,
            resolution,
            manifest,
            catalog,
            force=args.force,
            dry_run=False,
            reason="download",
        )
        records.append(record)
        log.info("[%-6s] %s: %s", record["status"].upper(), key, record["detail"])
    return records


def cmd_update(args) -> list[dict[str, Any]]:
    catalog = load_catalog()
    manifest = load_manifest()
    selected = select_apps(catalog, args.only, args.app)
    dry_run = not args.apply
    records: list[dict[str, Any]] = []

    for category, app in selected:
        key = app_key(category, app)
        if not is_mirrored(app):
            records.append(
                {
                    "file": key,
                    "name": app.get("Name"),
                    "status": "winget",
                    "detail": "not mirrored; installed through winget",
                    "auto_update": False,
                }
            )
            log.info("[WINGET] %s (catalog-only)", key)
            continue
        auto_update = app.get("AutoUpdate", True)
        if not auto_update and not args.include_manual:
            records.append(
                {
                    "file": key,
                    "name": app.get("Name"),
                    "status": "manual",
                    "detail": "auto-update disabled",
                    "auto_update": False,
                }
            )
            log.info("[MANUAL] %s", key)
            continue

        resolution = resolve_app(app, refresh=args.refresh)
        evaluation = evaluate(app, key, resolution, manifest)
        evaluation = with_manual_status(evaluation, app)
        entry = (manifest.get("apps") or {}).get(key) or {}

        if evaluation.status == "current" and not args.force:
            audit_ok, digest, verify, audit_error = audit_live(app, key, entry)
            if audit_ok:
                record = {
                    "file": key,
                    "name": app.get("Name"),
                    "status": "current",
                    "detail": evaluation.detail,
                    "version": resolution.version,
                    "sha256": digest,
                    "signature": (
                        "unsigned"
                        if verify and verify.unsigned
                        else ("ok" if verify else "not-checked")
                    ),
                    "publisher": verify.publisher if verify else None,
                }
                records.append(record)
                log.info("[CURRENT] %s", key)
                continue

            log.warning("[AUDIT] %s: %s", key, audit_error)
            if not auto_update or dry_run:
                records.append(
                    {
                        "file": key,
                        "name": app.get("Name"),
                        "status": "failed",
                        "detail": f"integrity audit failed: {audit_error}",
                        "signature": "failed",
                        "error": audit_error,
                    }
                )
                continue
            record = install_app(
                app,
                key,
                resolution,
                manifest,
                catalog,
                force=True,
                dry_run=False,
                reason=f"repair: {audit_error}",
            )
            records.append(record)
            log.info("[%-6s] %s: %s", record["status"].upper(), key, record["detail"])
            continue

        if evaluation.status in ("error",) and not args.force:
            records.append(
                {
                    "file": key,
                    "name": app.get("Name"),
                    "status": "failed",
                    "detail": evaluation.detail,
                    "error": resolution.error,
                }
            )
            log.error("[ERROR]  %s: %s", key, evaluation.detail)
            continue

        if not evaluation.update_available and not args.force:
            records.append(
                {
                    "file": key,
                    "name": app.get("Name"),
                    "status": "current",
                    "detail": evaluation.detail,
                    "version": resolution.version,
                }
            )
            log.info("[CURRENT] %s", key)
            continue

        record = install_app(
            app,
            key,
            resolution,
            manifest,
            catalog,
            force=args.force,
            dry_run=dry_run,
            reason=evaluation.detail,
        )
        records.append(record)
        log.info("[%-12s] %s: %s", record["status"].upper(), key, record["detail"])

    return records


def cmd_rollback(args) -> list[dict[str, Any]]:
    catalog = load_catalog()
    manifest = load_manifest()
    key, app = find_app(catalog, args.app)
    if not is_mirrored(app):
        if args.list:
            print(f"{key} is catalog-only; it installs through winget and has no local backups")
            return []
        raise AppstoreError(f"{key} is catalog-only; it installs through winget")
    target_dir = BACKUP_ROOT / Path(key).parent
    backups = sorted(
        (
            item
            for item in target_dir.glob(f"{Path(key).name}.*")
            if item.is_file()
        ),
        key=lambda item: item.stat().st_mtime,
        reverse=True,
    )
    if args.list:
        if not backups:
            print(f"No backups for {key}")
        for item in backups:
            print(f"{item.stat().st_mtime_ns}\t{item}")
        return []
    if not backups:
        raise AppstoreError(f"no backups for {key}")
    target = Path(args.backup) if args.backup else backups[0]
    if not target.exists():
        raise AppstoreError(f"backup not found: {target}")
    try:
        target.resolve().relative_to(BACKUP_ROOT.resolve())
    except ValueError as exc:
        raise AppstoreError(f"backup must live under {BACKUP_ROOT}") from exc

    live = APPS_ROOT / key
    verify = verify_file(target, app.get("Verify"))
    if not verify.ok:
        raise AppstoreError(f"backup failed signature verification: {verify.error}")

    entry = (manifest.get("apps") or {}).get(key) or {}
    history_item = next(
        (
            item
            for item in entry.get("history") or []
            if item.get("backup") and Path(str(item["backup"])) == target
        ),
        None,
    )
    current_backup = None
    if live.exists():
        current_backup = backup_live(live, key)
    tmp = live.with_name(live.name + ".rollback")
    shutil.copy2(target, tmp)
    os.chmod(tmp, 0o644)
    os.replace(tmp, live)

    digest = sha256_file(live)
    size = live.stat().st_size
    new_entry = {
        "name": app.get("Name"),
        "file": key,
        "sha256": digest,
        "size": size,
        "version": (history_item or {}).get("version"),
        "catalog_url": (history_item or {}).get("catalog_url"),
        "resolved_url": (history_item or {}).get("resolved_url"),
        "publisher": verify.publisher,
        "signature": "unsigned" if verify.unsigned else "ok",
        "verified_at": utc_now(),
        "promoted_at": utc_now(),
        "baseline": False,
        "force_check": False,
        "rollback_at": utc_now(),
        "rollback_from": str(current_backup) if current_backup else None,
        "history": list(entry.get("history") or []),
    }
    push_history(
        new_entry,
        {
            "sha256": entry.get("sha256"),
            "size": entry.get("size"),
            "version": entry.get("version"),
            "resolved_url": entry.get("resolved_url"),
            "catalog_url": app.get("Url"),
            "backup": str(current_backup) if current_backup else None,
            "promoted_at": entry.get("promoted_at"),
        },
    )
    manifest.setdefault("apps", {})[key] = new_entry
    save_manifest(manifest)

    if history_item and history_item.get("catalog_url"):
        app["Url"] = history_item["catalog_url"]
        save_catalogs(catalog)

    record = {
        "file": key,
        "name": app.get("Name"),
        "status": "updated",
        "detail": f"rolled back to {target.name}",
        "new_sha256": digest,
        "size": size,
        "backup": str(target),
        "signature": "unsigned" if verify.unsigned else "ok",
        "publisher": verify.publisher,
    }
    log.info("[ROLLBACK] %s -> %s", key, target)
    return [record]


def cmd_profile(args) -> list[dict[str, Any]]:
    """Apply a cache profile to both catalogs, optionally download and reconcile."""

    profile = (args.profile or CONFIG.cache_profile).strip().casefold()
    if profile not in CACHE_PROFILES:
        raise AppstoreError(
            "unknown cache profile %r (choose from %s)"
            % (profile, ", ".join(CACHE_PROFILES))
        )
    if args.download and not args.apply:
        raise AppstoreError("--download requires --apply")
    if args.reconcile and not args.apply:
        raise AppstoreError("--reconcile requires --apply")

    catalog = load_catalog()
    records: list[dict[str, Any]] = []
    before = sum(1 for _, app in iter_apps(catalog) if is_mirrored(app))

    def apply_profile() -> None:
        set_cache_profile(catalog, profile)
        save_catalogs(catalog)

    if args.apply or args.download or args.reconcile:
        with exclusive_lock():
            apply_profile()
            if args.download:
                download_args = argparse.Namespace(
                    only=args.only or [],
                    app=args.app or [],
                    refresh=args.refresh,
                    force=args.force,
                )
                records.extend(cmd_download(download_args))
            if args.reconcile:
                counts = reconcile_cache(catalog, profile)
                save_catalogs(catalog)
                records.append(
                    {
                        "file": "catalog",
                        "name": "cache reconciliation",
                        "status": "reconciled",
                        "detail": "present=%d missing=%d" % (counts["present"], counts["missing"]),
                    }
                )
    else:
        set_cache_profile(catalog, profile)

    after = sum(1 for _, app in iter_apps(catalog) if is_mirrored(app))
    record = {
        "file": "catalog",
        "name": "cache profile",
        "status": "profile",
        "detail": "%s: mirrored %d -> %d" % (profile, before, after),
        "profile": profile,
        "mirrored_before": before,
        "mirrored_after": after,
        "applied": bool(args.apply or args.download or args.reconcile),
    }
    records.insert(0, record)
    if args.json:
        emit_json({"profile": record, "records": records})
    else:
        print(
            "cache profile %s: mirrored %d -> %d%s"
            % (profile, before, after, "" if record["applied"] else " (dry run)")
        )
    return records


def cmd_status(args) -> list[dict[str, Any]]:
    path = STATUS_PATHS[0]
    if not path.exists():
        raise AppstoreError(f"no status file yet: {path}")
    data = json.loads(path.read_text(encoding="utf-8"))
    if args.json:
        emit_json(data)
    else:
        summary = data.get("summary", {})
        print(
            f"{data.get('finished_at', '?')}  command={data.get('command')}  "
            f"ok={data.get('ok')}  updated={summary.get('updated', 0)}  "
            f"failed={summary.get('failed', 0)}"
        )
        for app in data.get("apps", []):
            print(f"  {app.get('status', '?'):12} {app.get('file')}  {app.get('detail', '')}")
    return []


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="appstore.py",
        description="Maintain the STC WinUtils installer depot.",
    )
    parser.add_argument("-v", "--verbose", action="store_true", help="debug logging")
    sub = parser.add_subparsers(dest="command", required=True)

    def add_selection(p):
        p.add_argument("--only", action="append", metavar="CATEGORY", help="limit to category")
        p.add_argument("--app", action="append", metavar="APP", help="limit to application")
        p.add_argument("--refresh", action="store_true", help="bypass cached API responses")

    p_check = sub.add_parser("check", help="compare local installers with upstream")
    add_selection(p_check)
    p_check.add_argument("--signatures", action="store_true", help="also verify live signatures")
    p_check.add_argument("--json", action="store_true", help="machine-readable output")
    p_check.set_defaults(func=cmd_check)

    p_download = sub.add_parser("download", help="fill missing/broken installers")
    add_selection(p_download)
    p_download.add_argument("--force", action="store_true", help="re-download present files")
    p_download.add_argument("--json", action="store_true", help="machine-readable output")
    p_download.set_defaults(func=cmd_download)

    p_verify = sub.add_parser("verify", help="verify live Authenticode signatures")
    add_selection(p_verify)
    p_verify.add_argument("--hashes", action="store_true", help="also compare manifest hashes")
    p_verify.add_argument("--json", action="store_true", help="machine-readable output")
    p_verify.set_defaults(func=cmd_verify)

    p_baseline = sub.add_parser("baseline", help="create manifest from current depot")
    p_baseline.add_argument("--no-signatures", action="store_true", help="skip signature checks")
    p_baseline.add_argument("--no-network", action="store_true", help="skip version resolution")
    p_baseline.add_argument("--refresh", action="store_true", help="bypass cached API responses")
    p_baseline.add_argument("--json", action="store_true", help="print manifest")
    p_baseline.set_defaults(func=cmd_baseline)

    p_update = sub.add_parser("update", help="resolve, verify and promote updates")
    add_selection(p_update)
    p_update.add_argument("--apply", action="store_true", help="actually download and promote")
    p_update.add_argument("--dry-run", action="store_true", help="show the plan (default)")
    p_update.add_argument("--force", action="store_true", help="reinstall even if current")
    p_update.add_argument(
        "--include-manual",
        action="store_true",
        help="include applications with AutoUpdate=false",
    )
    p_update.add_argument("--json", action="store_true", help="machine-readable output")
    p_update.set_defaults(func=cmd_update)

    p_rollback = sub.add_parser("rollback", help="restore a previous installer")
    p_rollback.add_argument("--app", required=True, metavar="APP", help="application to roll back")
    p_rollback.add_argument("--list", action="store_true", help="list available backups")
    p_rollback.add_argument("--backup", metavar="PATH", help="specific backup file")
    p_rollback.add_argument("--json", action="store_true", help="machine-readable output")
    p_rollback.set_defaults(func=cmd_rollback)

    p_profile = sub.add_parser("profile", help="apply a local-cache profile")
    p_profile.add_argument(
        "--set",
        dest="profile",
        choices=CACHE_PROFILES,
        help="cache profile to apply (default: STC_CACHE_PROFILE)",
    )
    add_selection(p_profile)
    p_profile.add_argument("--apply", action="store_true", help="write the updated catalogs")
    p_profile.add_argument("--download", action="store_true", help="download newly mirrored apps")
    p_profile.add_argument("--force", action="store_true", help="re-download present files")
    p_profile.add_argument(
        "--reconcile",
        action="store_true",
        help="after downloading, mirror only files that exist",
    )
    p_profile.add_argument("--json", action="store_true", help="machine-readable output")
    p_profile.set_defaults(func=cmd_profile)

    p_status = sub.add_parser("status", help="show last updater status")
    p_status.add_argument("--json", action="store_true", help="print raw status JSON")
    p_status.set_defaults(func=cmd_status)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.command == "update" and args.apply and args.dry_run:
        parser.error("--apply and --dry-run are mutually exclusive")
    setup_logging(args.verbose)
    started_at = utc_now()
    started_monotonic = time.monotonic()
    records: list[dict[str, Any]] = []
    error: str | None = None
    fatal = False
    mutating = args.command in MUTATING_COMMANDS and not (
        args.command == "rollback" and getattr(args, "list", False)
    )

    try:
        if mutating:
            with exclusive_lock():
                records = args.func(args)
        else:
            records = args.func(args)
    except AppstoreError as exc:
        error = str(exc)
        fatal = True
        log.error("%s", exc)
    except Exception as exc:  # noqa: BLE001 - top-level guard
        error = f"unexpected error: {exc}"
        fatal = True
        log.exception("unexpected error")

    if mutating and not (args.command == "update" and not args.apply):
        status = make_status(
            args.command,
            records,
            not fatal,
            started_at,
            started_monotonic,
            error,
        )
        write_status(status)
        if args.json:
            emit_json(status)

    if fatal:
        return 1
    if args.command in ("check", "verify", "baseline"):
        if any(record.get("status") in ("error", "failed", "missing") for record in records):
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
