# Hardware / In-Band IPMI Collection

> [← Back to README](../README.md)

## Overview

Hardware collection is **in-band**: every fact COPS reports about a host's
hardware is produced *on that host* by its Target Agent, from OS-native
sources and local in-band IPMI.

There is **no out-of-band path**:

- no Redfish
- no LANplus / network IPMI (`ipmitool -H`, `-I lan`, `-I lanplus`)
- no management-side BMC client or credential profile
- no OOB SEL fan-out
- no SOL/KVM/iDRAC console transport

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

A future dedicated out-of-band provider (e.g. `CopsOobProvider`) can plug
into the same interface without changing the UI or the capability API.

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
- Powering **on** a fully powered-off host is **unavailable**: the agent
  is offline and no out-of-band provider exists. The UI disables the
  action and says why.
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

`bmc_ip` remains stored inventory metadata — useful for operator
reference, asset documentation, and a future dedicated OOB provider.
It never triggers a network connection, an identity merge, or an action.
BMC IP alone can never establish physical identity.

Legacy BMC credential files that may still exist on disk are inert:
nothing in the runtime reads them.

## Consoles

- **SSH terminal** — unchanged; interactive SSH is a separate operator
  workflow.
- **SOL** — unavailable. Serial-over-LAN required `ipmitool -I lanplus`
  (network IPMI), which is retired.
- **KVM / iDRAC** — unavailable. Both proxied a management-host→BMC
  connection. Operators may open the BMC's own web UI directly from their
  workstation.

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
