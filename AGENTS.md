# STC WinUtils — agent rules

Windows installer depot (`<apps-root>`), a WPF PowerShell client,
a Python updater, and optional Linux/CasaOS host glue. Two web roots must stay in
sync: `html/` (LAN, port 8088, gateway 80) and `stcwinutils-remote/` (optional
VPN/mesh tree, port 8089, compose profile `remote`).

## Always

1. **Probe before reading.** `python3 .opencode/skills/stc-project/scripts/probe.py`
   → ≤12 lines of state. Read `stc-project/SKILL.md` if you need the map.
2. **Load the skill first.** Use the router below before touching a domain file.
   Skills carry the idioms, so you generate from a template instead of re-reading 20k tokens.
3. **Never read a whole large file.** `grep` for the anchor, then `read` with
   `offset`/`limit` (±15 lines). Files >300 lines are read-only in slices
   (`appstore.py` 2.3k, `stcwinutils.ps1` 2.4k, `applications.json` 4.6k).
4. **Edit surgically.** `stc-edit`: snapshot, unique anchor + context, one logical
   change, ≤~40 lines per edit, preserve BOM/line endings. No whole-file rewrites.
5. **Verify after every edit.** `python3 .opencode/skills/stc-verify/scripts/verify.py --changed`.
   Full `--all` before deploy. Never "looks fine" without a passing check.
6. **Report ≤15 lines:** `Changed / Evidence / Risk / Next`, with `file:line` and log paths.

## Router

| Request touches | Load | First action |
|---|---|---|
| Session start, "where/why", unknown state | `stc-project` | run `probe.py` |
| Any file change | `stc-edit` | snapshot the files first |
| `appstore.py`, `winget_resolver.py`, `tools/*.py`, `catalog/`, `applications.json`, `manifest.json` | `stc-python` | read the matching reference template |
| `*.ps1`, `win`, `launcher.ps1`, `modules/`, WPF/client behavior | `stc-powershell` | confirm tree + PS 5.1 constraint |
| cron, samba, nginx, compose, iVentoy, Office ISO, deploy, reboot | `stc-ops` | read invariants before any command |
| "test / verify / broken / regression" | `stc-verify` | `verify.py --changed` or `--all` |
| branch, squash, tag, push, release | `docs/ai-workflow.md` | follow the Git flow section |

Order: `stc-project` (if state unknown) → domain skill → `stc-edit` → `stc-verify`.

## Hard boundaries

- **Never** run `appstore.py update --apply`, `refresh-office.sh`, `install_cron.sh`,
  `ensure-host-persistence.sh`, or `docker compose down` as a "test". They mutate
  the depot, host, or scheduled state. Deploy steps are manual and gated on approval.
- Do not edit generated files by hand: `updater-status.json`, `manifest.json` (except
  via `appstore.py baseline`), `.cache/`, `__pycache__/`, `office/cache/`.
- `applications.json` is hand-extensible but machine-maintained: keep schema, then run
  `verify.py`. Add the same entry to **both** trees (or run the documented sync step).
- PS 5.1 only: no `??`, `?.`, ternary `? :`, `ForEach-Object -Parallel`. `stcwinutils.ps1`
  keeps its UTF-8 BOM; module files and `win`/`launcher.ps1` must not gain one.
- Answers stay short by default. Escalate verbosity only when a check fails twice.

## Git flow (dev → main)

- **Small updates go to `dev`** (worktree `../stcwinutils-dev`, previewed by the
  dev nginx service). Tag each small update with an annotated patch tag
  `v1.x.y` (`y > 0`) on `dev`; push `dev` + tag.
- **Promote to `main` by squash**: `git merge --squash origin/dev` → one commit,
  verify `--all`, annotated minor tag `v1.x.0` (`v1.1.0`, `v1.2.0`, …), then
  push `main` + tag.
- Keep the number line shared and monotonic: after `main` reaches `v1.1.0`,
  next `dev` patches are `v1.1.y`, never `v1.0.y`. Never reuse a tag name.
- After promotion rebase `dev` onto `main` and push with `--force-with-lease`.
  **Never** force-push `main`; no merge commits on `main`; tags only on verified
  commits. `v1.0.0` stays on `6951c92` as the historical baseline.

## Tooling

- `/probe`, `/verify`, `/ship` commands; `stc-verifier` subagent for noisy checks.
- `stc-ops/scripts/q.sh` wraps chatty commands (exit code + last lines; full log in `.cache/q/`).
- `git` is initialized for cheap diffs/snapshots; `git diff --stat` before reporting.
- Run-only recipes live in each skill's `references/`; the full contract is `docs/ai-workflow.md`.
