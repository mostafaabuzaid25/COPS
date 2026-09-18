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
  OOB control plane (`CopsOobProvider` → `cops_oob_exec()`): power, SOL,
  and the SEL *fallback* lane inside `CopsSelService`.  It never feeds
  telemetry and never runs automatically.
- no management-side BMC telemetry client
- no independent OOB SEL fan-out — the fleet refresh retries failed
  agent targets through `CopsSelService`, which is the only place a
  LANplus SEL read can originate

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

SEL is served by one source-agnostic service, `CopsSelService`
(`R/services/sel_service.R`), consumed by the Node → SEL tab and by
Hardware Issues.  The UI never chooses a transport.

```text
GET  /api/v1/sel          # bounded recent window (agent, primary)
POST /api/v1/sel/clear    # token-gated; re-read and verified
```

**Read order.** The Target Agent local in-band IPMI read is primary.  A
successful agent read — including a healthy `0 records` — is the answer;
an empty SEL never triggers fallback.  Only when the agent read *fails*
(offline, unreachable, unsupported, timed out, stale beyond threshold)
may the service fall back to `CopsOobProvider` LANplus `sel elist`, and
only with a verified BMC endpoint, a bound credential profile,
`oob.sel.read`, and LANplus enabled.  Every record carries provenance
(`source_type` = `agent`/`oob`, `transport`, `source_label`) and the UI
shows a small `SOURCE: AGENT` / `SOURCE: OOB LANPLUS` badge on the same
table.  A recovered agent becomes preferred again on the next refresh —
nothing pins a node to OOB.  If both sources fail the UI shows
`SEL unavailable` and diagnostics retain both error chains.

**Clear.** `sel.clear` is destructive and confirmation-gated.  The agent
local clear is attempted first; a LANplus `sel clear` fallback is
permitted only when the agent definitively did not execute
(`agent_offline`, `unreachable`, `unsupported`, `not_supported`) — a
`timeout` never falls back because a timed-out POST may have executed.
Authorization denial, archive failure, command failure, or verification
failure means the agent was reached: no second destructive clear runs.
Exactly one provider executes per request; a successful clear performs
one refresh read and publishes the result.

A clear resolves to exactly one of three outcomes:

- `cleared` — command executed and the verification re-read proved the
  log empty (`ok`, `clear_executed`, `clear_verified`).
- `sel_clear_unverified` — the command executed (or may have, on a
  timeout) but verification failed or found records remaining
  (`clear_executed`, `clear_verified = false`,
  `sel_state = unknown_after_clear`).  The previous SEL record is kept
  and marked — an `events = []` payload is never published — and **no
  second clear is retried on any provider**.  The SEL tab shows
  `CLEAR SENT — VERIFICATION FAILED` plus REFRESH SEL; Hardware Issues
  keeps the last known events until a successful read reconciles them.
- `sel_clear_failed` — no provider executed a clear
  (`clear_executed = false`, `clear_verified = false`).

Audit records `sel.clear.executed` / `sel.clear.verified` /
`sel.clear.unverified` / `sel.clear.failed` with
user/node/asset/provider/request_id/executed/verified — never
credentials.

`bin/cops-sel-live` fans the agent read out over the fleet and then
retries failed targets through `CopsSelService` — the same normalized
store feeds Node → SEL and Hardware Issues, so source changes do not
duplicate physical SEL records (dedup fingerprint: asset, record id,
timestamp, sensor, event data).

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

All four interactive consoles share the COPS noVNC popup shell
(`kvm/vnc.html` + websockify + console grant) with distinct session
types — `ssh`, `sol`, `bmc_web`, `vnc` (`idrac`/`bmc` are compatibility
aliases that normalize to `bmc_web`; `kvm` is a deprecated alias that
normalizes to `vnc` — never to `bmc_web`).  Sessions key on
`node + console_type`, so BMC Web and VNC coexist on the same asset.
Popup titles identify the type: `BMC Web — <node>`, `VNC Console —
<node>`, `Serial Console — <node>`, `SSH Terminal — <node>`.

- **SSH terminal** — unchanged; interactive SSH is a separate operator
  workflow.
- **BMC Web** (`console_type = bmc_web`, `cops_console_start_bmc_web()`) —
  launches Xvfb + Chromium pointed at `https://<verified-bmc-ip>/` +
  x11vnc + websockify: the BMC's own web UI embedded inside the COPS
  noVNC popup.  Requires a verified endpoint and `bmc.web.open` +
  `console.open` — no LANplus credential.  Credentials never enter the
  URL; certificate errors are not bypassed unless the site explicitly
  sets `bmc_console_insecure_tls: true`.
- **VNC Console** (`console_type = vnc`, `cops_console_start_vnc()`) —
  the BMC's real VNC service through a native VNC client
  (`vncviewer`) on the management host.  `cops_oob_vnc_lookup()`
  resolves the bound credential profile's `vnc{enabled,port,password}`
  block — explicit configuration only, never vendor-inferred — and
  `cops_console_start_x_session_vnc()` writes the secret into a
  per-session mode-0600 password file inside the protected token
  directory — the standard VNC obfuscated form TigerVNC `-passwd`
  requires (DES-ECB of the 8-byte NUL-padded password under the fixed
  `e84ad660c4721ae0` key, via `openssl` over stdin) — then runs
  `vncviewer -passwd <file> <verified-bmc>::<vnc-port>` on the session's
  dedicated Xvfb display, exported through x11vnc + websockify to the
  noVNC popup.  The VNC password never reaches the browser: not in the
  URL, the DOM, JavaScript, Shiny inputs, WebSocket paths, Jobs, logs,
  or audit details — noVNC sees only the proxied local framebuffer.
  Missing prerequisites disable the control with an explicit reason
  (`vnc_not_configured`, `vnc_disabled`, `vnc_port_missing`,
  `vnc_password_missing`, `vnc_client_missing`, `provider_missing`,
  `endpoint_missing`, `credential_missing`, `permission_denied`); there
  is no silent fallback to BMC Web — OPEN BMC already provides that
  workflow.  Requires `bmc.vnc.open` + `console.open`.
  Operator paste (`Shift+Insert` or the `PASTE TEXT` toolbar button)
  sends clipboard text through the authenticated
  `console.paste` route to `cops_console_vnc_paste()`, which types it
  into the session's own Xvfb display via `xdotool` keystroke
  injection — independent of the remote VNC clipboard protocol.  Paste
  payloads are ephemeral: never logged, stored, audited beyond a byte
  count, or echoed in the response.
- **SOL** (`console_type = sol`) — explicit LANplus session
  (`ipmitool -I lanplus sol activate`) through `CopsOobProvider`,
  permission-gated (`oob.sol.open` + `console.open`) and audited, with
  the existing tmux/noVNC lifecycle.
- **OOB power** — explicit LANplus `chassis power` actions through the
  same provider, behind the drain interlock.

These render in Maintenance → Out-of-Band Management with per-capability
availability and reasons — a missing credential disables LANplus
functions and the VNC console without hiding the BMC Web console.
Maintenance holds only
Slurm maintenance, the OOB section, and the SSH shell: SEL lives on the
Node → SEL tab and in Hardware Issues, and there is no duplicate OS
reboot/shutdown surface (the Target Agent host-action backend remains an
internal API).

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
