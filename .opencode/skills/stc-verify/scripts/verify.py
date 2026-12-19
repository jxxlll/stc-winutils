#!/usr/bin/env python3
"""Change-aware verification for STC WinUtils.

Read-only except for its own log under .cache/verify/. Never touches the depot,
containers, cron, or Samba. Exit code 1 when any check fails.

Usage:
  verify.py                  # checks for git-changed files (default)
  verify.py --all            # everything at the requested level
  verify.py --paths a b      # explicit paths
  verify.py --level 0        # syntax only
  verify.py --level 3 --all  # pre-deploy (compose/nginx/HTTP smoke)
  verify.py --offline --all  # CI/fresh clone: no depot, containers or HTTP
  verify.py --list           # show path -> checks mapping
"""

from __future__ import annotations

import argparse
import ast
import json
import os
import re
import shutil
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from pathlib import Path

LIB = Path(__file__).resolve().parents[3] / "lib"
if not LIB.is_dir():
    raise SystemExit(f"verify.py: shared library not found at {LIB}")
sys.path.insert(0, str(LIB))

import stc_repo as repo  # noqa: E402

BOM = b"\xef\xbb\xbf"
PYTHON = sys.executable or "python3"


class Skip(Exception):
    """Check not applicable in this environment."""


# check id -> tier
TIERS = {
    "py-syntax": 0,
    "json-syntax": 0,
    "sh-syntax": 0,
    "ps-parse": 0,
    "xml-syntax": 0,
    "skill-frontmatter": 0,
    "catalog-schema": 1,
    "catalog-sync": 1,
    "manifest": 1,
    "encoding": 1,
    "unit": 2,
    "compose": 3,
    "nginx-conf": 3,
    "http-smoke": 3,
}


def normalize_path(value: str) -> str:
    path = value.strip().strip('"').replace("\\", "/")
    while path.startswith("./"):
        path = path[2:]
    return path


def relative(path: Path, root: Path) -> str:
    return path.resolve().relative_to(root.resolve()).as_posix()


def iter_repo_files(root: Path):
    prune = {
        ".git",
        ".cache",
        "backups",
        "logs",
        "__pycache__",
        "node_modules",
        "data",
    }
    for current, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if d not in prune]
        here = Path(current).relative_to(root)
        parts = set(here.parts)
        if parts & {"cache", "download", "odt"} and here.parts[:1] == ("office",):
            dirs[:] = []
            continue
        for name in files:
            yield (here / name).as_posix()


def changed_files(root: Path) -> list[str]:
    code, out, err = repo.run(
        ["git", "-C", str(root), "status", "--porcelain"], timeout=10
    )
    if code != 0:
        raise SystemExit(
            "verify.py: git is not available; pass --all or --paths\n" + (err or "")
        )
    paths: list[str] = []
    for line in out.splitlines():
        if not line.strip():
            continue
        name = line[2:].lstrip()
        if " -> " in name:  # rename: check the new path
            name = name.split(" -> ", 1)[1]
        paths.append(normalize_path(name))
    return paths


def map_checks(paths: list[str]) -> set[str]:
    selected: set[str] = set()

    def add(*ids: str) -> None:
        selected.update(ids)

    for raw in paths:
        path = raw.replace("\\", "/")
        name = Path(path).name
        if path.startswith("html/") or path.startswith("stcwinutils-remote/"):
            if path.endswith((".ps1", ".json", ".conf", ".xaml")) or name == "win":
                add("catalog-sync", "encoding")
        if path.endswith(".py") or path.startswith("tests/"):
            add("py-syntax")
        if path.startswith("tests/"):
            add("unit")
        if path.endswith(".json"):
            add("json-syntax")
        if name == "applications.json":
            add("catalog-schema")
        if name == "manifest.json":
            add("manifest")
        if path.endswith(".ps1") or name == "win":
            add("ps-parse")
        if path.endswith(".sh"):
            add("sh-syntax")
        if path.endswith(".conf"):
            add("nginx-conf")
        if path.endswith((".xaml", ".xml")):
            add("xml-syntax")
        if name == "docker-compose.yml":
            add("compose")
        if name == "SKILL.md" and path.startswith(".opencode/skills/"):
            add("skill-frontmatter")
        if path.endswith(".md") and path.startswith(".opencode/agents/"):
            add("agent-frontmatter", "skill-frontmatter")
        if path.endswith(".md") and path.startswith(".opencode/commands/"):
            add("skill-frontmatter")
    return selected


def check_py_syntax(ctx):
    failures = []
    for path in ctx["paths"]:
        if not path.endswith(".py"):
            continue
        target = ctx["root"] / path
        try:
            source = target.read_text(encoding="utf-8")
        except OSError as exc:
            failures.append(f"{path}: {exc}")
            continue
        try:
            ast.parse(source, filename=path)
        except SyntaxError as exc:
            failures.append(f"{path}:{exc.lineno}: {exc.msg}")
    return failures[:5]


