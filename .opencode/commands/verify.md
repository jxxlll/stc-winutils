---
description: Run change-aware verification
---

Run the verification for this change. If `$ARGUMENTS` is non-empty, treat it as
space-separated repo-relative paths and pass them with `--paths`; otherwise use
`--changed`.

Report exactly:

- the verdict line from the tool,
- for each FAIL: `check file:line reason`,
- the log path only when a check failed.

Do not paste the log, do not fix anything yet, and do not use `--all` unless the
change touches `docker-compose.yml` or a `default.conf`.
