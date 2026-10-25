# Hardware / Out-of-Band IPMI Collection

> [← Back to README](../README.md)

## Overview

Hardware collection is **out-of-band**: every BMC fact COPS reports —
identity, chassis status, sensors/SDR, FRU, SEL, DCMI power, power state —
is produced by the management-side FreeIPMI collector talking remote IPMI
2.0 LAN directly to each asset's bound BMC endpoint.

```text
COPS service → authorization/policy → BMC binding resolution
            → credential profile resolution → CopsFreeIpmiAdapter
            → out-of-band management network → target BMC
```

Nothing routes through a managed node, its OS, Slurm, or the Target
Agent.  The Target Agent still serves OS/workload telemetry; it has **no
IPMI path of any kind** — no `ipmitool -I open`, no `/dev/ipmi*` probing,
no SEL/FRU/power endpoints.

- Collection transport: **GNU FreeIPMI** (pinned, from the OS package
  repositories — never downloaded binaries).
- Preferred driver: **IPMI 2.0 LAN** (`-D LAN_2_0`); IPMI 1.5 (`-D LAN`)
  exists only as a documented per-binding compatibility fallback.
- Every request targets an **explicit remote BMC binding** — localhost,
  auto-probed local drivers, and in-band transports are rejected before
  any process spawns.

See [Data Acquisition and Command Execution](data-acquisition.md) for the complete execution matrix.

![Hardware / OOB Path](infographics/hardware-collector-path.svg)

## Components

| Piece | File | Role |
|---|---|---|
| FreeIPMI adapter | `R/services/freeipmi_service.R` | single execution boundary: endpoint validation, per-execution conf, ops table, taxonomy, retries, parsers |
| Binding service | `R/services/oob_collect_service.R` (`cops_bmc_binding`) | canonical per-asset binding: endpoint, port, protocol, privilege, cipher, enabled, contact state, capabilities |
| Fleet collector | `R/services/oob_collect_service.R` + `bin/cops-oob-collect` | bounded sweep, rate limits, circuit breakers, cancellation, stale preservation |
| Control plane | `R/services/oob_service.R` (`cops_oob_exec`) | operator-triggered FreeIPMI ops behind permissions/confirmation/audit |
| SEL service | `R/services/sel_service.R` | source-agnostic SEL; OOB lane is FreeIPMI `ipmi-sel` |

## The FreeIPMI adapter

`cops_freeipmi_exec(binding, cred, op, ...)` is the only place a FreeIPMI
process is constructed:

- **Endpoint validation first.** `cops_freeipmi_validate_endpoint()`
  rejects missing/disabled bindings, every local address shape
  (`localhost`, `127.*`, `::1`, `0.0.0.0`, `169.254.*`, `fe80:*`), bad
  ports, unknown protocol policies, and — honestly — non-default RMCP
  ports (FreeIPMI session tools cannot address them).
- **Per-execution config.** Credentials never appear on argv or in the
  environment.  Each run writes a `freeipmi.conf` inside a fresh 0700
  directory (file mode 0600), passes `--config-file`, and deletes the
  directory immediately after execution.
- **Ops table** (`COPS_FREEIPMI_OPS`) maps typed ops to the right tool:
  `bmc-info`, `ipmi-chassis`, `ipmi-sensors`, `ipmi-fru`, `ipmi-sel`,
  `ipmi-dcmi`, `ipmipower`, `ipmiconsole`.  Control ops
  (`power_on/off/cycle/reset`, `sel_clear`, `sol_deactivate`) are marked
  `control = TRUE` and demand `operator` privilege — a `user`-privileged
  binding fails closed rather than silently escalating.
- **Normalized failure taxonomy** (`COPS_OOB_FAILURE_CATEGORIES`):
  `bmc_not_mapped`, `credential_missing`, `unreachable`,
  `connection_timeout`, `authentication_failed`, `insufficient_privilege`,
  `ipmi_2_0_unavailable`, `unsupported_cipher_suite`, `bmc_busy`,
  `protocol_error`, `unsupported_capability`, `partial_response`,
  `parse_failure`, `rate_limited`, `collection_cancelled`,
  `unknown_failure`.  Raw exception text never surfaces as the primary
  error.
- **Retries**: transient codes (`connection_timeout`, `bmc_busy`) retry
  with jittered backoff; authentication/privilege failures are never
  retried — bad credentials are never hammered.
- **Parsers** normalize machine-readable output (`--comma-separated-output`)
  into typed models for sensors, SEL, FRU, `bmc-info`, chassis, DCMI,
  and power status — never human-formatted tables.

## The collection sweep

