#!/bin/bash
# Refresh the local Microsoft Office LTSC 2024 deployment source and rebuild
# the client ISO from Microsoft's official Office Content Delivery Network.
#
# The depot host is Linux, so the Office Deployment Tool (ODT) runs inside a
# pinned Wine container.  Only the ODT downloader and Microsoft's CDN are used;
# no repacked or third-party Office binaries are involved.
#
# Output (paths come from .env, see lib/common.sh):
#   $STC_OFFICE_OUT_DIR/
#     Microsoft.Office.LTSC.2024.<build>.iso   versioned, kept twice
#     Microsoft.Office.LTSC.2024.iso           stable symlink for the catalog
#     Microsoft.Office.LTSC.2024.iso.sha256    checksum of the stable image
#
# Usage:
#   refresh-office.sh                 refresh cache, reuse or rebuild ISO
#   refresh-office.sh --force         rebuild the ISO even if it already exists
#   refresh-office.sh --no-download   build from the existing local cache
#   refresh-office.sh --download-only refresh the cache, do not build an ISO
#   refresh-office.sh --check         report the current cache/ISO state
#
# The script is idempotent, serialised with flock, and safe for cron: a failed
# refresh leaves the previous stable ISO and symlink untouched.

set -euo pipefail

# dcron starts jobs with a minimal environment.  Docker, curl, and the
# coreutils used below must resolve consistently.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME="${HOME:-/root}"

STC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib"
# shellcheck source=../lib/common.sh
. "$STC_LIB_DIR/common.sh"
stc_load_env

BASE="$STC_BASE_DIR"
OFFICE="$STC_OFFICE_DIR"
CACHE="$OFFICE/cache"
ODT_DIR="$OFFICE/odt"
CONFIG_DIR="$OFFICE/config"
BUILD_DIR="$OFFICE/build"
STATE_DIR="$OFFICE/state"
LOG_DIR="$OFFICE/logs"
DOWNLOAD_DIR="$OFFICE/download"
OUT_DIR="$STC_OFFICE_OUT_DIR"

STABLE_NAME="${OFFICE_ISO_NAME:-Microsoft.Office.LTSC.2024.iso}"
VERSIONED_PREFIX="${STABLE_NAME%.iso}"
ISO_LABEL="${OFFICE_ISO_LABEL:-STC_OFFICE2024}"
PRODUCT="${OFFICE_PRODUCT:-ProPlus2024Volume}"
CHANNEL="${OFFICE_CHANNEL:-PerpetualVL2024}"
LANGUAGES="${OFFICE_LANGUAGES:-en-us}"
NGINX_CONTAINERS="${STC_NGINX_CONTAINER:-stcwinutils-nginx} ${STC_NGINX_REMOTE_CONTAINER:-stcwinutils-nginx-remote}"

ODT_URL="${ODT_URL:-https://download.microsoft.com/download/6c1eeb25-cf8b-41d9-8d0d-cc1dbc032140/officedeploymenttool_20527-20150.exe}"
ODT_SHA256="${ODT_SHA256:-28bc762075c758b5ef841fe94487565168deeed59f78ded5d5dfdfb08a9e827a}"
ODT_EXE="$DOWNLOAD_DIR/officedeploymenttool.exe"

WINE_IMAGE="${WINE_IMAGE:-stc-odt-wine:latest}"
ISO_IMAGE="${ISO_IMAGE:-stc-iso-builder:latest}"

LOCK_FILE="$OFFICE/.refresh.lock"
KEEP_ISOS=2
KEEP_CACHE_BUILDS=2
MIN_ISO_BYTES=2000000000
REQUIRED_FREE_KB=$((7 * 1024 * 1024))   # two 3.1 GB ISOs plus headroom

MODE="refresh"
FORCE=0
SKIP_DOWNLOAD=0
STAGE="$BUILD_DIR/stage"
ISO_TMP=""

log() {
    printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

die() {
    log "ERROR: $*" >&2
    exit 1
}

usage() {
    sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
}

sort_versions() {
    if printf '1\n' | sort -V >/dev/null 2>&1; then
        sort -V
    else
        sort
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --force) FORCE=1 ;;
        --no-download) SKIP_DOWNLOAD=1 ;;
        --download-only) MODE="download-only" ;;
        --check) MODE="check" ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

for dir in "$CACHE" "$ODT_DIR" "$CONFIG_DIR" "$BUILD_DIR" "$STATE_DIR" "$LOG_DIR" "$DOWNLOAD_DIR"; do
    mkdir -p "$dir"
done
[ -d "$OUT_DIR" ] || die "ISO output directory does not exist: $OUT_DIR"
[ -f "$CONFIG_DIR/download.xml" ] || die "missing $CONFIG_DIR/download.xml"
[ -f "$CONFIG_DIR/install.xml" ] || die "missing $CONFIG_DIR/install.xml"

