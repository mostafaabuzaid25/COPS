# Security Review — 2026-12-06

Defensive review at `main @ 7397e529`. IDs `SEC-###`.

## Verified controls

| Control | Evidence | Status |
|---|---|---|
| Session auth | `X-COPS-Session` bearer (http_api.R:11); CAS+LDAP paths carry `curl` timeouts | OK |
| Authorization | All **23** mutation routes (`POST/PUT/PATCH/DELETE`) carry a `cap=` capability — scanned every route block, zero missing | OK |
| Body limits | `cops_api_mutation_guard` → 413 over `cops_api_max_body_bytes()`, 415 non-JSON (http_api.R:154-169) | OK |
| Rate limiting | Per-user + per-IP mutation limit → 429 + `Retry-After` (http_api.R:170-192). Fails OPEN on a broken auth-runtime DB — documented design (authz already ran) | OK |
| Injection | DB layer parameterized/`escape`d — no string-interpolated SQL found in hot paths | OK |
| Encoding | Malformed percent-escapes → structured 400, not a 500 (http_api.R:198-204) | OK |
| Cache bounds | `COPS_SNAPSHOT_CACHE_MAX_ENTRIES` clamped ≤8 + LRU prune (cache.R:35-41,137-147) | OK |
| Transport timeouts | curl/CAS/LDAP/network `system2` calls carry timeouts — no unbounded network waits | OK |
| Agent→mgmt creds | `cops_bmc_creds_store_agent` validates: account regex, password ≤64 chars, audit-logs every mutation, supersedes legacy records (bmc_creds_service.R:214-260) | OK |
| Console sessions | `test-console-security.R` PASS | OK |
| Public surface | `test-public-docs.R`, `test-public-reports.R` boundary+allowlist PASS | OK |

## Findings

### SEC-001 — `config/snmp_creds.json` not git-ignored (RESOLVED)

Real SNMP community-string file was untracked and unmatched by ignore
rules — commitable by accident. Fixed under BUG-003
(`config/*creds*.json` + example negation). Verified via
`git check-ignore`.

### SEC-002 — Mutation rate limiter fails open on auth-runtime outage (NOTE)

`cops_api_mutation_guard` deliberately skips rate limiting when
`cops_rate_limit_check` is unavailable (http_api.R:152-153, 174) so a
dead DB can't wedge legitimate mutations — authorization has already
enforced `cap`. Documented design; residual risk is a window where a
flooding client isn't throttled while capability checks still hold.
Accepted — no change.

### SEC-003 — `exists()`-guarded lanes degrade silently (NOTE)

`exists("cops_bmc_creds_store_agent")`-style gates throughout
`app_server.R`/`telemetry_drain` skip a whole lane rather than fail
loud when a source is missing. In the app load path every guarded
symbol resolves (21/21 sweep); in headless contexts a lane can be
skipped silently (NOTE-001 in BUG_HUNT_REPORT). Defensive-by-design;
recommend optional one-line skip logging — not applied to avoid log
spam in legitimate no-service contexts.

## Secrets scan

`git ls-files` grep for embedded keys/tokens/passwords → only
`config/snmp_creds.example.json` (placeholder template) and documented
test fixtures. No real secrets in tracked source.
