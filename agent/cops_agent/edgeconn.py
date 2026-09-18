"""Pinned management-edge HTTP transport.

When ``pin_ip`` is set and the URL host is a DNS name, the TCP/TLS
connection targets ``pin_ip`` while Host/SNI/certificate verification
stay bound to the name — the urllib equivalent of
``curl --resolve name:port:ip``.  This keeps the agent on the
install-proven fabric path when the management name resolves to several
addresses (multi-fabric DNS, stale records): per-request resolution can
never rotate a heartbeat onto a sibling fabric the node cannot reach.
Nothing is ever written to /etc/hosts.
"""

import re
import socket
import urllib.request
from urllib.parse import urlsplit

_IP4 = re.compile(r"^\d+\.\d+\.\d+\.\d+$")


def is_ip4(value):
    return bool(_IP4.match(value or ""))


def request(url, method="GET", body=None, headers=None, ctx=None,
            pin_ip="", timeout=15):
    """HTTP(S) request, optionally pinned to a proven edge address.

    Returns ``(status, body_bytes)``; raises OSError on transport
    failure.  ``ctx`` is the TLS context for https URLs (cert chain +
    verification already configured by the caller).  When ``pin_ip`` is
    empty or the host is already an IP literal, the request goes through
    urllib unchanged.
    """
    parts = urlsplit(url)
    host = parts.hostname or ""
    port = parts.port or (443 if parts.scheme == "https" else 80)
    if pin_ip and not is_ip4(host):
        path = parts.path or "/"
        if parts.query:
            path += "?" + parts.query
        return _pinned(parts.scheme, host, port, path, method, body,
                       dict(headers or {}), ctx, pin_ip, timeout)
    req = urllib.request.Request(url, data=body, headers=headers or {},
                                 method=method)
    if ctx is not None and parts.scheme == "https":
        opener = urllib.request.build_opener(
            urllib.request.HTTPSHandler(context=ctx))
        with opener.open(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.status, resp.read()


def _pinned(scheme, host, port, path, method, body, headers, ctx,
            pin_ip, timeout):
    """Raw pinned request — connect to ``pin_ip``, verify/serve ``host``."""
    conn = socket.create_connection((pin_ip, port), timeout=timeout)
    try:
        if scheme == "https":
            if ctx is None:
                raise OSError("pinned https requires a TLS context")
            conn = ctx.wrap_socket(conn, server_hostname=host)
        hdrs = {"Host": "%s:%d" % (host, port), "Connection": "close"}
        hdrs.update(headers)
        data = body or b""
        wire = ("%s %s HTTP/1.1\r\n" % (method, path) +
                "".join("%s: %s\r\n" % kv for kv in hdrs.items()) +
                "Content-Length: %d\r\n\r\n" % len(data)).encode() + data
        conn.sendall(wire)
        buf = b""
        while True:
            chunk = conn.recv(65536)
            if not chunk:
                break
            buf += chunk
    finally:
        conn.close()
    head, _, payload = buf.partition(b"\r\n\r\n")
    status_line = head.split(b"\r\n", 1)[0].decode("utf-8", "replace")
    try:
        status = int(status_line.split()[1])
    except (IndexError, ValueError):
        status = 0
    if b"chunked" in head.lower():
        out = b""
        rest = payload
        while rest:
            line, _, rest = rest.partition(b"\r\n")
            try:
                n = int(line.strip(), 16)
            except ValueError:
                break
            if n == 0:
                break
            out += rest[:n]
            rest = rest[n:]
            if rest.startswith(b"\r\n"):
                rest = rest[2:]
        payload = out
    else:
        m = re.search(br"content-length:\s*(\d+)", head, re.I)
        if m:
            payload = payload[:int(m.group(1))]
    return status, payload
