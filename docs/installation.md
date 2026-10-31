# Installation

> [← Back to README](../README.md)

This is the reference deployment model for the current API-first COPS runtime. Adapt identity, PKI, firewall, package, and service-account details to site policy and validate in an isolated environment before production use.

See [Data Acquisition and Command Execution](data-acquisition.md) for the transport model.

## Deployment topology

| Layer | Required behavior |
|---|---|
| Frontend | Nginx terminates HTTPS/WebSockets and receives the constrained reverse tunnel; no collectors or infrastructure commands |
| Management | R/Shiny, orchestration, merge/cache, agent API client, reports, notifications, audit, consoles |
| Managed Linux nodes | Enrolled `cops-agent` reachable from the management host over verified HTTPS (:3835) |
| Slurm head/login hosts | Native `cops-exporter` with local Slurm CLI available |
| Hardware | BMC data collected out-of-band by the management-side FreeIPMI collector — the management host needs network routes to BMC subnets; the agent runs no IPMI |

Normal node/Slurm telemetry does **not** require passwordless SSH to every managed host. SSH is required only for workflows that intentionally use it: interactive terminals, administrator bootstrap/exporter installation, reverse tunnel setup, custom remote rules, and explicit legacy fallback.

## Management-host prerequisites

Typical requirements include:

- enterprise Linux 8/9 family or another tested Linux distribution;
- R 4.3.3 or newer and packages restored from `renv.lock`;
- `curl`;
- Python 3 (stdlib only) for `bin/cops-api`, `bin/cops-collect-http`, and related helpers; GNU FreeIPMI ≥ 1.6 on the management host for out-of-band BMC collection (`bmc-info`, `ipmi-sensors`, `ipmi-fru`, `ipmi-sel`, `ipmi-chassis`, `ipmi-dcmi`, `ipmipower`, `ipmiconsole`);
- OpenSSH client + `tmux` for explicit console/bootstrap/tunnel workflows;
- GNU Parallel/pdsh only for retained legacy/administrative paths;
- report toolchain where reports are enabled;
- local sendmail-compatible command where email is enabled;
- network routes to exporter hosts and BMC subnets.

Example RHEL-family package baseline:

```bash
sudo dnf install -y R R-devel git gcc gcc-c++ make \
  freeipmi parallel openssh-clients tmux curl jq openssl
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

## Appliance ISO image

`bin/cops-iso-build` produces a bootable enterprise-Linux-9 installer ISO
that turns a bare machine into a COPS appliance: the OS installs minimal,
the application payload lands under `/opt/COPS`, and the machine boots
into `SETUP_REQUIRED` — the browser-based setup wizard finishes the
deployment. This is an alternative to the manual `git clone` install
below; everything after `SETUP_REQUIRED` is identical.

### Build prerequisites

On the build host (enterprise Linux 9 family recommended):

- **Remaster tool** — one of:
  - `lorax` (`mkksiso`, preferred: it edits the base image's own boot
    config instead of reconstructing bootloader flags) — `dnf install lorax`;
  - or `xorriso` (provides `xorrisofs` + `osirrox` extraction — no loop
    mount or root needed) — `dnf install xorriso`.
- `isohybrid` (`syslinux`), `tar`, `sha256sum`, `python3`, `rsync`, `git`.
- **Base image**: a pinned Rocky Linux 9 x86_64 DVD ISO
  (`Rocky-9.x-x86_64-dvd.iso`). Pin the exact upstream build and its
  published SHA-256; pass it via `--base-sha256` so the build verifies
  the base before remastering and records the digest in the manifest.

```bash
# Stage-only: prove what a build ships without a base ISO.
bin/cops-iso-build --stage-only

# Full build: pinned base + verified digest.
bin/cops-iso-build --clean \
  --base /path/to/Rocky-9.x-x86_64-dvd.iso \
  --base-sha256 <published-digest>
