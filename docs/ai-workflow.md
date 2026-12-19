# AI workflow — token-efficient, surgical, verified

Contract for agents working in this repo. `AGENTS.md` is the short always-on
version; this file is the detail. Skills live in `.opencode/skills/`.

## Why

The five hot files are ~8,000 lines / ~120k tokens if read raw
(`appstore.py` 2.3k, `stcwinutils.ps1` 2.4k, `applications.json` 4.6k,
modules ~2k, `launcher.ps1` 0.3k). The depot has 242 catalog entries across two
web roots, 60 manifest entries, and 7 containers. Unstructured exploration costs
more than the change itself. The workflow replaces reading with **probing**, and
replaces "run everything" with **change-aware checks**.

## Loop

| Phase | Action | Token target |
|---|---|---|
| 1 Probe | `probe.py` (or `/probe`); `git status --short` | ≤1.5k |
| 2 Locate | symbol index / `grep -n`, then `read` ±15 lines | ≤1k |
| 3 Plan | ≤10 lines: files, trees, services, check tier, rollback | ≤300 |
| 4 Snapshot | `.opencode/skills/stc-edit/scripts/snapshot.sh <files>` | ~50 |
| 5 Edit | one logical change, anchored, verified immediately | diff only |
| 6 Verify | `verify.py --changed` (tier by blast radius) | ≤100 |
| 7 Report | `Changed / Evidence / Risk / Next` | ≤15 lines |

Stop and ask when: the change would touch production state (deploy, cron, samba,
containers, `<data-root>`), the edit exceeds ~40 lines / 20% of a file, or two
consecutive checks fail for different reasons.

## Output contract

Every tool we own prints one of:

```
PASS <check> <ms>
FAIL <check> <file>:<line> <one-line reason>
SKIP <check> <reason>
```

Rules:

- Success lines are one line each. Failure detail is capped at 20 lines.
- Full logs go to `.cache/` and are referenced by path, never pasted.
- `q.sh` wraps third-party commands: exit code + duration + last N lines.
- JSON state is projected with `jq -c`, never printed as tables.
- After two failures on the same check, print the 60-line log tail (precision
  beats brevity at that point).

## Verification tiers

Tier is chosen by blast radius, not by habit. `verify.py` maps changed paths to
checks; `--all` is for pre-deploy.

| Tier | Checks | Typical cost |
|---|---|---|
| T0 syntax | `ast.parse`, JSON parse, `bash -n`, XML parse, PS AST parse (pwsh container) | <2 s |
| T1 invariants | catalog schema/uniqueness, manifest↔disk, two-tree sync, BOM/encoding | ~0.3 s |
| T2 behavior | stdlib `unittest` for pure helpers (`tests/test_appstore.py`) | ~0.2 s |
| T3 integration | `docker compose config -q`, `nginx -t` in container, HTTP 200 | ~1 s |
| T4 live (opt-in `--net`) | `appstore.py check --app <one> --json`, updater freshness | minutes |

T4 and anything that writes (`update --apply`, Office refresh) are **manual** and
explicitly approved. They are not verification.

### Conflict resolution (important)

`html/` and `stcwinutils-remote/` are not byte-identical by design:

- **must be byte-identical:** `applications.json`, `tweaks.json`,
  `tweak-presets.json`, `packages.json`, `inputXML.xaml`, `default.conf`,
  `StcAppItem.dll`, `modules/install-common.ps1`, `modules/tweaks-engine.ps1`.
- **endpoint-only differences allowed:** `settings.json`, `stcwinutils.ps1`,
  `win`, `launcher.ps1`, `modules/{installers,menu,tweaks}.ps1`. After stripping
  comments and masking URLs/hosts/ports, their code lines must match as a multiset.
  A real fix applied to one tree shows up here as drift.
- **generated, never compared:** `updater-status.json`.

## Surgical edits

1. Snapshot touched files → `backups/pre-<slug>-<ts>/` (repo convention) plus
   `git diff` availability.
2. Locate the smallest unique anchor. Include one neighbouring line if the anchor
   is not unique.
3. Change one logical thing. Do not reformat, reorder keys, or "clean up" nearby
   code in the same edit.
4. Preserve encoding: BOM required for `stcwinutils.ps1`, `settings.json`,
   `tweaks.json`, `tweak-presets.json`; no BOM for modules, `win`, `launcher.ps1`,
   `applications.json`. LF only.
5. Re-run `verify.py --changed` immediately. A second unrelated change before
   verification makes failures ambiguous.

## Rollback

- `git restore --source=HEAD -- <file>` (working tree) or `/undo` in-session
  (snapshots need git).
- File-level: `cp backups/pre-<slug>-<ts>/<relpath> <relpath>`.
- Installer-level: `appstore.py rollback --app <name> --list` (depot, not code).
- Host-level: see `stc-ops/references/host.md`.

## Definition of done

- `verify.py --changed` green (or `--all` for deploy work), with the exact command
  and result in the report.
- `git diff --stat` shows only intended files; `git status` shows no stray files.
- Both trees updated where the change is shared.
- Deploy-path changes include the smoke evidence (HTTP/container/status), or an
  explicit "not deployed" note.
