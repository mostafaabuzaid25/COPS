# Mission Control remediation session checkpoint — FINAL STATE (2026-10-26)

## Authority and safety

- Main checkout `/opt/COPS`, branch `main`. Session commits (operator-owned):
  `33193548` OOB endpoint contract + UI batch · `eed04218` actionButton→
  cops_action_button migration · `52f0acf9` session-scoped busy emitter ·
  `6d2dfa9b` settle/flush-ack/contrast fixes + regression-repair batch.
- No pushes, deploys, service restarts, SSH, live BMC or node actions by
  agents. The operator restarted `cops-hpc-ops-*` mid-session (~19:2x);
  that predates commits `52f0acf9`+`6d2dfa9b`, so production does NOT yet
  serve final code — another operator restart is the remaining release step.
- Fixture-only verification throughout. Foreign fixtures at :54001 and
  /tmp/cops-fresh-e2e.tTQ13N untouched.

## What was implemented

- Mission Control Pro applied across all 9 workspaces + login/setup +
  node drawer + PDU drawer + notifications, both themes, 1920/1440/768/390.
- VMs kanban hero + native button cards; Workloads hero + tabs + humanized
  policy labels (canonical keys still submitted); Jobs hero + accessible
  child-table scroll region; Warning Center scroll regions; Config grid
  fixes; inventory-table treatment as the table reference.
- OOB hardening: `cops_oob_endpoint` explicit binding only
  (assigned → inventory → bmc_map; `agent_bmc_ip` diagnostic-only);
  `cops_freeipmi_validate_endpoint` literal unicast-IPv4 (rejects
  hostnames/IPv6/0-127-169.254-224+/all-ones/leading-zeros/mgmt-IP);
  `bmc_user` inventory fallback preserved on assigned path; resolver and
  conflict-contract failures fail closed (`binding_unavailable`);
  `cops_api_sel_read` forwards actor; SNMP credential setup fails closed.
- Global busy contract (www/action-busy.js): synchronous pending
  registration at click (macrotask visuals so delegated setInputValue
  fires first), `cops:action-state` terminal/busy messages
  (cops_send_action_state, session$userData seq), `cops:flush-ack` recurring
  (onFlushed once=FALSE — was the P0 leak), confirm-overlay correlation,
  capture-phase duplicate guard, 120s honest `data-cops-unconfirmed`
  (never silent re-arm of a possibly-dispatched mutation). ~30 mutation
  controls migrated to cops_action_button (now in R/ui_components.R).
- Dead outputs removed/bound: cfg_ipmi_form, cfg_inventory_result,
  cops_login_error/enroll/reset/password early renderUI(NULL).
- Product fixes found by regression: cluster-summary `res$output`
  double-unwrap (R/node_ui.R), rack slot WCAG picker (R/rack_ui.R),
  topology keyboard semantics + canvas region (R/topology.R), selectize
  dark arrow `html body :not(.no-arrow)` rule, orphan removal
  `cops_agent_verify_update` + ledger.

## Verification evidence (actual, not estimated)

- Full browser sweep `tests/ui/results/mission-control-post-busy4/`:
  **13,421/13,853 checks PASS; 432 fails, ALL classified: 0 real
  regressions** (280 fixture-clock drift, 139 intentional presentation,
  8 dead-output-removal outputIds, 4 DataTables timing, 1 harness gap).
  969 captures both themes ×4 widths; 0 console/page errors; 0 failed
  requests; 0 `data-cops-unconfirmed`; 897/897 settle checks;
  896/896 rack-slot metadata; dark selectize 17.76:1; topology
  keyboard/region verified in live DOM.
- Live busy probe: rack slot drawer open 892ms, pending drains <5s;
  sync refresh re-arm 93ms; PDU 850ms; async job holds busy to terminal.
- Full regression ladder `tests/run-regressions.py` + focused suites:
  all 16 prior failures repaired and green (3 product bugs + 13 test
  repairs); R/node/python suites pass; sanity-check WARN-only
  (environmental). Re-run ladder after final commit for the record.
- NOT browser-verified: drawer Cluster tab (fixture lacks cluster-head
  node + slurm endpoints — unit test test-node-drawer-ui.R covers the
  unwrap contract only). Honest gap.

## Remaining release steps (operator)

1. Restart the production service to load current HEAD (the approved
   procedure in docs/mission-control-pro-deployment.md — the earlier
   restart predates the final commits).
2. Authenticated URL verification at https://cops.case.edu/ — every tab
   in both themes, auth, WebSocket. Agent has no credentials; operator
   verification required. URL is NOT verified — do not claim delivery.

## Stale-scan state

- `cops_agent_verify_update`: zero live refs (only negative test +
  ledger docs). `cfg_ipmi_form`: zero live refs.
- Redfish retired; LANplus = explicit OOB control only.

## Remaining lead work — none blocking code-complete status

- Baseline refresh (`tests/ui/results/mission-control-fresh-baseline`
  predates intentional presentation changes) will absorb ~419 of the
  432 classified diffs on next sweep.
