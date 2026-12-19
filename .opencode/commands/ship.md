---
description: Pre-deploy gate and deploy checklist
---

Prepare a deploy for `$ARGUMENTS` (empty means the current changes).

1. Run `python3 .opencode/skills/stc-verify/scripts/verify.py --all --level 3`.
   Stop on any FAIL.
2. Show `git diff --stat` and `python3 .opencode/skills/stc-edit/scripts/diffstat.py --max-lines 30`.
   Confirm only intended files changed, no generated file, no tree drift.
3. Deploy per `stc-ops`: `nginx -s reload` only when a `default.conf` changed;
   otherwise no restart. Ask before any mutating host command.
4. Smoke: `probe.py`, HTTP 200 on 8088/8089, container health.
5. Reply with Changed / Evidence / Risk / Next, at most 15 lines, and say
   explicitly if nothing was deployed.
