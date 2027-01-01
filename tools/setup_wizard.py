#!/usr/bin/env python3
"""Host-side setup wizard for STC WinUtils.

The wizard writes the repository ``.env``, renders the deployment-specific
settings/entrypoint files, applies a cache profile, starts the containers, and
installs the schedule.  It is safe to re-run: values already in ``.env`` are
used as defaults and generated files are only replaced when their content
changes.

Examples
--------
    ./setup.sh                       # interactive, asks before applying
    ./setup.sh --apply               # re-apply the current .env without prompts
    ./setup.sh --profile full-offline --apply
    ./setup.sh --render              # regenerate settings.json / win only
    ./setup.sh --doctor              # read-only health checks
    ./setup.sh --set STC_LAN_IP=10.0.0.10 --set STC_LAN_PORT=8088 --apply

Only the standard library is used so the wizard runs on a fresh host before any
Python packages are installed.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import socket
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENV_FILE = ROOT / ".env"
ENV_EXAMPLE = ROOT / ".env.example"
RENDER = ROOT / "tools" / "render_config.py"
APPSTORE = ROOT / "appstore.py"

PROFILES = ("curated", "winget", "full-offline")
PROFILE_LABELS = {
    "curated": "curated (recommended): hand-tuned + selected winget installers",
    "winget": "winget only: no local installers, clients install from winget",
    "full-offline": "full offline: mirror every resolvable installer (large)",
}

FIELDS = [
    # (key, label, section, default_factory)
    ("STC_BASE_DIR", "Repository/host base directory", "paths", lambda v: str(ROOT)),
    ("STC_DATA_DIR", "Data directory for the installer depot", "paths", lambda v: str(ROOT / "data")),
    ("STC_TOOLS_DIR", "Tools root served at /tools", "paths", lambda v: str(Path(v.get("STC_DATA_DIR", ROOT / "data")) / "tools")),
    ("STC_APPS_ROOT", "Installer depot (apps root)", "paths", lambda v: str(Path(v.get("STC_TOOLS_DIR", ROOT / "data" / "tools")) / "Apps")),
    ("STC_STAGING_ROOT", "Download staging directory", "paths", lambda v: str(Path(v.get("STC_DATA_DIR", ROOT / "data")) / "staging")),
    ("STC_BACKUP_ROOT", "Installer backup directory", "paths", lambda v: str(Path(v.get("STC_DATA_DIR", ROOT / "data")) / "backups" / "apps")),
    ("STC_IVENTOY_DIR", "iVentoy data directory", "paths", lambda v: str(Path(v.get("STC_DATA_DIR", ROOT / "data")) / "iventoy")),
    ("STC_OFFICE_OUT_DIR", "Office ISO output directory", "paths", lambda v: str(Path(v.get("STC_APPS_ROOT", ROOT / "data" / "tools" / "Apps")) / "Documents")),
    ("STC_LAN_IP", "LAN IP or host name clients use", "network", lambda v: detect_lan_ip()),
    ("STC_LAN_PORT", "LAN HTTP port", "network", lambda v: "8088"),
    ("STC_REMOTE_ENABLED", "Enable the remote/Tailscale tree", "network", lambda v: "false"),
    ("STC_REMOTE_IP", "Remote IP or host name", "network", lambda v: ""),
    ("STC_REMOTE_PORT", "Remote HTTP port", "network", lambda v: "8089"),
    ("STC_GATEWAY_ENABLED", "Enable a port-80 Caddy/ZimaOS gateway", "network", lambda v: "false"),
    ("STC_GATEWAY_HOST", "Gateway DNS name (optional)", "network", lambda v: ""),
    ("STC_GATEWAY_ADMIN_SOCKET", "Caddy admin unix socket", "network", lambda v: "/run/caddy-admin.sock"),
    ("STC_GATEWAY_URL", "Gateway routes API URL", "network", lambda v: "http://127.0.0.1"),
    ("STC_GATEWAY_REMOTE_HOSTS", "Comma-separated remote gateway hosts", "network", lambda v: ""),
    ("STC_SMB_ENABLED", "Enable SMB quick-mount buttons", "smb", lambda v: "false"),
    ("STC_SMB_HOST", "SMB server for LAN clients", "smb", lambda v: v.get("STC_LAN_IP", "")),
    ("STC_SMB_HOST_REMOTE", "SMB server for remote clients", "smb", lambda v: v.get("STC_REMOTE_IP", "")),
    ("STC_SMB_HOST_ALT", "Alternate SMB host", "smb", lambda v: v.get("STC_SMB_HOST_REMOTE", "")),
    ("STC_SMB_HOST_NAME", "Optional SMB DNS/mDNS name", "smb", lambda v: ""),
    ("STC_SMB_USER", "SMB service account", "smb", lambda v: "users"),
    ("STC_SOFTWARE_SHARE", "Software share name", "smb", lambda v: "SOFTWARE"),
    ("STC_MAC_SHARE", "Mac software share name", "smb", lambda v: "MAC SOFTWARE"),
    ("STC_BACKUP_SHARE", "Backup share name", "smb", lambda v: "BACKUP DATA"),
    ("STC_TESTING_SHARE", "Tools/testing share name", "smb", lambda v: "STC_Tools"),
    ("STC_TESTING_SUBPATH", "Testing subfolder", "smb", lambda v: "Testing"),
    ("STC_GAMES_SHARE", "Games share name", "smb", lambda v: "Games"),
    ("STC_SDI_SUBPATH", "Snappy Driver Installer subfolder", "smb", lambda v: "SDI"),
    ("STC_SAMBA_ENABLED", "Restore CasaOS/ZimaOS Samba shares", "host", lambda v: "false"),
    ("STC_SAMBA_DIR", "Samba configuration directory", "host", lambda v: "/etc/samba"),
    ("STC_SAMBA_ACCOUNT", "CasaOS owner account for the tools share", "host", lambda v: ""),
    ("STC_SAMBA_BACKUP_SHARE", "Samba backup share name", "host", lambda v: "BACKUP DATA"),
    ("STC_SAMBA_BACKUP_DIR", "Samba backup share path", "host", lambda v: str(Path(v.get("STC_DATA_DIR", ROOT / "data")) / "BACKUP DATA")),
    ("STC_TOOLS_SHARE", "Samba tools share name", "host", lambda v: v.get("STC_TESTING_SHARE", "STC_Tools")),
    ("STC_CACHE_PROFILE", "Installer cache profile", "updater", lambda v: "curated"),
    ("STC_SIGNATURE_IMAGE", "Authenticode verification image", "updater", lambda v: "stc-osslsigncode:latest"),
    ("STC_SCHEDULER", "Scheduler (cron or systemd)", "updater", lambda v: "cron"),
    ("STC_UPDATE_SCHEDULE", "Updater cron expression", "updater", lambda v: "15 3 * * 1,4"),
    ("STC_PERSIST_SCHEDULE", "Self-heal cron expression", "updater", lambda v: "17 * * * *"),
    ("STC_OFFICE_SCHEDULE", "Office refresh cron expression", "updater", lambda v: "30 4 1 * *"),
    ("STC_UPDATE_ONCALENDAR", "Updater systemd OnCalendar", "updater", lambda v: "Mon,Thu *-*-* 03:15:00"),
    ("STC_PERSIST_ONCALENDAR", "Self-heal systemd OnCalendar", "updater", lambda v: "hourly"),
    ("STC_OFFICE_ONCALENDAR", "Office systemd OnCalendar", "updater", lambda v: "*-*-1 04:30:00"),
    ("STC_IVENTOY_ENABLED", "Enable the iVentoy PXE container", "optional", lambda v: "false"),
    ("STC_OFFICE_ENABLED", "Enable the Office LTSC refresh job", "optional", lambda v: "false"),
    ("STC_OFFICE_LANGUAGES", "Office languages (comma-separated)", "optional", lambda v: "en-us"),
    ("STC_OFFICE_PRODUCT", "Office product", "optional", lambda v: "ProPlus2024Volume"),
    ("STC_OFFICE_CHANNEL", "Office channel", "optional", lambda v: "PerpetualVL2024"),
    ("STC_NGINX_CONTAINER", "LAN nginx container name", "optional", lambda v: "stcwinutils-nginx"),
    ("STC_NGINX_REMOTE_CONTAINER", "Remote nginx container name", "optional", lambda v: "stcwinutils-nginx-remote"),
]

SECTION_TITLES = {
    "paths": "Paths",
    "network": "Network and gateway",
    "smb": "SMB quick-mount values",
    "host": "Host integrations",
    "updater": "Updater and scheduler",
    "optional": "Optional components",
}

BOOL_KEYS = {key for key, _, _, _ in FIELDS if key.endswith("_ENABLED")}
ADVANCED = {
    "STC_STAGING_ROOT",
    "STC_BACKUP_ROOT",
    "STC_IVENTOY_DIR",
    "STC_OFFICE_OUT_DIR",
    "STC_GATEWAY_ADMIN_SOCKET",
    "STC_GATEWAY_URL",
    "STC_GATEWAY_REMOTE_HOSTS",
    "STC_SAMBA_DIR",
    "STC_SAMBA_ACCOUNT",
    "STC_SAMBA_BACKUP_SHARE",
    "STC_SAMBA_BACKUP_DIR",
    "STC_TOOLS_SHARE",
    "STC_SIGNATURE_IMAGE",
    "STC_UPDATE_SCHEDULE",
    "STC_PERSIST_SCHEDULE",
    "STC_OFFICE_SCHEDULE",
    "STC_UPDATE_ONCALENDAR",
    "STC_PERSIST_ONCALENDAR",
    "STC_OFFICE_ONCALENDAR",
    "STC_OFFICE_LANGUAGES",
    "STC_OFFICE_PRODUCT",
    "STC_OFFICE_CHANNEL",
    "STC_NGINX_CONTAINER",
    "STC_NGINX_REMOTE_CONTAINER",
}
PATH_KEYS = {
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
}
PORT_KEYS = {"STC_LAN_PORT", "STC_REMOTE_PORT"}
CRON_KEYS = {"STC_UPDATE_SCHEDULE", "STC_PERSIST_SCHEDULE", "STC_OFFICE_SCHEDULE"}


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------


def detect_lan_ip() -> str:
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.settimeout(0.5)
        sock.connect(("8.8.8.8", 80))
        address = sock.getsockname()[0]
        sock.close()
        if address and not address.startswith("127."):
            return address
    except OSError:
        pass
    try:
        output = subprocess.run(
            ["hostname", "-I"], capture_output=True, text=True, timeout=3
        ).stdout.split()
        if output:
            return output[0]
    except (OSError, subprocess.SubprocessError):
        pass
    return "127.0.0.1"


def parse_env(path: Path) -> dict[str, str]:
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


def quote(value: str) -> str:
    if value and re.fullmatch(r"[A-Za-z0-9_./:@+*,%-]+", value):
        return value
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return '"%s"' % escaped


def truthy(value: str | bool | None) -> bool:
    if isinstance(value, bool):
        return value
    return str(value or "").strip().casefold() in ("1", "true", "yes", "on")


def fail(message: str) -> int:
    print("ERROR: " + message, file=sys.stderr)
    return 1


def run(command: list[str], *, dry: bool = False, check: bool = True, cwd: Path = ROOT) -> subprocess.CompletedProcess:
    printable = " ".join(str(part) for part in command)
    print(("would run: " if dry else "run: ") + printable)
    if dry:
        return subprocess.CompletedProcess(command, 0, "", "")
    result = subprocess.run(command, cwd=str(cwd), text=True, capture_output=True)
    if result.stdout.strip():
        print(result.stdout.rstrip())
    if result.stderr.strip():
        print(result.stderr.rstrip(), file=sys.stderr)
    if check and result.returncode != 0:
        raise RuntimeError("%s exited %d" % (printable, result.returncode))
    return result


def resolve_defaults(existing: dict[str, str], overrides: dict[str, str]) -> dict[str, str]:
    values = dict(existing)
    values.update(overrides)
    for key, _label, _section, factory in FIELDS:
        if key not in values or not str(values.get(key, "")).strip():
            if key == "STC_SMB_HOST":
                values[key] = values.get("STC_LAN_IP", "")
            elif key == "STC_SMB_HOST_REMOTE":
                values[key] = values.get("STC_REMOTE_IP", "")
            elif key == "STC_SMB_HOST_ALT":
                values[key] = values.get("STC_SMB_HOST_REMOTE", "")
            elif key == "STC_TOOLS_SHARE":
                values[key] = values.get("STC_TESTING_SHARE", "STC_Tools")
            else:
                values[key] = str(factory(values))
    return values


def validate(key: str, value: str) -> str | None:
    if key in PATH_KEYS:
        if not value:
            return "a path is required"
        if not value.startswith("/"):
            return "use an absolute path"
    if key in PORT_KEYS:
        if not value.isdigit() or not 1 <= int(value) <= 65535:
            return "use a port from 1 to 65535"
    if key in CRON_KEYS:
        parts = value.split()
        if len(parts) != 5:
            return "use a five-field cron expression"
    if key.endswith("_ENABLED") and value.casefold() not in (
        "true",
        "false",
        "1",
        "0",
        "yes",
        "no",
        "on",
        "off",
    ):
        return "use true or false"
    if key == "STC_CACHE_PROFILE" and value not in PROFILES:
        return "choose " + ", ".join(PROFILES)
    if key == "STC_SCHEDULER" and value not in ("cron", "systemd"):
        return "choose cron or systemd"
    if key in ("STC_LAN_IP", "STC_REMOTE_IP", "STC_SMB_HOST", "STC_SMB_HOST_REMOTE", "STC_SMB_HOST_ALT"):
        if value and not re.fullmatch(r"[A-Za-z0-9_.:-]+", value):
            return "use an IP address or DNS name"
    return None


def write_env(values: dict[str, str], path: Path) -> None:
    lines = [
        "# STC WinUtils deployment configuration.",
        "# Generated by ./setup.sh.  Do not commit this file: it contains the",
        "# host-specific addresses and paths for this installation.",
        "",
    ]
    for section, title in SECTION_TITLES.items():
        lines.append("# --- %s ----------------------------------------------------" % title)
        for key, _label, field_section, _factory in FIELDS:
            if field_section != section:
                continue
            value = values.get(key, "")
            if value == "" and key.endswith("_ENABLED"):
                value = "false"
            lines.append("%s=%s" % (key, quote(str(value))))
        lines.append("")
    known = {key for key, _, _, _ in FIELDS}
    extras = {key: value for key, value in values.items() if key.startswith("STC_") and key not in known}
    if extras:
        lines.append("# --- additional overrides --------------------------------------------")
        for key in sorted(extras):
            lines.append("%s=%s" % (key, quote(str(extras[key]))))
        lines.append("")
    path.write_text("\n".join(lines), encoding="utf-8")
    path.chmod(0o600)


def print_summary(values: dict[str, str]) -> None:
    print()
    print("Configuration")
    print("-------------")
    for section, title in SECTION_TITLES.items():
        print("  " + title)
        for key, label, field_section, _factory in FIELDS:
            if field_section != section:
                continue
            value = values.get(key, "")
            if key.endswith("_ENABLED"):
                value = "yes" if truthy(value) else "no"
            print("    %-28s %s" % (label + ":", value))
        print()


def interactive(values: dict[str, str]) -> dict[str, str]:
    print()
    print("STC WinUtils setup")
    print("==================")
    print("Press Enter to accept the value in brackets.  Values are stored in .env.")
    for section, title in SECTION_TITLES.items():
        fields = [
            field for field in FIELDS
            if field[2] == section and field[0] not in ADVANCED
        ]
        if not fields:
            continue
        print()
        print("[%s]" % title)
        for key, label, _section, _factory in fields:
            default = values.get(key, "")
            while True:
                suffix = " [%s]" % ("yes/no" if key.endswith("_ENABLED") else default)
                raw = input("  %s%s: " % (label, suffix)).strip()
                if not raw:
                    value = "true" if key.endswith("_ENABLED") and truthy(default) else (
                        "false" if key.endswith("_ENABLED") else default
                    )
                elif key.endswith("_ENABLED"):
                    value = "true" if truthy(raw) else "false"
                else:
                    value = raw
                problem = validate(key, value)
                if problem:
                    print("    " + problem)
                    continue
                values[key] = value
                break
    return values


# ---------------------------------------------------------------------------
# actions
# ---------------------------------------------------------------------------


def create_directories(values: dict[str, str], dry: bool) -> None:
    directories = [
        values["STC_BASE_DIR"],
        values["STC_DATA_DIR"],
        values["STC_TOOLS_DIR"],
        values["STC_APPS_ROOT"],
        values["STC_STAGING_ROOT"],
        values["STC_BACKUP_ROOT"],
        values["STC_OFFICE_OUT_DIR"],
        str(Path(values["STC_BASE_DIR"]) / "logs"),
        str(Path(values["STC_BASE_DIR"]) / ".cache"),
    ]
    if truthy(values.get("STC_IVENTOY_ENABLED")):
        directories += [
            str(Path(values["STC_IVENTOY_DIR"]) / "iso"),
            str(Path(values["STC_IVENTOY_DIR"]) / "data"),
        ]
    for directory in directories:
        print(("would create: " if dry else "create: ") + directory)
        if not dry:
            Path(directory).mkdir(parents=True, exist_ok=True)


def render(dry: bool) -> None:
    run([sys.executable, str(RENDER), "--env-file", str(ENV_FILE)], dry=dry)


def apply_profile(profile: str, download: bool, dry: bool) -> None:
    command = [sys.executable, str(APPSTORE), "profile", "--set", profile, "--apply"]
    if download:
        command += ["--download", "--reconcile"]
    run(command, dry=dry)


def compose_command(values: dict[str, str]) -> list[str]:
    command = ["docker", "compose"]
    if truthy(values.get("STC_REMOTE_ENABLED")):
        command += ["--profile", "remote"]
    if truthy(values.get("STC_IVENTOY_ENABLED")):
        command += ["--profile", "iventoy"]
    command += ["up", "-d"]
    return command


def start_containers(values: dict[str, str], dry: bool) -> None:
    if not shutil.which("docker"):
        print("WARNING: docker is not installed; skipping container start.", file=sys.stderr)
        return
    if not dry and subprocess.run(["docker", "info"], capture_output=True).returncode != 0:
        print("WARNING: the Docker daemon is not reachable; skipping container start.", file=sys.stderr)
        return
    run(compose_command(values), dry=dry)


def install_schedule(values: dict[str, str], dry: bool) -> None:
    scheduler = values.get("STC_SCHEDULER", "cron").casefold()
    script = "install_systemd.sh" if scheduler == "systemd" else "install_cron.sh"
    command = [str(ROOT / script)]
    if os.geteuid() != 0:
        if shutil.which("sudo") and subprocess.run(["sudo", "-n", "true"], capture_output=True).returncode == 0:
            command = ["sudo"] + command
        else:
            print(
                "WARNING: %s needs root.  Re-run with sudo, or run: sudo %s"
                % (script, ROOT / script),
                file=sys.stderr,
            )
            return
    run(command, dry=dry)


def host_integration(dry: bool) -> None:
    script = ROOT / "ensure-host-persistence.sh"
    command = [str(script)]
    if os.geteuid() != 0:
        if shutil.which("sudo") and subprocess.run(["sudo", "-n", "true"], capture_output=True).returncode == 0:
            command = ["sudo"] + command
        else:
            print("WARNING: run sudo %s to restore Samba/gateway units." % script, file=sys.stderr)
            return
    run(command, dry=dry)


# ---------------------------------------------------------------------------
# doctor
# ---------------------------------------------------------------------------


def container_running(name: str) -> bool:
    result = subprocess.run(
        ["docker", "inspect", "-f", "{{.State.Running}}", name],
        capture_output=True,
        text=True,
    )
    return result.returncode == 0 and result.stdout.strip() == "true"


def check(dry_run: bool = True) -> dict:
    result = {"ok": True, "checks": []}

    def add(name: str, ok: bool, detail: str) -> None:
        result["checks"].append({"name": name, "ok": ok, "detail": detail})
        if not ok:
            result["ok"] = False

    values = resolve_defaults(parse_env(ENV_FILE), {})
    add(".env", ENV_FILE.is_file(), str(ENV_FILE))

    generated = subprocess.run(
        [sys.executable, str(RENDER), "--env-file", str(ENV_FILE), "--check"],
        capture_output=True,
        text=True,
    )
    add(
        "generated config",
        generated.returncode == 0,
        (generated.stdout or generated.stderr).strip().splitlines()[-1] if (generated.stdout or generated.stderr).strip() else "render --check failed",
    )

    for key in ("STC_DATA_DIR", "STC_TOOLS_DIR", "STC_APPS_ROOT"):
        path = Path(values.get(key, ""))
        add(key, path.is_dir(), str(path))

    if shutil.which("docker"):
        info = subprocess.run(["docker", "info"], capture_output=True)
        add("docker daemon", info.returncode == 0, "reachable" if info.returncode == 0 else "not reachable")
        compose = subprocess.run(
            ["docker", "compose", "config", "-q"],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
        )
        add("compose file", compose.returncode == 0, (compose.stderr or "valid").strip()[-200:])
    else:
        add("docker", False, "not installed")

    http_targets = [
        ("STC_LAN_PORT", values.get("STC_NGINX_CONTAINER", "stcwinutils-nginx")),
    ]
    if truthy(values.get("STC_REMOTE_ENABLED")):
        http_targets.append(
            ("STC_REMOTE_PORT", values.get("STC_NGINX_REMOTE_CONTAINER", "stcwinutils-nginx-remote"))
        )
    for port_key, container in http_targets:
        port = int(values.get(port_key, "0") or 0)
        if not (shutil.which("docker") and container_running(container)):
            add(port_key, False, "container %s is not running" % container)
            continue
        url = "http://127.0.0.1:%d/" % port
        try:
            import urllib.request

            with urllib.request.urlopen(url, timeout=2) as response:
                add(port_key, response.status == 200, "HTTP %d" % response.status)
        except Exception as exc:  # noqa: BLE001
            add(port_key, False, "HTTP check failed: %s" % exc)

    profile = values.get("STC_CACHE_PROFILE", "curated")
    try:
        import json as _json

        catalog = _json.loads((ROOT / "html" / "applications.json").read_text(encoding="utf-8"))
        apps = [app for entries in catalog.values() for app in entries]
        mirrored = sum(1 for app in apps if app.get("Cache", True))
        add("cache profile", profile in PROFILES, "%s (%d mirrored)" % (profile, mirrored))
    except (OSError, ValueError) as exc:
        add("catalog", False, str(exc))

    scheduler = values.get("STC_SCHEDULER", "cron")
    if scheduler == "systemd":
        script = ROOT / "install_systemd.sh"
    else:
        script = ROOT / "install_cron.sh"
    schedule = subprocess.run([str(script), "--check"], capture_output=True, text=True)
    detail = (schedule.stdout or schedule.stderr).strip().splitlines()
    detail = detail[-1] if detail else "no output"
    add(
        "schedule",
        schedule.returncode == 0,
        detail if schedule.returncode == 0 else detail + " (run sudo %s)" % script.name,
    )

    return result


def print_doctor(result: dict) -> None:
    print("STC WinUtils doctor")
    print("===================")
    for item in result["checks"]:
        print("  [%s] %-18s %s" % ("ok" if item["ok"] else "FAIL", item["name"], item["detail"]))
    print()
    print("result: " + ("ok" if result["ok"] else "attention required"))


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--apply", action="store_true", help="apply without asking for confirmation")
    parser.add_argument("--non-interactive", action="store_true", help="never prompt; use .env/flags")
    parser.add_argument("--dry-run", action="store_true", help="show actions without changing anything")
    parser.add_argument("--render", action="store_true", help="only render settings.json / win")
    parser.add_argument("--doctor", action="store_true", help="run read-only health checks")
    parser.add_argument("--json", action="store_true", help="machine-readable doctor output")
    parser.add_argument("--profile", choices=PROFILES, help="cache profile to apply")
    parser.add_argument("--download", action="store_true", help="download installers while applying a profile")
    parser.add_argument("--no-containers", action="store_true", help="do not start/update containers")
    parser.add_argument("--no-scheduler", action="store_true", help="do not install the schedule")
    parser.add_argument("--no-host-integration", action="store_true", help="do not restore Samba/gateway units")
    parser.add_argument("--set", action="append", default=[], metavar="KEY=VALUE", help="override any .env value")
    parser.add_argument("--lan-ip", help="shortcut for --set STC_LAN_IP=...")
    parser.add_argument("--lan-port", help="shortcut for --set STC_LAN_PORT=...")
    parser.add_argument("--remote-ip", help="shortcut for --set STC_REMOTE_IP=...")
    parser.add_argument("--remote-port", help="shortcut for --set STC_REMOTE_PORT=...")
    parser.add_argument("--data-dir", help="shortcut for --set STC_DATA_DIR=...")
    args = parser.parse_args(argv)

    overrides: dict[str, str] = {}
    for item in args.set:
        if "=" not in item:
            return fail("--set expects KEY=VALUE, got %r" % item)
        key, value = item.split("=", 1)
        overrides[key.strip()] = value
    for key, value in (
        ("STC_LAN_IP", args.lan_ip),
        ("STC_LAN_PORT", args.lan_port),
        ("STC_REMOTE_IP", args.remote_ip),
        ("STC_REMOTE_PORT", args.remote_port),
        ("STC_DATA_DIR", args.data_dir),
    ):
        if value:
            overrides[key] = value
    if args.profile:
        overrides["STC_CACHE_PROFILE"] = args.profile

    if args.doctor:
        result = check()
        if args.json:
            print(json.dumps(result, indent=2))
        else:
            print_doctor(result)
        return 0 if result["ok"] else 1

    if args.render:
        render(args.dry_run)
        return 0

    if not ENV_FILE.is_file() and args.non_interactive and not overrides:
        return fail("no .env yet; run ./setup.sh interactively or pass --set values")

    existing = parse_env(ENV_FILE)
    values = resolve_defaults(existing, overrides)

    if not args.non_interactive and not args.apply:
        values = interactive(values)

    for key in overrides:
        problem = validate(key, values.get(key, ""))
        if problem:
            return fail("%s: %s" % (key, problem))

    print_summary(values)

    if args.dry_run:
        print("Dry run: no changes will be made.")
    elif not args.apply:
        answer = input("Apply this configuration? [y/N]: ").strip().casefold()
        if answer not in ("y", "yes"):
            print("Nothing changed.")
            return 0

    try:
        if not args.dry_run:
            write_env(values, ENV_FILE)
            print("wrote " + str(ENV_FILE))
        create_directories(values, args.dry_run)
        render(args.dry_run)
        if not args.no_scheduler or not args.no_host_integration:
            if not args.no_scheduler:
                install_schedule(values, args.dry_run)
            if not args.no_host_integration:
                host_integration(args.dry_run)
        else:
            print("schedule/host integration skipped")
        if not args.no_containers:
            start_containers(values, args.dry_run)
        profile = values.get("STC_CACHE_PROFILE", "curated")
        if profile not in PROFILES:
            return fail("invalid STC_CACHE_PROFILE=%r" % profile)
        apply_profile(profile, args.download, args.dry_run)
    except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
        return fail(str(exc))

    if not args.dry_run:
        result = check()
        print_doctor(result)
        return 0 if result["ok"] else 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