```

`--clean` stages `git archive HEAD` — installer files come from the same
archive, so uncommitted worktree edits cannot leak into a clean build.
Without `--clean` the live worktree ships (dev builds), and the manifest
records `dirty_worktree` plus the untracked/uncommitted file lists, so a
dev build is always attributable.

### Payload and provenance

The payload is pruned to an explicit allowlist of distributable paths
(application source + product defaults only) and then content-scanned:
live site data (`config/site.yml`, `config/racks.csv`,
`config/node_hosts.json`, `config/rack_pdus.csv`, `migration/`,
`tests/*/results`), private keys, and credential literals **fail the
build**. `config/site.template.yml` ships in place of `site.yml` and is
materialized on the appliance by `bin/cops-first-install`.

Outputs land in `dist/`:

```text
COPS-Appliance-<ver>-x86_64.iso          # remastered installer
COPS-Appliance-<ver>-x86_64.manifest.json# commit, dirty/untracked lists, payload+base digests
cops-payload-<ver>.tar.gz                # the sealed payload (also inside the ISO)
SHA256SUMS                               # covers exactly the delivered artifacts — sha256sum -c verifies
```

### Boot and install

The output ISO is BIOS+UEFI hybrid (`isohybrid --uefi`). **Secure Boot is
not claimed or verified** — use firmware setup to disable Secure Boot or
enroll site keys; do not assert otherwise.

The kickstart deliberately stops at the storage hub — the operator
confirms the target disk, nothing is wiped silently. The system installs
SELinux-enforcing with the firewall permitting `ssh` and `https`; `root`
is locked and a `cops-setup` wheel account is created with a per-install
random password that is printed **once** to the installer console and
**once** to `/dev/console` at first boot — never to a file, the journal,
or `/etc/issue`.

Kickstart `%post --nochroot` runs `post-install.sh /mnt/sysroot` from the
install media: it unpacks `cops-payload.tar.gz`, installs any bundled
`cops-rpms/` set (must be a complete dependency closure — `--nodeps` is
never used and a failed RPM/R install is fatal), untars the vendored
`r-library.tar.gz` onto `/usr/lib64/R/library`, creates the `cops`
service account, enables the two setup units, writes `SETUP_REQUIRED`,
and stages the one-time console credential. Before finishing it runs a
**dependency preflight**: every required binary and R package is
verified in the target; a repo `dnf install` runs as best-effort for
anything missing; and any still-missing dependency aborts the install
naming exactly what is absent (`cops-iso-deps --all` fixes the media).

### Media dependencies — `packaging/iso/deps.txt`

`deps.txt` is the single source of truth for appliance dependencies,
split into three groups:

| Group | Source | Contents |
|---|---|---|
| `dvd:` | ks.cfg `%packages` — must resolve on the EL9 DVD (BaseOS + AppStream) | git, jq, tmux, net-snmp-utils, openssh-clients, logrotate, chrony, tar, gzip, openssl, curl, sqlite, python3, rsync, iproute, sudo, firewalld, shadow-utils, passwd |
| `rpm:` | `cops-rpms/` bundle on the media — packages **not** on the DVD (EPEL) | R-core, freeipmi, python3-websockify, novnc (+ full transitive closure) |
| `rlib:` | `r-library.tar.gz` on the media — CRAN packages with no RPM build | shiny, DBI, RSQLite, jsonlite, ggplot2, dplyr, data.table, processx, sodium, openssl, knitr, ipaddress, scico, viridisLite, colorspace, htmltools |

Populate the two bundles on a **networked staging host matching the
target releasever** (EL9 DVD work needs EL9 + EPEL):

```bash
bin/cops-iso-deps --all        # fetch cops-rpms/ + build r-library.tar.gz
bin/cops-iso-deps --check      # verify the bundle covers deps.txt
bin/cops-iso-deps --releasever 9 --cran https://cran.example.org --all
```

`--check` is what release verification runs — it fails loudly listing
every manifest entry the bundle does not cover. `rpms/` and
`r-library.tar.gz` are gitignored build inputs, never committed.

### First boot

`cops-first-boot.service` (gated on `SETUP_REQUIRED`):

1. prints the `cops-setup` console password to `/dev/console` once and
   deletes its staged file;
2. runs `bin/cops-first-install --skip-services` — materializes
   directories, the `cops` account, fresh **agent CA** + **management
   CA**, a setup-UI TLS leaf signed by the management CA, service tokens,
   databases, `config/site.yml` from the template, and `setup.json`
   (`state: UNCONFIGURED`, one-time setup token `cst-…`, SHA-256 stored
   only, 24h expiry). Phases record markers under
   `/var/lib/cops-ops-state/phases/` — a failed boot retries only the
   unfinished phases and existing trust material is preserved
   (`--fresh` forces a full re-run; CA private keys are still kept);
3. serves the setup wizard Shiny on **127.0.0.1:3838 only** — the
   external path is `cops-setup-tls.service`, a Python-stdlib TLS
   terminator on `https://<mgmt-ip>:443` proxying to the loopback
   wizard. The wizard Shiny runs as root for now — the same privilege as
   the production `cops-hpc-ops-shiny` unit
   (`docs/privilege-separation.md`); TLS plus the one-time token are the
   boundary, and the privileged setup listener is a documented
   known-limitation that retires with `SETUP_REQUIRED`.

Browse to `https://<appliance-ip>/` — the token-gated setup wizard
collects site identity, administrators, inventory, credentials, and
integration settings.

### Activation

Wizard completion (or an operator) runs:

```bash
bin/cops-setup-activate --role standalone
```

which installs all `deploy/systemd` units, enables+starts the standalone
set (`api`, `shiny`, `refresh`, `audit-tailer`, `notify-worker.timer`,
`weekly-report.timer`, `websockify` when present, `tunnel` only when a
real frontend is configured), verifies `is-active`, locks `cops-setup`,
marks `setup.json` `state=READY` (burning the token hash), removes
`SETUP_REQUIRED`, and stamps `phases/.activate-done`. Any required
failure exits non-zero. Roles `mgmt`/`frontend`/`cluster` install units
but report service wiring as **NOT IMPLEMENTED** and keep
`SETUP_REQUIRED` (exit 3).

### Troubleshooting

| Symptom | Where to look |
|---|---|
| `%post` failed | `/var/log/cops-install.log` on the installed system (the `--log` target); `--erroronfail` aborts the install rather than shipping a partial appliance |
| No R runtime / missing deps | the preflight names every missing binary and R package — rebuild media with `bin/cops-iso-deps --all` on a networked staging host, or give the target network repos; the install is intentionally fatal |
| First boot stuck | `journalctl -u cops-first-boot` + `/var/log/cops-hpc-ops/first-boot.log`; unfinished phases resume on the next boot |
| Lost setup token | `bin/cops-setup reopen` (root) mints a fresh one — the raw token is never stored |
| Re-run install from scratch | `bin/cops-first-install --fresh` re-runs all phases (CA keys preserved; `cops-uninstall --full-reset` to rotate trust) |
| Non-standalone role | wire services manually — `cops-setup-activate` reports the role honestly unimplemented |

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

### Log rotation

The application logs (`audit.log`, `session.log`, poller logs, console helper logs) are append-only and unbounded. Install the shipped logrotate policy so `/var/log` cannot fill:

```bash
cp packaging/logrotate.d/cops-hpc-ops /etc/logrotate.d/cops-hpc-ops
logrotate -d /etc/logrotate.d/cops-hpc-ops   # dry-run verification
```

## BMC credentials

BMC credential files drive both OOB collection and the explicit
control plane. The file is read by `CopsOobProvider`
(`R/services/oob_service.R`) for operator-initiated FreeIPMI actions
(power, SEL list/clear, SOL) and by the OOB collector for read-only
sweeps. Format:

```json
{
  "node_credentials": { "node340": "idrac-default" },
  "profiles": [
    { "id": "idrac-default", "username": "root", "password": "…" }
  ]
}
```

`node_credentials` binds an asset name/alias to a profile id; the profile
carries the BMC account. The file must stay root-only (`0600`). The
provider can be disabled site-wide with `oob_lanplus: false` in
`site.yml` or `COPS_OOB_LANPLUS=0`.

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
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<node>:3835/api/v1/health
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<node>:3835/api/v1/system
```

### Action token

Nodes that accept token-gated POST actions such as Slurm drain/resume or SEL clear require the shared exporter token file:

```bash
sudo install -d -m 0700 /etc/cops-hpc-ops
sudo install -m 0600 /dev/null /etc/cops-hpc-ops/exporter.token
```

The exporter fails closed for action endpoints when no token is configured.

### Operator installation

Node bootstrap is manual operator work: Agent Management → Enrollment
shows ONE tokenless line that fits every node — the management name is
fetched first and the management IP is the in-pipe fallback, so DNS and
no-DNS nodes run the same command:

```bash
{ curl -fsSL http://<mgmt>:3836/cops-agent.sh || curl -fsSL http://<mgmt-ip>:3836/cops-agent.sh; } | sudo bash
```

— with no token, fingerprint, pin, or credential in the URL (nothing
leaks into shell history or proxy logs; no `-k`/`--insecure`).  On a
node whose resolver cannot answer the management name at all the
installer appends ONE tagged `/etc/hosts` record
(`<proven-edge-ip> <names> # cops-agent`) so the name resolves for
post-install consumers; a working resolver is never shadowed and the
running agent keeps the pinned address current.  The script fetched
over the plaintext
bootstrap lane calls `POST /api/v1/bootstrap/begin` itself: the edge
accepts the request on the listener binding (application-side CIDR
policy is retired — upstream network ACLs own source policy), mints a
short-lived
job-scoped bootstrap token into the response body, and the installer
establishes CA trust, switches to HTTPS, claims the token over the
verified channel, installs the pinned wheels, generates the node keypair
locally, exchanges the CSR for a signed certificate, reports stages to
the Jobs journal, auto-detects the node profile from machine facts, and
proves success through the running services' own version APIs.  After
enrollment all traffic is HTTPS/mTLS — HTTP is never an agent transport.
`--migrate` performs the RPM→pip transition on legacy nodes only — it is
never part of a fresh install.  There is no fleet deployment tool —
COPS manages an agent after it is installed/enrolled; it never installs
one by itself.

Normal refresh/FETCH DATA must not install, upgrade, restart, or repair remote agents automatically.

### Served installer integrity

`/cops-agent.sh` (and `/install.sh`) is served from the *published* artifact
`agent-repo/files/install.sh`, never from repository source directly.  The
publisher `bin/cops-repo-publish` stamps the artifact with
`COPS_INSTALLER_GIT_SHA` / `COPS_INSTALLER_SHA256` at render time, writes it
atomically (temp → validate → rename), and the installer logs its build ID on
startup (`[cops-install] installer build <sha>…`).

Consistency is enforced twice:

- **cops-api startup** — `_installer_sync_status()` compares the published
  artifact's embedded SHA256 against the repository source; on mismatch it
  re-publishes once (self-heal).  If it is still out of sync the endpoint
  stays gated.
- **Serve time** — every `GET /cops-agent.sh` re-checks the published hash;
  a stale or missing artifact returns `503 installer_out_of_sync` instead of
  bootstrap code that no longer matches the running COPS revision.

The `release-publish` action (`POST /api/v1/releases/publish`, dispatched
through `bin/cops-collect`) runs `bin/cops-repo-publish` as part of the
normal deployment/update workflow, so publishing is not a manual step.

All installer `curl` invocations use Bash arrays (`CURL_ARGS`,
`CURL_NET[@]`, `RESOLVE_ARGS[@]`, `CA_ARGS[@]`) — no dynamically
concatenated command strings — and every substituted value is
normalized to a canonical single-token string before substitution so a
list value can never split into phantom hostnames.

### Multi-fabric management edge (measured path selection)

When the management host has interfaces on several fabrics (for example
an MTU-1500 onboarding VLAN and an MTU-9000 jumbo management fabric),
the edge name may resolve differently per node — or staleness may leave
an old address in DNS/`/etc/hosts`.  The installer does **not** trust a
single resolved address:

1. Every A record for the edge name (plus the arrival-IP hint) is
   TCP-probed through every eligible local interface — real
   `connect()` calls bound to each candidate source address.
2. There is no application-side interface/CIDR allowlist — any up,
   non-loopback interface is eligible, including fabric NICs
   (InfiniBand-class devices, which commonly carry the fastest route to
   the edge).  Upstream network policy owns source restrictions.
3. Ranking is deterministic: the proven/pinned address first, then
   lowest connect latency, then a stable interface/address tie-break —
   never DNS answer order.
4. The proven edge IP is then pinned for the *whole* install via
   per-request `curl --resolve` (fetch → begin → claim → wheels →
   enrollment), so begin and claim can never land on different fabrics
   — the cause of `bootstrap claim FAILED — edge unreachable` after a
   successful `begin`.  The pip index uses the proven IP literal (the
   edge certificate carries IP SANs).
5. The proven path is persisted as `edge_ip:` in
   `/etc/cops-agent/agent.yml`; the running agent re-probes each
   heartbeat and re-pins a live path if the saved one dies.

`begin`/`claim` retry transport failures a bounded number of times and
report `edge_unreachable` distinctly from `bootstrap_network_denied`
(HTTP 403 — a refused source; today that can only come from upstream
policy outside the app).

**Operator note:** if fleet `/etc/hosts` files or DNS still pin the
management name to a retired fabric address, probing cannot manufacture
a route to an address that does not answer — fix the stale records.
The selector only chooses among addresses that actually respond.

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
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<head>:3835/slurm
curl -sS --cacert /etc/cops-hpc-ops/agent-ca/ca.crt --cert /etc/cops-hpc-ops/agent-ca/cops-mgmt.crt --key /etc/cops-hpc-ops/agent-ca/cops-mgmt.key https://<head>:3835/api/v1/slurm/health
```

No passwordless SSH to the head is required for normal Slurm collection/actions.

## Interactive SSH and legacy fallback

If interactive SSH terminals are enabled, configure SSH key access according to site policy and keep host-key verification enabled.

If the site intentionally needs the legacy collector during exporter rollout, configure it explicitly. Never rely on an undocumented silent fallback.

There are no collection-transport migration controls: managed-node telemetry
is the verified-HTTPS Target Agent API only.  `COPS_USE_HTTP_COLLECTOR` and
`COPS_LEGACY_SSH_FALLBACK` are deleted, and `cops-collect --ssh`/`--ipmi`
exit with a retirement error.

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

![Browser -> COPS_FND:443](infographics/installation-browser-cops_fnd-443-3.svg)

Restrict exporter access to the management host/network. Do not expose exporter action endpoints broadly.

## Clean-slate deployment tools

First-time and lifecycle operations are handled by root-only tools under
`bin/`:

- **`bin/cops-first-install`** — scaffolds a clean-slate deployment:
  required directories, fresh CA/trust state, auth database, setup state,
  and prints a one-time **setup token** (to `/dev/console` + interactive
  stdout only — never a file).  The raw token is never stored —
  only its SHA-256 lands in `site$setup_state_file`
  (`COPS_SETUP_STATE_FILE`, default `/var/lib/cops-ops-state/setup.json`).
  Phases are resumable via markers under
  `/var/lib/cops-ops-state/phases/`; existing trust material is preserved
  on re-run, and `--fresh` forces a full re-run.
- **`bin/cops-setup-activate --role <role>`** — retires bootstrap mode:
  installs/enables/starts the role's services, locks `cops-setup`, marks
  setup `READY`, and removes `SETUP_REQUIRED`.  `standalone` is fully
  wired; other roles install units and honestly report unimplemented
  wiring.
- **`bin/cops-setup-tls`** — Python-stdlib TLS terminator used during the
  appliance setup window (HTTPS `:443` → wizard on `127.0.0.1:3838`,
  cert signed by the management CA).
- **First-run setup wizard** — while the setup state marks the deployment
  incomplete, the app renders a token-gated nine-step wizard instead of the
  login page: site identity, management hostname/IP,
  administrator bootstrap (API-first `auth-setup-bootstrap`, issues a
  temporary password once in-band, forced change at first sign-in), rack
  inventory import (normalize/repair preview with keep/repair/quarantine
  counts), SNMP credentials, BMC credential profiles, Slurm clusters,
  email/notifications, and final validation.  Completion is one-way and
  burns the token.
- **`bin/cops-setup reopen`** — root-only maintenance command that marks
  the deployment incomplete again and mints a fresh one-time setup token.
- **`bin/cops-inventory-import`** — normalizes an operator-supplied
  inventory CSV into canonical `racks.csv` rows.  Deterministic issues are
  repaired (`REPAIR`), already-canonical rows are `KEEP`, ambiguous rows
  are preserved in a quarantine report — unknown hardware identity or
  placement is never guessed.
- **`bin/cops-inventory-migrate profiles`** — one-time canonical profile
  migration for `racks.csv`.  `--check` prints a dry-run report;
  `--apply` normalizes legacy tokens (`login`→`cluster-login`,
  `headnode`→`cluster-head`, `switch`→`network`, `compute`→`cpu`,
  `verticalpdu`→`pdu`, `rack-pdu`→`rack_pdu`, …) through the registry and
  resolves legacy `infrastructure` rows from authoritative evidence
  (`snmp_assets.csv` device class, `rack_pdus.csv` bay bindings, registry
  `physical_profile`, bay-shaped RU).  Ambiguous rows are preserved and
  flagged for operator review — never guessed, never dropped.  Runs
  through the locked/atomic `cops_inventory_mutate()` path, is
  idempotent, and refuses to apply to anything but the canonical
  inventory file.
- **`bin/cops-reachability-snapshot`** — captures registry/SNMP evidence
  and writes a reachable-only desired-state inventory plus an excluded
  asset report for unreachable or ambiguous assets.
- **`bin/cops-deployment-backup`** — creates and verifies a rollback backup
  under `/var/backups/cops/<backup_id>/`.  Every absolute source preserves
  its full path under `files/` (`/etc/cops-hpc-ops/ca` →
  `files/etc/cops-hpc-ops/ca` — no basename flattening).  The repository is
  preserved twice: a self-contained `git/cops.bundle` (offline rollback, no
  GitHub dependency) plus `repository-worktree.tar` for uncommitted and
  untracked work, with `meta/untracked-files.txt` proving coverage.  Live
  SQLite databases are snapshotted through the online-backup API (a plain
  `cp` races WAL churn and produces inconsistent copies).  Each source gets
  a per-item outcome (`copied`/`absent`/`optional_absent`/`failed`) in
  `backup-report.json`; any failed required source, missing trust material,
  manifest mismatch, or failed **restore rehearsal**
  (`cops-deployment-backup rehearse <dir>` — shape/hash/bundle/racks/
  SQLite/cert checks into a temporary root) makes `rollback_ready=false`.
- **`bin/cops-uninstall`** — gated removal with cumulative modes:
  `--application-only` (stop services + remove `$COPS_BASE`, preserving all
  runtime state, DBs, credentials and trust), `--purge-runtime` (adds
  runtime state/caches/jobs/logs), and `--full-reset` (adds trust material,
  config, credentials and unit files).  The deletion scope comes from one
  shared manifest, `bin/cops-deployment-paths`, which the backup plan also
  uses — every full-reset target is proven covered.  All removal targets
  are canonicalized with `realpath` and asserted against the manifest: the
  backup root, its ancestors, and generic roots can never be deleted, and
  the verified backup archive always survives.  `--full-reset` additionally
  requires `--backup-id` pointing at a `rollback_ready=true` backup whose
  manifest re-verifies, plus the interactively typed phrase
  `DELETE COPS DEPLOYMENT` — `--yes`, CI and environment variables cannot
  bypass it.  `--dry-run` prints the exact plan noninteractively.

BMC credential profiles are administered in the UI under
**Config → Infrastructure → BMC Credentials** (also embedded in the setup
wizard): list/add/edit/remove profiles and bind asset names to profile
ids.  The store is root-only `0600`; passwords are write-only — never
displayed, logged, or passed on command lines.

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
- node agent hardware reads (`/api/v1/hardware/*`, OS-native) plus a management-side OOB FreeIPMI sweep against a bound BMC;
- one authorized and one denied action;
- snapshot merge/publication;
- notification/report workflows;
- interactive SSH/SOL only if those features are enabled.

## SNMP

Infrastructure devices (switches, PDUs, UPSs, environmental) are polled by `bin/cops-snmp-poll`. To enable it: declare each device in `snmp_assets.csv` (see `config/snmp_assets.example.csv`) with a device class, vendor profile, and `snmp_credential_ref`; place the referenced community/SNMPv3 material in `site$snmp_creds_file` (`COPS_SNMP_CREDS_FILE`, default `/etc/cops-hpc-ops/snmp_creds.json`, root-only `0600` — template in `config/snmp_creds.example.json`); and permit the management host's read-only SNMP access on the devices. Credentials never enter rack CSVs, argv, logs, or the browser. `./bin/cops-sanity-check` reports `<ref> configured` and profile/tool readiness without printing secret material.

## High availability

For multi-node active/standby failover with a floating service address
see [High Availability](ha.md). The HA election daemon
(`bin/cops-ha-agent`), state replicator (`bin/cops-ha-sync`), and the
`cops-ha-*` systemd units ship in this repository — HA itself is
configured via the `ha_*` keys in `config/site.yml` after
`bin/cops-ha-bootstrap` wires the sync key on every member.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Architecture](architecture.md)
- [Collectors](collectors.md)
- [Configuration](configuration.md)
- [API-First Migration](api-migration.md)
- [High Availability](ha.md)
- [Security](security.md)
- [Troubleshooting](troubleshooting.md)
