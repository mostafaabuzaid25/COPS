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
  - [Notifications and Action Email](#notifications-and-action-email)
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

1. Open the official frontend at `http://<COPS_FND>:<COPS_SHINY_PORT>/`.
2. Enter your **Linux username** (for example, `testuser`) and the current
   6-digit TOTP code.
3. On first access, an administrator must have set your state to `ALLOWED` in
   the **Users & Access** tab.

#### First-Time TOTP Enrollment

1. Ask an admin to add you on **Config > Users & Access**.
2. From the login screen, choose **Set up authenticator**.
3. Enter your Linux username. COPS will email a short enrollment token to
   `username@<COPS_INSTITUTIONAL_DOMAIN>`.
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

#### Maintenance, Power, and Audit Email

When you successfully drain, resume, or power-cycle a node, COPS can send a
branded email for each action. Whether these emails are sent is controlled by
the `maintenance_actions`, `power_actions`, and `audit_alerts` rules in
**Config > Notifications > Settings & Routing**. All action emails use the same
outbox, retry, and delivery history as rule-based alerts.

Audit events such as SEL clear, SOL/SSH/KVM/iDRAC access, cluster edits, rule
CRUD, and user access changes also generate `audit_alert` emails when that rule
is enabled.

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
| "STALE" badge in the app bar | `cops-hpc-ops-refresh.service` may be stopped or a collector may be stuck. Check `journalctl -u cops-hpc-ops-refresh`. |
| GPU tab missing on a GPU node | Node may be powered off, SSH unreachable, or Slurm `Gres` does not advertise GPUs. |
| SEL shows old events | Click **Refresh** in the SEL tab to pull a fresh bounded window, or ask an admin to run `bin/cops-sel-live`. |

For more detail, see:

- [`docs/troubleshooting.md`](troubleshooting.md)
- [`AGENTS.md`](../AGENTS.md)

---

## Administrator Guide

### Rack Configuration

The physical rack layout is defined in the rack inventory CSV. The live path is
controlled by the `COPS_RACKS` environment variable (default:
`<COPS_RACKS_FILE>`).

```csv
hostname,rack,ru,height,cluster,high_bw,low_bw,type,bmc_ip,bmc_user,bmc_check
cpu-legacy-01,KH20,22,2,cluster-a,cpu-node-01,cpu-legacy-01,GPU,<BMC-IP>,root,yes
cpu-node-02,KH20,20,1,cluster-b,cpu-node-02t,cpu-node-02,CPU,<BMC-IP>,root,yes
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
legacy name (e.g., `cpu-legacy-01`), not the Slurm name (`cpu-node-01`).

```text
cpu-legacy-01:<BMC-IP>
cpu-node-02:<BMC-IP>
```

The map is used for:

- IPMI power control
- SOL console activation
- BMC credential profile lookup during collection

#### BMC credentials (`COPS_BMC_CREDS`)

BMC credentials live in a root-only file outside the repository.

```bash
<COPS_BMC_CREDS_FILE>   # default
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
`<COPS_MGMT>`. `<COPS_MGMT>` must be able to reach:

- **BMC subnets** for local `ipmitool -I lanplus`.
- **Compute nodes** via `ssh`/`pdsh`.
- **Slurm head nodes** via passwordless SSH.

#### Required SSH keys

Generate a dedicated key on `<COPS_MGMT>`:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_cops -N ""
# Repeat for each configured head node
ssh-copy-id -i ~/.ssh/id_cops.pub root@<COPS_SLURM_HEAD_EXAMPLE>
```

For compute nodes, COPS uses `StrictHostKeyChecking=accept-new` so reimaged
nodes are re-enrolled automatically. `<COPS_MGMT>` pre-cleans stale host keys
before each SSH sweep.

#### Management node responsibilities

| Service | Responsibility |
|---|---|
| `cops-hpc-ops-shiny.service` | Runs the Shiny app bound to `127.0.0.1:<COPS_SHINY_PORT>`. |
| `cops-hpc-ops-refresh.service` | Background collection loop (`bin/cops-refresh`). |
| `cops-hpc-ops-tunnel.service` | Reverse SSH tunnel to `<COPS_FND>`. |
| `cops-hpc-ops-websockify.service` | NoVNC/WebSocket proxy for detachable consoles. |
| `cops-hpc-ops-audit-tailer.service` | Formats the audit log into the journal. |

The frontend `<COPS_FND>` only runs nginx and the tunnel endpoint; it does **not**
run collectors, hold credentials, or act as a jump host.

### Slurm Configuration

The live cluster configuration is at the path set by `COPS_CLUSTERS_CONFIG`
(default: `<COPS_CLUSTERS_CONFIG>`). The repo file at
`config/clusters.json` is a template.

```json
{
  "clusters": [
    {
      "name": "cluster-a",
      "public_name": "Cluster A",
      "head_node": "<COPS_SLURM_HEAD_EXAMPLE>",
      "ssh_user": "root",
      "scheduler": "slurm",
      "enabled": true,
      "color": "#A6C8FF"
    }
  ],
  "ipmi": {
    "creds_file": "<COPS_BMC_CREDS_FILE>",
    "interface": "lanplus",
    "timeout_s": 10,
    "max_workers": 64
  },
  "ssh": {
    "max_workers": 64
  },
  "bmc_map_file": "<COPS_BMC_MAP_FILE>"
}
```

You can add, edit, or remove clusters from **Config > Infrastructure >
Clusters**. Changes take effect on the next collection cycle.

### Authentication and Superuser Configuration

Authentication behavior is controlled by `config/auth.yml` and the capability
map in `config/permissions.yml`. Runtime secrets live outside git under
`<COPS_MASTER_KEY>` directory and `<COPS_AUTH_DB>` directory.

#### Key files

| File | Purpose |
|---|---|
| `config/auth.yml` | Domain, TOTP settings, session timeouts, storage paths, superuser list. |
| `config/permissions.yml` | Maps Linux groups to COPS capabilities. |
| `<COPS_MASTER_KEY>` | libsodium master key for encrypting TOTP secrets. Mode `0600`. |
| `<COPS_AUTH_DB>` | User access, TOTP, sessions, enrollment tokens, audit log. |
| `<COPS_AUTH_MODE_FILE>` | Auth mode: `NORMAL` or `MAINTENANCE`. |

#### Bootstrap superusers

The `superusers` list in `config/auth.yml` grants admin access immediately:

```yaml
permissions:
  superusers:
    - testuser
```

You can also seed allowed users at first start with the environment variable:

```bash
COPS_BOOTSTRAP_ADMINS=root,testuser
```

#### Maintenance mode

To lock out normal users during identity-provider work:

```bash
sudo <COPS_APP_DIR>/bin/cops-authctl maintenance --reason "SSSD upgrade" --expires-in 60m
sudo <COPS_APP_DIR>/bin/cops-authctl normal --reason "SSSD upgrade complete"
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

### Notifications and Action Email

COPS sends email through the host's local `sendmail` interface. The active
configuration is `config/notifications.yml`, which is loaded when Shiny starts.

Administrators control which events generate mail from **Config > Notifications
> Settings & Routing**:

- **Built-in Event Feeds** — toggle each rule (`maintenance_actions`,
  `power_actions`, `audit_alerts`, `critical_alerts`, `slurm_alerts`, etc.).
- **Recipient Routing** — enable groups (administrators, operators, hardware,
  slurm, security) and edit their email addresses.
- **General & Flood Protection** — global on/off switch, test recipient, and
  per-recipient hourly/pending caps.

When an operator drains/resumes a node or powers it on/off/reset, COPS creates
an event, matches the corresponding rule, renders a branded HTML/plain-text
email, and queues it in the outbox. `cops-refresh` runs `cops-notify process`
after each collection cycle, and `do_maintain()` / `do_power()` also process
the outbox immediately after a successful action so the email is sent without
waiting for the next cycle.

Audit events logged through `cops_audit_log()` (rule CRUD, cluster edits,
SEL clear, SOL/SSH/KVM/iDRAC, user access, etc.) can also generate
`audit_alert` emails. Login/logout, rule triggers, and mail transport events
are intentionally excluded.

Troubleshooting:

- Check **Config > Notifications > Deliveries** for message status, retry
  count, and error summary.
- Check `journalctl -u cops-hpc-ops-refresh -f` for outbox processing.
- Use `bin/cops-notify process` to force an outbox run.
- Use `bin/cops-notify test --to <email>` to verify sendmail transport.

### Sanity Checker

`bin/cops-sanity-check` is a read-only R script that verifies repository,
security, configuration, services, ports, and connectivity.

```bash
cd <COPS_APP_DIR>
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

The collection pipeline is driven by `bin/cops-refresh` and `bin/cops-collect`.

#### `cops-refresh`

`bin/cops-refresh` is the background loop run by `cops-hpc-ops-refresh.service`.
It performs two cycles:

1. **Fast cycle** — Slurm/jobs collection every `COPS_REFRESH_INTERVAL` seconds
   (default 20).
2. **Full cycle** — IPMI + SSH collection every `COPS_FULL_REFRESH_INTERVAL`
   seconds (default 900).

The loop uses `flock` and respects interactive requests so user-triggered fetches
are not starved.

#### `cops-collect`

Use `bin/cops-collect` for one-shot or targeted collection:

```bash
<COPS_APP_DIR>/bin/cops-collect --all --force
<COPS_APP_DIR>/bin/cops-collect --slurm --force
<COPS_APP_DIR>/bin/cops-collect --ipmi --ssh --force
```

Collection sources:

| Source | Path | Output |
|---|---|---|
| IPMI | `<COPS_MGMT>` → local `ipmitool -I lanplus` | `<COPS_COLLECTION_DIR>/ipmi/` |
| SSH | `<COPS_MGMT>` → `pdsh`/`ssh` | `<COPS_COLLECTION_DIR>/ssh/` |
| Slurm | `<COPS_MGMT>` → SSH → head node | `<COPS_COLLECTION_DIR>/slurm/<cluster>/` |

After collection, `cops_merge_collection()` produces:

- `<COPS_COLLECTION_DIR>/nodes/<hostname>.json`
- `<COPS_COLLECTION_FILE>`

The Shiny frontend only reads the merged cache and never runs infrastructure
commands directly.

### SEL Archive and Clear Workflow

> `bin/cops-sel-archive` is **not yet present**. The workflow below documents
> the intended procedure once it is added; until then, use `bin/cops-sel-live`
> for live SEL collection and clear the SEL manually through the UI or `pdsh`.

The intended archive/clear workflow is:

1. **Collect** the current SEL for the node(s) you intend to clear.
   - Use the **Refresh** button in the node drawer's SEL tab, or
   - Run `<COPS_APP_DIR>/bin/cops-sel-live` to update the entire snapshot.
2. **Archive** the SEL before clearing.
   - `bin/cops-sel-archive` will write a timestamped JSON copy to
     `<COPS_SEL_ARCHIVE_DIR>/<node>_YYYYMMDD_HHMMSS.json`.
3. **Clear** the SEL.
   - Admin users can click **Clear SEL** in the node drawer, or
   - Run `bin/cops-sel-live --clear` to clear SEL across all reachable nodes
     and then recollect.
4. **Verify** the archive exists and the snapshot shows zero new events.

> Clearing SEL is destructive. Always archive first. The archive directory
> `<COPS_SEL_ARCHIVE_DIR>` is already created by deployment and is checked
> by `bin/cops-sanity-check`.

### Backup, Restore, Upgrade, and Troubleshooting

#### Backup

Back up these items regularly:

```text
<COPS_COLLECTION_DIR>/        # current snapshot and per-source data
<COPS_CLUSTERS_CONFIG> # live cluster config
<COPS_RACKS_FILE>   # rack layout
<COPS_BMC_MAP_FILE> # BMC host map
<COPS_BMC_CREDS_FILE>         # BMC credentials (root-only)
<COPS_MASTER_KEY>           # TOTP encryption key (root-only)
<COPS_AUTH_DB>      # user access, TOTP, sessions, audit log
<COPS_AUTH_MODE_FILE> directory/         # auth mode control files
<COPS_AUDIT_LOG>      # audit trail
```

A minimal restore is:

1. Restore the application code from git.
2. Restore `<COPS_COLLECTION_FILE>` or trigger a fresh
   collection.
3. Restore credentials, auth DB, and master key.
4. Restart services:

```bash
sudo systemctl restart cops-hpc-ops-shiny cops-hpc-ops-refresh \
                       cops-hpc-ops-websockify cops-hpc-ops-tunnel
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
| All nodes show `bmc_unreachable` | Check `<COPS_BMC_CREDS_FILE>` and network reachability from `<COPS_MGMT>`. |
| SSH reachable count drops | Verify `~/.ssh/id_cops` is still authorized on compute nodes; check `known_hosts`. |
| Slurm tab empty | Verify `clusters.json`, SSH to head nodes, and `slurmctld` status. |
| Console tokens fail | Check `<COPS_CONSOLE_TOKEN_FILE>` and SHM limits (`ipcs -m`). |

For more troubleshooting guidance, see [`docs/troubleshooting.md`](troubleshooting.md).

---

## Developer Guide

### Repository Layout

```text
<COPS_APP_DIR>/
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
│   ├── cops-collect        # Collection dispatcher
│   ├── cops-collect-one-node
│   ├── cops-fetch-missing  # Fetch Missing Data orchestrator
│   ├── cops-refresh        # Background refresh loop
│   ├── cops-sel-live       # Live SEL collection and clear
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
cd <COPS_APP_DIR>
for f in R/*.R app.R; do
  Rscript -e "invisible(parse('$f'))"
done
```

#### Collection regression tests

```bash
cd <COPS_APP_DIR>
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

Run the app on `<COPS_MGMT>` bound to loopback only:

```bash
cd <COPS_APP_DIR>
COPS_RACKS=config/racks.csv \
  R -e 'shiny::runApp(".", host="127.0.0.1", port=<COPS_SHINY_PORT>)'
```

Then tunnel or browse locally:

```bash
ssh -L <COPS_SHINY_PORT>:127.0.0.1:<COPS_SHINY_PORT> <COPS_MGMT>
```

Development defaults often run unauthenticated or with `COPS_APP_ROLE=admin`.
Never expose the development server directly.

#### Production

Production access is only through the official frontend:

```text
http://<COPS_FND>:<COPS_SHINY_PORT>/
```

The stack is:

```text
User -> <COPS_FND>:<COPS_SHINY_PORT> (nginx)
       -> 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT> (reverse SSH tunnel from <COPS_MGMT>)
       -> <COPS_MGMT>:127.0.0.1:<COPS_SHINY_PORT> (Shiny)
```

`<COPS_MGMT>` Shiny binds `127.0.0.1:<COPS_SHINY_PORT>` only. Direct browser access to
`<COPS_MGMT>` is disabled.

### Git Workflow

Use three primary branches:

| Branch | Purpose |
|---|---|
| `master` | Stable, tested code. Pull requests target this branch. |
| `development` | Integration branch for features before production. |
| `production` | What is deployed on `<COPS_MGMT>`. May lag behind `master`. |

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
git remote add github https://github.com/mostafaabuzaid25/cops-hpc-ops.git
git remote add gitlab https://gitlab.example.com/cops/cops-hpc-ops.git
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
2. Open `R/docs_ui.R` and add an entry to `cops_docs_list()`:

```r
list(id = "my-doc", title = "My Document", path = "docs/my-doc.md")
```

3. Ensure the file exists at runtime; `cops_docs_list()` filters out missing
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
5. After merge, deploy to `<COPS_MGMT>` and restart services.

#### Rollback

If a release breaks production:

1. Identify the last known-good commit on `production`.
2. Reset or revert on `<COPS_MGMT>`:

```bash
cd <COPS_APP_DIR>
sudo systemctl stop cops-hpc-ops-shiny cops-hpc-ops-refresh
git fetch origin
git reset --hard origin/production   # or a specific tag
for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done
Rscript tests/test-collection.R
sudo systemctl start cops-hpc-ops-shiny cops-hpc-ops-refresh \
                     cops-hpc-ops-websockify cops-hpc-ops-tunnel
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
