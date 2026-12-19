#!/bin/bash
# Keep the STC Samba share list intact on CasaOS/ZimaOS.
#
# CasaOS/icewhale-files regenerates /etc/samba/casa.<user>.conf on every
# startup and share change.  Two things break the Windows quick-mount buttons:
#
#   1. Guest sessions run as user "nobody", so Samba looks for
#      casa.nobody.conf.  CasaOS deletes that file as a stale user config.
#      Without it \\server\ enumerates no shares and Windows reports
#      "The network path was not found" (error 53).
#
#   2. The tools share is only generated for one account, so the "Testing
#      Tools" button fails for guest and for the service account.
#
# This script restores the guest config, adds the configured tools share for
# guest/users, and keeps the backup share restricted to real accounts.
#
# Values come from .env (see lib/common.sh).  The script is idempotent: it
# writes nothing when everything is already correct.  On a host without
# CasaOS configs it exits quietly, so it is safe to schedule everywhere.

set -u

STC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# shellcheck source=lib/common.sh
. "$STC_LIB_DIR/common.sh"
stc_load_env

SAMBA_DIR="$STC_SAMBA_DIR"
TOOLS_SHARE="$STC_TOOLS_SHARE"
TOOLS_PATH="$STC_TOOLS_DIR"
BACKUP_SHARE="$STC_SAMBA_BACKUP_SHARE"
BACKUP_PATH="$STC_SAMBA_BACKUP_DIR"
ACCOUNT="$STC_SAMBA_ACCOUNT"
ACCOUNT_CONF="$SAMBA_DIR/casa.${ACCOUNT}.conf"
USERS_CONF="$SAMBA_DIR/casa.${STC_SMB_USER}.conf"
SMB_CONF="$SAMBA_DIR/smb.conf"
STC_OVERRIDE="$SAMBA_DIR/stcwinutils-shares.conf"
STC_INCLUDE="include = $STC_OVERRIDE"

[ -d "$SAMBA_DIR" ] || exit 0

# Guest source: CasaOS writes "casa..conf"; some releases use casa.guest.conf.
GUEST_SRC=""
for candidate in "$SAMBA_DIR/casa..conf" "$SAMBA_DIR/casa.guest.conf" "$SAMBA_DIR/casa.nobody.conf"; do
    if [ -f "$candidate" ]; then
        GUEST_SRC="$candidate"
        break
    fi
done
GUEST_DST="$SAMBA_DIR/casa.nobody.conf"
GUEST_ALT="$SAMBA_DIR/casa.guest.conf"

# Nothing to restore when this is not a CasaOS-style Samba setup.
[ -n "$GUEST_SRC" ] || [ -f "$USERS_CONF" ] || [ -f "$ACCOUNT_CONF" ] || exit 0
[ -n "$TOOLS_SHARE" ] || exit 0

# One instance at a time: the systemd path unit and timer can overlap.
if command -v flock >/dev/null 2>&1; then
    exec 9>/run/stc-samba-shares.lock
    flock -n 9 || exit 0
fi

changed=0
smb_changed=0
had_override=0
[ -f "$STC_OVERRIDE" ] && had_override=1
SMB_SNAPSHOT=$(mktemp /tmp/stc-smb.XXXXXX) || exit 1
cp -a "$SMB_CONF" "$SMB_SNAPSHOT" 2>/dev/null || true
cleanup() { rm -f "$SMB_SNAPSHOT"; }
trap cleanup EXIT

ensure_share() {
    # ensure_share <file> <name> <path> <guest_ok> <read_only>
    local file="$1" name="$2" path="$3" guest_ok="$4" read_only="$5"
    [ -f "$file" ] || return 0
    grep -q "^\[$name\]" "$file" && return 0
    cat >> "$file" <<EOF

[$name]
browseable = yes
guest ok = $guest_ok
path = $path
read only = $read_only
recycle:repository = $path/.trash/smb
recycle:keeptree = yes
recycle:versions = yes
veto files = /.trash/ /.recycle/ /.zima_encrypted_folders/
delete veto files = yes
create mask = 0777
directory mask = 0777
EOF
    changed=1
}

ensure_copy() {
    # ensure_copy <source> <destination>
    local src="$1" dst="$2"
    [ -f "$src" ] || return 0
    [ "$src" = "$dst" ] && return 0
    if [ ! -f "$dst" ] || ! cmp -s "$src" "$dst"; then
        cp -a "$src" "$dst"
        changed=1
    fi
}

ensure_override_file() {
    local tmp
    tmp=$(mktemp /tmp/stc-smb-override.XXXXXX) || return 1
    cat > "$tmp" <<EOF
# STC WinUtil Samba overrides.
# CasaOS regenerates smb.conf and casa.*.conf; samba-guest-shares.sh restores
# this include. It is parsed after casa.%U.conf, so these values win here.
#
# The tools share keeps the recycle module but drops catia/fruit/streams_xattr,
# which are not needed on a Windows-only tools share and add per-request
# overhead.  The recycle options are repeated here on purpose: a later section
# that replaces "vfs objects" does not keep the earlier section's module
# options in the loaded service.
[$TOOLS_SHARE]
   path = $TOOLS_PATH
   vfs objects = recycle
   recycle:repository = $TOOLS_PATH/.trash/smb
   recycle:keeptree = yes
   recycle:versions = yes
EOF

    if [ ! -f "$STC_OVERRIDE" ] || ! cmp -s "$tmp" "$STC_OVERRIDE"; then
        cat "$tmp" > "$STC_OVERRIDE"
        chmod 0644 "$STC_OVERRIDE"
        changed=1
        smb_changed=1
    fi
    rm -f "$tmp"
}

