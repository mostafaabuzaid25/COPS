"""Local collection scheduler + cache.

Expensive discovery (DMI, PCI, Slurm identity, inventory, user activity)
must not run on every API request.  Collectors register under a cadence
tier; the scheduler refreshes them in the background and endpoints serve
cached data with honest timestamps and staleness state.

Tiers (seconds):
    FAST      10  cpu/mem/load/gpu/network counters
    MEDIUM    45  users, sessions, services, process summaries, filesystems
    SLOW     900  DMI, PCI, firmware, serials, disk inventory, net identity
    SLURM     10  scheduler state (controller profile)
    IDENTITY 900  identity refresh (also refreshed on config change)
"""

import threading
import time
import traceback

TIERS = {"fast": 10, "medium": 45, "slow": 900, "slurm": 10, "identity": 900}


class Scheduler(object):
    def __init__(self):
        self._jobs = {}          # name -> (fn, tier)
        self._cache = {}         # name -> {data, collected_at, state, error, age_s}
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._thread = None

    def register(self, name, fn, tier):
        self._jobs[name] = (fn, tier)

    def reconfigure(self, register_fn):
        """Live collector-set swap for a profile change (B6).

        Rebuilds the job table via ``register_fn(scheduler)`` — the same
        registrar used at startup — then drops cache entries for
        collectors that no longer exist so stale data is never served as
        current.  Existing collectors keep their cache; the next loop
        tick refreshes added ones.  Never spawns a second loop thread.
        """
        with self._lock:
            self._jobs = {}
            register_fn(self)
            stale = [n for n in self._cache if n not in self._jobs]
            for n in stale:
                del self._cache[n]
            fresh = [n for n in self._jobs if n not in self._cache]
        # Collect newly-added collectors synchronously so the first post-
        # reconfigure request isn't served an empty cache.
        for name in fresh:
            try:
                self._collect(name)
            except Exception:
                traceback.print_exc()

    def _collect(self, name):
        fn, tier = self._jobs[name]
        try:
            data = fn()
            entry = {"data": data, "collected_at": time.time(),
                     "state": "ok", "error": None}
        except Exception as e:
            entry = {"data": None, "collected_at": time.time(),
                     "state": "error",
                     "error": "%s: %s" % (type(e).__name__, e)}
        with self._lock:
            self._cache[name] = entry
        return entry

    def get(self, name, max_age=None):
        """Return {data, collected_at, state, age_s} or None.

        Never triggers a synchronous collection — callers that want
        freshness call ``collect_now`` explicitly or accept the timestamp.
        """
        with self._lock:
            e = self._cache.get(name)
            if e is None:
                return None
            e = dict(e)
        e["age_s"] = round(time.time() - e["collected_at"], 1)
        if max_age is not None and e["age_s"] > max_age:
            e["state"] = "stale"
        return e

    def collect_now(self, name):
        """Synchronous refresh — used on first request for cold caches."""
        if name not in self._jobs:
            return None
        return self._collect(name)

    def warm(self, name):
        """Refresh if the cache is empty or older than its tier interval."""
        with self._lock:
            e = self._cache.get(name)
        interval = TIERS.get(self._jobs[name][1], 60)
        if e is None or (time.time() - e["collected_at"]) >= interval:
            return self._collect(name)
        with self._lock:
            return dict(self._cache[name])

    def snapshot_states(self):
        """Per-collector freshness summary for /api/v1/agent/health."""
        with self._lock:
            out = {}
            for name, e in self._cache.items():
                out[name] = {"state": e["state"],
                             "age_s": round(time.time() - e["collected_at"], 1),
                             "error": e["error"]}
            return out

    def _loop(self):
        # Prime everything once at startup so first requests aren't empty.
        for name in list(self._jobs):
            try:
                self._collect(name)
            except Exception:
                traceback.print_exc()
        while not self._stop.is_set():
            now = time.time()
            for name, (fn, tier) in list(self._jobs.items()):
                interval = TIERS.get(tier, 60)
                with self._lock:
                    e = self._cache.get(name)
                if e is None or (now - e["collected_at"]) >= interval:
                    try:
                        self._collect(name)
                    except Exception:
                        pass
            self._stop.wait(2.0)

    def start(self):
        if self._thread is None:
            self._thread = threading.Thread(target=self._loop, daemon=True)
            self._thread.start()

    def stop(self):
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=5)
