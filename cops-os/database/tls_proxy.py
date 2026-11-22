#!/usr/bin/env python3
"""TLS terminator for the loopback data-domain service.

run.R binds 127.0.0.1 only; this proxy terminates TLS on the container's
private-fabric address and forwards each accepted stream to the loopback
listener. The plaintext hop never leaves the host: --target is restricted to
a loopback address. Authentication stays the domain service's X-COPS-Service
token + X-COPS-Session contract; this layer is transport protection only and
grants no trust of its own. Certificate rotation is a service restart.
"""
import argparse
import json
import os
from pathlib import Path
import select
import socket
import ssl
import stat
import sys
import threading

TLS_HANDSHAKE_TIMEOUT = 3
TUNNEL_IDLE_TIMEOUT = 120
MAX_CONNECTIONS = 32
BUFFER = 64 * 1024
LOOPBACK = {"127.0.0.1", "::1", "localhost"}


def private_file(path, owner_only=False):
    path = Path(path)
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or path.is_symlink():
        raise ValueError("credential file must be a regular file")
    if owner_only:
        if stat.S_IMODE(info.st_mode) & 0o077:
            raise ValueError("private key must be accessible only to its owner")
        if info.st_uid != os.geteuid():
            raise ValueError("private key must be owned by the service user")
    return path


def forward(source, targets, peers):
    data = source.recv(BUFFER)
    if not data:
        try:
            targets[source].shutdown(socket.SHUT_WR)
        except OSError:
            pass
        peers.discard(source)
        return
    targets[source].sendall(data)


def tunnel(client, upstream, slots):
    targets = {client: upstream, upstream: client}
    peers = {client, upstream}
    try:
        while len(peers) == 2:
            readable, _, _ = select.select(list(peers), [], [], TUNNEL_IDLE_TIMEOUT)
            if not readable:
                break
            for ready in readable:
                try:
                    forward(ready, targets, peers)
                except (OSError, ssl.SSLError):
                    peers.clear()
                    break
    finally:
        for member in (client, upstream):
            try:
                member.close()
            except OSError:
                pass
        slots.release()


def serve(listener, context, target, slots):
    while True:
        client, _ = listener.accept()
        if not slots.acquire(blocking=False):
            client.close()
            continue
        client.settimeout(TLS_HANDSHAKE_TIMEOUT)
        try:
            secured = context.wrap_socket(client, server_side=True,
                                          do_handshake_on_connect=False)
            try:
                secured.do_handshake()
            except BaseException:
                # wrap_socket detaches the fd: closing the raw socket is a
                # no-op; the TLS socket owns the connection now.
                secured.close()
                raise
        except (OSError, ssl.SSLError):
            client.close()
            slots.release()
            continue
        secured.settimeout(None)
        try:
            upstream = socket.create_connection(target, timeout=5)
        except OSError:
            secured.close()
            slots.release()
            continue
        upstream.settimeout(None)
        threading.Thread(target=tunnel, args=(secured, upstream, slots),
                         daemon=True).start()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bind", required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--cert", type=Path, required=True)
    parser.add_argument("--key", type=Path, required=True)
    parser.add_argument("--target", default="127.0.0.1")
    parser.add_argument("--target-port", type=int, default=8091)
    args = parser.parse_args()
    try:
        if not 0 <= args.port <= 65535 or not 1 <= args.target_port <= 65535:
            raise ValueError("ports must be within 0-65535 (listener) and 1-65535 (target)")
        if args.target not in LOOPBACK:
            raise ValueError("--target must be loopback; plaintext never leaves the host")
        cert = private_file(args.cert)
        key = private_file(args.key, owner_only=True)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(cert, key)
        listener = socket.socket(socket.AF_INET6 if ":" in args.bind else socket.AF_INET,
                                 socket.SOCK_STREAM)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind((args.bind, args.port))
        listener.listen(64)
        slots = threading.Semaphore(MAX_CONNECTIONS)
        print(json.dumps({"port": listener.getsockname()[1], "bind": args.bind,
                          "target": args.target + ":" + str(args.target_port),
                          "tls": True}), flush=True)
        serve(listener, context, (args.target, args.target_port), slots)
    except (OSError, ValueError, ssl.SSLError) as exc:
        print("data-domain TLS proxy failed: " + str(exc), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
