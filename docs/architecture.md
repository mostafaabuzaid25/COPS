# Architecture

> [← Back to README](../README.md)

COPS — Cluster Operations Platform & Services uses a three-layer architecture:

1. **Frontend / Access** — `<COPS_FND>` terminates browser HTTPS and the reverse tunnel. It does not collect infrastructure data and is not a compute jump host.
2. **Application / Operations / Collection** — `<COPS_MGMT>` runs Shiny, collection orchestration, merge/cache, audit, reporting, notifications, console helpers, and the **management-side FreeIPMI OOB collector** (`bin/cops-oob-collect`), which issues remote IPMI 2.0 LAN calls to each asset's bound BMC.
3. **Managed Infrastructure** — compute/GPU/login nodes and Slurm head nodes running the COPS Target Agent. OS and Slurm telemetry are exposed through the agent HTTP API; the agent serves **OS-native sources only** — it carries no IPMI path. BMC-facing data (SEL, FRU, sensors, chassis, DCMI) is produced out-of-band by the FreeIPMI collector.

The central architectural rule is:

> **API-first means remote collection is requested through an API and commands execute locally on the system that owns the data.**

COPS does not normally SSH into every node to execute telemetry commands. SSH remains for explicitly opened interactive consoles, controlled administrator bootstrap/deployment, custom remote-command rules, the frontend reverse tunnel, and explicitly enabled legacy fallback.

See [Data Acquisition and Command Execution](data-acquisition.md) for the command-by-command reference.

## Topology

![Browser](infographics/architecture-browser-1.svg)

![COPS architecture layer stack](infographics/architecture-stack.svg)

![COPS production architecture](infographics/architecture-overview.svg)

![COPS collection and consumer flow](infographics/data-flow.svg)

## Layer responsibilities

| Layer | Host / target | Role |
|---|---|---|
| Frontend / Access | `<COPS_FND>` | Browser-facing HTTPS, reverse-tunnel termination, WebSocket proxying. No collectors and no infrastructure command execution. |
| Application / Operations / Collection | `<COPS_MGMT>` | Shiny, collection orchestration, normalized snapshot, agent API fan-out, merge/cache, reporting, notifications, audit, console helpers. Also the **only** BMC transport origin: management-side FreeIPMI over remote IPMI 2.0 LAN to bound BMC endpoints (read-only sweep + operator-gated control plane). |
| Managed Linux nodes | CPU/GPU/login/utility nodes | Run the COPS Target Agent (`cops-agent`); it reads `/proc`, `/sys`, DMI and bounded OS commands locally — it carries no IPMI path. |
| Slurm head nodes | configured `head_node` / `exporter_host` | Run the Target Agent (controller profile); the agent executes Slurm CLI locally and exposes scheduler + authoritative identity APIs. |
| BMCs | iDRAC/BMC management controllers | **OOB FreeIPMI plane.** `CopsOobProvider` (`R/services/oob_service.R`) opens a FreeIPMI session to a BMC in response to an operator action (power, SOL, SEL) or the read-only `bin/cops-oob-collect` sweep. Verified `bmc_ip` binding + a credential profile + `oob.*` permission are all required before any control is even offered. |
| Network/facility devices | switches, PDUs, UPSs, environmental | Polled by the dedicated management-side SNMP collector (`R/services/snmp_service.R`, `bin/cops-snmp-poll`). Read-only `get`/`bulkwalk`; credentials resolved server-side by `snmp_credential_ref` and never enter argv/logs. SNMP is never inside the node agent. |

## Deployment and remote access

The Shiny application runs as `cops-hpc-ops-shiny` on `<COPS_MGMT>`, bound to `127.0.0.1:<COPS_SHINY_PORT>` only. Browser traffic reaches it through the reverse tunnel initiated by `<COPS_MGMT>` toward `<COPS_FND>`.

The frontend is intentionally outside the collection path. Compromise or outage of the browser-facing proxy must not turn it into a privileged compute/BMC jump host.

## Hardware acquisition model

