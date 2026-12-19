#!/usr/bin/env python3
"""Resolve installer metadata from the public winget manifest repository.

The CTT (ChrisTitusTech/winutil) catalog only stores vendor homepages and
winget package identifiers.  To fill a real local repository we need the
installer URL, SHA-256, installer type and silent switches that winget itself
would use.  Those live in ``microsoft/winget-pkgs`` under::

    manifests/<first letter>/<Publisher>/<Package...>/<version>/
        <PackageIdentifier>.installer.yaml

This module is dependency-free (stdlib only) so both ``appstore.py`` and the
import tool can use it on a bare ZimaOS host.  It intentionally parses only the
small YAML subset used by winget installer manifests instead of pulling in
PyYAML.

Public API::

    resolve_installer("Git.Git") -> dict
    parse_installer_yaml(text) -> list[dict]

All network calls are cached in ``.cache/winget``.  A stale cache is used when
GitHub is temporarily unreachable, which matters for the weekly cron job.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable

import stc_config

BASE_DIR = Path(__file__).resolve().parent
CACHE_DIR = stc_config.load().cache_dir / "winget"
USER_AGENT = "stcwinutils-winget-resolver/1.0"
DEFAULT_TTL = 6 * 3600
MIN_REQUEST_INTERVAL = 0.25
TREE_URL = "https://github.com/microsoft/winget-pkgs/tree/master/manifests/{path}"
RAW_URL = (
    "https://raw.githubusercontent.com/microsoft/winget-pkgs/master/"
    "manifests/{path}/{version}/{package_id}.installer.yaml"
)
API_URL = "https://api.github.com/repos/microsoft/winget-pkgs/contents/manifests/{path}?ref=master"

_LAST_REQUEST = 0.0


class ResolveError(RuntimeError):
    """Raised when a package cannot be resolved from winget-pkgs."""


@dataclass
class Installer:
    version: str
    architecture: str = ""
    installer_type: str = ""
    url: str = ""
    sha256: str | None = None
    scope: str | None = None
    silent: str | None = None
    product_code: str | None = None
    display_name: str | None = None
    publisher: str | None = None
    file_ext: str = ""
    manifest_url: str = ""
    package_id: str = ""

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


# ---------------------------------------------------------------------------
# HTTP / cache
# ---------------------------------------------------------------------------


def _cache_path(url: str) -> Path:
    digest = hashlib.sha256(url.encode("utf-8")).hexdigest()[:32]
    return CACHE_DIR / f"{digest}.json"


def _read_cache(url: str, ttl: int, allow_stale: bool) -> str | None:
    path = _cache_path(url)
    if not path.exists():
        return None
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    fetched = float(payload.get("fetched_at") or 0)
    fresh = (time.time() - fetched) <= ttl
    if not fresh and not allow_stale:
        return None
    text = payload.get("text")
    return text if isinstance(text, str) else None


def _write_cache(url: str, text: str) -> None:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    path = _cache_path(url)
    payload = {
        "url": url,
        "fetched_at": time.time(),
        "fetched_at_iso": datetime.now(timezone.utc).isoformat(),
        "text": text,
    }
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(payload), encoding="utf-8")
    tmp.replace(path)


def _throttle() -> None:
    global _LAST_REQUEST
    wait = MIN_REQUEST_INTERVAL - (time.monotonic() - _LAST_REQUEST)
    if wait > 0:
        time.sleep(wait)
    _LAST_REQUEST = time.monotonic()


def fetch_text(
    url: str,
    *,
    ttl: int = DEFAULT_TTL,
    refresh: bool = False,
    timeout: int = 30,
) -> str:
    """Fetch a URL with a JSON disk cache and a stale-cache fallback."""

    if not refresh:
        cached = _read_cache(url, ttl, allow_stale=False)
        if cached is not None:
            return cached

    last_error: Exception | None = None
    for attempt in range(1, 4):
        _throttle()
        request = urllib.request.Request(
            url,
            headers={
                "User-Agent": USER_AGENT,
                "Accept": "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8",
            },
        )
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                raw = response.read()
                charset = response.headers.get_content_charset() or "utf-8"
                text = raw.decode(charset, "replace")
            _write_cache(url, text)
            return text
        except urllib.error.HTTPError as exc:
            last_error = exc
            if exc.code == 404:
                break
            if exc.code == 429 or 500 <= exc.code < 600:
                time.sleep(2 * attempt)
                continue
            break
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            last_error = exc
            time.sleep(2 * attempt)

    stale = _read_cache(url, ttl, allow_stale=True)
    if stale is not None:
        return stale
    raise ResolveError(f"cannot fetch {url}: {last_error}")


# ---------------------------------------------------------------------------
# Winget path / version discovery
# ---------------------------------------------------------------------------


def manifest_bases(package_id: str) -> list[str]:
    """Return candidate manifest paths for a package identifier.

    Winget nests extra identifier segments as directories:
    ``Python.Python.3.14`` lives under ``p/Python/Python/3/14``.
    GitHub paths are case-sensitive, so try the common publisher casings too.
    """

    parts = [part for part in package_id.split(".") if part]
    if len(parts) < 2:
        raise ResolveError(f"not a winget package id: {package_id!r}")

    letter = parts[0][0].lower()
    publishers = []
    for candidate in (parts[0], parts[0].lower(), parts[0].upper(), parts[0].capitalize()):
        if candidate not in publishers:
            publishers.append(candidate)

    bases = []
    for publisher in publishers:
        base = "/".join([letter, publisher, *parts[1:]])
        if base not in bases:
            bases.append(base)
    return bases


def _version_key(value: str) -> tuple[Any, ...]:
    """Natural sort key that tolerates winget's non-semver versions."""

    tokens = [token for token in re.split(r"([0-9]+)", value) if token]
    key: list[Any] = []
    for token in tokens:
        if token.isdigit():
            key.append((0, int(token)))
        else:
            key.append((1, token.casefold()))
    return tuple(key)


