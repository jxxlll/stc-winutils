#!/usr/bin/env bash
# Quiet runner for chatty commands: keeps the full log, prints the tail.
#
#   q.sh [-n LINES] [-g PATTERN] [-t SECONDS] [-a] -- <command...>
#
#   -n  lines to print (default 15, failures always print)
#   -g  print only lines matching this extended regex
#   -t  kill the command after SECONDS
#   -a  print the tail even on success
#
# Prints: exit=<code> dur=<ms>ms log=<path>
# The log path is always printed so the full output stays one read away.
set -uo pipefail

BASE="${STC_BASE_DIR:-$(cd "$(dirname "$0")/../../../.." && pwd)}"
lines=15
pattern=""
limit=0
always=0

while [ $# -gt 0 ]; do
    case "$1" in
        -n) lines="${2:?}"; shift 2 ;;
        -g) pattern="${2:?}"; shift 2 ;;
        -t) limit="${2:?}"; shift 2 ;;
        -a) always=1; shift ;;
        --) shift; break ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) break ;;
    esac
done

if [ $# -eq 0 ]; then
    echo "usage: q.sh [-n LINES] [-g PATTERN] [-t SECONDS] [-a] -- <command...>" >&2
    exit 2
fi

logdir="$BASE/.cache/q"
mkdir -p "$logdir"
slug=$(basename "$1" | tr -c 'a-zA-Z0-9._-' '-')
log="$logdir/$(date -u +%Y%m%dT%H%M%SZ)-$slug.log"

start=$(date +%s%N 2>/dev/null || echo 0)
if [ "$limit" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
    timeout "$limit" "$@" >"$log" 2>&1
else
    "$@" >"$log" 2>&1
fi
code=$?
end=$(date +%s%N 2>/dev/null || echo 0)
if [ "$start" != "0" ] && [ "$end" != "0" ]; then
    dur=$(( (end - start) / 1000000 ))
else
    dur=0
fi

printf 'exit=%d dur=%dms log=%s\n' "$code" "$dur" "$log"

if [ -n "$pattern" ]; then
    grep -E -- "$pattern" "$log" | tail -n "$lines"
elif [ "$code" -ne 0 ] || [ "$always" -eq 1 ]; then
    tail -n "$lines" "$log"
fi

exit "$code"