ensure_include() {
    [ -f "$SMB_CONF" ] || return 0
    grep -qxF "$STC_INCLUDE" "$SMB_CONF" && return 0

    local tmp
    tmp=$(mktemp /tmp/stc-smb-include.XXXXXX) || return 1
    awk -v line="$STC_INCLUDE" '
        { print }
        !done && /^[[:space:]]*include[[:space:]]*=[[:space:]]*\/etc\/samba\/casa\.%U\.conf[[:space:]]*$/ { print line; done=1 }
    ' "$SMB_CONF" > "$tmp"

    # If CasaOS removed its own include, still append ours.
    if ! grep -qxF "$STC_INCLUDE" "$tmp"; then
        printf '%s\n' "$STC_INCLUDE" >> "$tmp"
    fi

    cat "$tmp" > "$SMB_CONF"
    rm -f "$tmp"
    changed=1
    smb_changed=1
}

set_global_param() {
    # set_global_param <key> <value>.  smb.conf has exactly one [global], so an
    # unanchored match is safe here.
    local key="$1" value="$2"
    local esc
    [ -f "$SMB_CONF" ] || return 0
    esc=$(printf '%s' "$key" | sed 's/[][\.*^$/]/\\&/g')

    if grep -qE "^[[:space:]]*${esc}[[:space:]]*=" "$SMB_CONF"; then
        grep -qE "^[[:space:]]*${esc}[[:space:]]*=[[:space:]]*${value}[[:space:]]*$" "$SMB_CONF" && return 0
        sed -i -E "s|^[[:space:]]*${esc}[[:space:]]*=.*|   ${key} = ${value}|" "$SMB_CONF"
    else
        local tmp
        tmp=$(mktemp /tmp/stc-smb-param.XXXXXX) || return 1
        awk -v line="   ${key} = ${value}" '
            !done && /^[[:space:]]*include[[:space:]]*=/ { print line; done=1 }
            { print }
            END { if (!done) print line }
        ' "$SMB_CONF" > "$tmp"
        cat "$tmp" > "$SMB_CONF"
        rm -f "$tmp"
    fi
    changed=1
    smb_changed=1
}

# Hardware stress-testing tools.  The Windows UI opens
# \\<host>\<tools-share>\<testing-subpath> through this read-only guest share.
ensure_share "$GUEST_SRC" "$TOOLS_SHARE" "$TOOLS_PATH" "yes" "yes"

# The service account used by the Windows client needs the same tools share;
# it stays read-only so client PCs cannot alter the toolkit.
ensure_share "$USERS_CONF" "$TOOLS_SHARE" "$TOOLS_PATH" "No" "yes"

# The backup share stays hidden from guest.  Keep the definition in the real
# account config in case CasaOS drops it while regenerating.
if [ -n "$BACKUP_SHARE" ] && [ -n "$BACKUP_PATH" ]; then
    ensure_share "$USERS_CONF" "$BACKUP_SHARE" "$BACKUP_PATH" "No" "No"
fi

# The owner account keeps write access to the toolkit and the backup share.
if [ -n "$ACCOUNT" ] && [ -f "$ACCOUNT_CONF" ]; then
    ensure_share "$ACCOUNT_CONF" "$TOOLS_SHARE" "$TOOLS_PATH" "No" "No"
    if [ -n "$BACKUP_SHARE" ] && [ -n "$BACKUP_PATH" ]; then
        ensure_share "$ACCOUNT_CONF" "$BACKUP_SHARE" "$BACKUP_PATH" "No" "No"
    fi
fi

# Guest sessions run as "nobody".  Keep the generated default and the literal
# "guest" copy identical to the current share set.
ensure_copy "$GUEST_SRC" "$GUEST_DST"
ensure_copy "$GUEST_SRC" "$GUEST_ALT"

# Windows-only tuning and the tools-share VFS override.  Every helper compares
# before writing so the inotify path unit cannot trigger a reload loop.
ensure_override_file
ensure_include
set_global_param "aio read size" "1"
set_global_param "aio write size" "1"
set_global_param "min receivefile size" "16384"
set_global_param "use sendfile" "yes"

if [ "$changed" -eq 1 ]; then
    if [ "$smb_changed" -eq 1 ] && ! testparm -s "$SMB_CONF" >/dev/null 2>&1; then
        cp -a "$SMB_SNAPSHOT" "$SMB_CONF"
        if [ "$had_override" -eq 0 ]; then rm -f "$STC_OVERRIDE"; fi
        logger -t stc-samba-shares "testparm rejected the generated Samba config; restored the previous smb.conf" 2>/dev/null || true
        exit 1
    fi
    logger -t stc-samba-shares "restored STC Samba shares and performance/VFS overrides" 2>/dev/null || true
    smbcontrol all reload-config >/dev/null 2>&1 || true
fi

exit 0
