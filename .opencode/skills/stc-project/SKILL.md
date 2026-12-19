---
name: STC Project Probe
description: >-
  Entry point for any STC WinUtils task and for questions about current repo
  state (catalog size, LAN vs Tailscale tree sync, manifest vs live installers,
  container/HTTP health, last updater run). Runs a compact probe and symbol
  index instead of reading appstore.py, stcwinutils.ps1, or applications.json
  in full.
---

# Project probe

## Run

```bash
python3 .opencode/skills/stc-project/scripts/probe.py          # 7-line snapshot
python3 .opencode/skills/stc-project/scripts/probe.py --json   # full detail
python3 .opencode/skills/stc-project/scripts/probe.py index    # symbol index
python3 .opencode/skills/stc-project/scripts/probe.py --fast   # skip docker/HTTP
```

`index` writes `.cache/ai/index.txt` (`file:line:kind:name`). Grep that file to
find code before grepping the 8k-line source tree:

```bash
grep -n "promote\|StcSmb" .cache/ai/index.txt | head
```

## Read the output

- `catalog` — apps/categories, schema state, duplicate keys. `ok` is computed,
  not cosmetic: it covers required fields, Url presence (non-winget/manual),
  duplicate `Category/File`, duplicate `Category/Name`, category mismatch.
- `trees` — `identical` files must be byte-equal; `endpoint` files may differ
  only in URLs/hosts/ports and comments. Any drift means a partial edit.
- `manifest` — entries vs files actually present in `<apps-root>`
  (`n/a` when the disk is unmounted).
- `services` — `stcwinutils-nginx`, `-remote`, `iventoy`, plus HTTP 200 or the
  failure code for 8088/8089.
- `updater` — `html/updater-status.json` summary; `FAIL` here means the scheduled
  updater reported failures, not that the repo is broken.
- `code` — line counts, to justify (or refuse) a full read.

## Map

`references/map.md` covers entry points, data flow, generated files, and which
file owns which behavior. Load it once per task, not per file.

## Rules

- Probe before `read`. A file over 300 lines is read in slices only.
- Probe is read-only: it never writes outside `.cache/ai/` (index) or logs.
- `git status --porcelain` is the cheap "what changed" after the repo has git.
- Probe does not check code syntax; that is `stc-verify`.
