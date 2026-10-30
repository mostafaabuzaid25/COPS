# In-band IPMI → FreeIPMI OOB migration inventory

> [← Back to README](../README.md)

Authoritative inventory of the retired and PURGED in-band IPMI surfaces
and their out-of-band replacements.  In-band IPMI no longer exists
anywhere in the codebase — there is no agent lane and no LAN-loss
fallback; a BMC unreachable on the management network reports an honest
failure.  Historical `ipmi_inband` records keep their original
provenance — they are never rewritten.

## Retired surfaces → replacement

| Legacy surface | Former path | Replacement |
|---|---|---|
| Node hardware collection | Target Agent `GET /api/v1/hardware/*` → `ipmitool -I open` | `bin/cops-oob-collect` → `cops_oob_collect_fleet()` → `CopsFreeIpmiAdapter` |
| Agent `IpmiInbandProvider` | `agent/cops_agent/collectors/hardware.py` | removed — agent is OS-native only (`OsNativeProvider`) |
| Agent chassis power | `POST /api/v1/hardware/power` → `ipmitool -I open chassis power` | `cops_oob_exec` → `ipmipower` (control plane, operator-gated) |
| Agent SEL read/clear | `GET /api/v1/sel`, `POST /api/v1/sel/clear` → `ipmitool -I open sel` | `CopsSelService` OOB lane → `ipmi-sel` |
| Management `ipmitool -I lanplus` | `cops_oob_exec` argv (`-I lanplus -H -U -P…`, `IPMI_PASSWORD` env) | FreeIPMI tools + per-execution 0600 `freeipmi.conf` |
| SOL launcher | `ipmitool -I lanplus sol activate` | `ipmiconsole -h <bmc> -D LAN_2_0 --config-file` in tmux |
| `lanplus_*` failure codes | ad-hoc strings | `COPS_OOB_FAILURE_CATEGORIES` taxonomy |
| `lanplus_oob` provenance | record `source`/`transport` | `freeipmi_oob` (+ `collection_driver`) |

## Agent payload fields

The agent still ships `bmc_ip`/`bmc_user`/`bmc_check` detection metadata
(`bmc_detect`) — used for binding resolution only, never telemetry.
`sel`, `fru`, `power`, `mc_info`, `sdr`, `dcmi` sections now originate
exclusively from the OOB collector; the agent's `hardware` collector is
OS-native and honestly reports `not_supported` for BMC-only capabilities.

## Scheduled jobs

| Job | Now |
|---|---|
| `bin/cops-refresh` | still orchestrates agent telemetry; launches the detached `bin/cops-oob-collect` flock'd sweep on the node cadence |
| `bin/cops-oob-collect` | new — fleet OOB sweep; merges records into `collection/ipmi/<host>.json` + `merged/all.json` with `freeipmi_oob` provenance |
| `bin/cops-sel-live` | OOB-only: refresh execs `cops-oob-collect --sel`; `--clear` fans out `cops_svc_sel_clear` per node.  The agent discover/fan-out helpers are deleted |
| `bin/cops-collect --ssh-only` / `--ipmi-only` | retired — both exit with a `retired:` error |

## UI surfaces updated

- Config → Collection: "Out-of-band hardware collection" panel (FreeIPMI
  health, binding/credential coverage, reachability, protocol coverage,
  last sweep, stale assets, failures by normalized reason, concurrency).
- BMC Credentials: bindings pane + "Verify BMC connection" (non-mutating
  `bmc-info`), credential/binding coverage.
- Node UI / SEL badge: `OOB FreeIPMI` source label; historical records
  keep `Agent`/`legacy in-band` labels.
- docs_ui catalog entries retitled from in-band to OOB/FreeIPMI.

## Site keys

`oob_collection.mode` (enabled|shadow|disabled), `workers`,
`timeout_sec`, `retries`, `rate_bmc_sec`, `rate_global_ms`,
`circuit_failures`, `circuit_cooldown_sec`, `stale_sec`, `sel_window`,
existing `bmc_creds_file`.  See `R/site.R` defaults +
`COPS_OOB_COLLECTION_*` env overrides.  (`sel_source` is removed — SEL
is OOB-only.)

## Binding schema

`{asset_id, hostname, bmc_ip, bmc_port=623, protocol=ipmi20|ipmi15,
privilege=user|operator|admin, cipher_suite, vendor_hint, enabled,
credential_profile, mapped, has_credential, last_attempt, last_success,
fail_count, circuit_open_until, capabilities, status}` — resolved by
`cops_bmc_binding()`; per-asset overrides via `node_credentials` object
entries.

## Failure taxonomy

`bmc_not_mapped, credential_missing, unreachable, connection_timeout,
authentication_failed, insufficient_privilege, ipmi_2_0_unavailable,
unsupported_cipher_suite, bmc_busy, protocol_error,
unsupported_capability, partial_response, parse_failure, rate_limited,
collection_cancelled, unknown_failure`.

## Test coverage

`tests/test-freeipmi-adapter.R` — endpoint rejection (localhost/local),
conf-file secret hygiene (0600/0700/delete-after, never argv/env),
taxonomy, retry policy, parsers on captured FreeIPMI 1.6 fixtures,
read/control split.
`tests/test-oob-collect.R` — read-only op intersection, pre-flight
classification, partial completion, stale preservation, cancellation,
concurrency bound, coverage/status.
`tests/test-oob-provider.R` — control-plane boundary, permissions,
secret hygiene, jobs/audit redaction, VNC/SOL.
`tests/test-sel-service.R` — source modes + OOB provenance.
`tests/test_hardware.py`, `test_agent.py`, `test_transport_retirement.py`
— agent-side zero-IPMI proof.

## Cutover notes

- `oob_collection.mode` is `enabled` (default) — OOB is authoritative.
  `shadow` collects under parallel provenance (canary window);
  `disabled` runs no BMC collection at all (data goes stale — nothing
  replaces it).
- Non-default RMCP ports fail closed (`unsupported_capability`) —
  FreeIPMI session tools don't expose a port flag.
- Agent `bmc_detect` no longer probes `ipmitool -I open` — BMC binding
  metadata is inventory/credential-authoritative; legacy caches expire.
