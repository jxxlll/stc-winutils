#!/bin/bash
# Periodic STC WinUtils installer-store maintenance.
#
# Invoked by /etc/cron.d/stcwinutils or the stcwinutils-update systemd timer.
# Operational detail goes to logs/appstore.log (rotated by the Python engine);
# anything written before logging starts, or a traceback, goes to logs/cron.log.

set -u

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME="${HOME:-/root}"

STC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# shellcheck source=lib/common.sh
. "$STC_LIB_DIR/common.sh"
stc_load_env

BASE="$STC_BASE_DIR"
LOG="$STC_LOG_DIR/cron.log"

mkdir -p "$STC_LOG_DIR"

# Keep the pre-engine crash log bounded.
if [ -f "$LOG" ] && [ "$(stat -c%s "$LOG" 2>/dev/null || echo 0)" -gt 10485760 ]; then
    mv -f "$LOG" "$LOG.1"
fi

echo "---" >> "$LOG"
echo "Starting STC WinUtils update: $(date)" >> "$LOG"

cd "$BASE" || exit 1

NICE=(nice -n 10)
if command -v ionice >/dev/null 2>&1; then
    NICE+=(ionice -c2 -n7)
fi

"${NICE[@]}" /usr/bin/python3 "$BASE/appstore.py" update --apply \
    1>/dev/null 2>>"$LOG"
status=$?

echo "Update finished (exit $status): $(date)" >> "$LOG"
exit "$status"