def _child_directories(text: str, base: str) -> list[str]:
    pattern = re.compile(
        r'"name":"([^"]+)","path":"manifests/'
        + re.escape(base)
        + r'/([^"]+)"'
    )
    names: list[str] = []
    seen: set[str] = set()
    for match in pattern.finditer(text):
        name, path_tail = match.group(1), match.group(2)
        if name != path_tail:
            continue
        if name not in seen:
            seen.add(name)
            names.append(name)
    return names


def _api_child_directories(text: str) -> list[str]:
    try:
        payload = json.loads(text)
    except ValueError:
        return []
    if not isinstance(payload, list):
        return []
    names = []
    for item in payload:
        if isinstance(item, dict) and item.get("type") == "dir":
            name = item.get("name")
            if isinstance(name, str):
                names.append(name)
    return names


def discover_versions(
    package_id: str,
    *,
    refresh: bool = False,
) -> tuple[str, str]:
    """Return ``(manifest_base, latest_version)`` for a package."""

    errors: list[str] = []
    for base in manifest_bases(package_id):
        url = TREE_URL.format(path=base)
        try:
            html = fetch_text(url, refresh=refresh)
        except ResolveError as exc:
            errors.append(str(exc))
            continue
        names = _child_directories(html, base)
        if not names:
            # GitHub sometimes serves a reduced page; the API is a fallback.
            try:
                names = _api_child_directories(fetch_text(API_URL.format(path=base), refresh=refresh))
            except ResolveError:
                names = []
        versions = sorted(
            (name for name in names if re.match(r"^[0-9]", name)),
            key=_version_key,
        )
        if versions:
            return base, versions[-1]
        errors.append(f"no version directories under {base}")

    raise ResolveError(
        f"cannot find a winget manifest for {package_id}; " + "; ".join(errors[-3:])
    )


def _manifest_candidates(
    package_id: str,
    base: str,
    version: str,
    *,
    refresh: bool = False,
) -> list[str]:
    candidates = [f"{package_id}.installer.yaml"]
    try:
        html = fetch_text(TREE_URL.format(path=f"{base}/{version}"), refresh=refresh)
        for name in _child_directories(html, f"{base}/{version}"):
            if name.casefold().endswith(".installer.yaml") and name not in candidates:
                candidates.append(name)
    except ResolveError:
        pass
    return candidates


# ---------------------------------------------------------------------------
# Installer manifest parser
# ---------------------------------------------------------------------------


def _clean_value(value: str) -> str | None:
    value = value.strip()
    if value in ("", "null", "~"):
        return None
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
        return value[1:-1]
    # Strip an inline YAML comment only when it is separated by whitespace.
    value = re.sub(r"\s+#.*$", "", value)
    return value.strip() or None