```
ONLINE HOST

    COPS (<COPS_MGMT>)
       |
       v  HTTPS/mTLS
    Target Agent API  (GET /api/v1/hardware/<capability>)
       |
       +-- OS-native collectors  (/proc, /sys, DMI, lscpu, lsblk, hwmon, nvidia-smi, ...)
       |
OOB BMC COLLECTION (management-side, FreeIPMI)
                  |
                  +-- ipmi-sensors / ipmi-sel / ipmi-fru / ipmi-chassis
                  +-- ipmi-dcmi / bmc-info / ipmipower --stat
                  +-- remote IPMI 2.0 LAN → bound BMC endpoint

OFFLINE HOST

    no Target Agent
       -> telemetry/hardware honestly unavailable (never an OOB fallback)
       -> the OOB CONTROL PLANE may still be AVAILABLE:
          verified BMC endpoint + credential profile + oob.* permission
          -> explicit operator action only

OOB CONTROL PLANE (explicit, audited, journaled)

    User action
       -> capability/authorization (oob.* permissions)
       -> CopsOobProvider  (R/services/oob_service.R)
       -> FreeIPMI tools over remote IPMI 2.0 LAN   (allowlisted ops only)
       -> BMC
          +-- chassis power status/on/off/reset/cycle
          +-- sel list / elist / info / clear
          +-- sol info / activate / deactivate

    Server-class assets additionally expose OPEN BMC / VNC CONSOLE as two
    distinct console session types inside the shared COPS noVNC popup:
       bmc_web = Xvfb + Chromium -> https://<verified-bmc>/ + x11vnc
                 (the BMC's own web UI embedded in the popup)
       vnc     = native VNC client (vncviewer) on the management host ->
                 the BMC's real VNC endpoint -> Xvfb -> x11vnc ->
                 websockify -> noVNC popup.  The VNC password resolves
                 server-side from the bound credential profile into a
                 per-session 0600 password file — it never reaches the
                 browser (noVNC is presentation only).  Requires an
                 explicit vnc{enabled,port,password} profile block —
                 never vendor-inferred — and never an alias for bmc_web.
                 Operator paste (Shift+Insert / PASTE TEXT) is xdotool
                 keystroke injection into the session's own X display,
                 not the VNC clipboard protocol.
    Session keys are node + console_type, so BMC Web and VNC coexist on
    the same asset; popup titles carry the type label.

    Capability dependencies are split per tier:
       BMC web console           = verified endpoint + console permission
       VNC console               = verified endpoint + console permission
                                   + explicit VNC credential profile
       FreeIPMI power/SEL/SOL   = verified endpoint + credential + permission
    `cops_oob_capabilities()` reports each capability's availability and
    reason (endpoint_missing / credential_missing / vnc_not_configured /
    vnc_disabled / vnc_port_missing / vnc_password_missing /
    vnc_client_missing / provider_missing / permission_denied); the
    Maintenance UI renders
    the Out-of-Band Management section for every server-class asset with
    disabled controls + reasons — capabilities are never silently hidden.
    User-facing capability surfaces are declared in
    R/capability_registry.R and enforced by tests/test-capability-registry.R.
```

Retired transports — **removed, not fallback**: Redfish, network
IPMI telemetry over raw `ipmitool -H` argv, management-side
compute-node SSH collection. The OOB
plane lives in `CopsOobProvider` (FreeIPMI control ops) and the
FreeIPMI collector (read-only telemetry) — it can never feed
telemetry, freshness, or schedules. Historical records may still carry
their labels; no runtime path can produce them.

## Runtime data-source separation

COPS keeps independent source state and provenance even though the default transport has changed from SSH to HTTP agent API.

| Logical source | Default transport | Execution location | Primary persisted evidence |
|---|---|---|---|
| Hardware ("ipmi") | FreeIPMI OOB (`bin/cops-oob-collect`) | management host -> BMC LAN | `collection/ipmi/<host>.json` |
| OS / node telemetry | Target Agent HTTP(S) | managed node | compatibility node record, historically represented through the `ssh` source schema |
| Slurm | Target Agent HTTP(S) | Slurm head | `collection/slurm/<cluster>/slurm.json` |

