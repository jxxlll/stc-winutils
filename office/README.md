# Microsoft Office LTSC 2024 local deployment

This directory builds and maintains the Office LTSC 2024 source that the STC
WinUtils installer serves to client PCs.

Only Microsoft components are used:

- the official **Office Deployment Tool (ODT)** from the Microsoft Download
  Center,
- Office LTSC 2024 Professional Plus from Microsoft's Office Content Delivery
  Network,
- the public **KMS Generic Volume License Key (GVLK)** for
  `ProPlus2024Volume`.

No repacked Office binaries, MAK keys, or third-party activation tools are
stored in the ISO.

## What the refresh does

`refresh-office.sh` runs these steps under a `flock` lock:

1. Verifies (or downloads) the pinned ODT executable and its SHA-256.
2. Runs `setup.exe /download` inside the pinned Wine container. ODT writes the
   `en-us` and `id-id` source to `cache/Office/Data`.
3. Detects the newest complete build.
4. Reuses the existing versioned ISO when the build has not changed. With
   `--force`, or when the ISO is missing/invalid, it stages `setup.exe`,
   `configuration.xml`, and the payload with hard links and builds a new ISO
   with `xorriso`.
5. Verifies the ISO contains `setup.exe`, `configuration.xml`, and `Office`,
   writes the SHA-256, and atomically repoints the stable symlink.
6. Keeps the two newest versioned ISOs and the two newest cached builds.
7. Reloads both nginx containers so `open_file_cache` serves the new symlink
   target immediately.

A failed run leaves the previous stable ISO and symlink untouched.

## Output

```
<apps-root>/Documents/
  Microsoft.Office.LTSC.2024.16.0.<build>.iso   versioned images (two kept)
  Microsoft.Office.LTSC.2024.iso               stable relative symlink
  Microsoft.Office.LTSC.2024.iso.sha256        checksum of the stable image
```

The catalog entry uses the stable name, so the client URL never changes:

```
http://<server>/tools/Apps/Documents/Microsoft.Office.LTSC.2024.iso
```

## Schedule

`/etc/cron.d/stcwinutils-office` refreshes the source and ISO on the first day
of each month at 04:30 local time. Output is appended to
`<repo-root>/logs/office-refresh.log`.

ZimaOS uses dillon's cron, so `/etc/cron.d` entries have no user field. Reinstall
both STC cron files after a ZimaOS update with:

```bash
<repo-root>/install_cron.sh
<repo-root>/install_cron.sh --check
```

`ensure-host-persistence.sh` also reinstalls the Office cron file hourly if it
disappears.

## Manual use

```bash
# Normal monthly refresh
<repo-root>/office/refresh-office.sh

# Force an ISO rebuild even when the build is unchanged
<repo-root>/office/refresh-office.sh --force

# Rebuild from the existing cache without contacting Microsoft
<repo-root>/office/refresh-office.sh --no-download --force

# Refresh the cache only
<repo-root>/office/refresh-office.sh --download-only

# Report the current cache build, stable ISO, and state file
<repo-root>/office/refresh-office.sh --check
```

Current state is recorded in `state/last-refresh.json` (build, ISO size,
SHA-256, ODT hash, languages, channel, and whether the ISO was reused).

## Installer behavior

The catalog entry is `Documents/Microsoft.Office.LTSC.2024.iso`:

- `IsoEntry`: `setup.exe`
- `Args`: `/configure configuration.xml`
- `RefreshDownload`: always download the stable ISO again in the CLI flow, so
  a `%TEMP%` copy from a previous month cannot hide a newer build.
- `Detect`: Click-to-Run `ProductReleaseIds` contains `ProPlus2024Volume`,
  `VersionToReport` is at least `16.0.17932.0`, and `WINWORD.EXE` exists.
- `Conflict`: refuses to install when another Click-to-Run Office product
  (Office 2021, Microsoft 365, etc.) or MSI Office 2007-2021 is present.
  Visio and Project 2024 may coexist and are allowed.

The conflict check runs before the multi-gigabyte ISO download and again inside
the installer as a safety net. Office is installed silently from the mounted
ISO with `AUTOACTIVATE=1`; activation uses the public GVLK and KMS DNS
auto-discovery. A KMS host must exist for activation to succeed.

## Configuration

- `config/download.xml` — ODT download product, channel, languages, and cache
  path (`Z:\work\cache` inside the container).
- `config/install.xml` — the `configuration.xml` embedded in the ISO. It has
  no `SourcePath`, so ODT uses the files beside `setup.exe`. It contains the
  public GVLK, `AUTOACTIVATE=1`, and `FORCEAPPSHUTDOWN=TRUE`.
- `Dockerfile.odt` — Debian + Wine 32-bit + Xvfb, built as
  `stc-odt-wine:latest`.
- `Dockerfile.iso` — Debian + xorriso, built as `stc-iso-builder:latest`.

To change languages, edit both XML files, run a refresh, and update the
catalog description. To update ODT later, change `ODT_URL` and `ODT_SHA256` at
the top of `refresh-office.sh`.

## Windows validation still required

The depot host is Linux, so these must be checked on a clean Windows PC:

1. A clean PC installs Office LTSC 2024 from the mounted ISO, with English UI
   and Indonesian proofing tools available.
2. A PC with Office 2021 or Microsoft 365 produces the conflict message before
   the ISO is downloaded.
3. A PC with MSI Office 2016 produces the conflict message.
4. `cscript ospp.vbs /dstatus` shows the GVLK and successful KMS activation
   when a KMS host is reachable.
5. The catalog detects the installed product and skips it on a later run.

## Rollback

The previous versioned ISO remains beside the stable symlink while it is one of
the two newest builds. To roll back, point the stable symlink at the older
version and reload nginx:

```bash
cd <apps-root>/Documents
ln -sfn Microsoft.Office.LTSC.2024.<old-build>.iso Microsoft.Office.LTSC.2024.iso
docker exec stcwinutils-nginx nginx -s reload
docker exec stcwinutils-nginx-remote nginx -s reload
```

The pre-change installer files are in
`<repo-root>/backups/pre-office2024-<timestamp>/` with a verified
`SHA256SUMS`.
