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
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<node>:3835/api/v1/health
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<node>:3835/api/v1/system
```

If the canonical hostname fails, test the aliases present in inventory (`ssh_host`, legacy/fabric name, hostname). The current HTTP collector tries those aliases in priority order.

### Common causes

- `cops-agent` is not installed/running;
- firewall blocks TCP 3835;
- `COPS_EXPORTER_ALLOW` does not permit `<COPS_MGMT>`;
- DNS/alias points to the wrong address;
- exporter service crashed or is stale/incompatible;
- node is genuinely down/unreachable.

Check on the node through the site's approved console/administrative path:

```bash
systemctl status cops-agent cops-updater
ss -lntp | grep ':3835'
journalctl -u cops-agent --since '-30 min'
```

Normal collection does not automatically install/restart the exporter and does not silently fall back to SSH.

## CPU shows 0% or N/A

### Symptom

A node's CPU utilization reads `0%`, `--`, `WARMUP`, `STALE`, or `ERROR`
in the node drawer / rack tiles while other telemetry looks fine.

### Meaning

CPU % is a real `/proc/stat` delta measured by the Target Agent — it is
**never** a fabricated zero.  Read the status literally:

- `WARMUP` — the agent has only one `/proc/stat` baseline so far (agent
  restart or first snapshot in this process).  The next poll has a real
  delta.  One sweep of `WARMUP` is normal after `systemctl restart
  cops-agent`.
- `--` / `not collected` — no measurement reached the snapshot:
  the agent's `utilization` block is missing (agent older than the
  utilization contract) and the Dell SDR `CPU Usage` fallback found no
  sensor (non-Dell hardware always lands here on old agents).
- `STALE` — a reading exists but its evidence is older than the OS-record
  freshness window (`cops_source_max_age("ssh")`, default 1200 s).  The
  last number is kept for context but no longer presented as current.
- `ERROR` — the agent's CPU collector raised, or the `/proc/stat`
  interval was invalid (counter reset after a reboot).
- `0.0%` — a **genuine** idle measurement (the delta was valid and zero).
  If you see `0%` it is a real reading, not a fallback.

### Diagnose the stage

```bash
bin/cops-telemetry-audit            # text table, one row per agent asset
bin/cops-telemetry-audit --json     # machine-readable
```

`stage` tells you where the value was lost:

| stage | meaning |
|---|---|
| `agent_offline` | heartbeat age > `COPS_AGENT_OFFLINE_SEC` — fix the agent, not telemetry |
| `collector_not_enabled` | no OS record in the latest snapshot — agent snapshot fetch failing or node not collected |
| `no_agent_metric` | OS record exists but no `utilization` block — **upgrade the agent** on that node |
| `ipmi_only` | CPU % comes only from Dell SDR text — works, but upgrade the agent for vendor-neutral coverage |
| `warming_up` / `stale` / `error` / `ok` | transient or healthy states as above |

The script is read-only (registry + snapshot-history DB + merged
snapshot + racks.csv) and never contacts a live agent.

### Verify on the node (admin shell)

```bash
curl -s --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt \
     --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key \
     https://<node>:3835/api/v1/snapshot | python3 -m json.tool | grep -A6 '"utilization"'
curl -s ... https://<node>:3835/api/v1/cpu | python3 -m json.tool
```

Two successive calls should move `cpu_status` from `warming_up` to `ok`
with a finite `cpu_utilization_pct`.  A persistent `error` or missing
`utilization` block means the node runs an agent build older than this
contract — update it through the Agent Updates workspace.

## Agent unreachable / TLS failures

Managed-node telemetry is verified-HTTPS-only and fails closed — there is
no HTTP or SSH fallback to troubleshoot.  Check the node's failed record
`error_code`: `agent_ca_unavailable` (missing CA bundle on the management
host), `management_identity_unavailable` (missing mgmt client cert/key),
`tls_verification_failed`, `certificate_name_mismatch` (SAN/hostname),
`enrollment_pending`, `identity_unresolved`, `connection_timeout`, or
`agent_unreachable`.  Fix trust/enrollment — never the transport.

SSH problems only matter for the explicit operator Console/Terminal, which
is not part of collection.

## Historical `ssh_status` looks failed

The normalized schema still contains SSH-era names. A field/path named
`ssh` or `ssh_status` is the agent-payload OS telemetry domain, not a
transport.

When investigating transport, inspect agent collection logs/state; do not
infer transport from the field name.

## Slurm cluster unavailable

### Verify configuration

Check the live cluster file selected by `COPS_CLUSTERS_CONFIG` and confirm the cluster has an exporter/head/login host.

### Verify head exporter

From `<COPS_MGMT>`:

```bash
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<head>:3835/api/v1/health
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<head>:3835/slurm
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<head>:3835/api/v1/slurm/health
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

