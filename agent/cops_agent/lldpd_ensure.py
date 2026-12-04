"""Bundled lldpd lifecycle — receive-only peer evidence.

The topology gate needs each node's LLDP neighbor table, and nodes have
no reachable package manager.  The wheel therefore vendors ``lldpd`` +
``lldpcli`` (built upstream, see packaging/vendor/lldpd/BUILD.md) and this
module makes them live:

* a working *system* lldpcli/lldpctl wins — nothing is staged or spawned
  over real operator config;
* otherwise the binaries are staged into ``<state_dir>/bin`` (exec bit
  fixed), that dir is prepended to PATH so the collection probe's
  ``command -v lldpcli`` resolves, and ``lldpd -r -L <cli>`` is spawned —
  receive-only (the node listens, never transmits; Transmitted stays 0)
  with privsep under daemon:daemon.  The daemon's chroot/socket/pid
  compile under ``<state>/var/run`` — the agent unit runs
  ``ProtectSystem=strict`` so /var/run is read-only in its mount
  namespace and a chroot outside the state dir dies at startup.
  ``-L`` is required: the upstream daemon starts *paused* until it can
  execute its client for startup config — point it at the staged
  binary or it never unpauses;
* ``ensure()`` is idempotent and cheap after first success (a /proc comm
  scan plus at most one stats query) — ``collect_ssh`` calls it so a dead
  daemon is respawned by the next collection sweep.
"""

import hashlib
import os
import shutil
import subprocess
import sys
import threading
import time

from .util import have, run

_STATE_DIR = os.environ.get("COPS_AGENT_STATE_DIR", "/var/lib/cops-agent")
_VENDOR = os.path.join(os.path.dirname(__file__), "vendor", "lldpd")
_BINARIES = ("lldpd", "lldpcli")
_LOCK = threading.Lock()   # serve-start races the priming collect on
                           # ensure(): an unlocked stage truncates the
                           # binary the other thread's execve reads —
                           # ETXTBSY — and both callers lose the spawn.


def _vendor_dir():
    return _VENDOR if all(
        os.path.isfile(os.path.join(_VENDOR, b)) for b in _BINARIES) else ""


def _stage_dir(state_dir):
    return os.path.join(state_dir or _STATE_DIR, "bin")


def _chroot_dir(state_dir):
    """Privsep chroot — compiled into the daemon as
    ``<state>/var/run/lldpd`` (lldpd --localstatedir=<state>/var).
    It MUST live under the agent state dir: cops-agent.service runs
    ``ProtectSystem=strict`` and /var/run is read-only in its mount
    namespace — a chroot there can neither be made nor populated, and
    the daemon dies at startup."""
    return os.path.join(state_dir or _STATE_DIR, "var", "run", "lldpd")


def _path_prepend(stage):
    if stage not in os.environ.get("PATH", "").split(":"):
        os.environ["PATH"] = stage + ":" + os.environ.get("PATH",
                                                        "/usr/bin:/bin")


def _sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def _stage(stage):
    """Copy vendor binaries into <state>/bin when content differs; keep
    the exec bit.  Returns the stage dir or "" on failure."""
    vendor = _vendor_dir()
    if not vendor:
        return ""
    try:
        os.makedirs(stage, exist_ok=True)
        for name in _BINARIES:
            src = os.path.join(vendor, name)
            dst = os.path.join(stage, name)
            # Content compare, not size: a rebuild that only changes a
            # compiled-in path can land byte-for-byte at the same size
            # (observed: --localstatedir swap, identical sizes), and a
            # size-only check would keep the stale binary staged forever.
            if not (os.path.isfile(dst)
                    and _sha256(dst) == _sha256(src)):
                # Atomic publish: a direct copyfile holds dst open-for-
                # write, and a concurrent ensure()'s execve on it fails
                # ETXTBSY.  Rename is atomic — the running/execs path
                # never sees a partial file.
                tmp = "%s.tmp-%d" % (dst, os.getpid())
                shutil.copyfile(src, tmp)
                os.chmod(tmp, 0o755)
                os.replace(tmp, dst)
            os.chmod(dst, 0o755)
    except OSError as e:
        sys.stderr.write("cops-agent: lldpd staging failed: %s\n" % e)
        return ""
    return stage


def _lldpd_alive():
    """Any lldpd process — ours or a system's.  /proc scan: no fork."""
    try:
        for pid in os.listdir("/proc"):
            if not pid.isdigit():
                continue
            try:
                with open("/proc/%s/comm" % pid, "r") as f:
                    if f.read().strip() == "lldpd":
                        return True
            except OSError:
                continue
    except OSError:
        pass
    return False


def _client():
    """Full path of the first usable client on PATH (system wins)."""
    for name in ("lldpcli", "lldpctl"):
        if have(name):
            return shutil.which(name)
    return ""


def _query_ok(client):
    """An answering daemon behind *client* — socket + query, bounded."""
    if not client:
        return False
    rc, _out, _err = run([client, "show", "statistics", "summary"],
                         timeout=5)
    return rc == 0


def _spawn(stage, state_dir=None):
    """Fork the receive-only daemon; it self-daemonizes.  Best-effort —
    a second spawn racing a live daemon loses its socket bind and exits."""
    try:
        os.makedirs(_chroot_dir(state_dir), exist_ok=True)
        subprocess.Popen(
            [os.path.join(stage, "lldpd"), "-r", "-L",
             os.path.join(stage, "lldpcli")],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError as e:
        sys.stderr.write("cops-agent: lldpd spawn failed: %s\n" % e)


def ensure(state_dir=None):
    """Make LLDP peer evidence collectable.  Returns the lane taken:
    ``system`` (an operator-owned daemon answers), ``running``/``spawned``
    (the vendored daemon), or ``unavailable`` (no client anywhere and
    nothing vendored).  Never raises — collection must not fail over LLDP.

    Serialized in-process: the serve-start hook and the priming collect
    fire ensure() concurrently, and an unlocked stage+spawn pair can both
    lose (see _LOCK)."""
    with _LOCK:
        return _ensure_impl(state_dir)


def _ensure_impl(state_dir=None):
    try:
        stage = _stage_dir(state_dir)
        # Prime PATH before any early return: a daemon spawned by a
        # previous agent process outlives us, so "already running" must
        # still leave the probe able to resolve the staged client.
        _path_prepend(stage)
        client = _client()
        if _query_ok(client):
            # A daemon answers already — ours or the operator's.
            if client.startswith(stage + os.sep):
                return "running"
            return "system"
        if _lldpd_alive():
            # Daemon up but not answering yet (paused startup or socket
            # still coming) — wait for it rather than spawn a second one.
            return "running" if os.path.isfile(
                os.path.join(stage, "lldpd")) else "system"
        if _stage(stage):
            # Verify the spawn, retry once — a silent loss here is the
            # staged-but-dead state the F4 gate then reports as missing.
            for _attempt in (1, 2):
                _spawn(stage, state_dir)
                for _wait in range(4):
                    time.sleep(0.5)   # privsep + socket bind beat
                    if _lldpd_alive():
                        return "spawned"
            sys.stderr.write(
                "cops-agent: lldpd spawn did not stay up\n")
        return "system" if client else "unavailable"
    except Exception:
        return "unavailable"
