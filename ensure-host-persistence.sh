#!/bin/bash
# Restore STC WinUtils host integration after a reboot, update, or CasaOS
# regeneration.
#
# Restores, when the matching component is enabled:
#   1. the updater/self-heal schedule (cron or systemd timers)
#   2. Samba share configs and the STC performance/VFS overrides (CasaOS only)
#   3. stc-samba-shares path/service/timer units
#   4. smb.service ExecStartPost drop-in
#   5. executable bits and a running scheduler
#
# Idempotent: files are only rewritten when their content differs, so this can
# run every hour without generating its own inotify/reload loop.

set -u

STC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# shellcheck source=lib/common.sh
. "$STC_LIB_DIR/common.sh"
stc_load_env

BASE="$STC_BASE_DIR"
LOG_DIR="$STC_LOG_DIR"
LOG="$LOG_DIR/persistence.log"
UNIT_DIR="/etc/systemd/system"
DROPIN_DIR="$UNIT_DIR/smb.service.d"
DROPIN="$DROPIN_DIR/samba-guest-shares.conf"
HAS_SYSTEMD=0
if command -v systemctl >/dev/null 2>&1 && [ -d "$UNIT_DIR" ]; then
    HAS_SYSTEMD=1
fi

mkdir -p "$LOG_DIR" || exit 1

