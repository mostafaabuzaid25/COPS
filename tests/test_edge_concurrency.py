#!/usr/bin/env python3
"""Edge listener concurrency tests — bin/cops-api EdgeServer must survive
a fleet-wide install burst (xdsh-driven probes + bootstrap POSTs from
hundreds of nodes at once).

Regression coverage for the production failure where probes succeeded but
bootstrap POSTs returned HTTP 000: the TLS sniff ran synchronously in the
accept loop and socketserver's default listen backlog (5) overflowed,
so the kernel RST'd overflowed SYNs.

Contract under test:
  * accept() is O(1) — a stalled sender can never serialize the loop.
  * The listen backlog absorbs a burst, not just a handful.
  * TLS and plaintext connections are both served under load.

Run: python3 tests/test_edge_concurrency.py
"""

import http.server
import importlib.machinery
import importlib.util
import os
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.request

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

BURST = 120          # simultaneous real requests per test
STALLERS = 40        # connect-and-say-nothing sockets
TIMEOUT = 30         # whole-burst deadline (s)


def load_api():
    """Import bin/cops-api (no .py suffix) as a module."""
    d = tempfile.mkdtemp(prefix="edge-conc-")
    yml = os.path.join(d, "site.yml")
    with open(yml, "w") as f:
        f.write("mgmt: edge.test\n")
    os.environ["COPS_SITE_YML"] = yml
    loader = importlib.machinery.SourceFileLoader(
        "cops_api_edge_conc", os.path.join(REPO, "bin", "cops-api"))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


class StubHandler(http.server.BaseHTTPRequestHandler):
    """Minimal handler — the mechanics under test are EdgeServer's, not
    the route table."""
    def log_message(self, *a):
        pass

    def do_GET(self):
        body = b'{"ok":true}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or "0")
        self.rfile.read(n)
        self.do_GET()


def make_pki(d):
    """edge cert (SAN IP:127.0.0.1) signed by a throwaway CA."""
    pki = os.path.join(d, "pki")
    os.makedirs(pki)
    devnull = subprocess.DEVNULL
    subprocess.run(["openssl", "genrsa", "-out",
                    os.path.join(pki, "ca.key"), "2048"],
                   check=True, stdout=devnull, stderr=devnull)
    subprocess.run(["openssl", "req", "-x509", "-new", "-key",
                    os.path.join(pki, "ca.key"), "-subj", "/CN=test ca",
                    "-out", os.path.join(pki, "ca.crt"), "-days", "1"],
                   check=True, stdout=devnull, stderr=devnull)
    subprocess.run(["openssl", "req", "-new", "-newkey", "rsa:2048",
                    "-nodes", "-keyout", os.path.join(pki, "edge.key"),
                    "-out", os.path.join(pki, "edge.csr"),
                    "-subj", "/CN=edge.test"],
                   check=True, stdout=devnull, stderr=devnull)
    ext = os.path.join(pki, "edge.ext")
    with open(ext, "w") as f:
        f.write("subjectAltName=DNS:edge.test,IP:127.0.0.1\n")
    subprocess.run(["openssl", "x509", "-req", "-in",
                    os.path.join(pki, "edge.csr"), "-CA",
                    os.path.join(pki, "ca.crt"), "-CAkey",
                    os.path.join(pki, "ca.key"), "-CAcreateserial",
                    "-out", os.path.join(pki, "edge.crt"),
                    "-days", "1", "-extfile", ext],
                   check=True, stdout=devnull, stderr=devnull)
    return pki


def http_get(port, tls_ctx=None):
    """One real request; returns True on HTTP 200."""
    try:
        if tls_ctx is None:
            with urllib.request.urlopen(
                    "http://127.0.0.1:%d/" % port, timeout=TIMEOUT) as r:
                return r.status == 200
        raw = socket.create_connection(("127.0.0.1", port), TIMEOUT)
        conn = tls_ctx.wrap_socket(raw, server_hostname="edge.test")
        conn.sendall(b"GET / HTTP/1.0\r\nHost: edge.test\r\n\r\n")
        buf = conn.recv(64)
        conn.close()
        return buf.startswith(b"HTTP/1.1 200") or \
            buf.startswith(b"HTTP/1.0 200")
    except Exception:
        return False


