"""Durable provisioning controller; host operations are injected, never implicit.

Callbacks receive a stable operation key and must be idempotent. Interrupted
callbacks require explicit reconciliation before another operation can execute.
This library is not a host installer or a service readiness probe.
"""
import fcntl
import json
import os
from pathlib import Path
import re
import stat
import tempfile
import uuid

STEPS = ("HOST_READY", "NETWORK_READY", "STORAGE_READY", "DATABASE_READY",
         "TELEMETRY_READY", "WORKERS_READY", "CORE_READY", "GATEWAY_READY",
         "SETUP_REQUIRED", "READY")
STATES = ("UNCONFIGURED",) + STEPS + ("DEGRADED", "RECOVERY_REQUIRED")


class RecoveryRequired(RuntimeError):
    pass


class Controller:
    def __init__(self, directory, callbacks, max_attempts=3):
        self.directory = Path(directory)
        if not isinstance(max_attempts, int) or isinstance(max_attempts, bool) or not 1 <= max_attempts <= 10:
            raise ValueError("max_attempts must be between 1 and 10")
        if set(callbacks) != set(STEPS) or not all(callable(v) for v in callbacks.values()):
            raise ValueError("an explicit callback is required for every step, including setup and READY")
        self.callbacks = callbacks
        self.max_attempts = max_attempts
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = self.directory.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError("state directory must be owned by this user and private")
        self.path = self.directory / "state.json"

    def _read(self):
        if not self.path.exists():
            return {"schema": 1, "installation": uuid.uuid4().hex,
                    "state": "UNCONFIGURED", "completed": [], "attempts": {},
                    "inflight": None, "error": None}
        fd = os.open(self.path, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd) as handle:
            info = os.fstat(handle.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
                raise RecoveryRequired("unsafe state journal permissions")
            try:
                data = json.load(handle)
            except (ValueError, UnicodeError) as exc:
                raise RecoveryRequired("invalid journal; operator recovery required") from exc
        done = data.get("completed") if isinstance(data, dict) else None
        if (not isinstance(done, list) or done != list(STEPS[:len(done)]) or
                len(done) > len(STEPS) or data.get("schema") != 1 or
                data.get("state") not in STATES or
                not isinstance(data.get("installation"), str) or
                re.fullmatch(r"[0-9a-f]{32}", data["installation"]) is None or
                not isinstance(data.get("attempts"), dict) or
                any(k not in STEPS or type(v) is not int or v < 0 for k, v in data["attempts"].items()) or
                data.get("inflight") not in (None, STEPS[len(done)] if len(done) < len(STEPS) else None)):
            raise RecoveryRequired("inconsistent journal; operator recovery required")
        expected_state = done[-1] if done else "UNCONFIGURED"
        allowed_states = {expected_state}
        if len(done) < len(STEPS):
            allowed_states.update(("DEGRADED", "RECOVERY_REQUIRED"))
        if data["state"] not in allowed_states:
            raise RecoveryRequired("journal state does not match completed operations")
        return data

    def _save(self, data):
        fd, name = tempfile.mkstemp(prefix=".state-", dir=self.directory)
        try:
            with os.fdopen(fd, "w") as handle:
                json.dump(data, handle, sort_keys=True)
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(name, self.path)
            fd = os.open(self.directory, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
        finally:
            if os.path.exists(name):
                os.unlink(name)

    def run(self, reconcile=None):
        """Advance once per step; False readiness pauses without marking success.

        reconcile(step, key) must return exactly True to acknowledge completion
        of a previously interrupted operation. False/unknown requires recovery;
        no potentially destructive callback is automatically replayed.
        Exceptions are recorded by type only, preventing secret leakage.
        """
        fd = os.open(self.directory / "controller.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            data = self._read()
            if data["inflight"]:
                step = data["inflight"]
                key = data["installation"] + ":" + step
                if reconcile is None or reconcile(step, key) is not True:
                    data.update(state="RECOVERY_REQUIRED", error="interrupted operation requires reconciliation")
                    self._save(data)
                    raise RecoveryRequired(data["error"])
                data["completed"].append(step)
                data.update(inflight=None, state=step, error=None)
                self._save(data)
            for step in STEPS[len(data["completed"]):]:
                attempts = data["attempts"].get(step, 0)
                if attempts >= self.max_attempts:
                    data.update(state="RECOVERY_REQUIRED", error="attempt limit reached")
                    self._save(data)
                    raise RecoveryRequired(data["error"])
                data["attempts"][step] = attempts + 1
                data.update(inflight=step, error=None)
                self._save(data)
                try:
                    ready = self.callbacks[step](data["installation"] + ":" + step)
                except Exception as exc:
                    # A callback may have changed external state before failing.
                    data.update(state="RECOVERY_REQUIRED", error=type(exc).__name__)
                    self._save(data)
                    raise RecoveryRequired("operation failed; reconcile before resuming") from exc
                if ready is not True:
                    if step == "READY":
                        # Waiting for an administrator is normal, not a failed
                        # provisioning attempt. Reloads must not burn retries.
                        data["attempts"][step] = attempts
                    data.update(inflight=None, state="SETUP_REQUIRED" if step == "READY" else "DEGRADED",
                                error="readiness not confirmed")
                    self._save(data)
                    return data
                data["completed"].append(step)
                data.update(inflight=None, state=step, error=None)
                self._save(data)
            return data
        finally:
            os.close(fd)
