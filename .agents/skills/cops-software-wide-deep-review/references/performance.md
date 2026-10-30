# Performance verification — fast path, fixture scales, metrics

Reference for performance claims in software-wide review. Sources:
`R/inventory_live_sync.R` (`cops_inventory_mutate_asset`),
`tests/test-inventory-mutation-perf.R`, `tests/test-p3-scale.R`,
`R/http_api.R` instrumentation. Policy: load/scale testing is
**synthetic fixtures only** (500 / 2,000 / 10,000 nodes, 100k jobs,
1M job events) — the fleet is never the load generator.

## Inventory mutation fast-path contract

`cops_inventory_mutate_asset()` (R/inventory_live_sync.R) is the
targeted single-asset entry of the canonical write service — same
inventory lock (`cops_inventory_lock`, 10 s), same transaction helpers,
same outbox + export drain, same placement/lifecycle/history semantics
as `cops_inventory_mutate()`, **without** the whole-frame
hydrate/rebind/validate/projection-rebuild the bulk path needs.

Resolution precedence (identical verdicts to the full bind):
`asset_id` direct → normalized-BMC claimant scan (exact-hostname
narrowing on multi-claim; SQL-prefiltered candidates) → unique
case-insensitive hostname/alias.

Contract knobs callers must preserve:
`expected`/`expected_fields` (optimistic concurrency — mismatch aborts
with `CONFLICT:` so a stale editor never silently overwrites),
`live_bound`/`live_keys`/`live_hosts` (agent-owned fields re-assert
from the asset record, never the staged row), `must_create`,
`missing_conflict`, `inherit_blank`, `strict_bmc`, `remove`,
`create_infra`. Rack-capacity check enforces registered `racks.height`.
A committed write surfaces `csv_exported = FALSE` (pending outbox) —
never silent success. Contract suite:
`tests/test-inventory-fastpath.R`.

## Benchmark fixture scales

`tests/test-inventory-mutation-perf.R` seeds synthetic estates at
**500 / 2,000 / 10,000** assets (deterministic `asset-%06d`/`node%05d`
ids, `rack_placements` + registered `racks` + `inventory_rows`
refresh). Budget: **median ≤ 300 ms and p95 ≤ 1 s at 2,000 assets**.
Each rep performs a real placement delta so the lock → txn → outbox →
export path runs every rep. Reps: 15 per scale (9 at 10k); the
quadratic frame-path baseline runs 1 rep and is skipped at 10k as
impractical — that skip is honest reporting, not hidden failure.
`tests/test-p3-scale.R` covers the 2k-asset/100k-job cursor + aggregate
benchmark; `tests/test-pagination.R` the keyset cursor contract.

## Metrics to report (fresh, per run)

- **p50 / p95 / max** per scale for the fast path (and the frame-path
  baseline where measured) — from the benchmark's sorted-rep
  percentiles, `median` = `p50`.
- **Stage timings** (`timings_ms` on every result): lock wait, resolve,
  txn/write, outbox event, export drain — report the breakdown, not
  just totals.
- **API latency**: `Server-Timing` header (`db`/`serialize`/`total`)
  per response; slow-request JSONL at `COPS_API_SLOW_MS` (default 500);
  `/api/v1/metrics` p50/p95/p99 per route (bounded 200-sample ring).
- **Browser-ack**: for UI-triggered saves, time click → server ack →
  rendered terminal state in the fixture browser (the busy-state
  contract correlates by request/job id — no blind timers).
- **Fixture cost**: seed time per scale (reported by the benchmark) so
  results carry their setup context.

## No historical number reuse

Recorded results are bound to the source SHA that produced them (e.g.
the 2026-10-30 HANDOVER figures: 500 → 94 ms median, 2k → 279 ms
median / 286 ms p95, 10k → 1.27 s median — historical evidence for the
fast-path fix, not a reusable claim). Any new report must:

1. record the HEAD SHA + dirty state (Phase 0 provenance),
2. re-run the benchmark on that revision,
3. quote the fresh numbers with the fixture scale and rep count —
   older figures may be cited only as labeled historical comparison.