def check_json_syntax(ctx):
    failures = []
    for path in ctx["paths"]:
        if not path.endswith(".json"):
            continue
        try:
            json.loads((ctx["root"] / path).read_text(encoding="utf-8-sig"))
        except json.JSONDecodeError as exc:
            failures.append(f"{path}:{exc.lineno}: {exc.msg}")
        except OSError as exc:
            failures.append(f"{path}: {exc}")
    return failures[:5]


def check_xml_syntax(ctx):
    failures = []
    for path in ctx["paths"]:
        if not path.endswith((".xaml", ".xml")):
            continue
        try:
            ET.parse(ctx["root"] / path)
        except ET.ParseError as exc:
            failures.append(f"{path}: {exc}")
        except OSError as exc:
            failures.append(f"{path}: {exc}")
    return failures[:5]


def check_sh_syntax(ctx):
    failures = []
    for path in ctx["paths"]:
        if not path.endswith(".sh"):
            continue
        code, _, err = repo.run(["bash", "-n", str(ctx["root"] / path)], timeout=10)
        if code != 0:
            failures.append(f"{path}: {err.splitlines()[-1] if err else 'syntax error'}")
    return failures[:5]


def check_ps_parse(ctx):
    targets = [
        path
        for path in ctx["paths"]
        if path.endswith(".ps1") or Path(path).name == "win"
    ]
    if not targets:
        return []
    missing = [path for path in targets if not (ctx["root"] / path).is_file()]
    if missing:
        return [f"{path}: missing" for path in missing[:5]]
    if not shutil.which("docker"):
        raise Skip("docker unavailable (PS AST parse needs the pwsh image)")

    def quote(value: str) -> str:
        return "'" + value.replace("'", "''") + "'"

    script = (
        "$bad=0;$files=@(" + ",".join(quote(p) for p in targets) + ");"
        "foreach($f in $files){$e=$null;$t=$null;"
        '[void][System.Management.Automation.Language.Parser]::ParseFile("/w/"+$f,[ref]$t,[ref]$e);'
        'if($e){foreach($x in $e){Write-Output ("{0}:{1}: {2}" -f $f,$x.Extent.StartLineNumber,$x.Message);$bad=1}}};'
        "exit $bad"
    )
    cmd = [
        "docker",
        "run",
        "--rm",
        "--network",
        "none",
        "-v",
        f"{ctx['root']}:/w:ro",
        "mcr.microsoft.com/powershell:lts-alpine",
        "pwsh",
        "-NoProfile",
        "-Command",
        script,
    ]
    code, out, err = repo.run(cmd, timeout=120)
    if code == 127:
        raise Skip("docker/pwsh image unavailable")
    if code != 0:
        lines = [line for line in out.splitlines() if line.strip()]
        if not lines:
            lines = [err[:300] or "parse failed"]
        return lines[:10]
    return []


def check_catalog_schema(ctx):
    stats = repo.catalog_stats(ctx["root"])
    if stats.get("error"):
        return [stats["error"]]
    failures = []
    for key in stats["duplicate_keys"][:3]:
        failures.append(f"{key}: duplicate key")
    for key in stats["duplicate_names"][:3]:
        failures.append(f"{key}: duplicate name")
    for key in stats["missing_required"][:3]:
        failures.append(key)
    for key in stats["missing_url"][:3]:
        failures.append(f"{key}: missing Url (not winget/manual)")
    for key in stats["category_mismatch"][:3]:
        failures.append(key)
    return failures


def check_catalog_sync(ctx):
    result = repo.tree_sync(ctx["root"])
    return [f"{entry['file']}: {entry['detail']}" for entry in result["drift"]][:8]


def check_manifest(ctx):
    if ctx.get("offline"):
        raise Skip("offline mode: no live depot or manifest")
    stats = repo.manifest_stats(ctx["root"])
    if stats.get("error"):
        return [stats["error"]]
    failures = [f"{key}: not on disk" for key in stats["missing"][:3]]
    failures += [f"{key}: size differs from manifest" for key in stats["size_mismatch"][:3]]
    failures += stats["invalid"][:3]
    return failures