## Hardware shows `agent_offline` / `hardware_unavailable`

### Symptom

A node's hardware capabilities (power state, sensors, SEL, FRU) report an
availability state rather than data.

### Meaning

BMC hardware is collected **out-of-band** by the management-side FreeIPMI collector —
BMC access is management-side FreeIPMI only (no Redfish, no raw
in-band IPMI; the agent carries no IPMI path). If the agent is unreachable, OS telemetry is honestly unavailable:

- `agent_offline` — the agent did not answer (host down, agent stopped,
  network/TLS problem). For a powered-off host this is expected: the
  agent is off too. Telemetry is honestly unavailable — the OOB control
  plane never substitutes for it, though explicit OOB power/SOL/SEL
  actions may still be available when BMC endpoint +
  credential + permission exist.
OOB FreeIPMI availability states (normalized):
- `bmc_not_mapped` — no BMC endpoint binding for this asset.
- `credential_missing` — no bound credential record / empty secret (agent has not provisioned its account yet).
- `unreachable` / `connection_timeout` — RMCP+ session could not be
  established to the bound BMC endpoint.
- `authentication_failed` / `insufficient_privilege` — credential
  rejected or lacks the needed privilege.
- `bmc_busy` / `rate_limited` — session limit or rate limiting.
- `unsupported_capability` — the BMC can't serve the op (e.g. no DCMI).
- `oob_not_configured` — the provider is disabled
  (`oob_lanplus`/`COPS_OOB_LANPLUS`), no VNC configuration exists on the
  bound credential record, or no BMC endpoint exists.

### Verify on the node (admin shell)

```bash
# from <COPS_MGMT>, against the bound BMC (secrets stay server-side):
sudo ipmipower -h <bmc-ip> -D LAN_2_0 -u <user> -p '<pass>' --stat
sudo ipmi-sel -h <bmc-ip> -D LAN_2_0 -u <user> -p '<pass>'
sudo bmc-info -h <bmc-ip> -D LAN_2_0 -u <user> -p '<pass>'
```

BMC availability is recoverable from `<COPS_MGMT>` (fix the binding,
credential record, network route, or BMC session limit). Legacy
agent-side `tool_missing`/`device_missing`/`permission_denied` states
exist only on pre-migration historical records — current agents carry
no IPMI path.

## Power action disabled / unavailable

Chassis power is an OOB control-plane op — `cops_oob_exec` →
`ipmipower` over remote IPMI 2.0 LAN to the bound BMC. Check:

1. the asset's BMC binding + credential record (BMC Credentials page — provisioned automatically by the node's agent);
2. the action's recorded availability reason (`bmc_not_mapped`,
   `credential_missing`, `unreachable`, `oob_not_configured`, ...);
3. Slurm drain/job safety evidence and confirmation binding;
4. whether the host is powered off — power-ON still works via the OOB control plane
   (the agent is off too); use the explicit OOB power control in the
   drawer, which substitutes only the agent-liveness check while keeping
   drain/zero-jobs/fresh-evidence requirements.

## GPU missing / `nvidia_smi_failed`

First verify scheduler expectation:

```bash
scontrol show node <node> | grep -i Gres
```

Then query the node exporter:

```bash
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<node>:3835/api/v1/gpu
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
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<node>:3835/api/v1/services?names=slurmd.service'
```

If the node exporter is stale/unreachable, dependent service state should become unknown/suppressed rather than manufacturing a service failure storm.

## Live SEL unavailable

Current SEL path is out-of-band FreeIPMI only — the agent's `/api/v1/sel`
answers an honest `unsupported`. To verify the OOB lane from `<COPS_MGMT>`
against the bound BMC (secrets stay server-side):

```bash
sudo ipmi-sel -h <bmc-ip> -D LAN_2_0 -u <user> -p '<pass>' --last 20
```