### Compatibility naming

Some normalized fields and paths still use historical names such as `ssh`, `ssh_status`, `collection/ssh/`, `state/ssh.json`, and `ipmi`. Under the default runtime these names identify the **source schema**, not the transport: "ipmi" records are produced by the management-side FreeIPMI out-of-band collector, and "ssh" records are the OS telemetry shape — the "ssh" schema does not imply a management-side SSH connection.

Management-side SSH collection is fully removed — the workers and the `COPS_USE_HTTP_COLLECTOR` opt-in are deleted, and `cops-collect --ssh`/`--ipmi` refuse with a retirement error. Unreachable agents are reported as failed evidence; there is no fallback transport.

## Command execution boundary

### Linux nodes

`<COPS_MGMT>` calls the COPS Target Agent (`cops-agent`, the evolution of
`cops-exporter`) over verified HTTPS/mTLS on port 3835.  The agent locally reads or
executes bounded operations such as:

- `/proc/stat`, `/proc/loadavg`, `/proc/meminfo`, `/proc/uptime`
- `/sys/class/net`, `/sys/class/dmi/id/*`, `/sys/class/hwmon`
- `hostname`, `nproc`, `df`, `systemctl`, sanitized `ps`
- optional `ip`, `bridge`, `nmcli`, `lldpcli`, `ethtool`, `lscpu`, `dmidecode`, `lspci`, `lsblk`, `sensors`
- `nvidia-smi` on GPU-capable nodes
- BMC-facing capabilities (SEL, FRU, SDR/sensors, chassis power) are
  NOT served by the agent — they report honest unsupported and are
  produced by the management-side FreeIPMI OOB collector instead

Shiny never parses those raw commands directly.

### Slurm

`<COPS_MGMT>` requests `GET /slurm` or structured `/api/v1/slurm/...` endpoints from the head-node agent. The agent locally runs `sinfo`, `scontrol`, `squeue`, and `sacct`.

Drain/resume uses token-gated HTTP POST actions. The agent executes:

```bash
scontrol update NodeName=<node> State=DRAIN Reason=<validated-reason>
scontrol update NodeName=<node> State=UNDRAIN
```

No runtime SSH to the head is required for normal scheduler collection or maintenance.

### Chassis power and SEL

Power status reads `ipmipower --stat` over remote IPMI 2.0 LAN;
mutations run `ipmipower --on/--off/--cycle/--reset` against the bound
BMC. The agent's `/api/v1/hardware/power` endpoint is retired. The
single user-facing power surface is Maintenance →
Out-of-Band Management → POWER CONTROL, which executes FreeIPMI
through `CopsOobProvider` behind the drain interlock;
the Target Agent host-action backend (`reboot`/`shutdown`) remains an
internal API with no drawer control.

SEL is served by `CopsSelService` (`R/services/sel_service.R`) —
**OOB-only**: every read is one explicit FreeIPMI `ipmi-sel` session
against the verified bound BMC endpoint (credential profile +
`oob.sel.read`), and every clear is one `ipmi-sel --clear`
(`oob.sel.clear`) behind confirmation, archive-first, and journal.
The agent's `GET /api/v1/sel` answers an honest `unsupported` and
`POST /api/v1/sel/clear` is gone — in-band IPMI is purged, so there is
no agent lane and no fallback; an OOB failure is terminal and honest.
A clear that executed but could not be verified
reports `sel_clear_unverified` (`clear_executed`, `clear_verified =
false`, `sel_state = unknown_after_clear`) — the previous record is
kept, no fabricated empty SEL is published, and no provider retries.
Audit outcomes are distinct: `sel.clear.executed` /
`sel.clear.verified` / `sel.clear.unverified` / `sel.clear.failed`.
Records carry `source_type`/`transport` provenance
and one normalized store feeds both the Node → SEL tab and Hardware
Issues.