def _indent(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def parse_installer_yaml(text: str, package_id: str = "", version: str = "") -> list[Installer]:
    """Parse the subset of a winget installer manifest we actually need.

    Handles both common layouts::

        Installers:
        - Architecture: x64
          InstallerType: exe
          InstallerSwitches:
            Silent: /S

    and the indented variant where list items start two spaces deeper.
    """

    lines = text.splitlines()
    start = None
    global_scope: str | None = None
    global_type: str | None = None
    global_switches: dict[str, str] = {}

    for index, raw in enumerate(lines):
        stripped = raw.strip()
        if stripped == "Installers:":
            start = index + 1
            break
        if not stripped or stripped.startswith("#") or _indent(raw) != 0:
            continue
        if stripped.startswith("Scope:"):
            global_scope = _clean_value(stripped.split(":", 1)[1])
        elif stripped.startswith("InstallerType:"):
            global_type = _clean_value(stripped.split(":", 1)[1])
        elif stripped.startswith("InstallerSwitches:"):
            for follow in lines[index + 1 :]:
                follow_stripped = follow.strip()
                if not follow_stripped or follow_stripped.startswith("#"):
                    continue
                if _indent(follow) <= _indent(raw):
                    break
                if ":" in follow_stripped:
                    key, value = follow_stripped.split(":", 1)
                    global_switches[key.strip().casefold()] = _clean_value(value) or ""

    if start is None:
        return []

    installers: list[Installer] = []
    current: dict[str, Any] | None = None
    item_indent: int | None = None
    section: str | None = None
    apps: dict[str, str] = {}

    for raw in lines[start:]:
        line = raw.rstrip()
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = _indent(line)

        is_item = stripped.startswith("-") and (
            item_indent is None or indent == item_indent
        )
        if is_item:
            if item_indent is None:
                item_indent = indent
            if indent == item_indent:
                current = {"switches": {}, "apps": {}}
                installers.append(current)
                section = None
                rest = stripped[1:].strip()
                if rest and ":" in rest:
                    key, value = rest.split(":", 1)
                    current[key.strip().casefold()] = _clean_value(value)
                continue

        if current is None:
            continue

        # A new top-level key (ManifestType, InstallerLocale, ...) ends the block.
        if item_indent is not None and indent <= item_indent and not stripped.startswith("-"):
            break

        if stripped.endswith(":"):
            section = stripped[:-1].strip().casefold()
            if section == "installerswitches":
                current["switches"] = {}
            continue

        if ":" not in stripped:
            continue
        key, value = stripped.split(":", 1)
        key_l = key.strip().casefold()
        value_l = _clean_value(value)

        if section == "installerswitches":
            current.setdefault("switches", {})[key_l] = value_l or ""
        elif section in ("appsandfeaturesentries", "appsandfeaturesentry"):
            # Keep only the first entry's useful display fields.  The list
            # marker ("- DisplayName: ...") must not become part of the key.
            key_l = key_l.lstrip("- ").strip()
            if key_l in ("displayname", "publisher", "displayversion") and key_l not in current["apps"]:
                current["apps"][key_l] = value_l or ""
        elif indent <= (item_indent or 0) + 2:
            current[key_l] = value_l

    result: list[Installer] = []
    for item in installers:
        switches = dict(global_switches)
        switches.update(item.get("switches") or {})
        url = item.get("installerurl") or ""
        if not isinstance(url, str) or not url.startswith("http"):
            continue
        sha = item.get("installersha256")
        if isinstance(sha, str):
            sha = sha.strip().lower()
            if not re.fullmatch(r"[0-9a-f]{64}", sha):
                sha = None
        else:
            sha = None
        apps_entry = item.get("apps") or {}
        result.append(
            Installer(
                version=version,
                architecture=str(item.get("architecture") or "").casefold(),
                installer_type=str(
                    item.get("installertype") or global_type or ""
                ).casefold(),
                url=url,
                sha256=sha,
                scope=str(item.get("scope") or global_scope or "").casefold() or None,
                silent=switches.get("silent") or None,
                product_code=item.get("productcode"),
                display_name=apps_entry.get("displayname"),
                publisher=apps_entry.get("publisher"),
                package_id=package_id,
            )
        )
    return result


# ---------------------------------------------------------------------------
# Selection / mapping
# ---------------------------------------------------------------------------


def _file_extension(url: str, installer_type: str) -> str:
    path = urllib.parse.urlsplit(url).path
    suffix = Path(path).suffix.casefold()
    if suffix in {".exe", ".msi", ".zip", ".msix", ".msixbundle", ".appx", ".appxbundle"}:
        return suffix
    if installer_type in ("msi", "wix"):
        return ".msi"
    if installer_type in ("msix", "appx"):
        return ".msix"
    if installer_type == "zip":
        return ".zip"
    return ".exe"


def _installer_type(installer: Installer) -> str:
    ext = _file_extension(installer.url, installer.installer_type)
    if ext in (".msi",):
        return "msi"
    if ext in (".msix", ".msixbundle", ".appx", ".appxbundle"):
        return "msix"
    if ext == ".zip" or installer.installer_type == "zip":
        return "zip"
    return "exe"


def silent_arguments(installer: Installer) -> str:
    """Return a silent install argument string suitable for Start-Process."""

    if installer.silent:
        return installer.silent
    kind = installer.installer_type
    if kind in ("msi", "wix") and _file_extension(installer.url, kind) == ".msi":
        return "/qn /norestart"
    if kind == "inno":
        return "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART"
    if kind == "nullsoft":
        return "/S"
    if kind == "burn":
        return "/quiet /norestart"
    if kind == "portable":
        return ""
    return ""


def choose_installer(
    installers: Iterable[Installer],
    preferred_arch: str = "x64",
) -> Installer:
    candidates = [
        item
        for item in installers
        if item.architecture not in ("arm", "arm64")
    ]
    if not candidates:
        candidates = list(installers)
    if not candidates:
        raise ResolveError("manifest contains no installers with a download URL")

    def score(item: Installer) -> tuple[int, int, int, int]:
        arch_order = {preferred_arch: 0, "neutral": 1, "x86": 2}
        type_order = {
            "exe": 0,
            "inno": 0,
            "nullsoft": 0,
            "burn": 0,
            "wix": 0,
            "msi": 0,
            "portable": 1,
            "zip": 2,
            "msix": 3,
            "appx": 3,
        }
        machine = 0 if (item.scope or "") == "machine" else 1
        silent = 0 if item.silent else 1
        return (
            arch_order.get(item.architecture, 9),
            type_order.get(item.installer_type, 5),
            machine,
            silent,
        )

    return sorted(candidates, key=score)[0]


def resolve_installer(
    package_id: str,
    *,
    arch: str = "x64",
    refresh: bool = False,
) -> dict[str, Any]:
    """Resolve a package to the installer winget would use on this platform."""

    base, version = discover_versions(package_id, refresh=refresh)
    errors: list[str] = []
    for filename in _manifest_candidates(package_id, base, version, refresh=refresh):
        url = RAW_URL.format(path=base, version=version, package_id=filename.removesuffix(".installer.yaml"))
        try:
            text = fetch_text(url, refresh=refresh)
        except ResolveError as exc:
            errors.append(str(exc))
            continue
        installers = parse_installer_yaml(text, package_id=package_id, version=version)
        if not installers:
            errors.append(f"no installers parsed from {filename}")
            continue
        chosen = choose_installer(installers, preferred_arch=arch)
        chosen.file_ext = _file_extension(chosen.url, chosen.installer_type)
        chosen.manifest_url = url
        chosen.package_id = package_id
        return {
            "package_id": package_id,
            "version": version,
            "manifest_base": base,
            "manifest_url": url,
            "installer": chosen.to_dict(),
            "type": _installer_type(chosen),
            "args": silent_arguments(chosen),
            "file_ext": chosen.file_ext,
            "portable": chosen.installer_type == "portable",
        }

    raise ResolveError(
        f"cannot read an installer manifest for {package_id} {version}; "
        + "; ".join(errors[-3:])
    )


if __name__ == "__main__":  # small manual test helper
    import sys

    if len(sys.argv) < 2:
        print("usage: winget_resolver.py <Package.Id> [Package.Id ...]")
        raise SystemExit(2)
    for package in sys.argv[1:]:
        try:
            result = resolve_installer(package, refresh=True)
            print(json.dumps(result, indent=2))
        except ResolveError as exc:
            print(f"{package}: ERROR {exc}", file=sys.stderr)
