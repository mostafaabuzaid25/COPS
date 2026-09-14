# Troubleshooting

> [← Back to README](../README.md)

Troubleshoot the current API-first runtime by separating **node exporter**, **Slurm exporter**, and **BMC** failures. Do not start by assuming an SSH collector failure.

See [Data Acquisition and Command Execution](data-acquisition.md) for the expected transport for each target type.

## Node telemetry missing

### Symptom

A managed CPU/GPU/login node is missing current OS/hardware telemetry or Fetch Data reports that the exporter did not answer on any alias.

### Check exporter reachability first

From `<COPS_MGMT>`:

```bash
curl -sS --connect-timeout 5 http://<node>:3835/api/v1/health
curl -sS --connect-timeout 5 http://<node>:3835/api/v1/system
```

If the canonical hostname fails, test the aliases present in inventory (`ssh_host`, legacy/fabric name, hostname). The current HTTP collector tries those aliases in priority order.

### Common causes

- `cops-exporter` is not installed/running;
- firewall blocks TCP 3835;
- `COPS_EXPORTER_ALLOW` does not permit `<COPS_MGMT>`;
- DNS/alias points to the wrong address;
- exporter service crashed or is stale/incompatible;
- node is genuinely down/unreachable.

Check on the node through the site's approved console/administrative path:

```bash
systemctl status cops-exporter
ss -lntp | grep ':3835'
journalctl -u cops-exporter --since '-30 min'
```

Normal collection does not automatically install/restart the exporter and does not silently fall back to SSH.

## Legacy SSH collector troubleshooting

Use this section **only** when the operator explicitly enabled:

```text
COPS_USE_HTTP_COLLECTOR=0
```

or:

```text
COPS_LEGACY_SSH_FALLBACK=1
```

Then SSH key, firewall, sshd, banner, and host-key problems can matter to telemetry. Test with:

```bash
ssh -o BatchMode=yes -o ConnectTimeout=10 <node> 'printf OK\n'
```

Do not apply legacy SSH troubleshooting to a normal HTTP-exporter failure.

## Historical `ssh_status` looks failed

The normalized schema still contains SSH-era names. A field/path named `ssh` or `ssh_status` can represent compatibility OS telemetry obtained through HTTP.

When investigating transport, inspect exporter collection logs/state and `COPS_USE_HTTP_COLLECTOR` / `COPS_LEGACY_SSH_FALLBACK`; do not infer transport from the field name.

## Slurm cluster unavailable

### Verify configuration

Check the live cluster file selected by `COPS_CLUSTERS_CONFIG` and confirm the cluster has an exporter/head/login host.

### Verify head exporter

From `<COPS_MGMT>`:

```bash
curl -sS http://<head>:3835/api/v1/health
curl -sS http://<head>:3835/slurm
curl -sS http://<head>:3835/api/v1/slurm/health
```

If the exporter is reachable but `/slurm` fails, test the Slurm CLI locally on the head through the approved admin path:

```bash
sinfo -N -l -r
scontrol show nodes
squeue
sacct -X -S now-1day -n -P
```

Normal Slurm collection does not require passwordless SSH from COPS to the head. SSH matters only for explicit legacy/bootstrap/console workflows.

## Drain/resume fails

Drain/resume is a token-gated HTTP POST to the head exporter.

Check:

1. exporter health;
2. `COPS_EXPORTER_TOKEN_FILE` / matching token configuration;
3. action allowlist/network access;
4. node-name mapping;
5. Slurm privilege of the exporter execution identity;
6. Time Machine/live-evidence/action authorization guards.

Current commands are:

```bash
scontrol update NodeName=<node> State=DRAIN Reason=<reason>
scontrol update NodeName=<node> State=UNDRAIN
```

If logs show `State=RESUME`, the running exporter/code is stale.

## BMC/IPMI authentication failure

### Symptom

BMC collection/power reports authentication failure, unknown power, or inability to establish an IPMI session.

### Verify from management host

```bash
python3 bin/cops-bmc-redfish --creds /etc/cops-hpc/bmc_creds.json --node <node> <bmc-ip> power status
```

Common causes:

- wrong credential profile or node/profile affinity;
- locked BMC user;
- Redfish disabled or not exposed by the BMC firmware;
- network/TCP 443 blockage to the BMC;
- BMC firmware/controller issue.

