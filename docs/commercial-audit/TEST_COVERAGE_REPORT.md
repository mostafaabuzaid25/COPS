# Test Coverage Report

Status: IN REVIEW. No coverage percentage is claimed.

## Evidence available at intake

- Targeted isolated fixtures from the prior audit passed for collection, leases, snapshot sync/history, retired assets, rack/PDU, optimistic merge, BMC credentials, generic BMC console, VNC, console security, migration reporting, service rules, display labels and busy-state.
- `tests/test-iso-stage.sh`: 49 passed, 0 failed.
- `tests/test-sel-oob.R`: failed the assertion requiring `bmc_detect.py` to avoid `ipmitool`.
- Whole-app browser run: 550 assertions at cutoff; 101 baseline artifacts unavailable and one desktop Config traversal timeout.
- Broad regression runner: could not execute because `bwrap` returned `pivot_root: Invalid argument`.
- `bin/cops-sanity-check`: failed overall; local environment checks are not treated as source defects without reproduction.

## Remaining

Enumerate all tests against modules and critical paths, repair fixture isolation, rerun source tests, add meaningful regression tests for confirmed bugs, then run browser, software-wide regression and sanity on the same source SHA. Track skips and environment blockers separately from failures.
