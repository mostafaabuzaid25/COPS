# Performance Report — 2026-12-06

Pass-4 performance/leak review at `main @ 7397e529`. IDs `PERF-###`.

## Verified bounded resources

| Resource | Bound | Evidence |
|---|---|---|
| Snapshot cache | ≤8 entries, LRU prune | `COPS_SNAPSHOT_CACHE_MAX_ENTRIES` + `cops_snapshot_cache_prune` (cache.R:35-41,137-147,244) |
| Heartbeat queue | durable SQLite spool (disk, not memory), drained by workers | `R/telemetry_drain.R`; live-drain observed converging the backlog |
| Request bodies | `cops_api_max_body_bytes()` → 413 | http_api.R:156-160 |
| Network waits | all curl/CAS/LDAP/`system2` network calls carry explicit timeouts | grep sweep — no timeout-less call |
| Source load | bytecode precompile cache (`R/source_loader.R` `loadcmp()`) removes the ~140-file JIT stall at session restore | app_sources.R:14-23 comment + loader |
| Static assets | deferred manifest (`cops_asset_manifest`) — common bundle + per-tab lazy load, `?v=` fingerprints defeat stale caching | cache.R:99-131 |
| JS intervals | `admin-infra.js:122` perpetual interval is single-registration cheap DOM work — not stacking; other intervals self-clear | grep sweep |

## Benchmarks already in the suite (re-ran this pass)

- `tests/bench-topo-scale.R` — 500/1k/5k/10k-endpoint topology benchmark.
- `tests/test-p3-scale.R` — 2k-asset/100k-job cursor + aggregate benchmark.
- `tests/test-inventory-mutation-perf.R` — 500/2k/10k save-latency benchmark.
- `tests/test-pagination.R` — keyset cursor contract (no OFFSET scans).

## Findings

### PERF-001 — No unbounded growth found

Every cache/queue audited is either size-bounded + pruned (snapshot
cache) or disk-backed with worker drain (heartbeat/telemetry spool).
No in-memory collection grows without a bound.

### PERF-002 — Asset loader keeps browsers fresh without re-fetch storms

`?v=` per-file fingerprints in the manifest mean unchanged assets keep
long cache lifetimes while changed ones bust — no redundant transfers,
no stale-JS window. Verified manifest emits per-file versions
(cache.R:103-105).

### PERF-003 — No redundant frontend re-render/observer stacks

BUG-005's contract explicitly forbids dynamic per-row observers;
single static observers + delegation (`cops-admin-table.js`
`collapseRowMenus`) keep DOM listener counts flat.

## Not optimized (measured-no-need)

- JIT-compile of sources — already solved by `loadcmp()` precompile.
- Topology render — covered by `bench-topo-scale.R` envelope tests.

No before/after deltas required: the pass found no hot-path
inefficiency to change; the evidence is the bound/table audit above.
