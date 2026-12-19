#!/usr/bin/env bash
# Snapshot repo files into backups/pre-<slug>-<ts>/ before an edit.
#
#   snapshot.sh [--slug NAME] <repo-relative file>...
#
# Prints one line: the snapshot directory. Restore with:
#   cp <dir>/<relpath> <relpath>
set -uo pipefail

BASE="${STC_BASE_DIR:-$(cd "$(dirname "$0")/../../../.." && pwd)}"
slug="change"
files=()

while [ $# -gt 0 ]; do
    case "$1" in
        --slug) slug="${2:?--slug needs a value}"; shift 2 ;;
        -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
        --) shift; files+=("$@"); break ;;
        *) files+=("$1"); shift ;;
    esac
done

if [ ${#files[@]} -eq 0 ]; then
    echo "usage: snapshot.sh [--slug NAME] <repo-relative file>..." >&2
    exit 2
fi

slug=$(printf '%s' "$slug" | tr -c 'a-zA-Z0-9._-' '-')
ts=$(date -u +%Y%m%dT%H%M%SZ)
dest="$BASE/backups/pre-$slug-$ts"
mkdir -p "$dest"
: > "$dest/manifest.txt"

for raw in "${files[@]}"; do
    rel="${raw#./}"
    if [ "${rel#/}" != "$rel" ]; then
        rel="${rel#"$BASE"/}"
    fi
    src="$BASE/$rel"
    if [ ! -f "$src" ]; then
        echo "skip missing: $rel" >&2
        continue
    fi
    mkdir -p "$dest/$(dirname "$rel")"
    cp -p "$src" "$dest/$rel"
    sha=$(sha256sum "$src" | cut -d' ' -f1)
    printf '%s  %s\n' "$sha" "$rel" >> "$dest/manifest.txt"
done

echo "$dest"