## Data publication

Every collection generation stages transient results under `collection/raw/<run-id>/`. Current missing/unreachable workers become explicit failure evidence; an older success is never allowed to look like a fresh success.

`cops_merge_collection()` publishes:

- `collection/nodes/<hostname>.json`
- `collection/merged/all.json`

Shiny renders from the merged snapshot. Opening a rack, node drawer, cluster page, report, or topology view must not trigger raw infrastructure collection in the render path.

## Service monitoring

Watched systemd services use the agent API (`GET /api/v1/services?names=...`) on the normal path. The agent runs read-only systemd inspection locally. A rule does not create its own SSH session.

Node/agent unreachability and stale telemetry suppress dependent service checks rather than manufacturing a storm of service failures.

## SNMP boundary

SNMP infrastructure polling is implemented as a dedicated management-side
collector, kept strictly separate from the node agent:

```text
snmp_assets.csv + snmp_creds.json (credential refs)
  -> bin/cops-snmp-poll (per-asset, cadence class fast/normal/slow)
  -> cops_snmp_poll_asset() in R/services/snmp_service.R
  -> vendor profile (config/snmp_profiles/*.yml) selects OIDs + tables
  -> R/snmp_normalize.R normalizes into provenance-bearing metrics/events
  -> per-asset snapshots + PDU drawer in the Racks view
```

- Only infrastructure device classes are eligible (`pdu`, `switch`,
  `router`, `fabric`, `ups`, `environmental`, `cooling`, `rack_sensor`,
  `other_snmp`); server profiles are refused outright by
  `cops_snmp_asset_ok()`.
- All operations are reads — there is no SNMP SET path.
- Secrets live only in `site$snmp_creds_file`
  (`COPS_SNMP_CREDS_FILE`, default `/etc/cops-hpc-ops/snmp_creds.json`)
  keyed by `snmp_credential_ref`; material is passed to Net-SNMP through a
  private `0600` `snmp.conf` + `SNMPCONFPATH`, never argv/logs/Jobs/UI.
- Poll failures write honest snapshots (`quality = "unavailable"` /
  `"stale"`); Net-SNMP error values are normalized away, never to zero.
- Tests use explicit executor injection (`exec_fn`) plus
  `tests/fixtures/snmp_mock.R` — there is no environment-controlled mock
  seam in production (`tests/test_snmp_collector.R`).

SNMP must not be mixed into the node agent merely because it is another monitoring protocol.

![Provider layer](infographics/architecture-nodeprovider-http-exporter-2.svg)

## Security invariants

- `<COPS_FND>` is browser access only and never a collection jump host.
- Normal node and Slurm monitoring is agent-API based.
- Interactive SSH is a separate, explicit operator workflow.
- Legacy SSH/pdsh collection is deleted; it cannot be a fallback, silent or otherwise.
- BMC credentials live only in the server-side profile store (`site$bmc_creds_file`, default `/etc/cops-hpc/bmc_creds.json`, mode 0600, write-only secrets) and are read solely inside the FreeIPMI exec boundary — materialized into a per-execution 0600 `freeipmi.conf`, never argv/logs/browser. Any legacy credential files that remain on disk outside that store are inert configuration, never read by a collection path.
- Agent POST actions require a configured token (and mTLS where enrolled) and fail closed without one.
- Process telemetry excludes argv/environment secrets.
- Historical Time Machine state is display-only and cannot authorize live mutation.
- Current failures remain failures; last-known values are contextual history only.
- Agent-inaccessible hardware reports an explicit availability state (`agent_offline`, `hardware_unavailable`, `device_missing`, `permission_denied`, `tool_missing`, `not_supported`, `timeout`, `command_failed`, `oob_not_configured`) — never a fabricated network-BMC error.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Collectors](collectors.md)
- [Data Flow](data-flow.md)
- [API-First Migration](api-migration.md)
- [Hardware / out-of-band IPMI](ipmi.md)
- [Slurm](slurm.md)
- [Security](security.md)