`bin/cops-oob-collect` runs the fleet sweep (wired into the refresh
cadence on the node cycle, flock'd against overlap):

- bounded worker concurrency (`oob_collection.workers`, default 8, cap 32);
- per-BMC and global rate limits; session + per-op timeouts;
- per-BMC serialization — one BMC is never probed twice concurrently;
- circuit breakers (`oob_collection.circuit_failures` / `circuit_cooldown_sec`);
- cancellation via flag file or predicate — pending targets are marked
  `collection_cancelled`;
- partial completion is first-class — one BMC failure never fails the run;
- stale preservation — a failed refresh keeps the last valid record and
  marks it `stale` with `last_good_collected_at`;
- the sweep requests only `COPS_FREEIPMI_READ_OPS` — the op list is
  intersected unconditionally, so scheduled collection can never execute
  a power/config/SOL command.

Each collected record carries provenance `bmc_check = freeipmi_oob` /
`transport = freeipmi_oob` / `collection_driver` — distinguishable from
historical `ipmi_inband` records, which are never rewritten.

## Site configuration

`config/site.yml` (`R/site.R` defaults in parentheses):

```yaml
oob_collection:
  mode: enabled            # enabled | shadow | disabled
  workers: 8               # 1..32
  timeout_sec: 25          # per-op exec timeout (3..120)
  retries: 2               # transient retries (0..5)
  rate_bmc_sec: 60         # min interval per BMC (0 disables)
  rate_global_ms: 50       # global pacing between execs
  circuit_failures: 4      # failures before breaker opens
  circuit_cooldown_sec: 900
  stale_sec: 1800          # freshness horizon
  sel_window: 50           # bounded SEL read
sel_source: oob_first      # oob_first | agent_first | oob_only | agent_only
```

Environment overrides follow `COPS_OOB_COLLECTION_*` /
`COPS_SEL_SOURCE`.

## BMC bindings and credentials

Every asset resolves a typed binding (`cops_bmc_binding()`):
`bmc_ip`, `bmc_port` (default 623), `protocol` (`ipmi20`/`ipmi15`),
`privilege`, `cipher_suite`, `enabled`, `credential_profile`, contact
state (`last_attempt`, `last_success`, `fail_count`,
`circuit_open_until`), `capabilities`.

Endpoint resolution follows the verified `cops_oob_endpoint()` precedence
(registry assigned → registry `bmc_ip` → agent-reported → inventory →
exact-key `config/bmc_map.txt`) — there is no hostname guessing, no
SSH-host substitution, no vendor inference.

Credentials live only in the protected store
(`site$bmc_creds_file`, default `/etc/cops-hpc/bmc_creds.json`, mode
0600).  `node_credentials` binds asset → profile; a binding entry may be
a bare profile id or `{profile, port, protocol, privilege, cipher_suite,
enabled}`.  Secrets travel only inside the per-execution conf file —
never argv, env, logs, job records, audit metadata, or the browser.  The
UI "Verify BMC connection" action is a non-mutating `bmc-info` identity
request.

## Read vs control separation

Read-only collection: `bmc_info`, `chassis`, `sensors`, `sdr`, `fru`,
`sel`, `sel_info`, `dcmi_power`, `power_status` — `user` privilege.

Control plane (separate permission, confirmation, journal, audit):
`power_on`, `power_off`, `power_cycle`, `power_reset`, `sel_clear`,
`sol_deactivate`, interactive SOL via `ipmiconsole` — `operator`
privilege, never reachable from scheduled collection.

## SEL

`CopsSelService` remains source-agnostic with provenance stamps
(`source_type`, `transport`, `source_label`).  Under
`oob_collection.mode = enabled` the agent in-band lane is retired and
reads serve from the FreeIPMI lane (`transport = freeipmi_oob`,
label `OOB FreeIPMI`); `sel_source` controls ordering/pinning during
migration.  SEL clear archives evidence first, executes once, and
verifies with a re-read — an unverified clear preserves prior records
and reports `sel_clear_unverified` rather than retrying destructively.

## Consoles

Console model unchanged: SSH, BMC Web (verified-endpoint browser
navigation), VNC (native client, explicit `vnc{…}` profile block), and
SOL — which now runs `ipmiconsole -h <bmc> -D LAN_2_0 --config-file
<per-exec conf>` inside the same tmux/noVNC lifecycle instead of
`ipmitool -I lanplus sol activate`.

## Dependency

GNU FreeIPMI ≥ 1.6 — install from the OS trusted repositories:

```bash
sudo dnf install -y freeipmi
```

`./bin/cops-sanity-check` reports each required tool
(`bmc-info`, `ipmi-sensors`, `ipmi-fru`, `ipmi-sel`, `ipmi-chassis`,
`ipmi-dcmi`, `ipmipower`, `ipmiconsole`) as an individual PASS/WARN.
FreeIPMI is GPL; COPS invokes it as an external program (no linking).

## Failure semantics

- A BMC failure describes the *remote* endpoint — mapped to the
  normalized taxonomy, never a fake local error.
- Failed refreshes preserve the last valid record and mark it stale.
- Last-known state cannot satisfy a current safety interlock.
- Historical `ipmi_inband` provenance is retained verbatim.

## Related documentation

- [OOB migration inventory](ipmi-oob-migration.md)
- [Data Acquisition and Command Execution](data-acquisition.md)
- [Collectors](collectors.md)
- [Architecture](architecture.md)
- [Data Flow](data-flow.md)
- [Security](security.md)
- [Node Viewer](node-viewer.md)