def check_encoding(ctx):
    failures = []
    for path in ctx["paths"]:
        if not (path.startswith("html/") or path.startswith("stcwinutils-remote/")):
            continue
        name = Path(path).name
        if not (path.endswith(repo.TEXT_SUFFIXES) or name == "win"):
            continue
        target = ctx["root"] / path
        try:
            raw = target.read_bytes()
        except OSError as exc:
            failures.append(f"{path}: {exc}")
            continue
        has_bom = raw.startswith(BOM)
        if path in repo.BOM_REQUIRED and not has_bom:
            failures.append(f"{path}: missing UTF-8 BOM")
        if path not in repo.BOM_REQUIRED and has_bom:
            failures.append(f"{path}: unexpected UTF-8 BOM")
        try:
            raw.decode("utf-8-sig")
        except UnicodeDecodeError as exc:
            failures.append(f"{path}: not UTF-8 ({exc.reason} at byte {exc.start})")
        if b"\r\n" in raw:
            failures.append(f"{path}: CRLF line endings (repo uses LF)")
    return failures[:8]


def check_unit(ctx):
    tests = ctx["root"] / "tests"
    if not tests.is_dir():
        raise Skip("no tests/ directory")
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    try:
        proc = subprocess.run(
            [PYTHON, "-m", "unittest", "discover", "-s", "tests", "-t", ".", "-q"],
            cwd=str(ctx["root"]),
            capture_output=True,
            text=True,
            errors="replace",
            timeout=180,
            env=env,
        )
    except subprocess.TimeoutExpired:
        return ["unit tests timed out after 180s"]
    if proc.returncode == 0:
        return []
    tail = [
        line
        for line in (proc.stderr + "\n" + proc.stdout).splitlines()
        if line.strip() and not line.startswith("=")
    ]
    return tail[-8:] or ["unit tests failed"]


def check_compose(ctx):
    if not shutil.which("docker"):
        raise Skip("docker unavailable")
    code, out, err = repo.run(
        ["docker", "compose", "config", "-q"], timeout=60
    )
    if code == 127:
        raise Skip("docker compose plugin unavailable")
    if code != 0:
        return (err or out or "compose config failed").splitlines()[-5:]
    return []


def check_nginx_conf(ctx):
    targets = [path for path in ctx["paths"] if path.endswith(".conf")]
    if not shutil.which("docker"):
        raise Skip("docker unavailable")
    failures = []
    for path in targets[:4]:
        source = ctx["root"] / path
        if not source.is_file():
            failures.append(f"{path}: missing")
            continue
        cmd = [
            "docker",
            "run",
            "--rm",
            "--network",
            "none",
            "-v",
            f"{source}:/etc/nginx/conf.d/default.conf:ro",
            "nginx:alpine",
            "nginx",
            "-t",
        ]
        code, out, err = repo.run(cmd, timeout=60)
        if code == 127:
            raise Skip("nginx image unavailable")
        text = out + "\n" + err
        if code != 0 or "test is successful" not in text:
            detail = next(
                (line for line in text.splitlines() if "emerg" in line or "error" in line),
                text.splitlines()[-1] if text.splitlines() else "nginx -t failed",
            )
            failures.append(f"{path}: {detail.strip()[:180]}")
    return failures[:5]


def check_http_smoke(ctx):
    if ctx.get("offline"):
        raise Skip("offline mode: no containers or HTTP")
    services = repo.service_stats()
    containers = services["containers"]
    if not services["docker"]:
        raise Skip("docker unavailable")
    if not any(name in containers for name in ("stcwinutils-nginx", "stcwinutils-nginx-remote")):
        raise Skip("web containers are not running")
    failures = []
    for port, code in services["http"].items():
        if str(code) != "200":
            failures.append(f"http://127.0.0.1:{port}/ -> {code}")
    return failures


def parse_frontmatter(text: str) -> dict[str, str]:
    if not text.startswith("---"):
        return {}
    end = text.find("\n---", 3)
    if end < 0:
        return {}
    fields: dict[str, str] = {}
    current = None
    for line in text[3:end].splitlines():
        match = re.match(r"^([A-Za-z0-9_/-]+):\s*(.*)$", line)
        if match:
            key, value = match.group(1), match.group(2).strip()
            fields[key] = value
            current = key
        elif current and line.startswith((" ", "\t")):
            fields[current] = (fields[current] + " " + line.strip()).strip()
    for key, value in fields.items():
        fields[key] = value.strip(">|- ").strip()
    return fields


def check_frontmatter(ctx):
    failures = []
    targets = []
    for path in ctx["paths"]:
        if Path(path).name == "SKILL.md" and path.startswith(".opencode/skills/"):
            targets.append((path, "skill"))
        elif path.endswith(".md") and path.startswith(".opencode/agents/"):
            targets.append((path, "agent"))
        elif path.endswith(".md") and path.startswith(".opencode/commands/"):
            targets.append((path, "command"))
    for path, kind in targets:
        try:
            text = (ctx["root"] / path).read_text(encoding="utf-8")
        except OSError as exc:
            failures.append(f"{path}: {exc}")
            continue
        fields = parse_frontmatter(text)
        if not fields:
            failures.append(f"{path}: missing YAML frontmatter")
            continue
        if kind == "skill":
            skill_id = Path(path).parent.name
            if not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", skill_id):
                failures.append(f"{path}: id '{skill_id}' is not kebab-case")
            if not fields.get("name"):
                failures.append(f"{path}: missing name")
            description = fields.get("description", "")
            if len(description) < 40:
                failures.append(f"{path}: description too short ({len(description)})")
        else:
            if not fields.get("description"):
                failures.append(f"{path}: missing description")
            if kind == "agent" and not fields.get("mode"):
                failures.append(f"{path}: missing mode")
    return failures[:8]


