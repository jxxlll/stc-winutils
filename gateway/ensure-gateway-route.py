#!/usr/bin/env python3
"""Expose the STC WinUtil bootstrap on a ZimaOS/Caddy gateway (port 80).

Two things are needed for ``irm http://<host>/win | iex``:

1. ``/stc/*`` is registered through the official ZimaOS gateway routes API so
   the asset tree (launcher.ps1, modules/, tools/) is reachable without a port.
   The gateway only creates prefix routes (``/stc/*``), which is exactly what
   the asset tree needs.
2. ``/win`` is an extensionless file, so it needs an exact path match.  The
   gateway route API always appends ``/*``; therefore the exact route is
   injected into the running Caddy config through the admin unix socket.  The
   route is tagged with an @id so re-runs are idempotent and a systemd timer
   can restore it after the gateway reloads its generated Caddyfile.

The exact ``/win`` route is intentionally host-agnostic: the same bootstrap is
served for every host name or IP that reaches this gateway.  Requests for
other paths are untouched.

When a separate remote tree is configured, ``/stc/*`` is additionally
host-routed for the configured remote addresses to the standalone remote tree,
so those clients receive the remote settings.json while LAN clients keep the
LAN tree.

All values come from the repository ``.env`` (``stc_config``); the script is
safe to run on a plain Linux host without a ZimaOS gateway, where it exits 0
only if no gateway is expected.  Set ``STC_GATEWAY_ENABLED=false`` to disable.
"""

from __future__ import annotations

import http.client
import json
import socket
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import stc_config  # noqa: E402

CONFIG = stc_config.load()

ADMIN_SOCKET = CONFIG.gateway_admin_socket
GATEWAY_URL = CONFIG.gateway_url

ROUTE_PREFIX = "/stc"
ROUTE_TARGET = "http://127.0.0.1:%d" % CONFIG.lan_port

WIN_ROUTE_ID = "stcwinutils-win-entry"
WIN_PATH = "/win"
WIN_TARGET = "127.0.0.1:%d" % CONFIG.lan_port

# The remote tree is a separate copy on its own port.  Requests that arrive
# over the remote network must be routed there, otherwise they would get the
# LAN-oriented settings.json.
REMOTE_STC_ROUTE_ID = "stcwinutils-remote-stc"
REMOTE_HOSTS = CONFIG.gateway_remote_hosts
REMOTE_STC_TARGET = "127.0.0.1:%d" % CONFIG.remote_port

RETRIES = 30
RETRY_DELAY = 2.0


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, socket_path, timeout=15):
        super().__init__("localhost", timeout=timeout)
        self.socket_path = socket_path

    def connect(self):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self.socket_path)
        self.sock = sock


def admin_request(method, path, payload=None):
    conn = UnixHTTPConnection(ADMIN_SOCKET)
    headers = {"Host": "localhost"}
    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    try:
        conn.request(method, path, body=data, headers=headers)
        response = conn.getresponse()
        body = response.read()
        return response.status, body
    finally:
        conn.close()


def gateway_routes():
    request = urllib.request.Request(GATEWAY_URL + "/v1/gateway/routes")
    with urllib.request.urlopen(request, timeout=15) as response:
        return json.loads(response.read().decode("utf-8"))


def ensure_gateway_route():
    routes = gateway_routes()
    if any(route.get("path") == ROUTE_PREFIX for route in routes):
        return False

    body = json.dumps({"path": ROUTE_PREFIX, "target": ROUTE_TARGET}).encode("utf-8")
    request = urllib.request.Request(
        GATEWAY_URL + "/v1/gateway/routes",
        data=body,
        method="POST",
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(request, timeout=15) as response:
        response.read()
    print("registered gateway prefix route %s -> %s" % (ROUTE_PREFIX, ROUTE_TARGET))
    return True


def win_route():
    return {
        "@id": WIN_ROUTE_ID,
        "match": [{"path": [WIN_PATH]}],
        "handle": [
            {
                "handler": "reverse_proxy",
                "upstreams": [{"dial": WIN_TARGET}],
            }
        ],
    }


def remote_stc_route():
    return {
        "@id": REMOTE_STC_ROUTE_ID,
        "match": [
            {
                "host": list(REMOTE_HOSTS),
                "path": [ROUTE_PREFIX, ROUTE_PREFIX + "/*"],
            }
        ],
        "handle": [
            {
                "handler": "reverse_proxy",
                "upstreams": [{"dial": REMOTE_STC_TARGET}],
            }
        ],
    }


def route_signature(route):
    """Semantic identity of the injected route (ignore unrelated Caddy keys)."""
    match = json.dumps(route.get("match") or [], sort_keys=True)
    dials = []
    for handler in route.get("handle") or []:
        if handler.get("handler") != "reverse_proxy":
            continue
        for upstream in handler.get("upstreams") or []:
            dials.append(upstream.get("dial"))
    return match, tuple(dials)


def is_port_80(server):
    for listen in server.get("listen", []):
        listen = str(listen)
        if listen == ":80" or listen.endswith(":80"):
            return True
    return False


def ensure_injected_routes():
    status, body = admin_request("GET", "/config/")
    if status != 200:
        raise RuntimeError("admin GET /config/ returned %s" % status)

    config = json.loads(body.decode("utf-8"))
    servers = config.get("apps", {}).get("http", {}).get("servers", {})
    desired_routes = [
        (win_route(), "exact Caddy route %s -> %s" % (WIN_PATH, WIN_TARGET)),
    ]
    if REMOTE_HOSTS:
        desired_routes.append(
            (
                remote_stc_route(),
                "host route %s%s -> %s"
                % (",".join(REMOTE_HOSTS), ROUTE_PREFIX, REMOTE_STC_TARGET),
            )
        )
    changed = False

    for desired, label in desired_routes:
        wanted = route_signature(desired)
        route_id = desired["@id"]
        for server in servers.values():
            if not is_port_80(server):
                continue
            routes = server.setdefault("routes", [])
            existing_index = next(
                (index for index, route in enumerate(routes) if route.get("@id") == route_id),
                None,
            )
            if existing_index is None:
                routes.insert(0, desired)
                changed = True
                print("injected " + label)
            elif route_signature(routes[existing_index]) != wanted:
                # Upgrade path: replace an older definition instead of skipping
                # it (the systemd timer calls this script every minute).
                routes[existing_index] = desired
                changed = True
                print("updated " + label)

    if not changed:
        return False

    status, body = admin_request("POST", "/load", config)
    if status not in (200, 204):
        raise RuntimeError(
            "admin POST /load returned %s: %s" % (status, body[:300].decode("utf-8", "replace"))
        )
    return True


def main():
    if not CONFIG.gateway_enabled:
        print("gateway integration is disabled (STC_GATEWAY_ENABLED=false)")
        return 0

    last_error = None
    for attempt in range(1, RETRIES + 1):
        try:
            ensure_gateway_route()
            # The gateway reloads Caddy when its routes change; inject afterwards.
            time.sleep(0.5)
            ensure_injected_routes()
            return 0
        except Exception as exc:  # noqa: BLE001 - retried until the gateway is up
            last_error = exc
            if attempt == RETRIES:
                break
            time.sleep(RETRY_DELAY)

    print("could not configure the gateway route: %s" % last_error, file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