A `REDFISH_UNAVAILABLE` result means the helper could not complete the
request — check the stderr detail for whether the failure was transport
(unreachable/refused/timeout) or authentication (all profiles rejected).
There is no LANplus fallback; if the BMC does not offer Redfish, the
capability is reported as unsupported.

## Redfish unavailable

Redfish support varies by vendor/generation. Check:

```bash
curl -k -u '<user>:<password>' https://<bmc>/redfish/v1/Systems
```

Use this only in a controlled admin shell; avoid leaking credentials into shell history where local policy prohibits it.

There is no LANplus fallback on the management side. If the BMC does not
expose a capability over Redfish, the helper reports an explicit
`UNSUPPORTED`/`REDFISH_UNAVAILABLE` state; fixing the BMC's Redfish
exposure (or the network path to TCP 443) is the only repair.

## Power action says BMC IP not found

Check, in order:

1. current rack inventory `bmc_ip`;
2. canonical BMC map selected by `COPS_BMC_MAP_FILE` / cluster config;
3. inventory/Slurm name mapping;
4. whether the node is in trusted inventory.

Power actions resolve the BMC independently of node-exporter reachability.

## GPU missing / `nvidia_smi_failed`

First verify scheduler expectation:

```bash
scontrol show node <node> | grep -i Gres
```

Then query the node exporter:

```bash
curl -sS http://<node>:3835/api/v1/gpu
```

If GPUs are expected but the endpoint reports command failure, check locally on the node:

```bash
nvidia-smi
```

Typical causes include driver/library mismatch, failed driver load, device error, or missing utility.

A CPU-only node without `nvidia-smi` should return an empty/not-applicable GPU result rather than be treated as a GPU incident.

## Service Availability shows node unreachable

Watched services use exporter HTTP, not one SSH connection per rule.

Check:

```bash
curl -sS 'http://<node>:3835/api/v1/services?names=slurmd.service'
```

If the node exporter is stale/unreachable, dependent service state should become unknown/suppressed rather than manufacturing a service failure storm.

## Live SEL unavailable

Current in-band SEL path uses exporter HTTP:

```bash
curl -sS http://<node>:3835/api/v1/sel
```

SEL clear is token-gated. If live in-band SEL is unavailable, OOB BMC collection can still provide bounded SEL evidence through the Redfish helper (`cops-sel-oob`) where the BMC exposes it.

## Network topology missing interfaces

Check the node exporter and then local tools on the affected node:

```bash
curl -sS http://<node>:3835/api/v1/network
ip -j address
ip -j route
ip -j -d link show
```

Optional evidence such as LLDP, nmcli, bridge, and ethtool depends on those utilities/features being installed and available.

There is currently no production SNMP provider. Missing switch/PDU SNMP data is not an exporter failure.

## Rack PDU values are configured but not live

PDU bay amps/voltage/phase are inventory/nameplate metadata. They are not proof that COPS is polling the PDU.

Live switch/PDU/UPS SNMP monitoring is not implemented yet.

## Interactive SSH terminal fails

This is different from telemetry collection.

Check:

- target alias in normalized inventory/cache;
- SSH key/authorization;
- TCP 22/firewall;
- host-key mismatch;
- tmux session/helper state.

Fixing the interactive terminal should not require changing the node exporter collector.

## Collection remains `partial`

A partial generation means some intended current targets did not produce valid current evidence.

Inspect:

- collection state JSON;
- fetch/refresh logs;
- `.missing` reasons during the run;
- exporter/BMC/Slurm reachability independently.

Do not “fix” a partial run by preserving an old success as current.

## Notification delivery issue

COPS uses the existing local sendmail-compatible interface. `Accepted` means the local mailer accepted the message; it does not prove final inbox delivery.

Check notification outbox/attempt state and the host mail logs.

## Time Machine blocks an action

Expected behavior. Historical view is display-only and cannot authorize live power, scheduler, SEL-clear, or console mutation. Return to LIVE/current evidence and retry after normal authorization/safety checks pass.

## Useful focused tests

```bash
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-api-first-migration.R
Rscript --vanilla tests/test-power-safety.R
Rscript --vanilla tests/test-notifications.R
Rscript --vanilla tests/test-docs.R
```

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Installation](installation.md)
- [Configuration](configuration.md)
- [Collectors](collectors.md)
- [Slurm](slurm.md)
- [BMC / Redfish / IPMI](ipmi.md)
- [GPU Monitoring](gpu.md)