CHECKS = {
    "py-syntax": check_py_syntax,
    "json-syntax": check_json_syntax,
    "sh-syntax": check_sh_syntax,
    "ps-parse": check_ps_parse,
    "xml-syntax": check_xml_syntax,
    "skill-frontmatter": check_frontmatter,
    "catalog-schema": check_catalog_schema,
    "catalog-sync": check_catalog_sync,
    "manifest": check_manifest,
    "encoding": check_encoding,
    "unit": check_unit,
    "compose": check_compose,
    "nginx-conf": check_nginx_conf,
    "http-smoke": check_http_smoke,
}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="STC WinUtils verification")
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument("--all", action="store_true", help="verify the whole repo")
    scope.add_argument("--paths", nargs="+", help="explicit repo-relative paths")
    scope.add_argument("--changed", action="store_true", help="git-changed files (default)")
    parser.add_argument(
        "--level", type=int, choices=(0, 1, 2, 3), default=3, help="max tier"
    )
    parser.add_argument("--json", action="store_true", help="machine-readable report")
    parser.add_argument("--offline", action="store_true", help="skip live depot/container checks")
    parser.add_argument("--list", action="store_true", help="show path->checks mapping")
    args = parser.parse_args(argv)

    root = repo.ROOT
    if args.paths:
        paths = [normalize_path(item) for item in args.paths]
    elif args.all:
        paths = list(iter_repo_files(root))
    else:
        paths = changed_files(root)

    if args.list:
        for path in paths:
            print(f"{path}: {', '.join(sorted(map_checks([path]))) or '-'}")
        return 0

    selected = set(CHECKS) if args.all else map_checks(paths)
    selected = {name for name in selected if TIERS[name] <= args.level}

    if not selected:
        print(f"verify: 0 checks (no code change in {len(paths)} path(s))")
        return 0

    ctx = {"root": root, "paths": paths, "all": args.all, "offline": args.offline}
    log_dir = root / ".cache" / "verify"
    log_dir.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    log_path = log_dir / f"{stamp}-{os.getpid()}.log"

    results = []
    started = time.perf_counter()
    for name in CHECKS:
        if name not in selected:
            continue
        check_started = time.perf_counter()
        try:
            failures = CHECKS[name](ctx) or []
            status = "PASS" if not failures else "FAIL"
        except Skip as exc:
            failures, status = [str(exc)], "SKIP"
        except Exception as exc:  # a broken check must not hide the others
            failures, status = [f"{type(exc).__name__}: {exc}"], "FAIL"
        elapsed = int((time.perf_counter() - check_started) * 1000)
        results.append({"check": name, "status": status, "ms": elapsed, "failures": failures})

    total_ms = int((time.perf_counter() - started) * 1000)
    passed = sum(1 for r in results if r["status"] == "PASS")
    failed = sum(1 for r in results if r["status"] == "FAIL")
    skipped = sum(1 for r in results if r["status"] == "SKIP")

    log_lines = [f"verify scope={'all' if args.all else 'changed'} level={args.level}"]
    log_lines.append(f"paths: {', '.join(paths[:20])}{' ...' if len(paths) > 20 else ''}")
    for item in results:
        log_lines.append(f"{item['status']} {item['check']} {item['ms']}ms")
        for line in item["failures"]:
            log_lines.append(f"    {line}")
    log_path.write_text("\n".join(log_lines) + "\n", encoding="utf-8")

    if args.json:
        print(
            json.dumps(
                {
                    "scope": "all" if args.all else "changed",
                    "level": args.level,
                    "total_ms": total_ms,
                    "passed": passed,
                    "failed": failed,
                    "skipped": skipped,
                    "results": results,
                    "log": relative(log_path, root),
                },
                indent=2,
            )
        )
    else:
        print(
            f"verify: {len(results)} checks  {passed} pass  {failed} fail  "
            f"{skipped} skip  ({total_ms}ms)"
        )
        for item in results:
            if item["status"] != "PASS":
                print(f"{item['status']} {item['check']}")
                for line in item["failures"][:6]:
                    print(f"  {line}")
        if failed:
            print(f"log: {relative(log_path, root)}")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
