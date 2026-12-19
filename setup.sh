#!/bin/sh
# Host-side setup entry point.  See tools/setup_wizard.py for the options.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

if ! command -v python3 >/dev/null 2>&1; then
    echo "setup.sh: python3 is required" >&2
    exit 1
fi

exec python3 "$HERE/tools/setup_wizard.py" "$@"
