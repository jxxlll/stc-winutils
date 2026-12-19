---
name: STC Surgical Edits
description: >-
  Use before changing any file in STC WinUtils (edit, fix, add, rename,
  refactor, update config/catalog/PowerShell). Enforces snapshot-first,
  anchor-based surgical edits, encoding preservation (UTF-8 BOM, LF), two-tree
  consistency, and a compact diff review instead of whole-file rewrites.
---

# Surgical edits

## Procedure

1. **Snapshot** the files you will touch:

   ```bash
   .opencode/skills/stc-edit/scripts/snapshot.sh --slug <topic> <file>...
   ```

2. **Locate** the smallest unique anchor: `grep -n`, then `read` with
   `offset`/`limit`. Never rewrite a 2k-line file to change 5 lines.
3. **Edit** with `edit` (exact `oldString` → `newString`) or `write` only for a
   new file. Include one neighbouring line when the anchor repeats.
4. **Propagate**: shared changes go to both trees; never copy `html/` over
   `stcwinutils-remote/` (it would overwrite Tailscale endpoints).
5. **Verify** immediately: `verify.py --changed`.
6. **Review** the diff, not the file: `diffstat.py` (git) or
   `diffstat.py --backup <snapshot-dir>`.

## Rules

- One logical change per edit. No drive-by reformatting, key reordering, or
  comment rewrites.
- Budget: ≤ ~40 changed lines or 20% of a file. Larger means restructure
  deliberately, with the user informed.
- Encoding is part of correctness:
  - UTF-8 **BOM** required: `stcwinutils.ps1`, `settings.json`, `tweaks.json`,
    `tweak-presets.json` (both trees).
  - UTF-8 **without BOM**: modules, `win`, `launcher.ps1`, `applications.json`,
    `default.conf`, `inputXML.xaml`.
  - LF only. No trailing whitespace. Preserve the final newline.
- JSON: 2-space indent, no key reordering, ASCII-safe values as currently
  written (`ensure_ascii=False` style, UTF-8 bytes).
- PowerShell: PS 5.1 syntax only (see `stc-powershell`).
- Never hand-edit `html/updater-status.json`, `.cache/`, `__pycache__/`, or
  `manifest.json` (regenerate with `appstore.py baseline`).
- If the edit changes behavior, add or extend a test in `tests/` when the code
  is pure Python.

## Reference

`references/formats.md` — per-file encoding table, anchor patterns per file
type, two-tree divergence rules, and the post-edit checklist.