SEL reads run through `CopsSelService` — OOB-only.  Every explicit SEL read is one `ipmi-sel` session against the verified BMC endpoint (requires `oob.sel.read`); a failure is reported honestly — there is no agent lane and no fallback.  SEL clear is one OOB `ipmi-sel --clear` (requires `oob.sel.clear`) with archive-first evidence preservation, Jobs journaling, and one post-clear verification read; an executed-but-unprovable clear reports `sel_clear_unverified`, never a fabricated empty SEL.  The SEL tab's source badge shows `OOB FREEIPMI` for new records (historical agent records keep their `AGENT` label).  OOB failure codes: `bmc_not_mapped`, `credential_missing`, `unreachable`, `connection_timeout`, `authentication_failed`, `insufficient_privilege`, `bmc_busy`, `unsupported_capability`, `permission_denied`.

A clear has three outcomes: `cleared` (verified by re-read), `sel_clear_unverified` (the command executed or may have — a timeout counts — but verification failed or found records remaining), and `sel_clear_failed` (no provider executed). `sel_clear_unverified` never publishes `events = []`: the previous record stays marked `unknown_after_clear`, the SEL tab shows `CLEAR SENT — VERIFICATION FAILED` with REFRESH SEL, and **no automatic retry runs on any provider** — investigate manually, then REFRESH SEL to reconcile. Audit distinguishes `sel.clear.executed` / `sel.clear.verified` / `sel.clear.unverified` / `sel.clear.failed`.

