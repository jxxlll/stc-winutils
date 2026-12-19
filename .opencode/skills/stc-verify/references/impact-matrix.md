# Verification impact matrix

`verify.py --changed` derives checks from the changed paths. `--all` runs every
check up to `--level`. Costs are measured on this host.

| Path pattern | Checks | Tier | Cost |
|---|---|---|---|
| `appstore.py`, `winget_resolver.py`, `tools/*.py`, `.opencode/**/*.py` | `py-syntax` | 0 | 0.1 s |
| `tests/*` | `py-syntax`, `unit` | 0/2 | 0.2 s |
| `*.ps1`, `html/win` | `ps-parse`, `encoding`, `catalog-sync` | 0/1 | 1.3 s |
| `*.json` (web roots) | `json-syntax`, `encoding`, `catalog-sync` | 0/1 | 0.1 s |
| `applications.json` | above + `catalog-schema` | 1 | 0.1 s |
| `manifest.json` | `json-syntax`, `manifest` | 1 | 0.1 s |
| `*.sh` | `sh-syntax` | 0 | 0.01 s |
| `*.xaml`, `*.xml` | `xml-syntax` | 0 | 0.05 s |
| `default.conf` | `nginx-conf` | 3 | 0.4 s |
| `docker-compose.yml` | `compose` | 3 | 0.2 s |
| `.opencode/skills/*/SKILL.md`, agents, commands | frontmatter | 0 | 0.01 s |
| `docs/*.md`, `AGENTS.md` | none | — | — |

`catalog-sync` and `encoding` are attached to any change under `html/` or
`stcwinutils-remote/`, because a partial two-tree edit is the most common
regression in this repo.

## Levels

- `--level 0` — syntax only. Use while iterating.
- `--level 1` — invariants. Default for non-deploy work.
- `--level 2` — adds offline unit tests.
- `--level 3` — adds compose/nginx/HTTP. Use before deploy or after touching
  host glue.

## Escalation

| Symptom | Action |
|---|---|
| same check fails twice | print `.cache/verify/<ts>.log` tail (60 lines), stop editing |
| `ps-parse` fails with a here-string error | inspect the full here-string, not just the reported line |
| `catalog-sync` drift | apply the same change to the other tree (or confirm it is endpoint-only) |
| `manifest` missing/size | depot disk state; check `<data-root>` mount before editing JSON |
| `http-smoke` 502/000 | container state, not code: `docker ps`, `nginx -s reload` |

## Not checked (and why)

- **PowerShell behavior** — WPF/Windows only; static parse plus Windows checklist.
- **Live upstream versions/signatures** — network; `appstore.py check` is manual,
  opt-in, and slow.
- **Samba/gateway/iVentoy runtime** — host-level; `probe.py` reports state, and
  `stc-ops/references/host.md` has the triage recipes.
- **Installer contents** — only present/size from `manifest.json`; hashes are
  verified by `appstore.py verify --hashes` on demand.
