# Performance Benchmarks

Status: IN REVIEW. No new commercial-scale benchmark was completed in this phase.

## Existing evidence

`HANDOVER.md` describes synthetic inventory mutation measurements at 500, 2,000 and 10,000 assets, and other benchmark suites cover job cursors and topology scale. These are prior repository evidence, not independently reproduced in this audit segment. The earlier fixture regression runner failed before execution due to bubblewrap setup; it provides no benchmark result.

## Required reproducible matrix

Run isolated synthetic datasets at 100, 500, 1,000, 5,000 and 10,000 assets; include 100k jobs where supported. Record commit, fixture seed, hardware/container limits, warm/cold cache, concurrency, median/P95/P99, throughput, CPU, RSS, disk and network. Separate API, ingestion, refresh, UI hydration, database query and worker durations. Do not use live fleet infrastructure.

No before/after optimization claim is made. Users & Workloads polling, cursor preservation, per-session isolation and cache consistency remain in review.
