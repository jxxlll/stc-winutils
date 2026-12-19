# Optional ZimaOS / CasaOS integration

The core server works on any Linux host with Docker.  The scripts below add
ZimaOS-specific persistence and sharing.  Leave the corresponding
`STC_*_ENABLED` values at `false` on a plain host.

## Samba share repair

CasaOS regenerates `/etc/samba/casa.<user>.conf` and
`/etc/samba/casa.nobody.conf` when shares change.  This can break the Windows
quick-mount buttons: guest sessions run as `nobody`, and the tools share may
only be generated for the owner account.

Enable it when your shares are managed by CasaOS:

```bash
STC_SAMBA_ENABLED=true
STC_SAMBA_DIR=/etc/samba
STC_SAMBA_ACCOUNT=<casaos-owner>
STC_TOOLS_SHARE=<tools-share>
STC_TESTING_SHARE=<tools-share>
STC_TESTING_SUBPATH=Testing
STC_SAMBA_BACKUP_SHARE=<backup-share>
STC_SAMBA_BACKUP_DIR=<backup-path>
```

Then run:

```bash
sudo ./samba-guest-shares.sh
sudo ./ensure-host-persistence.sh
```

What the repair does:

1. Finds the CasaOS-generated guest config (`casa..conf` or
   `casa.guest.conf`) and keeps `casa.nobody.conf` in sync.
2. Adds the tools share to the guest and service-account configs, read-only.
3. Adds the backup share only to real accounts.
4. Adds an include and a tools-share VFS override with the recycle module.
5. Adds a few safe Samba performance settings.
6. Validates with `testparm` and restores the previous `smb.conf` if the
   generated file is rejected.

The script exits quietly when the host has no CasaOS configs, so it is safe to
schedule it everywhere.

`ensure-host-persistence.sh` installs:

- `stc-samba-shares.path` — watches `/etc/samba`
- `stc-samba-shares.service` — runs the repair
- `stc-samba-shares.timer` — safety net every minute
- `smb.service.d/samba-guest-shares.conf` — runs after Samba starts

## Port-80 gateway

ZimaOS exposes a Caddy gateway on port 80.  The optional integration:

1. registers `/stc/*` through the gateway routes API,
2. injects the exact `/win` route through the Caddy admin unix socket,
3. adds a host route for the remote tree when `STC_REMOTE_ENABLED=true`,
4. runs `gateway/ensure-gateway-route.py` every minute from
   `stcwinutils-gateway-route.timer`.

Enable it with:

```bash
STC_GATEWAY_ENABLED=true
STC_GATEWAY_HOST=<gateway-name>
STC_GATEWAY_ADMIN_SOCKET=/run/caddy-admin.sock
STC_GATEWAY_URL=http://127.0.0.1
STC_GATEWAY_REMOTE_HOSTS=<remote-name-or-ip>
```

Then run `./setup.sh --apply` or `sudo ensure-host-persistence.sh`.

## Cron on ZimaOS

ZimaOS keeps `/var` on tmpfs and uses dillon's cron.  Entries in `/etc/cron.d`:

- have no user field,
- reject environment-assignment lines,
- run as root,
- are only re-read at cron startup.

`install_cron.sh` writes the files and restarts `dcron` when it is active.
`ensure-host-persistence.sh` re-installs them at boot and hourly, so a ZimaOS
update does not leave the updater unscheduled.

## iVentoy

```bash
STC_IVENTOY_ENABLED=true
STC_IVENTOY_DIR=<iventoy-data>
```

`docker compose --profile iventoy up -d` starts the PXE container.  The helper
`iventoy-wait-lan.sh` waits for a real LAN default route before starting iVentoy,
which avoids an empty NIC scan when Docker starts before DHCP.

## What is not automated

- Creating CasaOS shares or user accounts.
- Installing Caddy or the ZimaOS gateway.
- Opening firewall ports for SMB, HTTP, or PXE.
- TLS certificates or authentication.

Those remain host-specific; the repository only provides the glue it can test.
