# Code Quality Report

Status: IN REVIEW. This is not a whole-codebase quality verdict.

## Inventory

At intake the repository had 5,583 tracked files: 187 under `R/`, 38 under `agent/`, 53 `bin/cops-*` entrypoints, 77 under `www/`, 348 under `tests/`, 258 under `docs/`, and 3,997 under `.agents/` (mostly diagrams/assets and skill material). The audit manifest includes every tracked path and starts unreviewed unless evidence is recorded.

## Initial findings

- `R/services/oob_service.R` documents a stricter binding-authority contract than its inventory lookup currently enforces.
- `agent/cops_agent/bmc_detect.py` conflicts with the repository OOB-only hardware policy.
- `bin/cops-sanity-check` uses a permission predicate that accepts any mode beginning with `6`; it does not prove owner-only access.
- The broad regression runner is currently blocked at sandbox startup, so its summary cannot be treated as source-level failures or as a green quality gate.

## Still in scope

Exception safety and cleanup, global mutable state, blocking Shiny observers, all executable shell/Python/R entrypoints, dependency cycles, duplicate implementations, dead code, cache invalidation, retries, data-loss paths, and error/status semantics have not yet been exhaustively reviewed. No coverage percentage is claimed until the complete test inventory and execution status are reconciled.
