# Audit checkpoint

HEAD: 5781e84a (main, clean)
Started: 2026-12-02 — full-repo deep review (17-phase brief)
Scope: 578 first-party code files
Method: canonical cops-software-wide-deep-review + batch static analysis

## Session 2 boundary — ALL PLANNED MODULES COVERED

**Completed this session**:
- F11 jobs-engine BEGIN/COMMIT throws -> store_error/NULL (ef3f4de7, deployed)
- F12 as.Date stop/length-0 class — 3 latent sites (a949f74d, deployed)
- Module coverage: jobs engine, agent_update_service, oob_*, inventory_live_sync,
  agent_store, app_server sweep, R/api routes, www/*.js, agent py, DB layer,
  config/packaging — ledger `audit/FINDINGS.md` coverage matrix

**Session 3** — evidence gates closed:
- test-p3-scale.R PASS (2k assets/100k jobs — bounded pages + keyset sweep)
- test-inventory-mutation-perf.R PASS (500/2k/10k — median ≤204ms)
- bin/cops-ui-verify fixture browser PASS **278/278**, 0 console errors
- Driver drift fixed: verify.js + setup.js asserted retired operator-managed
  BMC profile controls; now assert the agent-provisioned read-only contract
  (e433a1cb)

**Session 4**:
- bin/ sweep (60 entry points) — CLEAN (argv vectors, accept-new SSH,
  mktemp+trap, no eval/TOFU; cops-api boundary documented in HANDOVER)
- bin/cops-ui-verify --setup PASS **39/39** — two setup.js drifts fixed
  (integrations disclosures; inv_report re-render closes details so the
  preview wait must read textContent) — c2adb5dc
- config/racks.csv.live-dirty — expected durable dirty-mark (pending
  live-sync retry), not litter

**Not yet done**:
- bin/cops-ui-verify --live at :3838 — BLOCKED on COPS_UI_LIVE_TOKEN
  (minting a prod session row is an external write; needs operator creds)
- findings ledger remains: F2/F3/F6 OPEN-external, F4 OPEN (agent rollout
  shipped 1.3.6 — activation needs lldpad on nodes OR snmp_assets enrollment)

**Method when resumed**: re-read AGENTS.md + FINDINGS.md; remaining work is
evidence-gathering (benchmarks, browser) not module review.
