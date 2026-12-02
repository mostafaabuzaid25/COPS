# Test results ledger


## Baseline — 2026-12-02 (HEAD c1a8158d)

- Parse: 185/185 R files OK · 23/23 JS node --check OK · agent py compileall OK · 60 bin bash -n OK
- Suites run: 36 R test files + 3 bash contract sets — all PASS
  (collection, lease, snapshot-sync, retired-assets, clusters-ui, racks-workspace-ui,
   rack-pdu, snapshot-history, node-drawer-ui, optimistic-merge, sel-oob, bmc-creds,
   oob-provider, generic-bmc-console, vnc-console, console-security, migration-report,
   sel-live, rule-engine, service-rules, notifications×4, docs, docs-ui, report,
   network-report, public-reports, reports-retirement, app-authorization, public-docs,
   agent-identity, telemetry-drain, inventory-live-truth, jobs-engine, http-api,
   pagination, inventory-sync, inventory-fastpath, network-switch, snmp-pipeline,
   snmp-collector(55), ai-provider(45), ai-kelvin(21), iso-stage(49), iso-blockers(117),
   first-install(36))
- One failure found+fixed mid-audit: test-docs linted audit/*.md (heading-blank-line) — fixed
- NOT RUN: test-p3-scale + test-inventory-mutation-perf (benchmarks, long), cops-sanity-check
  (targets prod host), browser pass (browser unresponsive this session — prior pass green)