VNC CONSOLE availability reasons: `vnc_not_configured` (the bound credential record has no `vnc` block — add one to the node's record in the root-only store), `vnc_disabled` (profile VNC block present but `enabled = false`), `vnc_port_missing` (enabled but no port), `vnc_password_missing` (enabled but no VNC password stored), `vnc_client_missing` (no native `vncviewer` on the management host), `provider_missing` (Xvfb/x11vnc/websockify not installed), `endpoint_missing` (no verified BMC address), `credential_missing` (no credential record bound to the asset), `permission_denied` (`bmc.vnc.open` not granted). The VNC console is a real native VNC client session — it is never inferred from vendor and never falls back to BMC Web; use OPEN BMC for the BMC's own web UI instead.

VNC paste (`Shift+Insert` / `PASTE TEXT`) errors: `paste_too_large` (exceeds `console_paste_max_bytes`, default 16 KiB — not truncated), `paste_busy` (a paste is already in flight for that session), `paste_tool_missing` (`xdotool` not installed on the management host), `console_window_unavailable` (no VNC viewer window on the session display), `console_session_closed` (session ended mid-paste), `console_session_expired` / `console_session_forbidden` (session gone or owned by another login). If the browser denies clipboard access the popup falls back to the Paste Text dialog — the feature never depends on the remote VNC clipboard protocol.

## Network topology missing interfaces

Check the node exporter and then local tools on the affected node:

```bash
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<node>:3835/api/v1/network
ip -j address
ip -j route
ip -j -d link show
```

Optional evidence such as LLDP, nmcli, bridge, and ethtool depends on those utilities/features being installed and available.

Missing switch/PDU SNMP data is not an exporter failure — infrastructure
telemetry comes from `bin/cops-snmp-poll` against `snmp_assets.csv`.
Check the asset's snapshot quality (`unavailable`/`stale`), its
`snmp_credential_ref` resolution, and that the device class/profile are
declared correctly; server-class assets are refused by the collector.

## Rack PDU values are configured but not live

PDU bay amps/voltage/phase in rack CSVs are inventory/nameplate metadata.
Live electrical values appear only in the PDU drawer when the bay is bound
to an SNMP asset with a current snapshot; a missing or failed poll shows
honest unavailable state, not a fabricated zero.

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

## Agent update fails with `INVALID_VERSION`

`latest` resolves per channel against **two** requirements: a release
row registered `AVAILABLE` *and* a matching wheel in the package index
(`/var/lib/cops/agent-repo/pypi/packages`). A release registered but
never published produces this error; the message names the release.

- Check what the channel resolves to and which wheels exist:

  ```bash
  Rscript --vanilla -e 'source("R/services/agent_update_service.R"); print(cops_agent_update_latest_for_channel("production"))'
  ls /var/lib/cops/agent-repo/pypi/packages/
  ```

- To make a registered version deployable, publish its wheel:
  `bin/cops-repo-publish --version X.Y.Z` (builds from
  `packaging/pypi/*/pyproject.toml`; verify the source tree is at the
  intended release first).
- Fleet **Update All** additionally requires the gate
  (`agent_update_all: "1"` in `config/site.yml` or
  `COPS_AGENT_UPDATE_ALL=1`) — it is intentionally disabled until
  single-node update is proven reproducible.

## Users & Workloads shows no data / `backend_unreachable`

The workspace is populated by `bin/cops-workload-poll`, spawned on a
schedule by `bin/cops-refresh` (interval from
`config/workload_policies.yml` → `poll_interval_s`). Check
`/var/log/cops-hpc-ops/workload-poll.log`:

- **`cannot open file '.../R/cache.R'`** — a source path resolved
  relative to the caller's cwd. Fixed: `auth_permissions.R` now tries
  `COPS_BASE`/`COPS_APP_DIR` before cwd, and the poller exports
  `COPS_BASE` from its own script path.
- **Per-node `backend_unreachable`** — every advertised route refused.
  Agents advertise several addresses (`assets.routes_json`); the sweep
  walks all of them (a listener bound on `.223.x` but not `.207.x` is
  reached on the second candidate). `ok=0` now means *no* route
  answered — check `cops-agent.service` on that node.
- **`user_count`/`session_count` empty on a reachable node** —
  `/api/v1/agent/user-activity` is only enabled on `cluster-login`
  profile agents; a protected `cpu` node returns its process table but
  no user/session rows. That is expected, not an error.
- Empty tables across all nodes with no recent rows means the poller
  isn't running: `systemctl status cops-hpc-ops-refresh.service` and
  the poll log are the first stops.

## UI verification harness misbehaves

`bin/cops-ui-verify` spins a seeded fixture on an ephemeral port and
drives it with Playwright. Two failure modes that look like app bugs
but aren't:

- **A stale fixture already holds the requested `--port`.** The spawned
  app exits on bind failure; the readiness loop now checks the spawned
  PID is alive and aborts with "a stale instance is holding it" — kill
  the leftover `shiny::runApp` process (`pgrep -fa 43838` or the port
  shown) and re-run.
- **State-mutating checks leave residue.** A run that was interrupted
  mid-way can leave cancelled engine jobs, cleared SEL markers, retired
  assets, or interactive collection leases in its `$WORK` dir; pointing
  the driver at that instance again reproduces phantom failures.
  Always let the harness create a fresh fixture rather than reusing a
  kept one for assertion runs.
- **Leaked fixture tempdirs fill the disk.** Killed R test processes
  never run `tempdir()` cleanup, so aborted suites accumulate
  `Rtmp*/cops-*` trees (a single `cops-deploy-*` run is ~12 GB).  When
  `/` reaches 100%, unrelated tests fail with confusing symptoms —
  `tests/test-deployment-tools.R` reported manifest/verify mismatches
  that were really `cp`/`tar` dying on a full disk.  Check `df -h /`
  and sweep stale `Rtmp*` dirs before assuming an app bug; the
  deployment suite now sweeps `cops-deploy-*` leftovers older than a
  day at startup.
- **Sweeping `/tmp` can break the *live* app.** A running R/Shiny
  process keeps its `tempdir()` path cached — deleting
  `/tmp/Rtmp<...>` out from under it makes every subsequent
  `tempfile()` fail (curl configs, serializers), which surfaces as
  broken UI panels, not disk errors.  Only remove `Rtmp*` dirs whose
  owning PID is gone; confirm with
  `lsof +D /tmp/RtmpX 2>/dev/null` or check
  `/proc/<pid>/environ` for `TMPDIR`. If it already happened,
  recreate the directory with the same owner/permissions — R resumes
  without a restart.

## Useful focused tests

```bash
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-api-first-migration.R
Rscript --vanilla tests/test-power-safety.R
Rscript --vanilla tests/test-notifications.R
Rscript --vanilla tests/test-docs.R
```

## Deployment and container diagnosis

The latest handover records Core in CT 100 with `cops-app.service`; older
systemd names describe conventional deployments. Establish the configured
service/listener and actual container source revision before diagnosing a stale
UI. Host checkout edits do not publish to Core. A running container or shared
volume does not prove database isolation, backup readiness or HA. Keep
inspection read-only; do not restart services as a verification step.
See [COPS OS & Deployment](deployment-architecture.md).

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Installation](installation.md)
- [Configuration](configuration.md)
- [Collectors](collectors.md)
- [Slurm](slurm.md)
- [Hardware / out-of-band IPMI](ipmi.md)
- [GPU Monitoring](gpu.md)
