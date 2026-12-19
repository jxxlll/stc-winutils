#!/bin/sh
# iVentoy scans NICs/IPs once, at process start. Docker starts this container
# at boot, often before eth0 has carrier/DHCP. Wait for a real IPv4 default
# route so the LAN address is present in iVentoy's scan list.
set -u

TIMEOUT="${WAIT_LAN_TIMEOUT:-600}"
INTERVAL=2
waited=0

log() { echo "[wait-lan] $*"; }

has_lan_route() {
    awk '
        $2 == "00000000" && $8 == "00000000" && $3 != "00000000" &&
        $1 !~ /^(lo|docker|br-|virbr|zt|tailscale|tun|thunderbolt|veth|wg)/ { found = 1 }
        END { exit(found ? 0 : 1) }
    ' /proc/net/route
}

if has_lan_route; then
    log "LAN default route already present"
else
    log "waiting up to ${TIMEOUT}s for LAN IPv4 default route"
    while ! has_lan_route; do
        if [ "$waited" -ge "$TIMEOUT" ]; then
            log "WARNING: timeout after ${TIMEOUT}s; starting iVentoy anyway"
            break
        fi
        sleep "$INTERVAL"
        waited=$((waited + INTERVAL))
    done
    [ "$waited" -lt "$TIMEOUT" ] && log "LAN ready after ${waited}s"
fi

exec /usr/local/bin/iventoy-entrypoint.sh
