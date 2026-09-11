# Installation

> [← Back to README](../README.md)

This is the reference deployment model for the current API-first COPS runtime. Adapt identity, PKI, firewall, package, and service-account details to site policy and validate in an isolated environment before production use.

See [Data Acquisition and Command Execution](data-acquisition.md) for the transport model.

## Deployment topology

| Layer | Required behavior |
|---|---|
| Frontend | Nginx terminates HTTPS/WebSockets and receives the constrained reverse tunnel; no collectors or infrastructure commands |
| Management | R/Shiny, orchestration, merge/cache, BMC LANplus, reports, notifications, audit, consoles |
| Managed Linux nodes | Native `cops-exporter` reachable from the management host over HTTP |
| Slurm head/login hosts | Native `cops-exporter` with local Slurm CLI available |
| BMC network | Redfish HTTPS and/or IPMI RMCP+ reachable directly from the management host |

Normal node/Slurm telemetry does **not** require passwordless SSH to every managed host. SSH is required only for workflows that intentionally use it: interactive terminals, administrator bootstrap/exporter installation, reverse tunnel setup, custom remote rules, and explicit legacy fallback.

## Management-host prerequisites

Typical requirements include:

- enterprise Linux 8/9 family or another tested Linux distribution;
- R 4.3.3 or newer and packages restored from `renv.lock`;
- `curl`;
- `ipmitool` for BMC LANplus/SOL;
- OpenSSH client + `tmux` for explicit console/bootstrap/tunnel workflows;
- GNU Parallel/pdsh only for retained legacy/administrative paths;
- report toolchain where reports are enabled;
- local sendmail-compatible command where email is enabled;
- network routes to exporter hosts and BMC subnets.

Example RHEL-family package baseline:

```bash
sudo dnf install -y R R-devel git gcc gcc-c++ make \
  ipmitool parallel openssh-clients tmux curl jq openssl
```

Install `pdsh` only when the site needs the legacy collector/custom administrative workflows that use it.

Restore the R environment from the lock file:

```bash
Rscript --vanilla -e 'install.packages("renv")'
Rscript --vanilla -e 'renv::restore()'
```

## Install source

```bash
sudo git clone https://github.com/mostafaabuzaid25/COPS.git /opt/COPS
cd /opt/COPS
```

Use a reviewed commit/tag for production.

## Runtime data and secrets

Keep live configuration and secrets outside git. Typical paths include:

```text
/etc/cops/cops.env
/etc/cops-hpc/clusters/clusters.json
/etc/cops-hpc/bmc_creds.json
/etc/cops-hpc-ops/racks.csv
/etc/cops-hpc-ops/bmc_map.txt
/etc/cops-hpc-ops/exporter.token
/etc/cops-hpc-ops/collection/
/var/lib/cops/notifications.sqlite
/var/log/cops-hpc-ops/
```

Use the narrowest owner/group permissions possible. BMC and exporter tokens must never be committed, copied into rack CSVs, placed in command argv, or returned to browsers.

## BMC credentials

Create the root-only credential profile file outside git:

```bash
sudo install -m 0600 /dev/null /etc/cops-hpc/bmc_creds.json
sudoedit /etc/cops-hpc/bmc_creds.json
```

COPS supplies BMC passwords through `IPMI_PASSWORD` and `ipmitool -E`. Never use `ipmitool -P`.

Verify BMC reachability from the management host rather than from the frontend.

## Deploy the native node exporter

The exporter is the default telemetry transport and must be installed on every managed Linux node that COPS should collect normally.

COPS does not auto-install or auto-upgrade an unreachable exporter during collection.

### Manual deployment

Copy the exporter:

```bash
sudo install -m 0755 /opt/COPS/bin/cops-exporter /usr/local/bin/cops-exporter
```

Create a systemd unit on the managed node. Restrict the allow list to the COPS management network/host:

```ini
[Unit]
Description=COPS native exporter
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/cops-exporter
Environment="COPS_EXPORTER_ALLOW=<COPS_MGMT_CIDR>"
Environment="COPS_EXPORTER_PORT=3835"
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
```

