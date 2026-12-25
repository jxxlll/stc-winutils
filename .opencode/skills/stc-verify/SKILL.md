---
name: STC Verification
description: >-
  Use after any change, when something is broken, or before deploying in STC
  WinUtils (test, verify, check, regression, "does this still work"). Runs only
  the change-relevant checks: Python/JSON/PS AST syntax, catalog schema, manifest
  vs disk, LAN-vs-Tailscale sync, BOM/encoding, offline unit tests, compose and
  nginx config, HTTP smoke.
---

# Verification

## Run

```bash
python3 .opencode/skills/stc-verify/scripts/verify.py --changed   # default, git diff
python3 .opencode/skills/stc-verify/scripts/verify.py --paths html/modules/menu.ps1
python3 .opencode/skills/stc-verify/scripts/verify.py --all --level 1   # fast pre-commit
python3 .opencode/skills/stc-verify/scripts/verify.py --all --level 3   # pre-deploy
python3 .opencode/skills/stc-verify/scripts/verify.py --list            # mapping only
python3 .opencode/skills/stc-verify/scripts/verify.py --json
```

Exit code 1 = failure. Full detail lands in `.cache/verify/<ts>.log`; stdout stays
under ~10 lines.

## Tiers

| Level | Checks | Use for |
|---|---|---|
| 0 | `py-syntax`, `json-syntax`, `sh-syntax`, `ps-parse`, `xml-syntax`, frontmatter | every edit (default includes these) |
| 1 | `catalog-schema`, `catalog-sync`, `manifest`, `encoding` | catalog/manifest/any web-root change |
| 2 | `unit` (`tests/`) | Python helper changes |
| 3 | `compose`, `nginx-conf`, `http-smoke` | deploy, container/conf changes |

`ps-parse` runs the PowerShell parser in `mcr.microsoft.com/powershell:lts-alpine`
with `--network none` (~1.3 s). `nginx-conf` runs `nginx -t` in `nginx:alpine`.
Integration checks **skip** (not fail) when containers/images are absent.

## Reading results

```
PASS catalog-sync 40ms
FAIL ps-parse
  html/modules/menu.ps1:142: Missing closing '}' in statement block
```

Fix the file:line, re-run the same command. If the same check fails twice, print
the 60-line log tail and stop guessing. `SKIP` is reported with a reason and
never hides a real failure.

## Boundaries

- Verification is read-only. It must not run `appstore.py update --apply`,
  `refresh-office.sh`, `install_cron.sh`, `ensure-host-persistence.sh`, or any
  `docker compose` mutation.
- Network requests are opt-in only (`--net` checks live in `appstore.py check`,
  run manually).
- PS execution is not possible on this host (WPF/Windows). `ps-parse` is static;
  behavioral UI checks stay a Windows-client step (see `stc-powershell`).

## Git flow gate

- Small updates land on `dev` (worktree `../stcwinutils-dev`), annotated patch
  tags `v1.x.y` (`y > 0`); `main` gets one squashed commit per batch, annotated
  minor tag `v1.x.0` (`v1.1.0`, …). Shared monotonic version line, never reuse a
  tag; after `main` reaches `v1.1.0`, dev patches are `v1.1.y`.
- `verify.py --changed` per dev edit; `verify.py --all` on the squash commit
  before tagging/pushing `main`. Never force-push `main`, no merge commits on
  `main`; `--force-with-lease` on `dev` only. Details: `docs/ai-workflow.md`.

## Extending

Add a function to `scripts/verify.py`, register it in `CHECKS`, assign a tier in
`TIERS`, and map paths in `map_checks`. Keep output to `file:line: reason` and cap
failures at ~5. `references/impact-matrix.md` documents the current mapping.
