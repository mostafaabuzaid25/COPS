# BMC / Redfish / IPMI Collection

> [← Back to README](../README.md)

## Overview

BMC collection is out-of-band and independent of node OS telemetry.

COPS uses two BMC-side mechanisms:

1. **Redfish HTTPS** for supported telemetry/resources.
2. **`ipmitool -I lanplus` from `<COPS_MGMT>`** as the compatibility/fallback path and for current power/SOL workflows.

Normal BMC collection does not require SSH to the compute node.

See [Data Acquisition and Command Execution](data-acquisition.md) for the complete execution matrix.

## Redfish telemetry

Where the firmware exposes the required resources, COPS queries paths such as:

```text
/redfish/v1/Systems
/redfish/v1/Systems/<system>
<chassis>/Thermal
<manager resource>
```

Redfish can provide:

- current power state
- temperatures and fans
- product/model/serial information
- manufacturer
- management-controller firmware

Redfish availability varies by BMC generation/vendor. Missing Redfish resources do not justify inventing values.

## LANplus fallback

When Redfish cannot supply the required evidence, `ipmitool` executes locally on `<COPS_MGMT>`, which has direct network access to BMC subnets.

Typical reads are:

```bash
ipmitool ... chassis power status
ipmitool ... sdr list
ipmitool ... sdr type temperature
ipmitool ... fru print 0
ipmitool ... sel elist last 50
ipmitool ... mc info
```

The application frontend never directly executes `ipmitool`.

## Credential handling

BMC credentials live in the configured root-only credential file outside git.

The password is supplied through the environment:

```bash
IPMI_PASSWORD=...
ipmitool -I lanplus -H <bmc> -U <user> -E ...
```

Never use `-P`; it exposes the password in process arguments.

Credential material must not appear in:

- source code
- browser responses
- collection JSON
- command argv
- logs/audit text
- rack/inventory CSVs

## Current power actions

The current power executor is local LANplus on `<COPS_MGMT>`.

Supported command shapes include:

```bash
ipmitool ... chassis power on
ipmitool ... chassis power off
ipmitool ... chassis power reset
ipmitool ... chassis power cycle
ipmitool ... chassis power status
```

Do **not** describe current power mutation as Redfish-first. Redfish is used in collection where supported; the current action executor reuses the LANplus/IPMI command builder.

Power mutation remains protected by the higher-level safety boundary: exact authorization, LIVE/fresh scheduler evidence, drain/job checks where required, confirmation binding, and audit.

## SEL

### Bulk OOB SEL

The fleet/BMC collector uses a bounded recent window:

```bash
ipmitool ... sel elist last 50
```

The result is a recent window, not a lifetime SEL count.

### Live in-band SEL

For live node-side SEL, the normal runtime uses the node exporter:

```text
GET /api/v1/sel
POST /api/v1/sel/clear
```

Clear is token-gated and verified. This replaced the normal runtime SSH/pdsh in-band SEL fan-out.

### OOB SEL utility

`bin/cops-sel-oob` remains available for direct BMC LANplus SEL operations where appropriate.

## SOL

Serial-over-LAN remains a BMC/IPMI operation. The helper runs `ipmitool sol ...` locally on `<COPS_MGMT>` inside the controlled console workflow, using the root-only credential source and environment-based password handling.

## Legacy in-band IPMI

Older pdsh/SSH in-band IPMI paths may remain in the codebase for explicit fallback or compatibility. They are not the normal BMC architecture and cannot serve powered-off systems.

## Failure semantics

- Redfish/IPMI timeout or authentication failure remains a current BMC failure.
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