detect_build() {
    local build dir
    local latest=""
    while IFS= read -r build; do
        [ -n "$build" ] || continue
        dir="$CACHE/Office/Data/$build"
        [ -d "$dir" ] || continue
        # A downloader that stops on the 2 GiB signed-int boundary leaves the
        # stream one byte short of 2147483648; such a cache can never install.
        stream_bytes=$(stat -c %s "$dir/stream.x64.x-none.dat" 2>/dev/null || echo 0)
        if [ "$stream_bytes" -gt 0 ] \
            && [ $((stream_bytes % 2147483648)) -eq 2147483647 ]; then
            log "WARN: $build has a truncated stream.x64.x-none.dat ($stream_bytes bytes); ignoring it." >&2
            continue
        fi
        if [ -s "$dir/stream.x64.x-none.dat" ] \
            && [ -s "$dir/stream.x64.en-us.dat" ] \
            && [ -s "$dir/stream.x64.id-id.dat" ] \
            && [ -s "$dir/i640.cab" ] \
            && [ -s "$dir/s640.cab" ] \
            && [ -s "$dir/a640_exp.cab" ] \
            && [ -s "$CACHE/Office/Data/v64.cab" ] \
            && [ -s "$CACHE/Office/Data/v64_$build.cab" ]; then
            latest="$build"
        fi
    done < <(ls -1 "$CACHE/Office/Data" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort_versions)
    printf '%s' "$latest"
}

check_state() {
    local build
    build=$(detect_build)
    echo "Cache directory : $CACHE"
    echo "Complete build  : ${build:-none}"
    if [ -L "$OUT_DIR/$STABLE_NAME" ]; then
        echo "Stable ISO      : $(readlink "$OUT_DIR/$STABLE_NAME")"
        stat -Lc 'Stable ISO bytes: %s' "$OUT_DIR/$STABLE_NAME" 2>/dev/null || true
    elif [ -e "$OUT_DIR/$STABLE_NAME" ]; then
        echo "Stable ISO      : regular file (not a symlink)"
    else
        echo "Stable ISO      : missing"
    fi
    if [ -f "$STATE_DIR/last-refresh.json" ]; then
        echo "Last refresh    :"
        cat "$STATE_DIR/last-refresh.json"
    fi
}

if [ "$MODE" = "check" ]; then
    check_state
    exit 0
fi

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    log "Another Office refresh is already running; exiting."
    exit 0
fi

cleanup() {
    local rc=$?
    if [ -d "$STAGE" ]; then
        rm -rf "$STAGE"
    fi
    if [ -n "$ISO_TMP" ] && [ -f "$ISO_TMP" ]; then
        rm -f "$ISO_TMP"
    fi
    if [ "$rc" -ne 0 ]; then
        log "ERROR: Office refresh failed (exit $rc); the previous stable ISO was left in place."
    fi
}
trap cleanup EXIT

command -v docker >/dev/null 2>&1 || die "docker is required"
docker info >/dev/null 2>&1 || die "the Docker daemon is not reachable"
command -v flock >/dev/null 2>&1 || die "flock is required"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required"
command -v curl >/dev/null 2>&1 || die "curl is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

ensure_images() {
    if ! docker image inspect "$WINE_IMAGE" >/dev/null 2>&1; then
        log "Building $WINE_IMAGE (one-time)..."
        docker build -t "$WINE_IMAGE" -f "$OFFICE/Dockerfile.odt" "$OFFICE" \
            || die "failed to build $WINE_IMAGE"
    fi
    if ! docker image inspect "$ISO_IMAGE" >/dev/null 2>&1; then
        log "Building $ISO_IMAGE (one-time)..."
        docker build -t "$ISO_IMAGE" -f "$OFFICE/Dockerfile.iso" "$OFFICE" \
            || die "failed to build $ISO_IMAGE"
    fi
}

ensure_odt() {
    if [ -f "$ODT_EXE" ] && echo "$ODT_SHA256  $ODT_EXE" | sha256sum -c - >/dev/null 2>&1; then
        log "ODT is cached and verified: $(basename "$ODT_EXE")"
        return 0
    fi
    log "Downloading ODT from Microsoft: $ODT_URL"
    local tmp="$ODT_EXE.part"
    rm -f "$tmp"
    curl -fL --retry 3 --retry-delay 5 --connect-timeout 30 --max-time 600 \
        -o "$tmp" "$ODT_URL" || { rm -f "$tmp"; die "ODT download failed"; }
    if ! echo "$ODT_SHA256  $tmp" | sha256sum -c - >/dev/null 2>&1; then
        rm -f "$tmp"
        die "ODT checksum mismatch; refusing to use the downloaded file"
    fi
    mv -f "$tmp" "$ODT_EXE"
    log "ODT downloaded and verified: $(sha256sum "$ODT_EXE" | awk '{print $1}')"
}

