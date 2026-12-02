# Findings ledger

| # | Severity | Area | Finding | Status |
|---|----------|------|---------|--------|
| F1 | S2→FIXED | collect.R | Blank-profile (`auto` display-blanked) dropped agent-bound servers from sweep+OOB lanes — 10 nodes starved (cops, hpc-ww1, hpc-db3t, lab2t-9t). Root-caused + fixed `10a9e81f`, deployed, live-verified (389→400 servers, ssh/cops.json written) | RESOLVED |
| F2 | S3 | registry data | hpc-db3t → `identity_unresolved` — no verified route name despite enrollment trail. Honest closed failure now visible (was silent `missing`). Registry/enrollment data gap, not code | OPEN — operator-side |
| F3 | S3 | infra state | lab2t/3t/6t/7t/8t/9t → `agent_unreachable` (powered down or agent absent) — now honestly reported instead of invisible | OPEN — external |
| F4 | S3 | fabric activation | 0/1318 NICs carry LLDP on prod — `___NET_LLDPAD___` ships in the agent package; fleet agents are 1.3.5 → needs agent rollout. arp_gateway edges additionally need switch `bridge_mac` (snmp_assets.csv enrollment) | OPEN — documented deps |
| F5 | S4 | collect.R:3582/3588 | `cops_read_ssh`/`cops_read_ipmi` build file paths from registry hostnames without local `cops_validate_node` re-check. Writers validate (`cops_write_missing_node_records:513`); readers trust frame data. Defense-in-depth gap only — registry `os_hostname` can't contain `/` | NOTED — hardening |
| F6 | S2 | external | `cops-hpc-ops-backup.service` DR-mirror SSH `copsdata@10.77.10.1` denied nightly — standing finding, external credential fix | OPEN — external |
| F7 | INFO | zz_console.R | `bash -c` interpolations audited — `port`/`display` are `sample()`-generated ints, not user input | CLEAN |
| F8 | INFO | sweep classes | 64 unguarded `as.POSIXct` sites sampled — all epoch-numeric or suppressWarnings-guarded; `env[[key]]` audited; `if(length())`/`1:nrow` classes clean | CLEAN |
