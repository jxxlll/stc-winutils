#!/bin/bash
# Install (or re-install) the STC WinUtils updater, Office refresh, and
# host self-heal systemd timers.
#
# Use this instead of install_cron.sh on hosts that run systemd and do not
# provide a cron daemon.  The timers read the same .env file as the scripts.
#
# Usage: install_systemd.sh [--check]
#   --check  exit 0 when the installed units are current, 10 when they differ.

set -euo pipefail

STC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# shellcheck source=lib/common.sh
. "$STC_LIB_DIR/common.sh"
stc_load_env

BASE="$STC_BASE_DIR"
UNIT_DIR="${STC_SYSTEMD_DIR:-/etc/systemd/system}"
MODE="install"

case "${1:-}" in
    --check) MODE="check" ;;
    "") ;;
    *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac

if ! command -v systemctl >/dev/null 2>&1; then
    echo "systemctl is not available; use STC_SCHEDULER=cron" >&2
    exit 1
fi

chmod 0755 "$BASE/run_updater.sh" 2>/dev/null || true
[ -f "$BASE/ensure-host-persistence.sh" ] && chmod 0755 "$BASE/ensure-host-persistence.sh"
[ -f "$BASE/office/refresh-office.sh" ] && chmod 0755 "$BASE/office/refresh-office.sh"

tmpdir=$(mktemp -d /tmp/stc-systemd.XXXXXX)
trap 'rm -rf "$tmpdir"' EXIT

write_unit() {
    local name="$1"
    cat > "$tmpdir/$name"
}

write_unit stcwinutils-update.service <<EOF
[Unit]
Description=STC WinUtils installer-store update
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
EnvironmentFile=-$BASE/.env
ExecStart=$BASE/run_updater.sh
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=7
EOF

write_unit stcwinutils-update.timer <<EOF
[Unit]
Description=Run the STC WinUtils installer-store update

[Timer]
OnCalendar=$STC_UPDATE_ONCALENDAR
Persistent=true
RandomizedDelaySec=15m

[Install]
WantedBy=timers.target
EOF

write_unit stcwinutils-persist.service <<EOF
[Unit]
Description=Restore STC WinUtils host integration
ConditionPathExists=$BASE/ensure-host-persistence.sh

[Service]
Type=oneshot
EnvironmentFile=-$BASE/.env
ExecStart=$BASE/ensure-host-persistence.sh
EOF

write_unit stcwinutils-persist.timer <<EOF
[Unit]
Description=Periodically restore STC WinUtils host integration

[Timer]
OnBootSec=2min
OnCalendar=$STC_PERSIST_ONCALENDAR
Persistent=false

[Install]
WantedBy=timers.target
EOF

write_unit stcwinutils-office.service <<EOF
[Unit]
Description=Refresh the Microsoft Office deployment source and ISO
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
EnvironmentFile=-$BASE/.env
ExecStart=$BASE/office/refresh-office.sh
EOF

write_unit stcwinutils-office.timer <<EOF
[Unit]
Description=Refresh the Microsoft Office deployment source and ISO

[Timer]
OnCalendar=$STC_OFFICE_ONCALENDAR
Persistent=true
RandomizedDelaySec=30m

[Install]
WantedBy=timers.target
EOF

units=(stcwinutils-update.service stcwinutils-update.timer stcwinutils-persist.service stcwinutils-persist.timer)
if [ "$STC_OFFICE_ENABLED" = "true" ]; then
    units+=(stcwinutils-office.service stcwinutils-office.timer)
fi

changed=0
for unit in "${units[@]}"; do
    if [ ! -f "$UNIT_DIR/$unit" ] || ! cmp -s "$tmpdir/$unit" "$UNIT_DIR/$unit"; then
        changed=1
    fi
done
if [ "$STC_OFFICE_ENABLED" != "true" ] && [ -f "$UNIT_DIR/stcwinutils-office.timer" ]; then
    changed=1
fi

if [ "$changed" -eq 0 ]; then
    if [ "$MODE" = "check" ]; then
        echo "up to date: STC systemd timers"
    else
        echo "Already installed: STC systemd timers"
    fi
    exit 0
fi

if [ "$MODE" = "check" ]; then
    echo "out of date: STC systemd timers" >&2
    exit 10
fi

for unit in "${units[@]}"; do
    install -m 0644 "$tmpdir/$unit" "$UNIT_DIR/$unit"
done

if [ "$STC_OFFICE_ENABLED" != "true" ]; then
    systemctl disable --now stcwinutils-office.timer >/dev/null 2>&1 || true
    rm -f "$UNIT_DIR/stcwinutils-office.service" "$UNIT_DIR/stcwinutils-office.timer"
fi

systemctl daemon-reload
systemctl enable --now stcwinutils-persist.timer stcwinutils-update.timer >/dev/null 2>&1 || true
if [ "$STC_OFFICE_ENABLED" = "true" ]; then
    systemctl enable --now stcwinutils-office.timer >/dev/null 2>&1 || true
fi

echo "Installed STC systemd timers in $UNIT_DIR"
