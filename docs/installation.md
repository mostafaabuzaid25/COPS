# Installation

> [← Back to README](../README.md)

This is the reference production layout. Adapt package management, identity,
PKI, firewall, and service accounts to local policy. Test first on an isolated
host with sample inventory.

## Deployment topology

| Layer | Required behavior |
|---|---|
| Frontend | Nginx terminates HTTPS and WebSockets; HTTP is redirect-only; reverse-tunnel upstreams are loopback-only |
| Management | R/Shiny, collection, cache, reports, notifications, actions, and consoles; Shiny binds loopback only |
| Managed infrastructure | BMC access for IPMI, SSH access to compute/GPU nodes, SSH access to Slurm head nodes |

![Architecture](infographics/architecture-overview.svg)

## Prerequisites

### Management host

- Enterprise Linux 8/9 family or another tested Linux distribution.
- R 4.3.3 or newer.
- Git, compiler/toolchain, and development headers needed by `renv.lock`.
- `ipmitool`, `pdsh`, GNU Parallel, OpenSSH client, `tmux`, `curl`, `jq`, and
  standard Linux inventory/network tools.
- Pandoc or Quarto and the R Markdown/plotting packages used by reports.
- A local `sendmail`-compatible command when email is enabled.
- Direct routes to intended BMC networks and SSH routes to managed hosts.

Typical RHEL-family starting point:

```bash
sudo dnf install -y R R-devel git gcc gcc-c++ make \
  ipmitool pdsh parallel openssh-clients tmux curl jq openssl
```

System library requirements vary by R package and distribution. Restore the
project lockfile rather than maintaining a hand-written partial package list:

```bash
Rscript --vanilla -e 'install.packages("renv")'
Rscript --vanilla -e 'renv::restore()'
```

### Frontend

- Nginx with TLS and WebSocket proxy support.
- SSH server accepting only the constrained reverse-tunnel key/path required
  by the management host.
- Approved server certificate/key. Any CA signing key remains outside the
  frontend and outside the repository.

## Install source

```bash
sudo git clone https://github.com/mostafaabuzaid25/COPS.git /opt/COPS
cd /opt/COPS
```

Use a signed release/tag or an internally reviewed commit for production.
Review the [public release checklist](public-release-checklist.md) before
publishing or mirroring a deployment checkout.

## Runtime directories and secrets

Create runtime paths outside the repository. The exact owner depends on the
service account; sensitive files should normally be `0600` or `0640` with the
narrowest group access.

```text
/etc/cops/cops.env                         deployment environment
/etc/cops-hpc/clusters/clusters.json      live cluster configuration
/etc/cops-hpc/bmc_creds.json              BMC credential profiles
/etc/cops-hpc-ops/racks.csv               live rack inventory
/etc/cops-hpc-ops/bmc_map.txt             live node/BMC mapping
/etc/cops-auth/auth.sqlite                 Password verifiers, access state, and sessions
/var/lib/cops-auth/auth.sqlite             identity, access, sessions, audit
/var/lib/cops/notifications.sqlite         notification state/outbox
/var/lib/cops-pki/                         optional server PKI material
/etc/cops-hpc-ops/collection/              collector records and merged snapshot
/var/cache/cops-hpc-ops/reports/           published report library
/var/log/cops-hpc-ops/                     service and audit logs
```

Never copy production credentials, private keys, databases, inventory, reports,
or logs back into git.

## Environment

Install the template and edit every site value:

```bash
sudo install -d -m 0750 /etc/cops
sudo install -m 0640 deploy/systemd/cops.env /etc/cops/cops.env
sudoedit /etc/cops/cops.env
```

At minimum, verify:

- `COPS_FND`, `COPS_TLS_HOSTNAME`, and HTTPS certificate names;
- loopback `COPS_SHINY_HOST` and service ports;
- cluster, rack, BMC-map, credential, cache, collection, report, log, and
  database paths;
- institutional domain, from address, administrators, and superusers;
- tunnel identity and remote/local ports;
- HTTPS hostname, server certificate/key, and trusted proxy-secret paths.

See [`configuration.md`](configuration.md).

## SSH setup

Use a dedicated key and restrict it according to site policy.

```bash
sudo ssh-keygen -t ed25519 -f /root/.ssh/id_cops -N ""
sudo ssh-copy-id -i /root/.ssh/id_cops.pub root@<SLURM_HEAD>
sudo ssh -o BatchMode=yes root@<SLURM_HEAD> 'sinfo -V'
sudo ssh -o BatchMode=yes <COMPUTE_NODE> 'printf OK'
```

Repeat for every configured head node and representative compute targets.
Pre-populate or review host keys; do not globally disable host-key checking.

## BMC credentials

Create the credential profile file outside git and restrict it:

```bash
sudo install -m 0600 /dev/null /etc/cops-hpc/bmc_creds.json
sudoedit /etc/cops-hpc/bmc_creds.json
```

COPS passes passwords through protected environment handling and
`ipmitool -E`. Never use `ipmitool -P` or include passwords in inventory,
arguments, logs, or screenshots.

## Install services

Install only the units required by the deployment:

```bash
sudo cp deploy/systemd/*.service deploy/systemd/*.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now \
  cops-hpc-ops-shiny.service \
  cops-hpc-ops-refresh.service \
  cops-hpc-ops-tunnel.service \
  cops-hpc-ops-audit-tailer.service \
  cops-hpc-ops-notify-worker.timer \
  cops-hpc-ops-weekly-report.timer
```

Enable `cops-hpc-ops-websockify.service` only when console workflows require
it.

Confirm Shiny remains loopback-only:

```bash
systemctl is-active cops-hpc-ops-shiny cops-hpc-ops-refresh
ss -lntp | grep ':3838'
curl -I http://127.0.0.1:3838/
```

The listener must not be `0.0.0.0:3838` or `[::]:3838`.

## Deploy the node exporter

COPS can deploy or upgrade the exporter on demand via **Config > Infrastructure >
Install Exporter**, which runs `bin/cops-exporter-install --install`.  That
button is the only COPS UI that triggers remote installation; the scheduled
refresh service, the regular HTTP collector, and **Config > FETCH DATA** never
call the installer.

Administrators can also run the installer directly, or place the binary and
service unit by hand.

### One-click deployment from COPS

1. Make sure the COPS management host has SSH key access to every target node.
2. Go to **Config > Infrastructure > Node exporter** and click the
   **Install Exporter** button.
3. COPS will deploy/upgrade the exporter on the whole inventory in the
   background.

### Minimal manual deployment

1. Copy the current binary to the node:

   ```bash
   sudo cp /opt/COPS/bin/cops-exporter /usr/local/bin/cops-exporter
   sudo chmod 755 /usr/local/bin/cops-exporter
   ```

2. Install the runtime dependency. `ipmitool` is optional — the exporter still reports OS telemetry when local IPMI is unavailable.

   ```bash
   # EL/Fedora
   sudo dnf install -y python3
   # Debian/Ubuntu
   sudo apt-get update && sudo apt-get install -y python3
   ```

3. Create `/etc/systemd/system/cops-exporter.service` on the node. Restrict `COPS_EXPORTER_ALLOW` to the COPS management host CIDRs:

   ```ini
   [Unit]
   Description=COPS node exporter
   After=network.target

   [Service]
   Type=simple
   ExecStart=/usr/local/bin/cops-exporter
   Environment="COPS_EXPORTER_ALLOW=10.0.0.0/8"
   Restart=on-failure
   RestartSec=5

   [Install]
   WantedBy=multi-user.target
   ```

4. If the node will accept Slurm drain/resume or SEL clear actions, write a shared token:

   ```bash
   sudo mkdir -p /etc/cops-hpc-ops
   sudo install -m 600 /dev/null /etc/cops-hpc-ops/exporter.token
   echo '<SHARED_TOKEN>' | sudo tee /etc/cops-hpc-ops/exporter.token >/dev/null
   ```

5. Open the exporter port (default `3835/tcp`) in the node firewall and start the service:

   ```bash
   sudo firewall-cmd --permanent --add-port=3835/tcp  # or equivalent for the site firewall
   sudo systemctl daemon-reload
   sudo systemctl enable --now cops-exporter.service
   ```

6. Verify the endpoint from the management host:

   ```bash
   curl -s http://<node>:3835/api/v1/health
   ```

The [API migration guide](api-migration.md) documents the structured exporter endpoints and the action token.

## Frontend HTTPS and tunnel

1. Constrain the reverse-tunnel key on the frontend with no agent/X11/PTY and
   only the required forwarding permissions.
2. Configure the management unit to initiate loopback remote forwards for
   Shiny and any enabled console upstreams.
3. Copy `deploy/nginx/cops-ssl.conf` to a site-owned template and replace
   `cops.example.edu` and certificate paths.
4. Create the shared proxy-secret include with restrictive permissions.
5. Run `nginx -t`, reload Nginx, and confirm TCP 80 redirects while TCP 443
   serves the application and upgrades WebSockets.

```bash
curl -I http://<COPS_FND>/
curl -I https://<COPS_FND>/
openssl s_client -connect <COPS_FND>:443 -servername <COPS_FND>
```

Public access to Shiny, websockify, tunnel-loopback ports, config,
source, databases, keys, and internal health endpoints must be denied.

## Initial collection and reports

```bash
sudo /opt/COPS/bin/cops-validate-inventory
sudo /opt/COPS/bin/cops-collect
sudo /opt/COPS/bin/cops-report-prewarm
sudo /opt/COPS/bin/cops-notify status
```

Review collector state and confirm the merged snapshot is valid before opening
the application to users.

## Verification

From the checkout:

```bash
for file in R/*.R app.R; do
  Rscript --vanilla -e "invisible(parse('$file'))"
done
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-rule-engine.R
Rscript --vanilla tests/test-notifications.R
Rscript --vanilla tests/test-custom-rules.R
Rscript --vanilla tests/test-network-tree.R
Rscript --vanilla tests/test-network-flow.R
Rscript --vanilla tests/test-report.R
Rscript --vanilla tests/test-network-report.R
Rscript --vanilla tests/test-docs.R
node --check www/network-topology.js
node --check www/fetch-progress.js
Rscript --vanilla tests/test-https-security.R
Rscript --vanilla tests/test-https-ca-onboarding.R
./bin/cops-sanity-check
```

Then smoke-test password sign-in and forced change, each primary tab, node drawer navigation,
authorized and denied actions, collection progress, topology expansion, rule
test email, report regeneration/open/download, theme persistence, and logout.

## Upgrade and rollback

Before upgrading, back up runtime configuration, databases, PKI,
inventory, and collection state outside the checkout. Record the current
release/commit and run the sanity checker. Apply the reviewed release, restore
the R environment, run migrations/tests, restart services, and smoke
test.

Rollback with a normal git revert or deployment of the last known-good release;
do not use destructive history or filesystem commands on a live data path.

## Related documentation

- [Configuration](configuration.md)
- [Architecture](architecture.md)
- [Security](security.md)
- [Troubleshooting](troubleshooting.md)
- [Public Release Checklist](public-release-checklist.md)
