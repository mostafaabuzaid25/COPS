# COPS — AI / Maintainer Handover

> **Read this first.** This handover summarizes the current Development-branch architecture. Also read `AGENTS.md`, the current source, tests, and [`docs/data-acquisition.md`](docs/data-acquisition.md) before modifying collection or action paths.

**Last reconciled:** 2026-09-11

## Project state

COPS — Cluster Operations Platform & Services — is beta/development software for HPC/GPU operations. Passing offline tests is not a production-readiness claim. Live deployment validation remains required.

## Current architecture

The runtime is **HTTP exporter first**.

```text
Browser
  |
  v
<COPS_FND>                 browser access only
  |
  v
<COPS_MGMT>                Shiny + orchestration + merge/cache + BMC LANplus
  |
  +-- HTTP --> node exporter ------> local Linux commands / /proc / /sys
  +-- HTTP --> Slurm exporter -----> local Slurm CLI
  +-- HTTPS -----------------------> BMC Redfish
  +-- LANplus ---------------------> BMC IPMI
```

### The central rule

API-first does **not** mean COPS stopped using Linux/Slurm commands. It means those commands execute locally on the node/head that owns the data and COPS requests results over HTTP.

Do not reintroduce normal monitoring as `ssh <node> <command>` or `ssh <head> scontrol ...`.

## Normal collection paths

### CPU/GPU/login/utility nodes

`cops_collect_nodes()` → `bin/cops-collect-http` → native `cops-exporter`.

Exporter target aliases are tried over HTTP in priority order from available inventory fields (agent-registry names, `ssh_host`, legacy name, hostname). The historical `ssh_target` field/query name is compatibility naming only.

Exporter misses become explicit missing/failed current evidence. There is no silent SSH fallback.

### Explicit legacy controls

Legacy SSH/IPMI collection remains only for transition/rollback:

```text
COPS_USE_HTTP_COLLECTOR=0
COPS_LEGACY_SSH_FALLBACK=1
```

Do not enable these by default.

### Slurm

`<COPS_MGMT>` fetches `GET /slurm` or structured `/api/v1/slurm/...` endpoints from the configured head/exporter host.

The exporter locally executes:

```bash
sinfo -N -l -r
scontrol show nodes
squeue ...
scontrol show hostnames ...
sacct ...
scontrol show partition
```

Drain/resume is token-gated HTTP POST. Current resume implementation is:

```bash
scontrol update NodeName=<node> State=UNDRAIN
```

### BMC

BMC telemetry is independent of node OS collection.

- Redfish HTTPS is used where supported.
- LANplus fallback executes locally on `<COPS_MGMT>`.
- Current BMC power mutation also uses local LANplus/IPMI.
- SOL is a BMC/IPMI workflow.

Typical BMC reads include power status, SDR, temperature SDR, FRU 0, bounded SEL, and MC info.

Credentials remain in the root-only credential file and are passed to `ipmitool` through `IPMI_PASSWORD` + `-E`, never `-P`.

## Node exporter command model

The exporter locally handles system/CPU/memory/storage/network/GPU/services/process/inventory telemetry.

Examples:

- `/proc/stat`, `/proc/loadavg`, `/proc/meminfo`, `/proc/uptime`
- `/sys/class/net`, `/sys/class/dmi/id/*`
- `hostname`, `nproc`, `df`
- `systemctl`
- sanitized `ps` without argv/env
- optional `ip`, `bridge`, `nmcli`, `lldpcli`, `ethtool`
- `lscpu`, `dmidecode`, `lspci`, `lsblk`, `sensors`
- `nvidia-smi` on GPU nodes

Shiny should consume normalized data, not duplicate those parsers.

## Compatibility schema warning

The normalized model still contains SSH-era names:

```text
ssh
ssh_status
collection/ssh/
state/ssh.json
```

Under the default HTTP collector, those names can represent OS telemetry obtained over HTTP. Do not infer transport from the source name.

