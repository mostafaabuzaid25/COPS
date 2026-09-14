# BMC / Redfish Collection

> [← Back to README](../README.md)

## Overview

BMC collection is out-of-band and independent of node OS telemetry.

All management-side BMC traffic uses **Redfish HTTPS** through
`bin/cops-bmc-redfish`, a session-less Redfish client executed on
`<COPS_MGMT>`. There is no network IPMI/LANplus transport: a capability the
BMC does not expose over Redfish reports an explicit
`REDFISH_UNAVAILABLE`/`UNSUPPORTED` state.

Normal BMC collection does not require SSH to the compute node.

See [Data Acquisition and Command Execution](data-acquisition.md) for the complete execution matrix.

## The Redfish helper

`bin/cops-bmc-redfish` is invoked as:

```bash
python3 bin/cops-bmc-redfish --creds <bmc_creds.json> --node <host> <bmc_ip> <subcmd>...
```

It reads the credential file itself, honors the configured credential
profiles (remembered per-node profile first; auth failure tries the next
profile, transport failure stops immediately), and emits
ipmitool-compatible text on stdout so the existing R parsers are unchanged.

Subcommands cover the surface the old `ipmitool` reads did:

```bash
power status|on|off|cycle|reset     # PowerState / ResetType
sensors | sdr | temp                # chassis Thermal/Power resources
fru                                 # system identity
sel elist | sel clear               # LogServices SEL entries
mc info                             # manager / firmware info
sweep                               # bounded connectivity probe
```

Redfish can provide:

- current power state and power actions
- temperatures and fans
- product/model/serial information
- manufacturer
- management-controller firmware
- SEL entries and SEL clear

Redfish availability varies by BMC generation/vendor. Missing Redfish
resources produce an explicit unavailable/unsupported state — COPS never
invents values and never falls back to network IPMI.

## Credential handling

BMC credentials live in the configured root-only credential file outside
git. The helper reads them directly; passwords never appear on argv, in
output, or in logs.

Credential material must not appear in:

- source code
- browser responses
- collection JSON
- command argv
- logs/audit text
- rack/inventory CSVs

## Power actions

The power executor runs through `cops-bmc-redfish` on `<COPS_MGMT>`;
`power on|off|cycle|reset` map to the Redfish `ResetType` action and
`power status` to `PowerState`.

Power mutation remains protected by the higher-level safety boundary:
exact authorization, LIVE/fresh scheduler evidence, drain/job checks where
required, confirmation binding, and audit.

## SEL

### Bulk OOB SEL

`bin/cops-sel-oob` drives bounded recent-window SEL collection and
clear-with-verify operations through the Redfish helper. The result is a
recent window, not a lifetime SEL count.

### Live in-band SEL

For live node-side SEL, the normal runtime uses the node exporter:

```text
GET /api/v1/sel
POST /api/v1/sel/clear
```

Clear is token-gated and verified. This replaced the normal runtime
SSH/pdsh in-band SEL fan-out.

## SOL

Serial-over-LAN remains a BMC console workflow inside the controlled
console feature, using the root-only credential source.

## Legacy in-band IPMI

The Target Agent's node-local hardware path may use local in-band IPMI
(`-I open`) where configured — that is node-local transport, not a
network protocol. Older pdsh/SSH in-band IPMI paths may remain for
explicit fallback or compatibility; they cannot serve powered-off systems.

## Failure semantics

- Redfish timeout, authentication failure, or missing capability remains a
  current BMC failure (`REDFISH_UNAVAILABLE`/`UNSUPPORTED`).
- Exporter/OS success does not rewrite the BMC power observation.
- Last-known power may be retained as explicitly historical context only.
- Last-known state cannot satisfy a current safety interlock.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Collectors](collectors.md)
- [Architecture](architecture.md)
- [Data Flow](data-flow.md)
- [Security](security.md)
- [Node Viewer](node-viewer.md)