def burst(port, n, tls_ctx=None, results=None):
    """Fire n requests as simultaneously as thread-spawn allows."""
    results = results if results is not None else []
    barrier = threading.Barrier(n)

    def one():
        try:
            barrier.wait(10)
        except threading.BrokenBarrierError:
            pass
        results.append(http_get(port, tls_ctx))

    threads = [threading.Thread(target=one, daemon=True)
               for _ in range(n)]
    for t in threads:
        t.start()
    deadline = time.time() + TIMEOUT
    for t in threads:
        t.join(max(0.1, deadline - time.time()))
    return results


class EdgeFixture:
    """Spin a real cops-api EdgeServer on an ephemeral loopback port."""
    def __init__(self, tls):
        self.api = load_api()
        self.dir = tempfile.mkdtemp(prefix="edge-conc-pki-")
        pki = make_pki(self.dir)
        self.srv = self.api.EdgeServer(("127.0.0.1", 0), StubHandler)
        if tls:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(os.path.join(pki, "edge.crt"),
                                os.path.join(pki, "edge.key"))
            self.srv.ssl_ctx = ctx
        self.port = self.srv.server_address[1]
        self.thread = threading.Thread(
            target=self.srv.serve_forever, daemon=True)
        self.thread.start()

    def stop(self):
        self.srv.shutdown()
        self.srv.server_close()
        self.thread.join(5)
        shutil.rmtree(self.dir, ignore_errors=True)


class TestEdgeBurst(unittest.TestCase):

    def test_backlog_is_burst_sized(self):
        api = load_api()
        self.assertGreaterEqual(
            api.EdgeServer.request_queue_size, 256,
            "listen backlog must absorb a fleet install burst")

    def test_plaintext_burst_all_served(self):
        fx = EdgeFixture(tls=True)
        try:
            results = burst(fx.port, BURST)
            self.assertEqual(len(results), BURST)
            self.assertTrue(all(results),
                            "%d/%d plaintext requests failed"
                            % (results.count(False), BURST))
        finally:
            fx.stop()

    def test_tls_burst_all_served(self):
        fx = EdgeFixture(tls=True)
        try:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            results = burst(fx.port, BURST, tls_ctx=ctx)
            self.assertEqual(len(results), BURST)
            self.assertTrue(all(results),
                            "%d/%d TLS requests failed"
                            % (results.count(False), BURST))
        finally:
            fx.stop()

    def test_stalled_senders_cannot_serialize_accept(self):
        """Connect-and-say-nothing sockets interleaved with real requests.
        Under the old accept-loop sniff each stall cost up to 5s of loop
        time; in-thread sniffing keeps real latency in the milliseconds."""
        fx = EdgeFixture(tls=True)
        stalls = []
        try:
            for _ in range(STALLERS):
                s = socket.create_connection(("127.0.0.1", fx.port), 5)
                stalls.append(s)   # held open, never sends a byte
            t0 = time.time()
            results = burst(fx.port, BURST)
            elapsed = time.time() - t0
            self.assertTrue(all(results),
                            "%d/%d requests failed behind stalls"
                            % (results.count(False), BURST))
            self.assertLess(
                elapsed, 15,
                "real requests serialized behind stalled senders "
                "(%.1fs)" % elapsed)
        finally:
            for s in stalls:
                try:
                    s.close()
                except OSError:
                    pass
            fx.stop()

    def test_mixed_burst(self):
        """TLS and plaintext on one port at once — both sniff branches
        under load."""
        fx = EdgeFixture(tls=True)
        try:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            plain, tls = [], []
            t1 = threading.Thread(
                target=burst, args=(fx.port, BURST // 2, None, plain),
                daemon=True)
            t2 = threading.Thread(
                target=burst, args=(fx.port, BURST // 2, ctx, tls),
                daemon=True)
            t1.start(); t2.start()
            t1.join(TIMEOUT); t2.join(TIMEOUT)
            self.assertTrue(all(plain) and all(tls),
                            "mixed burst failures: plain=%d/%d tls=%d/%d"
                            % (plain.count(False), len(plain),
                               tls.count(False), len(tls)))
        finally:
            fx.stop()


if __name__ == "__main__":
    unittest.main(verbosity=2)
