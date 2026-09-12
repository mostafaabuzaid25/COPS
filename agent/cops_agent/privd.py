"""Client for the cops-privd privileged broker.

The unprivileged agent reaches root operations ONLY through this client:
a typed JSON request over the protected Unix socket /run/cops/privd.sock.
No shell strings ever cross this boundary — just an operation name and a
request id.
"""

import json
import os
import socket


class PrivdError(Exception):
    pass


def privd_available(socket_path):
    return bool(socket_path) and os.path.exists(socket_path)


def call(socket_path, operation, request_id, timeout=660, params=None):
    """Invoke a fixed broker operation.  Returns the broker's reply dict."""
    req = {"operation": operation, "request_id": request_id}
    if params:
        req["params"] = params
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        s.connect(socket_path)
        s.sendall(json.dumps(req).encode("utf-8") + b"\n")
        chunks = []
        while True:
            data = s.recv(65536)
            if not data:
                break
            chunks.append(data)
            if b"\n" in data:
                break
    finally:
        s.close()
    raw = b"".join(chunks).split(b"\n", 1)[0]
    try:
        reply = json.loads(raw.decode("utf-8"))
    except ValueError:
        raise PrivdError("invalid reply from cops-privd")
    return reply