A future rename to `node`/`exporter` requires a versioned schema migration and regression coverage.

## SEL

- bulk/OOB: BMC LANplus `sel elist last 50`;
- live in-band: exporter `GET /api/v1/sel`;
- clear: token-gated exporter `POST /api/v1/sel/clear` with verification.

## Interactive SSH

Interactive SSH remains intentional for operator terminals. It is separate from monitoring collection.

Other intentional SSH uses can include administrator bootstrap/exporter deployment, custom remote-command rules, and the reverse tunnel to the frontend.

## SNMP status

There is **no production SNMP provider yet** for switches, PDUs, UPSs, or environmental devices.

Planned provider architecture:

```text
NodeProvider  -> HTTP exporter
SlurmProvider -> head exporter
BmcProvider   -> Redfish / LANplus
SnmpProvider  -> switches / PDUs / UPSs / environment
```

Do not describe SNMP polling as implemented until code/tests exist.

## Frontend/cache invariant

Shiny renders the merged normalized snapshot. Opening normal pages/tabs must not fan out infrastructure commands.

`cops_merge_collection()` publishes:

```text
collection/nodes/<hostname>.json
collection/merged/all.json
```

Incomplete generations are `partial`; missing workers get current failure evidence. A prior success must never remain looking fresh after a current miss.

## Security/action invariants

- Browser UI state is not authorization.
- Sensitive handlers recheck server-side capability/session state.
- Exporter POST actions require a token and fail closed without one.
- BMC secrets never enter argv/browser/cache/logs.
- Historical Time Machine evidence cannot authorize live actions.
- Power mutation requires the current safety/interlock checks in code; do not weaken them for transport convenience.
- Head/login node protected-host rules are detection/guardrail features, not permission to terminate workloads automatically.

### Hardening pass (2026-09-14)

- `bin/cops-api` fails closed without a management token; edge read
  commands need `X-COPS-Read-Token`; `?key=` credentials are gone;
  oversized bodies get 413 with the connection closed.
- Agent trust is split: enrollment CA signs node certs; a dedicated
  management CA (`/etc/cops-hpc-ops/mgmt-ca/`) signs `CN=cops-mgmt`.
  Updater privileged ops require a management-peer cert — an agent cert
  alone is not enough.  Heartbeats are bound to the enrolled cert
  fingerprint.
- The agent exposes `/api/v1/hardware/*` (in-band Redfish first, local
  `ipmitool -i open` fallback; never LANPLUS) with per-capability
  provenance — see `agent/cops_agent/collectors/hardware.py`.
- Identity: `assets.profile` (agent runtime role) and
  `assets.physical_profile` (inventory class) are separate columns;
  `cops_inventory_frame()` is a pure read — reconciliation/agent-sync
  moved to `cops_inventory_maintenance()` on the refresh path.  Only
  active aliases correlate; BMC IP alone never merges;
  `cops_asset_merge()` is transactional.
- Placement: `cops_parse_placement()` (R/rack_pdu.R) is the single parser.
  `pdu` rows take an explicit bay `1.1`–`1.4`; `rack_pdu` rows take RU
  (character suffixes allowed).  Invalid rows are quarantined to
  `bad_rows` with a visible issue — they no longer kill the rack layout.
  There is no automatic bay assignment; duplicate bay claims render
  CONFLICT.
- Jobs: `cops_job_*` now persists to `jobs.sqlite` (WAL) instead of
  `jobs.jsonl`; the legacy file is imported once and renamed
  `.imported`.
- Alert scope: rules/incidents exclude nodes whose registry asset is
  parked (retired/merged) via `cops_alert_excluded_names()` — one
  contract, fail-open.  Metric health reports stale-source skips
  explicitly.

### Live verification (2026-09-14)

- `cops-hpc-ops-api` runs with provisioned `/etc/cops-hpc-ops/api.token`
  + `api-read.token` (0600 root).  Verified: no token → 401, bad token →
  401, `?key=` ignored → 401, CA endpoints public, edge commands need
  the read token, heartbeat without client cert → 401.
