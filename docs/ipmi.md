# Hardware / In-Band IPMI Collection

> [← Back to README](../README.md)

## Overview

Hardware collection is **in-band**: every fact COPS reports about a host's
hardware is produced *on that host* by its Target Agent, from OS-native
sources and local in-band IPMI.

There is **no out-of-band telemetry path**:

- no Redfish
- no LANplus / network IPMI collection (`ipmitool -H`, `-I lan`,
  `-I lanplus`) — LANplus exists ONLY as an explicit, operator-triggered
  OOB control plane (`CopsOobProvider` → `cops_oob_exec()`): power,
  SEL, SOL.  It never feeds telemetry and never runs automatically.
- no management-side BMC telemetry client
- no OOB SEL fan-out

A host that is powered off has no reachable agent, so its hardware is
honestly unavailable — that is the expected behavior, not a gap to work
around.

See [Data Acquisition and Command Execution](data-acquisition.md) for the complete execution matrix.

![Hardware / In-band Path](infographics/hardware-collector-path.svg)

## The agent hardware API

`<COPS_MGMT>` requests capabilities, never commands:

```text
GET  /api/v1/hardware                  # capability inventory
GET  /api/v1/hardware/<capability>     # health, inventory, sensors,
                                       # thermal, power, firmware, fru,
                                       # management
GET  /api/v1/sel                       # system event log window
POST /api/v1/sel/clear                 # token-gated, verified by re-read
POST /api/v1/hardware/power            # token/mTLS-gated action
```

Each response carries a provenance label naming the provider that produced
it — `os_native`, `hwmon`, or `ipmi_inband`.

## Providers

`HardwareCollector` resolves providers in order:

1. `OsNativeProvider` — `/proc`, `/sys`, DMI, `lscpu`, `lsblk`, `lspci`,
   `dmidecode`, `hwmon`, `nvidia-smi`, `ethtool`, `uptime`, machine-id.
   Preferred wherever Linux exposes the fact reliably.
2. `IpmiInbandProvider` — local `ipmitool -I open` against `/dev/ipmi*`.
   Owns SEL, FRU, SDR/sensors, and chassis power where a local IPMI device
   exists.

Example command surface (all node-local):

```bash
ipmitool -I open mc info
ipmitool -I open chassis power status
ipmitool -I open sdr elist
ipmitool -I open sdr type Temperature
ipmitool -I open fru print
ipmitool -I open sel elist last 50
```

The out-of-band control plane (`CopsOobProvider`, LANplus) is a separate
explicit-action surface — it never serves this collection API.

## Normalized availability states

When local IPMI cannot serve a capability the agent returns an explicit
state instead of a value:

| State | Meaning |
|---|---|
| `tool_missing` | no `ipmitool` binary |
| `device_missing` | no `/dev/ipmi*` device / OpenIPMI interface |
| `permission_denied` | the agent cannot open the device |
| `timeout` | local command timed out |
| `command_failed` | `ipmitool` exited non-zero |
| `not_supported` / `unsupported` | capability absent on this host |
| `agent_offline` | the agent itself is unreachable |
| `hardware_unavailable` | no provider could serve the request |
| `oob_not_configured` | no out-of-band provider exists (expected) |

These states are first-class UI vocabulary — they are never rewritten into
a fake `bmc_unreachable` network error.

## Power actions

`POST /api/v1/hardware/power` accepts only `on`, `off`, `cycle`, `reset`
and executes `ipmitool -I open chassis power <action>` locally.

- `on` is effectively a verified no-op when the agent is reachable — a
  truly powered-off host has no agent to receive the call.
- Powering **on** a fully powered-off host is unavailable in-band (the
  agent is offline); where a verified BMC endpoint + credential exist,
  explicit LANplus `power.on` is offered under Maintenance →
  Out-of-Band Management, behind the same drain interlock.
- The management-side safety interlock is unchanged: exact authorization,
  fresh drained scheduler evidence, zero active jobs, agent liveness,
  confirmation binding, and audit.

## SEL

SEL is available only while the OS/agent is alive and local IPMI works.

```text
GET  /api/v1/sel          # bounded recent window
POST /api/v1/sel/clear    # token-gated; re-read and verified
```

`bin/cops-sel-live` fans the operation out over the node agents and
publishes verified results into the snapshot. An unreachable agent is a
failed target — there is no second transport to retry through.

The UI distinguishes `SEL available`, `unsupported`, `agent_offline`, and
`local IPMI unavailable`.

## BMC metadata

`bmc_ip` is stored inventory metadata that binds the verified OOB
endpoint — resolved from the registry asset, the committed
`config/racks.csv`, or an exact-key `config/bmc_map.txt` binding.
BMC IP alone never establishes physical identity and never triggers a
network connection on the telemetry plane.

BMC credentials live runtime-only in the protected store
(`site$bmc_creds_file`, default `/etc/cops-hpc/bmc_creds.json`):
`node_credentials` binds an asset's real names to a credential profile
id; the profile holds the username/password.  Secrets never reach argv,
logs, Jobs, the API, or the browser — the password travels in
`IPMI_PASSWORD` only while an operator-initiated LANplus action runs.

## Consoles and out-of-band control

- **SSH terminal** — unchanged; interactive SSH is a separate operator
  workflow.
- **BMC Web / KVM** — vendor-neutral browser navigation to the verified
  BMC endpoint (`https://<bmc-ip>/`); they require a verified endpoint and
  permission — no LANplus credential.  The KVM console additionally needs
  a KVM provider for the asset: vendor identification (iDRAC, iLO, XCC,
  Supermicro) selects the embedded console provider, an explicit
  `bmc_provider`/`bmc_kvm` declaration wins, and an unknown vendor reports
  `kvm_unsupported` rather than claiming support.  The console opens the
  BMC's own web surface and the operator launches the vendor remote
  console there.
- **SOL** — explicit LANplus session (`ipmitool -I lanplus sol activate`)
  through `CopsOobProvider`, permission-gated and audited, with the
  existing tmux/noVNC lifecycle.
- **OOB power / SEL** — explicit LANplus operator actions
  (`chassis power`, `sel elist/clear`) through the same provider.

All of these render in Maintenance → Out-of-Band Management with
per-capability availability and reasons — a missing credential disables
LANplus functions without hiding BMC Web/KVM navigation.

## Failure semantics

- A local IPMI failure describes the *local* device/tool — never a remote
  BMC.
- Agent/OS success does not rewrite the hardware observation.
- Last-known power may be retained as explicitly historical context only.
- Last-known state cannot satisfy a current safety interlock.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Collectors](collectors.md)
- [Architecture](architecture.md)
- [Data Flow](data-flow.md)
- [Security](security.md)
- [Node Viewer](node-viewer.md)