if [ -f "$LOG" ] && [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    mv -f "$LOG" "$LOG.1"
fi

log() {
    printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG"
}

if command -v flock >/dev/null 2>&1; then
    exec 9>/run/stc-persistence.lock
    flock -n 9 || exit 0
fi

changed=0

write_if_changed() {
    # write_if_changed <path>  (content on stdin)
    local path="$1"
    local tmp
    tmp=$(mktemp /tmp/stc-persist.XXXXXX) || return 1
    cat > "$tmp"
    if [ ! -f "$path" ] || ! cmp -s "$tmp" "$path"; then
        mkdir -p "$(dirname "$path")"
        cat "$tmp" > "$path"
        chmod 0644 "$path"
        changed=1
        log "restored $path"
    fi
    rm -f "$tmp"
}

# 1. Schedule. --check exits 10 when the installed content differs.
if [ "$STC_SCHEDULER" = "systemd" ]; then
    if [ -x "$BASE/install_systemd.sh" ]; then
        if "$BASE/install_systemd.sh" >> "$LOG" 2>&1; then
            changed=1
            log "installed systemd timers"
        else
            log "ERROR: install_systemd.sh failed"
        fi
    else
        log "ERROR: STC_SCHEDULER=systemd but install_systemd.sh is missing"
    fi
elif [ -x "$BASE/install_cron.sh" ]; then
    "$BASE/install_cron.sh" --check >/dev/null 2>&1
    cron_rc=$?
    if [ "$cron_rc" -ne 0 ]; then
        if "$BASE/install_cron.sh" >> "$LOG" 2>&1; then
            changed=1
            log "installed cron schedule"
        else
            log "ERROR: install_cron.sh failed"
        fi
    fi
else
    log "ERROR: install_cron.sh is missing"
fi

# 2. Samba shares, include, include-order override and global tuning.  This is
# CasaOS-specific glue; plain Samba hosts keep their own configuration.
if [ "$STC_SAMBA_ENABLED" = "true" ] && [ -x "$BASE/samba-guest-shares.sh" ]; then
    if ! "$BASE/samba-guest-shares.sh" >> "$LOG" 2>&1; then
        log "ERROR: samba-guest-shares.sh failed"
    fi
fi

if [ "$HAS_SYSTEMD" -eq 1 ] && [ "$STC_SAMBA_ENABLED" = "true" ]; then
    # 3. systemd units that keep the Samba restore alive.
    write_if_changed "$UNIT_DIR/stc-samba-shares.path" <<EOF
[Unit]
Description=Watch Samba config for CasaOS regeneration (STC shares)

[Path]
PathModified=$STC_SAMBA_DIR
Unit=stc-samba-shares.service

[Install]
WantedBy=paths.target
EOF

    write_if_changed "$UNIT_DIR/stc-samba-shares.service" <<EOF
[Unit]
Description=Restore STC Samba shares after CasaOS config regeneration
ConditionPathIsDirectory=$STC_SAMBA_DIR
After=icewhale-files.service

[Service]
Type=oneshot
EnvironmentFile=-$BASE/.env
ExecStart=$BASE/samba-guest-shares.sh
Nice=10
EOF

    write_if_changed "$UNIT_DIR/stc-samba-shares.timer" <<EOF
[Unit]
Description=Periodically restore STC Samba shares (safety net)

[Timer]
OnBootSec=20s
OnUnitActiveSec=60s
AccuracySec=5s
Unit=stc-samba-shares.service

[Install]
WantedBy=timers.target
EOF

    # 4. Re-apply the Samba overrides when smb.service starts after an update.
    write_if_changed "$DROPIN" <<EOF
[Service]
ExecStartPost=$BASE/samba-guest-shares.sh
EOF

    if [ "$changed" -eq 1 ]; then
        systemctl daemon-reload 2>/dev/null || true
    fi

    systemctl enable --quiet stc-samba-shares.path >/dev/null 2>&1 || true
    systemctl enable --quiet stc-samba-shares.timer >/dev/null 2>&1 || true
    systemctl start stc-samba-shares.path >/dev/null 2>&1 || true
    systemctl start stc-samba-shares.timer >/dev/null 2>&1 || true
elif [ "$HAS_SYSTEMD" -eq 1 ] && [ "$STC_SAMBA_ENABLED" != "true" ]; then
    # Samba glue was disabled; remove units installed by an earlier run.
    for unit in stc-samba-shares.path stc-samba-shares.service stc-samba-shares.timer; do
        if [ -f "$UNIT_DIR/$unit" ]; then
            systemctl disable --now "$unit" >/dev/null 2>&1 || true
            rm -f "$UNIT_DIR/$unit"
            changed=1
            log "removed $unit (samba integration disabled)"
        fi
    done
    if [ -f "$DROPIN" ]; then
        rm -f "$DROPIN"
        changed=1
        log "removed $DROPIN (samba integration disabled)"
    fi
    if [ "$changed" -eq 1 ]; then
        systemctl daemon-reload 2>/dev/null || true
    fi
fi

# 4b. Optional Caddy/ZimaOS gateway route.  The timer restores the exact /win
# route and the remote host route after a gateway reload.
if [ "$HAS_SYSTEMD" -eq 1 ] && [ "$STC_GATEWAY_ENABLED" = "true" ]; then
    write_if_changed "$UNIT_DIR/stcwinutils-gateway-route.service" <<EOF
[Unit]
Description=Expose STC WinUtils on the Caddy gateway
After=zimaos-gateway.service
Wants=zimaos-gateway.service

[Service]
Type=oneshot
EnvironmentFile=-$BASE/.env
ExecStart=/usr/bin/python3 $BASE/gateway/ensure-gateway-route.py
EOF

    write_if_changed "$UNIT_DIR/stcwinutils-gateway-route.timer" <<EOF
[Unit]
Description=Keep the STC WinUtils gateway route registered

[Timer]
OnBootSec=30s
OnUnitActiveSec=60s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload 2>/dev/null || true
    systemctl enable --quiet stcwinutils-gateway-route.timer >/dev/null 2>&1 || true
    systemctl start stcwinutils-gateway-route.timer >/dev/null 2>&1 || true
elif [ "$HAS_SYSTEMD" -eq 1 ] && [ "$STC_GATEWAY_ENABLED" != "true" ]; then
    if [ -f "$UNIT_DIR/stcwinutils-gateway-route.timer" ]; then
        systemctl disable --now stcwinutils-gateway-route.timer >/dev/null 2>&1 || true
        rm -f "$UNIT_DIR/stcwinutils-gateway-route.service" "$UNIT_DIR/stcwinutils-gateway-route.timer"
        systemctl daemon-reload 2>/dev/null || true
        log "removed gateway route units (gateway integration disabled)"
    fi
fi

# 5. Scripts must stay executable; the selected scheduler must be running.
for script in run_updater.sh samba-guest-shares.sh install_cron.sh install_systemd.sh ensure-host-persistence.sh; do
    [ -f "$BASE/$script" ] && chmod 0755 "$BASE/$script"
done
[ -f "$BASE/office/refresh-office.sh" ] && chmod 0755 "$BASE/office/refresh-office.sh"

if [ "$STC_SCHEDULER" = "cron" ] && command -v systemctl >/dev/null 2>&1; then
    if ! systemctl is-active --quiet dcron 2>/dev/null && systemctl list-unit-files dcron.service >/dev/null 2>&1; then
        systemctl start dcron 2>/dev/null || log "ERROR: could not start dcron"
    fi
fi

log "self-heal complete (changed=$changed, scheduler=$STC_SCHEDULER)"
exit 0