run_odt_download() {
    log "Refreshing the Office source with ODT (Wine container)..."
    docker run --rm \
        -v "$OFFICE:/work" \
        -w /work \
        "$WINE_IMAGE" \
        bash -c '
            set -e
            xvfb-run -a wineboot -u >/dev/null 2>&1 || true
            if [ ! -s /work/odt/setup.exe ]; then
                rm -rf /work/odt
                mkdir -p /work/odt
                echo "Extracting Office Deployment Tool..."
                xvfb-run -a wine /work/download/officedeploymenttool.exe /extract:Z:\\work\\odt /quiet
            fi
            [ -s /work/odt/setup.exe ] || { echo "ODT setup.exe was not extracted" >&2; exit 1; }
            echo "Running ODT /download..."
            timeout 14400 xvfb-run -a wine /work/odt/setup.exe /download Z:\\work\\config\\download.xml
        ' || die "ODT download failed"
}

verify_iso() {
    local filename="$1"
    docker run --rm \
        -v "$OUT_DIR:/out:ro" \
        "$ISO_IMAGE" \
        bash -c '
            set -e
            img="/out/$1"
            listing=$(xorriso -indev "$img" -ls / 2>/dev/null)
            printf "%s\n" "$listing" | grep -q "setup.exe"
            printf "%s\n" "$listing" | grep -q "configuration.xml"
            printf "%s\n" "$listing" | grep -q "Office"
        ' bash "$filename"
}

publish_iso() {
    local filename="$1"
    local sha size
    sha=$(sha256sum "$OUT_DIR/$filename" | awk '{print $1}')
    size=$(stat -c %s "$OUT_DIR/$filename")
    chmod 0644 "$OUT_DIR/$filename"
    printf '%s  %s\n' "$sha" "$STABLE_NAME" > "$OUT_DIR/$STABLE_NAME.sha256"
    chmod 0644 "$OUT_DIR/$STABLE_NAME.sha256"
    ln -sfn "$filename" "$OUT_DIR/$STABLE_NAME"
    ISO_SHA="$sha"
    ISO_SIZE="$size"
    log "Published $filename ($size bytes, sha256 $sha)"
}

odt_sha() {
    if [ -f "$ODT_EXE" ]; then
        sha256sum "$ODT_EXE" | awk '{print $1}'
    else
        printf 'not-downloaded'
    fi
}

