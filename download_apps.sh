#!/bin/bash
# STC WinUtil - installer mirror maintenance (compatibility wrapper)
#
# The real implementation lives in appstore.py.  This wrapper keeps the old
# command-line contract working:
#
#   ./download_apps.sh          # fill missing/broken files only
#   FORCE=1 ./download_apps.sh  # re-download everything
#
# Every downloaded file is signature-verified before it is promoted, previous
# versions are backed up, and both applications.json catalogs stay in sync.

set -u

STC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# shellcheck source=lib/common.sh
. "$STC_LIB_DIR/common.sh"
stc_load_env

ARGS=()
if [ "${FORCE:-0}" = "1" ]; then
    ARGS+=(--force)
fi

exec /usr/bin/python3 "$STC_BASE_DIR/appstore.py" download "${ARGS[@]}" "$@"
