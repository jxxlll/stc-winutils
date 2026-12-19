#!/bin/bash
# Install (or re-install) the STC WinUtils updater, Office refresh, and
# host self-heal cron jobs.
#
# ZimaOS keeps /var on tmpfs and /etc on a persistent overlay, so the jobs must
# live in /etc/cron.d rather than in a user crontab.  Run this script again
# after a ZimaOS update if /etc/cron.d/stcwinutils disappears.
#
# Usage: install_cron.sh [--check]
#   --check  exit 0 when the installed files are current, 10 when they differ.

set -euo pipefail

STC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# shellcheck source=lib/common.sh
. "$STC_LIB_DIR/common.sh"
stc_load_env

BASE="$STC_BASE_DIR"
LOG_DIR="$STC_LOG_DIR"
CRON_DIR="$STC_CRON_DIR"
TARGET="$CRON_DIR/stcwinutils"
OFFICE_TARGET="$CRON_DIR/stcwinutils-office"
MODE="install"

case "${1:-}" in
    --check) MODE="check" ;;
    "") ;;
    *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac

chmod 0755 "$BASE/run_updater.sh" 2>/dev/null || true
if [ -f "$BASE/ensure-host-persistence.sh" ]; then
    chmod 0755 "$BASE/ensure-host-persistence.sh"
fi
if [ -f "$BASE/office/refresh-office.sh" ]; then
    chmod 0755 "$BASE/office/refresh-office.sh"
fi
mkdir -p "$LOG_DIR" "$CRON_DIR"

tmp=$(mktemp /tmp/stc-cron.XXXXXX)
office_tmp=$(mktemp /tmp/stc-office-cron.XXXXXX)
trap 'rm -f "$tmp" "$office_tmp"' EXIT

cat > "$tmp" <<EOF
# STC WinUtils installer-store refresh and host self-heal.
# Updater: $STC_UPDATE_SCHEDULE (local time).
# Persistence: at boot and $STC_PERSIST_SCHEDULE, to restore Samba/cron/systemd
# files that a ZimaOS update or CasaOS regeneration may have replaced.
# Re-apply with $BASE/install_cron.sh.
# NOTE: ZimaOS uses dillon's cron; /etc/cron.d entries have no user field,
# reject environment-assignment lines, and run as root.  The scripts set their
# own PATH/HOME.
$STC_UPDATE_SCHEDULE $BASE/run_updater.sh
@reboot $BASE/ensure-host-persistence.sh
$STC_PERSIST_SCHEDULE $BASE/ensure-host-persistence.sh
EOF

cat > "$office_tmp" <<EOF
# Microsoft Office LTSC source and ISO refresh.
# $STC_OFFICE_SCHEDULE (local time).  Downloads the current Office source with
# Microsoft's ODT, rebuilds the ISO only when the build changes, keeps the two
# newest versioned ISOs, and swaps the stable Microsoft.Office.LTSC.2024.iso
# symlink used by the installer catalog.
# Re-apply with $BASE/install_cron.sh.
# NOTE: ZimaOS/dillon's cron entries have no user field.
$STC_OFFICE_SCHEDULE $BASE/office/refresh-office.sh >> $LOG_DIR/office-refresh.log 2>&1
EOF

targets_changed=0
office_changed=0
if [ ! -f "$TARGET" ] || ! cmp -s "$tmp" "$TARGET"; then
    targets_changed=1
fi
if [ "$STC_OFFICE_ENABLED" = "true" ]; then
    if [ ! -f "$OFFICE_TARGET" ] || ! cmp -s "$office_tmp" "$OFFICE_TARGET"; then
        office_changed=1
    fi
elif [ -f "$OFFICE_TARGET" ]; then
    # Office refresh was disabled; remove a schedule installed earlier.
    office_changed=1
fi

if [ "$targets_changed" -eq 0 ] && [ "$office_changed" -eq 0 ]; then
    if [ "$MODE" = "check" ]; then
        echo "up to date: $TARGET"
    else
        echo "Already installed: $TARGET"
    fi
    exit 0
fi

if [ "$MODE" = "check" ]; then
    if [ "$targets_changed" -eq 1 ]; then
        echo "out of date: $TARGET" >&2
    fi
    if [ "$office_changed" -eq 1 ]; then
        echo "out of date: $OFFICE_TARGET" >&2
    fi
    exit 10
fi

if [ "$targets_changed" -eq 1 ]; then
    cat "$tmp" > "$TARGET"
    chown root:root "$TARGET" 2>/dev/null || true
    chmod 0644 "$TARGET"
    echo "Installed $TARGET:"
    cat "$TARGET"
fi

if [ "$office_changed" -eq 1 ]; then
    if [ "$STC_OFFICE_ENABLED" = "true" ]; then
        cat "$office_tmp" > "$OFFICE_TARGET"
        chown root:root "$OFFICE_TARGET" 2>/dev/null || true
        chmod 0644 "$OFFICE_TARGET"
        echo "Installed $OFFICE_TARGET:"
        cat "$OFFICE_TARGET"
    else
        rm -f "$OFFICE_TARGET"
        echo "Removed $OFFICE_TARGET (office refresh disabled)."
    fi
fi

# dillon's cron only (re)reads /etc/cron.d at startup on ZimaOS, so apply the
# new schedule immediately.  At boot the file is already present.
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet dcron 2>/dev/null; then
    systemctl restart dcron
    echo "Restarted dcron."
fi
