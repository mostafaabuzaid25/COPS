# Orphan removal ledger

## cops_agent_verify_update — removed (working tree, 2026-10-25)

- **Was:** `R/services/agent_update_service.R` ~1244–1319 — a synchronous
  300 s polling verify loop (reconnect + version + fresh heartbeat).
- **Reachability evidence:** repository scan (`grep -rn
  "cops_agent_verify_update\|agent_verify_update\|verify_update" R/ bin/
  agent/ tests/ app.R global.R`) returned exactly 1 hit — the definition
  itself. No call sites, no `get()`/`do.call()`/string-built dispatch in
  `agent_update_service.R`, no exported/registered reference.
- **Classification:** dead code — current serving/reconcile paths use
  `cops_agent_update_jobs_refresh` / the reconcile functions (unchanged).
- **Rollback:** `git diff R/services/agent_update_service.R` — pure
  deletion of the function + docstring; restore with `git checkout`.
- **Guard:** `tests/test-agent-update-flow.R` now asserts the helper no
  longer exists and has zero references in the service file.
  Result: `agent update flow tests: OK`.
