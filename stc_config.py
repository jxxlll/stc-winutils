"""Deployment configuration shared by the STC WinUtils tools.

The canonical source is a ``.env`` file in the repository root.  Environment
variables override the file, so cron/systemd/container callers can inject
values without editing it.  Paths default to the repository's ``data/`` tree,
which keeps a fresh clone runnable without any host-specific edits.

This module is standard-library only and intentionally has no side effects.
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import Iterable

ROOT = Path(__file__).resolve().parent
DEFAULT_ENV_FILE = ROOT / ".env"


def _parse_env_file(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    try:
        text = path.read_text(encoding="utf-8-sig")
    except OSError:
        return values
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[7:].strip()
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
            value = value[1:-1]
        if key:
            values[key] = value
    return values


def load_values(env_file: str | Path | None = None) -> dict[str, str]:
    path = Path(env_file) if env_file else Path(
        os.environ.get("STC_ENV_FILE", str(DEFAULT_ENV_FILE))
    )
    values = _parse_env_file(path)
    for key in list(values):
        if key in os.environ:
            values[key] = os.environ[key]
    for key, value in os.environ.items():
        if key.startswith("STC_"):
            values[key] = value
    return values


def _as_bool(value: str | bool | None, default: bool = False) -> bool:
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    return value.strip().casefold() not in ("", "0", "false", "no", "off", "none")


def _as_int(value: str | int | None, default: int) -> int:
    try:
        return int(str(value))
    except (TypeError, ValueError):
        return default


class Config:
    """Typed view of the deployment configuration."""

    def __init__(self, env_file: str | Path | None = None):
        self.env_file = Path(env_file) if env_file else DEFAULT_ENV_FILE
        self.values = load_values(env_file)

    def get(self, key: str, default: str = "") -> str:
        value = self.values.get(key)
        return default if value is None else str(value)

    def bool(self, key: str, default: bool = False) -> bool:
        return _as_bool(self.values.get(key), default)

    def int(self, key: str, default: int) -> int:
        return _as_int(self.values.get(key), default)

    def path(self, key: str, default: Path) -> Path:
        value = self.get(key)
        return Path(value).expanduser() if value else default

    # --- paths ---------------------------------------------------------
    @property
    def base_dir(self) -> Path:
        return self.path("STC_BASE_DIR", ROOT)

    @property
    def data_dir(self) -> Path:
        return self.path("STC_DATA_DIR", self.base_dir / "data")

    @property
    def tools_dir(self) -> Path:
        return self.path("STC_TOOLS_DIR", self.data_dir / "tools")

    @property
    def apps_root(self) -> Path:
        return self.path("STC_APPS_ROOT", self.tools_dir / "Apps")

    @property
    def staging_root(self) -> Path:
        return self.path("STC_STAGING_ROOT", self.data_dir / "staging")

    @property
    def backup_root(self) -> Path:
        return self.path("STC_BACKUP_ROOT", self.data_dir / "backups" / "apps")

    @property
    def iventoy_dir(self) -> Path:
        return self.path("STC_IVENTOY_DIR", self.data_dir / "iventoy")

    @property
    def office_dir(self) -> Path:
        return self.path("STC_OFFICE_DIR", self.base_dir / "office")

    @property
    def office_out_dir(self) -> Path:
        return self.path("STC_OFFICE_OUT_DIR", self.apps_root / "Documents")

    @property
    def cache_dir(self) -> Path:
        return self.path("STC_CACHE_DIR", self.base_dir / ".cache")

    @property
    def log_dir(self) -> Path:
        return self.path("STC_LOG_DIR", self.base_dir / "logs")

    # --- network -------------------------------------------------------
    @property
    def lan_ip(self) -> str:
        return self.get("STC_LAN_IP", "127.0.0.1")

    @property
    def lan_port(self) -> int:
        return self.int("STC_LAN_PORT", 8088)

    @property
    def remote_enabled(self) -> bool:
        return self.bool("STC_REMOTE_ENABLED", False)

    @property
    def remote_ip(self) -> str:
        return self.get("STC_REMOTE_IP", "")

    @property
    def remote_port(self) -> int:
        return self.int("STC_REMOTE_PORT", 8089)

    @property
    def dev_preview(self) -> bool:
        return self.bool("STC_DEV_PREVIEW", False)

    @property
    def dev_port(self) -> int:
        return self.int("STC_DEV_PORT", 8092)

    @property
    def gateway_enabled(self) -> bool:
        return self.bool("STC_GATEWAY_ENABLED", False)

    @property
    def gateway_host(self) -> str:
        return self.get("STC_GATEWAY_HOST", "")

    @property
    def gateway_admin_socket(self) -> str:
        return self.get("STC_GATEWAY_ADMIN_SOCKET", "/run/caddy-admin.sock")

    @property
    def gateway_url(self) -> str:
        return self.get("STC_GATEWAY_URL", "http://127.0.0.1")

    @property
    def gateway_remote_hosts(self) -> list[str]:
        raw = self.get("STC_GATEWAY_REMOTE_HOSTS", "")
        hosts = [item.strip() for item in raw.split(",") if item.strip()]
        if not hosts and self.remote_enabled and self.remote_ip:
            hosts = [self.remote_ip]
        return hosts

    @property
    def nginx_container(self) -> str:
        return self.get("STC_NGINX_CONTAINER", "stcwinutils-nginx")

    @property
    def nginx_remote_container(self) -> str:
        return self.get("STC_NGINX_REMOTE_CONTAINER", "stcwinutils-nginx-remote")

    # --- SMB / Samba ---------------------------------------------------
    @property
    def smb_enabled(self) -> bool:
        return self.bool("STC_SMB_ENABLED", False)

    @property
    def smb_host(self) -> str:
        return self.get("STC_SMB_HOST", self.lan_ip)

    @property
    def smb_host_remote(self) -> str:
        return self.get("STC_SMB_HOST_REMOTE", self.remote_ip)

    @property
    def smb_host_alt(self) -> str:
        return self.get("STC_SMB_HOST_ALT", self.smb_host_remote)

    @property
    def smb_host_name(self) -> str:
        return self.get("STC_SMB_HOST_NAME", "")

    @property
    def smb_user(self) -> str:
        return self.get("STC_SMB_USER", "")

    @property
    def software_share(self) -> str:
        return self.get("STC_SOFTWARE_SHARE", "")

    @property
    def mac_share(self) -> str:
        return self.get("STC_MAC_SHARE", "")

    @property
    def backup_share(self) -> str:
        return self.get("STC_BACKUP_SHARE", "")

    @property
    def sdi_subpath(self) -> str:
        return self.get("STC_SDI_SUBPATH", "")

    @property
    def testing_share(self) -> str:
        return self.get("STC_TESTING_SHARE", "")

    @property
    def testing_subpath(self) -> str:
        return self.get("STC_TESTING_SUBPATH", "")

    @property
    def games_share(self) -> str:
        return self.get("STC_GAMES_SHARE", "")

    @property
    def samba_enabled(self) -> bool:
        return self.bool("STC_SAMBA_ENABLED", False)

    @property
    def samba_dir(self) -> Path:
        return self.path("STC_SAMBA_DIR", Path("/etc/samba"))

    @property
    def samba_account(self) -> str:
        return self.get("STC_SAMBA_ACCOUNT", "")

    @property
    def samba_backup_share(self) -> str:
        return self.get("STC_SAMBA_BACKUP_SHARE", "")

    @property
    def samba_backup_dir(self) -> Path:
        return self.path("STC_SAMBA_BACKUP_DIR", self.tools_dir.parent / "BACKUP DATA")

    # --- updater -------------------------------------------------------
    @property
    def cache_profile(self) -> str:
        return self.get("STC_CACHE_PROFILE", "curated").strip().casefold()

    @property
    def signature_image(self) -> str:
        return self.get("STC_SIGNATURE_IMAGE", "stc-osslsigncode:latest")

    @property
    def scheduler(self) -> str:
        return self.get("STC_SCHEDULER", "cron").strip().casefold()

    @property
    def update_schedule(self) -> str:
        return self.get("STC_UPDATE_SCHEDULE", "15 3 * * 1,4")

    @property
    def persist_schedule(self) -> str:
        return self.get("STC_PERSIST_SCHEDULE", "17 * * * *")

    @property
    def office_schedule(self) -> str:
        return self.get("STC_OFFICE_SCHEDULE", "30 4 1 * *")

    @property
    def iventoy_enabled(self) -> bool:
        return self.bool("STC_IVENTOY_ENABLED", False)

    @property
    def office_enabled(self) -> bool:
        return self.bool("STC_OFFICE_ENABLED", False)

    # --- URL model -----------------------------------------------------
    def _lan_urls(self) -> tuple[str, str]:
        host = self.lan_ip
        port = self.lan_port
        if self.gateway_enabled:
            return (f"http://{host}/stc", f"http://{host}:{port}")
        return (f"http://{host}:{port}", f"http://{host}:{port}/stc")

    def _remote_urls(self) -> tuple[str, str] | None:
        if not self.remote_enabled or not self.remote_ip:
            return None
        host = self.remote_ip
        port = self.remote_port
        if self.gateway_enabled:
            return (f"http://{host}/stc", f"http://{host}:{port}")
        return (f"http://{host}:{port}", f"http://{host}:{port}/stc")

    def _dev_urls(self) -> tuple[str, str]:
        """LAN dev-preview mirrors (port 8092, never the production roots)."""
        port = self.dev_port
        direct = f"http://{self.lan_ip}:{port}"
        prefixed = f"http://{self.lan_ip}:{port}/stc"
        if self.gateway_enabled:
            return (prefixed, direct)
        return (direct, prefixed)

    def _dev_remote_urls(self) -> tuple[str, str] | None:
        if not self.remote_enabled or not self.remote_ip:
            return None
        port = self.dev_port
        direct = f"http://{self.remote_ip}:{port}"
        prefixed = f"http://{self.remote_ip}:{port}/stc"
        if self.gateway_enabled:
            return (prefixed, direct)
        return (direct, prefixed)

    def urls(self, tree: str) -> tuple[str, str]:
        """Return (base, fallback) for the LAN or remote tree."""
        if tree == "lan" and self.dev_preview:
            return self._dev_urls()
        if tree == "remote":
            remote = self._remote_urls()
            if remote:
                return remote
        return self._lan_urls()

    def settings(self, tree: str) -> dict[str, object]:
        base, fallback = self.urls(tree)
        if tree == "remote":
            smb_host = self.smb_host_remote or self.remote_ip
            smb_alt = self.smb_host
        else:
            smb_host = self.smb_host
            smb_alt = self.smb_host_alt
        return {
            "BaseUrl": base,
            "FallbackBaseUrl": fallback,
            "SmbHost": smb_host,
            "SmbHostAlt": smb_alt,
            "SmbHostName": self.smb_host_name,
            "SmbUser": self.smb_user,
            "SoftwareShare": self.software_share,
            "MacShare": self.mac_share,
            "BackupShare": self.backup_share,
            "SdiSubPath": self.sdi_subpath,
            "TestingShare": self.testing_share,
            "TestingSubPath": self.testing_subpath,
            "GamesShare": self.games_share,
            "SambaUser": self.samba_account,
            "CacheProfile": self.cache_profile,
            "UserAgent": f"STCWinUtil/1.0 (+{self.gateway_host or self.lan_ip})",
        }

    def deployments(self, tree: str) -> list[dict[str, object]]:
        """Mirror probe order for the ``win`` bootstrap."""
        result: list[dict[str, object]] = []
        if tree == "lan" and self.dev_preview:
            dev_lan = self._dev_urls()
            dev_remote = self._dev_remote_urls()
            result.append({"Base": dev_lan[0], "Fallback": dev_lan[1], "Preferred": True})
            result.append({"Base": dev_lan[1], "Fallback": dev_lan[0], "Preferred": True})
            if dev_remote:
                result.append({"Base": dev_remote[0], "Fallback": dev_remote[1], "Preferred": False})
                result.append({"Base": dev_remote[1], "Fallback": dev_remote[0], "Preferred": False})
            return result
        lan = self._lan_urls()
        remote = self._remote_urls()
        if tree == "remote" and remote:
            result.append({"Base": remote[0], "Fallback": remote[1], "Preferred": True})
            result.append({"Base": remote[1], "Fallback": remote[0], "Preferred": True})
            result.append({"Base": lan[0], "Fallback": lan[1], "Preferred": False})
            result.append({"Base": lan[1], "Fallback": lan[0], "Preferred": False})
        else:
            result.append({"Base": lan[0], "Fallback": lan[1], "Preferred": True})
            result.append({"Base": lan[1], "Fallback": lan[0], "Preferred": True})
            if remote:
                result.append({"Base": remote[0], "Fallback": remote[1], "Preferred": False})
                result.append({"Base": remote[1], "Fallback": remote[0], "Preferred": False})
        return result

    def required_missing(self) -> list[str]:
        """Values a client cannot operate without."""
        required = {
            "STC_LAN_IP": self.lan_ip if self.lan_ip not in ("", "127.0.0.1") else "",
            "STC_SMB_HOST": self.smb_host,
            "STC_SMB_USER": self.smb_user,
        }
        return [key for key, value in required.items() if not str(value).strip()]

    def masked(self) -> dict[str, str]:
        secret = ("TOKEN", "PASSWORD", "SECRET", "KEY")
        result = {}
        for key in sorted(self.values):
            value = self.values[key]
            if any(word in key.upper() for word in secret):
                result[key] = "***" if value else ""
            else:
                result[key] = value
        return result


def load(env_file: str | Path | None = None) -> Config:
    return Config(env_file)


def iter_stc_env(values: dict[str, str]) -> Iterable[tuple[str, str]]:
    for key in sorted(values):
        if key.startswith("STC_"):
            yield key, values[key]