prune_isos() {
    local -a isos=()
    local count i
    mapfile -t isos < <(ls -1 "$OUT_DIR/$VERSIONED_PREFIX".*.iso 2>/dev/null | sort_versions)
    count=${#isos[@]}
    for ((i = 0; i < count - KEEP_ISOS; i++)); do
        log "Removing old ISO: $(basename "${isos[$i]}")"
        rm -f -- "${isos[$i]}"
    done
}

prune_cache() {
    local -a builds=()
    local count i build
    mapfile -t builds < <(ls -1 "$CACHE/Office/Data" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort_versions)
    count=${#builds[@]}
    for ((i = 0; i < count - KEEP_CACHE_BUILDS; i++)); do
        build="${builds[$i]}"
        log "Removing old cached Office build: $build"
        rm -rf -- "$CACHE/Office/Data/$build"
        rm -f -- "$CACHE/Office/Data/v64_$build.cab"
    done
}

write_state() {
    STATE_BUILD="$1" \
    STATE_ISO="$2" \
    STATE_BYTES="$3" \
    STATE_SHA="$4" \
    STATE_REUSED="$5" \
    STATE_ODT_SHA="$6" \
    STATE_LANGUAGES="$7" \
    python3 - "$STATE_DIR/last-refresh.json" <<'PY'
import json
import os
import sys
from datetime import datetime, timezone

state = {
    "status": "ok",
    "refreshedAt": datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
    "build": os.environ["STATE_BUILD"],
    "iso": os.environ["STATE_ISO"],
    "isoBytes": int(os.environ["STATE_BYTES"]),
    "isoSha256": os.environ["STATE_SHA"],
    "isoReused": os.environ["STATE_REUSED"] == "1",
    "odt": "officedeploymenttool.exe",
    "odtSha256": os.environ["STATE_ODT_SHA"],
    "product": "ProPlus2024Volume",
    "channel": "PerpetualVL2024",
    "languages": os.environ["STATE_LANGUAGES"].split(","),
}
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(state, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
    chmod 0644 "$STATE_DIR/last-refresh.json"
}

ensure_images

if [ "$SKIP_DOWNLOAD" -eq 0 ]; then
    ensure_odt
    run_odt_download
else
    log "Skipping the ODT download (--no-download)."
fi

BUILD=$(detect_build)
[ -n "$BUILD" ] || die "no complete Office build was found in $CACHE/Office/Data"
log "Complete Office build: $BUILD"

if [ "$MODE" = "download-only" ]; then
    ODT_SHA=$(odt_sha)
    log "Cache refresh complete; ISO build skipped (--download-only)."
    log "ODT sha256: $ODT_SHA"
    exit 0
fi

VERSIONED="$VERSIONED_PREFIX.$BUILD.iso"
ISO_REUSED=0
ISO_SHA=""
ISO_SIZE=""

if [ "$FORCE" -eq 0 ] && [ -f "$OUT_DIR/$VERSIONED" ] \
    && [ "$(stat -c %s "$OUT_DIR/$VERSIONED" 2>/dev/null || echo 0)" -ge "$MIN_ISO_BYTES" ] \
    && verify_iso "$VERSIONED"; then
    log "Reusing the existing ISO for build $BUILD (use --force to rebuild)."
    publish_iso "$VERSIONED"
    ISO_REUSED=1
else
    if [ -f "$OUT_DIR/$VERSIONED" ]; then
        log "Existing ISO for $BUILD is incomplete or invalid; rebuilding."
        rm -f -- "$OUT_DIR/$VERSIONED"
    fi

    AVAIL_KB=$(df -Pk "$OUT_DIR" | awk 'NR==2 {print $4}')
    if [ -z "$AVAIL_KB" ] || [ "$AVAIL_KB" -lt "$REQUIRED_FREE_KB" ]; then
        die "not enough free space in $OUT_DIR (need 7 GB, have ${AVAIL_KB:-0} KB)"
    fi

    log "Staging the ISO tree with hard links (no extra payload copy)..."
    rm -rf "$STAGE"
    mkdir -p "$STAGE/Office"
    cp -a "$ODT_DIR/setup.exe" "$STAGE/setup.exe"
    cp -a "$CONFIG_DIR/install.xml" "$STAGE/configuration.xml"
    if ! cp -al "$CACHE/Office/Data" "$STAGE/Office/Data" 2>/dev/null; then
        log "Hard-link staging unavailable; falling back to a full copy."
        rm -rf "$STAGE/Office/Data"
        cp -a "$CACHE/Office/Data" "$STAGE/Office/Data"
    fi
    [ -s "$STAGE/setup.exe" ] || die "staged setup.exe is missing"
    [ -s "$STAGE/configuration.xml" ] || die "staged configuration.xml is missing"
    [ -s "$STAGE/Office/Data/$BUILD/stream.x64.x-none.dat" ] || die "staged Office payload is incomplete"

    ISO_TMP="$OUT_DIR/.$VERSIONED.part"
    rm -f -- "$ISO_TMP"
    log "Building $VERSIONED with xorriso..."
    docker run --rm \
        -v "$OFFICE:/work:ro" \
        -v "$OUT_DIR:/out" \
        "$ISO_IMAGE" \
        xorriso -as mkisofs -iso-level 3 -J -joliet-long -r \
            -V "$ISO_LABEL" \
            -o "/out/.$VERSIONED.part" /work/build/stage \
        || die "xorriso failed to build the ISO"

    SIZE=$(stat -c %s "$ISO_TMP" 2>/dev/null || echo 0)
    [ "$SIZE" -ge "$MIN_ISO_BYTES" ] || die "built ISO is unexpectedly small ($SIZE bytes)"
    verify_iso ".$VERSIONED.part" || die "built ISO failed the content check"

    mv -f "$ISO_TMP" "$OUT_DIR/$VERSIONED"
    ISO_TMP=""
    publish_iso "$VERSIONED"
    rm -rf "$STAGE"
    ISO_REUSED=0
fi

ODT_SHA=$(odt_sha)
write_state "$BUILD" "$VERSIONED" "$ISO_SIZE" "$ISO_SHA" "$ISO_REUSED" "$ODT_SHA" "$LANGUAGES"

prune_isos
prune_cache

log "Reloading nginx so the updated symlink is not served from open_file_cache..."
for container in $NGINX_CONTAINERS; do
    if docker ps --format '{{.Names}}' | grep -qx "$container"; then
        if docker exec "$container" nginx -s reload >/dev/null 2>&1; then
            log "Reloaded $container."
        else
            log "WARNING: could not reload $container; clients may see the old ISO for up to 30 seconds."
        fi
    fi
done

log "Office refresh complete: build $BUILD, ISO $VERSIONED, reused=$ISO_REUSED"
log "Stable ISO: $OUT_DIR/$STABLE_NAME -> $(readlink "$OUT_DIR/$STABLE_NAME")"
