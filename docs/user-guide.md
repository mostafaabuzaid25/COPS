# COPS User Guide

> **Audience:** operators, system administrators, and developers working on the
> Cluster Operations Platform & Services (COPS) R/Shiny HPC dashboard.

This guide complements the detailed docs in `docs/` and the operational notes in
`AGENTS.md`. It is organized by role so you can skip to the sections relevant to
your work.

---

## Table of Contents

- [Operator Guide](#operator-guide)
  - [Login and TOTP](#login-and-totp)
  - [Rack Navigation and Node Drawer](#rack-navigation-and-node-drawer)
  - [Views and Alerts](#views-and-alerts)
  - [Report Generation](#report-generation)
  - [Basic Troubleshooting](#basic-troubleshooting)
- [Administrator Guide](#administrator-guide)
  - [Rack Configuration](#rack-configuration)
  - [Host and BMC Configuration](#host-and-bmc-configuration)
  - [SSH Setup and Management Node Responsibilities](#ssh-setup-and-management-node-responsibilities)
  - [Slurm Configuration](#slurm-configuration)
  - [Authentication and Superuser Configuration](#authentication-and-superuser-configuration)
  - [Sanity Checker](#sanity-checker)
  - [Collection Cycle](#collection-cycle)
  - [SEL Archive and Clear Workflow](#sel-archive-and-clear-workflow)
  - [Backup, Restore, Upgrade, and Troubleshooting](#backup-restore-upgrade-and-troubleshooting)
- [Developer Guide](#developer-guide)
  - [Repository Layout](#repository-layout)
  - [Syntax Checks and Tests](#syntax-checks-and-tests)
  - [Development vs Production Runtime](#development-vs-production-runtime)
  - [Git Workflow](#git-workflow)
  - [GitHub and GitLab Dual Remote](#github-and-gitlab-dual-remote)
  - [Adding Documentation to the Config Tab](#adding-documentation-to-the-config-tab)
  - [Hotfix and Rollback Procedure](#hotfix-and-rollback-procedure)

---

## Operator Guide

### Login and TOTP

COPS uses Linux identity + TOTP (RFC 6238) for authentication.

1. Open the official frontend at `http://kslpower.utech.case.edu:3838/`.
2. Enter your **Linux username** (for example, `mxa1026`) and the current
   6-digit TOTP code.
3. On first access, an administrator must have set your state to `ALLOWED` in
   the **Users & Access** tab.

#### First-Time TOTP Enrollment

1. Ask an admin to add you on **Config > Users & Access**.
2. From the login screen, choose **Set up authenticator**.
3. Enter your Linux username. COPS will email a short enrollment token to
   `username@case.edu`.
4. Enter the enrollment token, scan the QR code with your authenticator app,
   then confirm the first 6-digit code.

> Enrollment tokens are short-lived (default 10 minutes, configurable in
> `config/auth.yml`). If one expires, request a fresh enrollment from an admin.

#### Resetting TOTP

If you lose your authenticator device or the codes stop working:

1. Contact a COPS administrator.
2. The admin will revoke your existing TOTP enrollment from **Users & Access**.
3. Re-enroll using the first-time flow above.

### Rack Navigation and Node Drawer

The **Racks** tab is the default operational view.

- Each row represents one physical 42U rack.
- Rack units are drawn top-down (RU 42 at the top, RU 1 at the bottom).
- Nodes are colored by **hardware type** (GPU, CPU, SMP, head node, storage,
  network, etc.) and show a **cluster badge** and a **state badge**.
- Click any node to open the **Node Drawer** with detailed tabs.

The state badge combines power and Slurm state into a single effective color:

| Color / Badge | Meaning |
|---|---|
| Green | Healthy / IDLE / powered on |
| Blue | MIXED / ALLOCATED / active |
| Yellow / Brown | DRAIN / DRAINING / DRAINED |
| Red | DOWN / CRITICAL |
| Dark / Grey | Powered off or no telemetry |

Hover over a slot to see hostname, RU, cluster, and quick health summary.

### Views and Alerts

#### Node Drawer Tabs

When you click a node, the drawer opens with context-aware tabs:

| Tab | Content |
|---|---|
| **Overview** | Status, health summary, power/thermal, CPU and memory utilization, GPU summary, location. |
| **CPU** | CPU model, core count, package-level live utilization, frequency, temperature. |
| **Memory** | Total, available, and used memory; DIMM-level detail when available. |
| **GPU** | Per-GPU diagrams, utilization, memory, temperature, power, fan speed, clocks, P-state. CPU-only nodes show "CPU NODE." |
| **Network** | Discovered interfaces, IPs, subnets, routes, LLDP neighbors, and health findings. |
| **Sensors** | BMC SDR temperatures, fans, voltages, and power draw with source labels. |
| **SEL** | System Event Log entries, severity counts, refresh and CSV export. |
| **Alerts / Health** | Banner alerts in the app bar warn of stale data, unreachable collectors, duplicate IPs, or critical SEL events. |

#### Per-Core CPU

The topology detail callout renders a live per-physical-core heat map. Colors
show utilization; values are sampled over two one-second `/proc/stat` snapshots
on the target node. SMT threads are aggregated to the physical core. Core
frequency and package temperature are shown alongside the map.

### Report Generation

COPS can produce two kinds of reports from the current snapshot:

1. **Rack Layout PDF** — On the **Racks** tab, click **Export PDF** or **Export
   B/W** to download a printable rack diagram. The PDF shows rack/RU layout,
   node labels, cluster badges, and a mode-aware legend (Slurm state, health, or
   power state).
2. **Network Topology Report** — On the **Network Topology** tab, click
   **Report** to download a text summary of subnets, interfaces, routes,
   VLANs, gateways, BMC addresses, LLDP neighbors, and health findings.

> There is no single automatic "Data Center Report" that bundles every view.
> Use the rack PDF and network report together to document the current state of
> the data center.

### Basic Troubleshooting

| Symptom | What to check |
|---|---|
| Login rejected with "invalid TOTP" | Clock skew on your device; re-enroll if needed. |
| Blank rack view or "Rack layout not configured" | Verify `config/racks.csv` exists and has the required columns. |
| Node shows "NOT IN SNAPSHOT" | The node may be powered off, BMC unreachable, or removed from Slurm. See `docs/troubleshooting.md`. |
| "STALE" badge in the app bar | `ksl-hpc-ops-refresh.service` may be stopped or a collector may be stuck. Check `journalctl -u ksl-hpc-ops-refresh`. |
| GPU tab missing on a GPU node | Node may be powered off, SSH unreachable, or Slurm `Gres` does not advertise GPUs. |
| SEL shows old events | Click **Refresh** in the SEL tab to pull a fresh bounded window, or ask an admin to run `bin/ksl-sel-live`. |

For more detail, see:

- [`docs/troubleshooting.md`](troubleshooting.md)
- [`AGENTS.md`](../AGENTS.md)

---

## Administrator Guide

### Rack Configuration

The physical rack layout is defined in the rack inventory CSV. The live path is
controlled by the `KSL_RACKS` environment variable (default:
`/opt/ksl-hpc-ops/config/racks.csv`).

```csv
hostname,rack,ru,height,cluster,high_bw,low_bw,type,bmc_ip,bmc_user,bmc_check
comp349,KH20,22,2,markov,compt349,comp349,GPU,192.168.180.72,root,yes
node002,KH20,20,1,markov03,node002t,node002,CPU,192.168.177.201,root,yes
```

#### Required columns

| Column | Meaning |
|---|---|
| `hostname` | **Legacy** node name (must match `config/bmc_map.txt`). |
| `rack` | Rack name, e.g., `KH20`. |
| `ru` | Rack-unit position (top of the node). |
| `height` | Height in U. Must be exact for correct drawing. |
| `cluster` | Internal cluster name from `clusters.json`. |

#### Optional but important columns

| Column | Meaning |
|---|---|
| `high_bw` | Slurm / high-bandwidth target name (the `t`-suffixed form). |
| `low_bw` | Legacy target name (no trailing `t`). |
| `type` | `GPU`, `CPU`, `SMP`, `HEADNODE`, `STORAGE`, `SWITCH`, `PDU`, etc. |
| `bmc_ip` | BMC IPv4 address. A valid IP makes the row a collection target. |
| `bmc_user` | BMC username. |
| `bmc_check` | Filled in by the collector (`lanplus`, `inband`, `-`). |

#### Editing the layout

You can edit the CSV directly or use the **Config > Infrastructure > Inventory**
section in the UI:

- **Edit** a single row in the table.
- **Remove** a row.
- **Bulk replace** by pasting the full CSV content.
- After editing, click **Apply Inventory**.

> The refresh service can update `racks.csv` automatically when the collector
> learns new routing facts. Always review `git status` before committing changes
> to this file.

### Host and BMC Configuration

#### BMC map (`config/bmc_map.txt`)

This file maps **legacy** hostnames to BMC IP addresses. It is keyed by the
legacy name (e.g., `comp349`), not the Slurm name (`compt349`).

```text
comp349:192.168.180.72
comp350:192.168.180.73
```

The map is used for:

- IPMI power control
- SOL console activation
- BMC credential profile lookup during collection

#### BMC credentials (`KSL_BMC_CREDS`)

BMC credentials live in a root-only file outside the repository.

```bash
/etc/ksl-hpc/bmc_creds.json   # default
```

Requirements:

- Mode `0600`, owned by `root`.
- Contains username/password profiles.
- Never checked into git.
- Referenced by `clusters.json` (`ipmi.creds_file`).

Passwords are exported as `IPMI_PASSWORD` and consumed by `ipmitool -E`. Never
use `ipmitool -P`, because it exposes the password in `ps`.

### SSH Setup and Management Node Responsibilities

COPS runs all collection and control commands from the management host
`hpcmgmt1`. `hpcmgmt1` must be able to reach:

- **BMC subnets** for local `ipmitool -I lanplus`.
- **Compute nodes** via `ssh`/`pdsh`.
- **Slurm head nodes** via passwordless SSH.

#### Required SSH keys

Generate a dedicated key on `hpcmgmt1`:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_cops -N ""
ssh-copy-id -i ~/.ssh/id_cops.pub root@markov01
ssh-copy-id -i ~/.ssh/id_cops.pub root@hpc11
ssh-copy-id -i ~/.ssh/id_cops.pub root@hpcmaster1
```

For compute nodes, COPS uses `StrictHostKeyChecking=accept-new` so reimaged
nodes are re-enrolled automatically. `hpcmgmt1` pre-cleans stale host keys
before each SSH sweep.

#### Management node responsibilities

| Service | Responsibility |
|---|---|
| `ksl-hpc-ops-shiny.service` | Runs the Shiny app bound to `127.0.0.1:3838`. |
| `ksl-hpc-ops-refresh.service` | Background collection loop (`bin/ksl-refresh`). |
| `ksl-hpc-ops-tunnel.service` | Reverse SSH tunnel to `kslpower`. |
| `ksl-hpc-ops-websockify.service` | NoVNC/WebSocket proxy for detachable consoles. |
| `ksl-hpc-ops-audit-tailer.service` | Formats the audit log into the journal. |

The frontend `kslpower` only runs nginx and the tunnel endpoint; it does **not**
run collectors, hold credentials, or act as a jump host.

### Slurm Configuration

The live cluster configuration is at the path set by `KSL_CLUSTERS_CONFIG`
(default: `/etc/ksl-hpc/clusters/clusters.json`). The repo file at
`config/clusters.json` is a template.

```json
{
  "clusters": [
    {
      "name": "markov",
      "public_name": "MARKOV",
      "head_node": "markov01",
      "ssh_user": "root",
      "scheduler": "slurm",
      "enabled": true,
      "color": "#A6C8FF"
    }
  ],
  "ipmi": {
    "creds_file": "/etc/ksl-hpc/bmc_creds.json",
    "interface": "lanplus",
    "timeout_s": 10,
    "max_workers": 64
  },
  "ssh": {
    "max_workers": 64
  },
  "bmc_map_file": "/opt/ksl-hpc-ops/config/bmc_map.txt"
}
```

You can add, edit, or remove clusters from **Config > Infrastructure >
Clusters**. Changes take effect on the next collection cycle.

### Authentication and Superuser Configuration

Authentication behavior is controlled by `config/auth.yml` and the capability
map in `config/permissions.yml`. Runtime secrets live outside git under
`/etc/cops-auth/` and `/var/lib/cops-auth/`.

#### Key files

| File | Purpose |
|---|---|
| `config/auth.yml` | Domain, TOTP settings, session timeouts, storage paths, superuser list. |
| `config/permissions.yml` | Maps Linux groups to COPS capabilities. |
| `/etc/cops-auth/master.key` | libsodium master key for encrypting TOTP secrets. Mode `0600`. |
| `/var/lib/cops-auth/auth.sqlite` | User access, TOTP, sessions, enrollment tokens, audit log. |
| `/var/lib/cops-auth/control/auth-mode.json` | Auth mode: `NORMAL` or `MAINTENANCE`. |

#### Bootstrap superusers

The `superusers` list in `config/auth.yml` grants admin access immediately:

```yaml
permissions:
  superusers:
    - mxa1026
```

You can also seed allowed users at first start with the environment variable:

```bash
COPS_BOOTSTRAP_ADMINS=root,mxa1026
```

#### Maintenance mode

To lock out normal users during identity-provider work:

```bash
sudo /opt/ksl-hpc-ops/bin/cops-authctl maintenance --reason "SSSD upgrade" --expires-in 60m
sudo /opt/ksl-hpc-ops/bin/cops-authctl normal --reason "SSSD upgrade complete"
```

Invalid or unreadable auth control files put the app into `LOCKDOWN`.

#### Capabilities

`config/permissions.yml` assigns capabilities to Linux groups. Examples:

| Group | Capabilities |
|---|---|
| `cops-viewer` | Read all views. |
| `cops-operator` | Viewer + drain/resume and collection run. |
| `cops-power` | BMC power and SOL console. |
| `cops-admin` | All capabilities (`"*"`). |

The effective role is derived from the user's Linux group membership; UI
visibility alone is not authorization.

### Sanity Checker

`bin/cops-sanity-check` is a read-only R script that verifies repository,
security, configuration, services, ports, and connectivity.

```bash
cd /opt/ksl-hpc-ops
./bin/cops-sanity-check
```

Exit codes:

| Exit code | Meaning |
|---|---|
| `0` | Overall PASS |
| `1` | Overall WARN (no FAIL) |
| `2` | Overall FAIL |

Run it before and after deployments, upgrades, or configuration changes. It is
also referenced in `AGENTS.md`.

### Collection Cycle

The collection pipeline is driven by `bin/ksl-refresh` and `bin/ksl-collect`.

#### `ksl-refresh`

`bin/ksl-refresh` is the background loop run by `ksl-hpc-ops-refresh.service`.
It performs two cycles:

1. **Fast cycle** — Slurm/jobs collection every `KSL_REFRESH_INTERVAL` seconds
   (default 20).
2. **Full cycle** — IPMI + SSH collection every `KSL_FULL_REFRESH_INTERVAL`
   seconds (default 900).

The loop uses `flock` and respects interactive requests so user-triggered fetches
are not starved.

#### `ksl-collect`

Use `bin/ksl-collect` for one-shot or targeted collection:

```bash
/opt/ksl-hpc-ops/bin/ksl-collect --all --force
/opt/ksl-hpc-ops/bin/ksl-collect --slurm --force
/opt/ksl-hpc-ops/bin/ksl-collect --ipmi --ssh --force
```

Collection sources:

| Source | Path | Output |
|---|---|---|
| IPMI | `hpcmgmt1` → local `ipmitool -I lanplus` | `/etc/ksl-hpc-ops/collection/ipmi/` |
| SSH | `hpcmgmt1` → `pdsh`/`ssh` | `/etc/ksl-hpc-ops/collection/ssh/` |
| Slurm | `hpcmgmt1` → SSH → head node | `/etc/ksl-hpc-ops/collection/slurm/<cluster>/` |

After collection, `ksl_merge_collection()` produces:

- `/etc/ksl-hpc-ops/collection/nodes/<hostname>.json`
- `/etc/ksl-hpc-ops/collection/merged/all.json`

The Shiny frontend only reads the merged cache and never runs infrastructure
commands directly.

### SEL Archive and Clear Workflow

> `bin/cops-sel-archive` is **not yet present**. The workflow below documents
> the intended procedure once it is added; until then, use `bin/ksl-sel-live`
> for live SEL collection and clear the SEL manually through the UI or `pdsh`.

The intended archive/clear workflow is:

1. **Collect** the current SEL for the node(s) you intend to clear.
   - Use the **Refresh** button in the node drawer's SEL tab, or
   - Run `/opt/ksl-hpc-ops/bin/ksl-sel-live` to update the entire snapshot.
2. **Archive** the SEL before clearing.
   - `bin/cops-sel-archive` will write a timestamped JSON copy to
     `/var/lib/cops/sel-archive/<node>_YYYYMMDD_HHMMSS.json`.
3. **Clear** the SEL.
   - Admin users can click **Clear SEL** in the node drawer, or
   - Run `bin/ksl-sel-live --clear` to clear SEL across all reachable nodes
     and then recollect.
4. **Verify** the archive exists and the snapshot shows zero new events.

> Clearing SEL is destructive. Always archive first. The archive directory
> `/var/lib/cops/sel-archive` is already created by deployment and is checked
> by `bin/cops-sanity-check`.

### Backup, Restore, Upgrade, and Troubleshooting

#### Backup

Back up these items regularly:

```text
/etc/ksl-hpc-ops/collection/        # current snapshot and per-source data
/etc/ksl-hpc/clusters/clusters.json # live cluster config
/opt/ksl-hpc-ops/config/racks.csv   # rack layout
/opt/ksl-hpc-ops/config/bmc_map.txt # BMC host map
/etc/ksl-hpc/bmc_creds.json         # BMC credentials (root-only)
/etc/cops-auth/master.key           # TOTP encryption key (root-only)
/var/lib/cops-auth/auth.sqlite      # user access, TOTP, sessions, audit log
/var/lib/cops-auth/control/         # auth mode control files
/var/log/ksl-hpc-ops/audit.log      # audit trail
```

A minimal restore is:

1. Restore the application code from git.
2. Restore `/etc/ksl-hpc-ops/collection/merged/all.json` or trigger a fresh
   collection.
3. Restore credentials, auth DB, and master key.
4. Restart services:

```bash
sudo systemctl restart ksl-hpc-ops-shiny ksl-hpc-ops-refresh \
                       ksl-hpc-ops-websockify ksl-hpc-ops-tunnel
```

#### Upgrade

1. Review `CHANGELOG.md` and `AGENTS.md` for new constraints.
2. Run `bin/cops-sanity-check` before the upgrade.
3. Apply code changes (git pull or deploy from a release tag).
4. Run syntax checks and `tests/test-collection.R`.
5. Restart the systemd services and verify the frontend.
6. Run `bin/cops-sanity-check` again.

#### Common administrator issues

| Symptom | Action |
|---|---|
| All nodes show `bmc_unreachable` | Check `/etc/ksl-hpc/bmc_creds.json` and network reachability from `hpcmgmt1`. |
| SSH reachable count drops | Verify `~/.ssh/id_cops` is still authorized on compute nodes; check `known_hosts`. |
| Slurm tab empty | Verify `clusters.json`, SSH to head nodes, and `slurmctld` status. |
| Console tokens fail | Check `/etc/ksl-hpc-ops/console-tokens` and SHM limits (`ipcs -m`). |

For more troubleshooting guidance, see [`docs/troubleshooting.md`](troubleshooting.md).

---

## Developer Guide

### Repository Layout

```text
/opt/ksl-hpc-ops/
├── app.R                  # Shiny entry point
├── R/                     # Backend logic and UI modules
│   ├── api_client.R       # IPMI, Slurm, SOL, SSH terminal, name resolution
│   ├── auth*.R            # Authentication, authorization, sessions, TOTP, audit
│   ├── cache.R            # Snapshot cache read/write
│   ├── collect.R          # IPMI/SSH/Slurm collectors and merge engine
│   ├── docs_ui.R          # Config > Documentation tab file list
│   ├── inventory*.R       # Rack inventory loading and validation
│   ├── network.R          # Network model, CIDR, topology, findings
│   ├── network_ui.R       # Network Topology tab rendering
│   ├── node_ui.R          # Node drawer tabs
│   ├── rack_config.R      # Rack CSV loading and config UI
│   ├── rack_pdf.R         # Rack layout PDF export
│   ├── rack_ui.R          # Rack grid rendering
│   ├── ssh.R              # Managed SSH connections
│   ├── telemetry.R        # Live CPU/NIC telemetry
│   ├── topology*.R        # SVG topology and detail callouts
│   └── zz_console.R       # NoVNC / console helpers
├── bin/                   # CLI scripts and daemons
│   ├── cops-authctl       # Auth mode control (root only)
│   ├── cops-sanity-check  # Repository and runtime health checker
│   ├── ksl-collect        # Collection dispatcher
│   ├── ksl-collect-one-node
│   ├── ksl-fetch-missing  # Fetch Missing Data orchestrator
│   ├── ksl-refresh        # Background refresh loop
│   ├── ksl-sel-live       # Live SEL collection and clear
│   └── ...
├── config/                # Template configuration
│   ├── auth.yml
│   ├── bmc_map.txt
│   ├── clusters.json
│   ├── permissions.yml
│   └── racks.csv
├── docs/                  # Markdown documentation and SVG infographics
│   ├── infographics/
│   └── *.md
├── deploy/                # systemd unit files
│   └── systemd/
├── tests/                 # R regression tests
│   ├── test-collection.R
│   └── testthat/
└── www/                   # Static assets
    ├── styles.css
    └── brand/
```

### Syntax Checks and Tests

#### R syntax check

Before starting the app or committing, parse every R source file:

```bash
cd /opt/ksl-hpc-ops
for f in R/*.R app.R; do
  Rscript -e "invisible(parse('$f'))"
done
```

#### Collection regression tests

```bash
cd /opt/ksl-hpc-ops
Rscript tests/test-collection.R
```

Expected output: `collection architecture tests: OK` (or similar passing
message).

#### R package tests with testthat

```bash
Rscript -e 'library(testthat); test_dir("tests/testthat")'
```

#### Sanity check

```bash
./bin/cops-sanity-check
```

Run all of the above in CI before merging to `master`.

### Development vs Production Runtime

#### Development

Run the app on `hpcmgmt1` bound to loopback only:

```bash
cd /opt/ksl-hpc-ops
KSL_RACKS=config/racks.csv \
  R -e 'shiny::runApp(".", host="127.0.0.1", port=3838)'
```

Then tunnel or browse locally:

```bash
ssh -L 3838:127.0.0.1:3838 hpcmgmt1
```

Development defaults often run unauthenticated or with `KSL_APP_ROLE=admin`.
Never expose the development server directly.

#### Production

Production access is only through the official frontend:

```text
http://kslpower.utech.case.edu:3838/
```

The stack is:

```text
User -> kslpower:3838 (nginx)
       -> 127.0.0.1:3837 (reverse SSH tunnel from hpcmgmt1)
       -> hpcmgmt1:127.0.0.1:3838 (Shiny)
```

`hpcmgmt1` Shiny binds `127.0.0.1:3838` only. Direct browser access to
`hpcmgmt1` is disabled.

### Git Workflow

Use three primary branches:

| Branch | Purpose |
|---|---|
| `master` | Stable, tested code. Pull requests target this branch. |
| `development` | Integration branch for features before production. |
| `production` | What is deployed on `hpcmgmt1`. May lag behind `master`. |

Typical flow:

1. Create a feature branch from `development`.
2. Make changes, run syntax checks and tests.
3. Open a pull request to `development`.
4. After review and merge, test on a staging host.
5. Fast-forward or merge `development` into `production` for release.

> Never commit credentials, live config, or collection cache. `config/racks.csv`
> is live-updated by the refresh service, so always check `git status` before
> committing.

### GitHub and GitLab Dual Remote

The repository is intended to live on both GitHub and GitLab as a mirrored
setup. The local clone should have both remotes configured:

```bash
git remote add github https://github.com/mostafaabuzaid25/ksl-hpc-ops.git
git remote add gitlab https://gitlab.example.com/ksl/ksl-hpc-ops.git
```

`bin/cops-sanity-check` checks for the presence of `github` and `gitlab`
remotes and emits a `WARN` if either is missing. If only one remote is
configured, CI and mirror pushes will still work, but the dual-remote layout
makes the repository resilient to host outages.

To keep both hosts in sync:

```bash
git push github master development production
git push gitlab master development production
```

### Adding Documentation to the Config Tab

The **Config > Documentation** tab renders markdown files listed in
`R/docs_ui.R`. To expose a new document:

1. Add the Markdown file under `docs/` (or the repo root for top-level files
   like `CHANGELOG.md`).
2. Open `R/docs_ui.R` and add an entry to `ksl_docs_list()`:

```r
list(id = "my-doc", title = "My Document", path = "docs/my-doc.md")
```

3. Ensure the file exists at runtime; `ksl_docs_list()` filters out missing
   files.
4. Restart the Shiny app so the new list is loaded.

The modal viewer uses `commonmark::markdown_html()` to render the file.

### Hotfix and Rollback Procedure

#### Hotfix

1. Branch from `production`:

```bash
git checkout production
git checkout -b hotfix/short-description
```

2. Make the minimal fix and update `CHANGELOG.md`.
3. Run syntax checks, `tests/test-collection.R`, and `bin/cops-sanity-check`.
4. Open pull requests to both `master` and `production`.
5. After merge, deploy to `hpcmgmt1` and restart services.

#### Rollback

If a release breaks production:

1. Identify the last known-good commit on `production`.
2. Reset or revert on `hpcmgmt1`:

```bash
cd /opt/ksl-hpc-ops
sudo systemctl stop ksl-hpc-ops-shiny ksl-hpc-ops-refresh
git fetch origin
git reset --hard origin/production   # or a specific tag
for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done
Rscript tests/test-collection.R
sudo systemctl start ksl-hpc-ops-shiny ksl-hpc-ops-refresh \
                     ksl-hpc-ops-websockify ksl-hpc-ops-tunnel
```

3. Verify the frontend and run `bin/cops-sanity-check`.
4. Push the rollback to GitHub/GitLab if the branch history was changed.

> Always keep a tagged release for each deployed version so rollback is just
> `git checkout <tag>`.

---

## Related Documentation

- [`README.md`](../README.md) — Project overview and quick start
- [`AGENTS.md`](../AGENTS.md) — Operational commands and constraints
- [`HANDOVER.md`](../HANDOVER.md) — Authoritative AI-agent handover
- [`CHANGELOG.md`](../CHANGELOG.md) — Release history
- [`docs/architecture.md`](architecture.md) — System architecture
- [`docs/configuration.md`](configuration.md) — Configuration reference
- [`docs/collectors.md`](collectors.md) — Collector internals
- [`docs/troubleshooting.md`](troubleshooting.md) — Detailed troubleshooting