- `bin/cops-ui-verify --live` → **8/8 PASS** (badge LIVE, Jobs, Racks,
  compt340 drawer, zero console errors).  Live sessions must be minted
  for a user with an ACTIVE `password_credentials` row — `root` has none
  (policy_check revokes); use `mxa1026` + `COPS_UI_LIVE_NODE=compt340`.
- `tests/ui/live-fetch.js --confirm-fetch` → **11/11 PASS**: FETCH DATA
  click → badge SYNC → DONE "Updated 533 nodes in 2.2 minutes" → badge
  LIVE without reload.  Stage timeline QUEUED → DISPATCHED → RUNNING →
  VERIFYING → DONE.
- compt340 runs `1.1.0.dev15` (published via `bin/cops-repo-publish
  --dev 15` + `POST /api/v1/agents/<asset>/update`).  The dev14 updater
  rejected the new mgmt-CA client cert (`tlsv1 unknown ca`) → manual
  install.sh path; its run did not pull dev15 (stale index resolution)
  and the job honestly FAILED.  Direct keyed-index `pip install
  --upgrade` + service restart completed the deploy; heartbeat confirms
  dev15 and `mgmt-ca.crt` self-healed on first boot.
- `/api/v1/hardware/*` live on compt340: `redfish_inband` absent (no
  in-band Redfish on this Dell), `ipmi_inband` serves health/sensors/
  thermal/power/fru/sel/management with provenance; `inventory` +
  `firmware` correctly report ok=false (no provider).  No LANPLUS.
- `/etc/cops-hpc-ops/racks.csv` reclassified (backup
  `racks.csv.bak-20260914`): 59 `network`, 12 `infrastructure`,
  6 `rack_pdu`, 26 `pdu` at bay `1.1` — zero `oob` rows remain.
  `cops_load_local_racks`: 27 racks, 0 quarantined, 0 bay conflicts.
  Session tokens rotate on use — always mint a fresh token per live run.

## Important files

| Path | Purpose |
|---|---|
| `AGENTS.md` | Repository/agent constraints and architecture migration rules |
| `app.R` | App/UI bootstrap |
| `R/app_server.R` | Server behavior/action orchestration |
| `R/api_client.R` | API/exporter/BMC/console client helpers |
| `R/collect.R` | Collection orchestration/parsers/merge |
| `R/services/` | Service boundaries |
| `bin/cops-exporter` | Native node/head HTTP exporter |
| `bin/cops-collect-http` | Default fleet HTTP collector |
| `bin/cops-collect` | Dispatcher |
| `bin/cops-refresh` | Background refresh |
| `bin/cops-api` | Loopback backend façade |
| `docs/data-acquisition.md` | Canonical transport/command map |
| `docs/api-migration.md` | Migration state/remaining cleanup |
| `tests/test-api-first-migration.R` | API-first regression tests |

## Before changing collection architecture

1. Inspect current source rather than relying on historical comments.
2. Identify whether the change belongs to NodeProvider/exporter, SlurmProvider, BmcProvider, or future SnmpProvider.
3. Keep execution local to the data owner when practical.
4. Keep fallback explicit and observable.
5. Preserve independent source timestamps/failures.
6. Update documentation and regression tests in the same change.

Minimum focused tests:

```bash
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-api-first-migration.R
Rscript --vanilla tests/test-power-safety.R
Rscript --vanilla tests/test-docs.R
```

## Current documentation order

Start with:

1. `README.md`
2. `docs/data-acquisition.md`
3. `docs/architecture.md`
4. `docs/collectors.md`
5. `docs/data-flow.md`
6. `docs/api-migration.md`
7. provider-specific docs (`slurm.md`, `ipmi.md`, `gpu.md`)

Historical changelog/review documents can describe older SSH-era designs and should be read as history, not as current runtime truth.