Start it:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now cops-exporter.service
```

From `<COPS_MGMT>` verify:

```bash
curl -sS http://<node>:3835/api/v1/health
curl -sS http://<node>:3835/api/v1/system
```

### Action token

Nodes that accept token-gated POST actions such as Slurm drain/resume or SEL clear require the shared exporter token file:

```bash
sudo install -d -m 0700 /etc/cops-hpc-ops
sudo install -m 0600 /dev/null /etc/cops-hpc-ops/exporter.token
```

The exporter fails closed for action endpoints when no token is configured.

### Administrator-assisted deployment

`bin/cops-exporter-install --install` may use SSH as an explicit administrator bootstrap mechanism. That is deployment tooling, not the runtime monitoring architecture.

If the Config UI exposes an Install Exporter action, treat it with the same administrative boundary. Normal refresh/FETCH DATA must not install, upgrade, restart, or repair remote exporters automatically.

## Slurm head installation

Install the same `cops-exporter` on each configured Slurm head/login/exporter host.

The exporter service account/environment must be able to execute the site's read-only Slurm commands locally:

```bash
sinfo -N -l -r
scontrol show nodes
squeue
sacct
scontrol show partition
```

For drain/resume actions, configure the exporter token and ensure the exporter execution identity has the intended Slurm administrative authority.

Verify from `<COPS_MGMT>`:

```bash
curl -sS http://<head>:3835/slurm
curl -sS http://<head>:3835/api/v1/slurm/health
```

No passwordless SSH to the head is required for normal Slurm collection/actions.

## Interactive SSH and legacy fallback

If interactive SSH terminals are enabled, configure SSH key access according to site policy and keep host-key verification enabled.

If the site intentionally needs the legacy collector during exporter rollout, configure it explicitly. Never rely on an undocumented silent fallback.

Relevant migration controls include:

```text
COPS_USE_HTTP_COLLECTOR=0
COPS_LEGACY_SSH_FALLBACK=1
```

These settings are transitional/legacy controls, not recommended steady-state architecture.

## COPS services

Install the systemd units required by the deployment, then verify Shiny remains loopback-only. Typical services include Shiny, refresh, reverse tunnel, notification worker, audit/report helpers, and optional console proxy.

Example checks:

```bash
systemctl status cops-hpc-ops-shiny cops-hpc-ops-refresh cops-hpc-ops-tunnel
ss -lntp | grep ':3838'
curl -I http://127.0.0.1:3838/
```

The Shiny listener must not be exposed directly to untrusted networks.

## Frontend HTTPS and reverse tunnel

`<COPS_MGMT>` initiates the reverse SSH tunnel toward `<COPS_FND>`. The frontend terminates HTTPS and proxies WebSockets to the loopback tunnel endpoint.

The frontend remains browser access only; do not give it compute/BMC collection duties.

## Firewall model

At minimum consider these flows:

```text
Browser -> COPS_FND:443
COPS_MGMT -> COPS_FND:ssh           reverse tunnel establishment
COPS_MGMT -> managed-node:3835      node exporter
COPS_MGMT -> Slurm-head:3835        Slurm exporter
COPS_MGMT -> BMC:443                Redfish
COPS_MGMT -> BMC:623/udp            IPMI RMCP+
```

Restrict exporter access to the management host/network. Do not expose exporter action endpoints broadly.

## Initial validation

Before user exposure:

```bash
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-api-first-migration.R
Rscript --vanilla tests/test-power-safety.R
Rscript --vanilla tests/test-docs.R
./bin/cops-sanity-check
```

Then verify representative targets:

- CPU exporter health/system/CPU/memory/storage/network;
- GPU exporter `/api/v1/gpu`;
- Slurm exporter `/slurm` and structured Slurm health;
- Redfish/LANplus BMC reads;
- one authorized and one denied action;
- snapshot merge/publication;
- notification/report workflows;
- interactive SSH/SOL only if those features are enabled.

## SNMP

No production SNMP provider is currently installed by COPS for switches, PDUs, UPSs, or environmental devices. Do not open SNMP firewall paths or configure community credentials “for COPS” until that provider is implemented and reviewed.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Architecture](architecture.md)
- [Collectors](collectors.md)
- [Configuration](configuration.md)
- [API-First Migration](api-migration.md)
- [Security](security.md)
- [Troubleshooting](troubleshooting.md)
