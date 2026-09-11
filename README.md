# COPS

**Cluster Operations Platform & Services**

COPS is an operations console for HPC and GPU data centers. It combines rack
visualization, independent Redfish/IPMI, native HTTP node exporter, and Slurm
collection, hardware and GPU telemetry, network discovery, guarded maintenance
actions, email notification rules, and technical reports in one R/Shiny
application.

![COPS feature overview](docs/infographics/feature-overview.svg)

[![Version](https://img.shields.io/badge/version-1.0.0-2f6fed?style=flat-square)](VERSION)
[![Status](https://img.shields.io/badge/status-beta-e7a119?style=flat-square)](#project-status)
[![License](https://img.shields.io/badge/license-MIT-2f6fed?style=flat-square)](LICENSE)

## What COPS provides

| Workspace | Capabilities |
|---|---|
| **Racks** | Physical-capacity scorecard, grouped operations/facilities/utilization views, rack/RU layout, search, node drawer, rack administration, and color/print PDF export |
| **Clusters** | Unified Slurm node state, capacity, partitions, reasons, GRES, active jobs, placements, and users |
| **Hardware Issues** | Consolidated reachability, sensor, SEL, and component findings |
| **Network Topology** | COPS → domain → subnet → node flow, lazy expansion, search, filters, details, tables, and network findings |
| **Reports** | Reusable HTML/PDF Data Center and Network reports generated from the latest completed snapshot |
| **Config** | Active/retired inventory, authentication, HTTPS security, users, permissions, notifications, infrastructure groups, colors, and local documentation |

Clicking a rack or topology node opens a seven-tab drawer: **Overview**,
**Topology**, **Cluster / Groups**, **Jobs**, **SEL**, **BIOS/Hardware**, and
**Maintenance**.

The complete implemented feature map is in
[`docs/feature-reference.md`](docs/feature-reference.md). New readers should start
with [`About COPS`](docs/about-cops.md); operators should start
with the [`User Guide`](docs/user-guide.md).

## Architecture

![COPS architecture](docs/infographics/architecture-overview.svg)

COPS separates browser access, operations, and managed infrastructure:

![COPS architecture layer stack](docs/infographics/architecture-stack.svg)

The Shiny process and console proxy bind to loopback in production. The public
frontend terminates HTTPS and forwards WebSockets. Browser access uses the
server certificate only; COPS does not operate a client-certificate or root-CA
application gate. The management host initiates the reverse tunnel; the
frontend is not a collection jump host.

### Cache-driven frontend

Redfish/IPMI, SSH, and Slurm are independent collectors with separate state and
staleness. Their records are merged into an atomic normalized snapshot. Shiny
renders only from that snapshot; opening a page does not run infrastructure
commands.

![Collection data flow](docs/infographics/data-flow.svg)

This separation is intentional:

- an unavailable BMC does not erase SSH or Slurm evidence;
- a scheduler outage does not hide hardware telemetry;
- explicit power-off suppresses SSH, while unknown BMC state does not hide a
  potentially running node;
- every combined collection uses a run-scoped staging generation, and an
  incomplete generation is published as `partial` with explicit current
  failure records for workers that did not finish; and
- each source retains its own status and observation timestamp so consumers do
  not mistake older evidence for a current successful collection.

See [`docs/architecture.md`](docs/architecture.md),
[`docs/collectors.md`](docs/collectors.md), and
[`docs/data-flow.md`](docs/data-flow.md).

## Major features

### Rack operations and node detail

- CSV-driven physical rack layout with node type, cluster, health, thermal,
  power, and Slurm display modes.
- Search, pagination, add/remove/edit workflows, and printable rack PDFs.
- Interactive chassis topology for CPUs, memory, GPUs, NICs, fans, PSUs,
  storage, and PCIe components.
- Evidence labels distinguish live, derived, inferred, unavailable, and stale
  values.
- Guarded drain/resume, Redfish/IPMI power, SEL, SSH terminal, SOL, and vendor console
  workflows.

![Rack and node drawer](docs/infographics/rack-node-ui.svg)

### Hardware and GPU telemetry

- Power, SDR sensors, FRU, SEL, and management-controller data through local
  `ipmitool -I lanplus`.
- OS, DMI, CPU, memory, disk, interface, route, PSU, and accelerator evidence
  through a bounded SSH/pdsh collector.
- Per-GPU model, utilization, memory, temperature, power, fan, clocks, and
  P-state from `nvidia-smi` when supported.
- AISC, DGX, and vendor-specific evidence is displayed when the collector can
  substantiate it; missing fields remain unavailable rather than invented.

![GPU monitoring](docs/infographics/gpu-monitoring.svg)

### Network discovery

The network workspace is read-only. It discovers addresses, interfaces,
routes, gateways, bonds/teams, bridges, VLANs, neighbors, LLDP, DNS, BMC
addresses, speeds, drivers, MTU, and link errors from OS-first evidence.

Its primary visualization expands from network domains to subnets and then
nodes. Selecting a node opens the node drawer at Topology. Dedicated tabs show
subnets, interfaces, routes, BMC data, and prioritized findings.

![Network discovery flow](docs/infographics/network-topology-flow.svg)

See [`docs/network-topology.md`](docs/network-topology.md).

### Streaming collection progress

**Config → Infrastructure → Fetch Data** shows a mounted streaming panel with
five phases: Prepare, Fleet scan, Scheduler, Snapshot, and Complete. It updates
fleet completion, active workers, remaining nodes, issues, throughput,
estimated time, and a bounded event stream without rebuilding the page.

### Notifications and custom rules

COPS uses the server's existing local `sendmail` interface; it does not install
or manage a mail transfer agent.

- Built-in severity, recovery, SEL, Slurm, hardware, collection, maintenance,
  power, security, and audit feeds.
- Stateful metric and Service Availability incidents with generated identity,
  scope/coverage, trigger and recovery persistence, hysteresis, explicit
  missing-data policy, repeat/escalation, grouping, optional aggregation,
  routing, cooldowns, and flood caps.
- Persistent systemd discovery plus one bounded read-only watched-service
  fanout for enabled rules; node outages suppress dependent service checks.
- Custom command rules that run a Bash or Python script once on each scoped SSH
  node, parse its stdout as CSV, and send one combined table with Hostname,
  Status, data columns, and Error.
- Durable SQLite outbox, retries, idempotency, delivery history, responsive
  branded HTML, and plain-text fallback.

Custom rules are remote execution, not ordinary notification administration.
Creating or changing them requires `custom-rules:manage`; testing, emailing,
or scheduled execution requires `custom-rules:execute`. The default mapping
places both capabilities in the dedicated `cops-custom-rule-admin` Linux group
and the scheduler disables rules whose recorded owner no longer has execution
authority.

![Notification pipeline](docs/infographics/notification-pipeline.svg)

See [`docs/notifications.md`](docs/notifications.md).

### Reports

The **Reports** tab publishes two cached products after a full collection:

- **Data Center Technical Assessment** — fleet/rack/cluster totals, capacity,
  health, evidence quality, and conservative lifecycle screening.
- **Network Infrastructure Report** — domains, subnets, interface state,
  routes, BMC reachability, and prioritized findings.

Both can be regenerated, opened repeatedly, or downloaded as self-contained
HTML and printable PDF. Large registers are summarized into totals and
intervals; detailed operational tables remain available elsewhere in COPS.

![Report center](docs/infographics/report-center.svg)

Lifecycle output is a snapshot-based screening aid, not an automated server
retirement decision.

### Authentication and HTTPS

COPS uses ordinary server-authenticated HTTPS plus Linux/SSSD identity,
email-assisted temporary-password setup and reset, forced password change, server-side
viewer/operator/admin capabilities, session controls, rate limiting,
maintenance modes, and audit logging. It does not require a browser or device
certificate. Because the deployment uses a private self-signed root CA,
approval emails attach that public CA with its SHA-256 fingerprint and install
instructions. Allowed users can request a rate-limited resend from the login
screen; administrators can resend it to one or all allowed users.

Sensitive handlers make a fresh, exact capability decision against the
current authenticated username, bearer-session row, access mode, and backend
permission map. Users granted only `cluster:<name>:view` or `:operate` receive
a server-side snapshot slice containing only that cluster's nodes and rack
slots; administrative capabilities without data-view authority do not imply
fleet-wide visibility.

### History and Time Machine

COPS stores bounded node metric history and periodic compressed restore points
in SQLite. Timestamp-only collection rewrites are deduplicated by semantic
snapshot identity, while changed metrics and a configured heartbeat continue
to populate node history. Time Machine mounts a historical observation for
display only; it does not overwrite the live collector file, and power,
maintenance, and console actions are locked until the session returns to LIVE.

See [`docs/security.md`](docs/security.md) and [`docs/auth.md`](docs/auth.md).

## Requirements

The reference deployment uses a Linux management host and a separate HTTPS
frontend. Exact versions are site policy; the current tested baseline is R
4.3.3 or newer on an enterprise Linux 8/9 family host.

### Management host

- R and packages pinned by `renv.lock`.
- `ipmitool`, `pdsh`, GNU Parallel, OpenSSH client, `tmux`, and standard Linux
  inventory/network tools.
- Passwordless SSH to managed compute nodes and configured Slurm head nodes.
- Direct network access to intended BMC subnets.
- A local `sendmail`-compatible interface if email is enabled.
- Pandoc/Quarto plus report dependencies when HTML/PDF generation is enabled.

### HTTPS frontend

- Nginx with server-side TLS, WebSocket proxying, and loopback access to the
  reverse-tunnel endpoint.
- A valid public or institutionally trusted server certificate and private key
  managed outside the repository.

## Quick start for development

Do not point a development checkout at production credentials or networks.

```bash
git clone https://github.com/mostafaabuzaid25/COPS.git
cd COPS

# Restore the R environment according to your site policy.
Rscript --vanilla -e 'renv::restore()'

# Parse the application and run offline tests first.
Rscript --vanilla -e 'invisible(parse("app.R")); cat("app.R parses OK\n")'
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-docs.R

# Development listener: keep it on loopback.
COPS_SHINY_HOST=127.0.0.1 COPS_SHINY_PORT=3838 \
  Rscript --vanilla -e 'shiny::runApp(".", host="127.0.0.1", port=3838)'
```

The sample files under `config/` describe the schema. Production credentials,
authentication databases, certificates, live inventory, caches, reports, and
logs belong outside the checkout. See [`docs/installation.md`](docs/installation.md)
and [`docs/configuration.md`](docs/configuration.md).

## Production deployment

1. Create dedicated runtime directories and root-protected secrets outside the
   repository.
2. Copy and customize `deploy/systemd/cops.env`; keep Shiny and auxiliary
   services loopback-only.
3. Configure rack, cluster, BMC map, credentials, identity, notification, and
   report paths.
4. Install and validate the systemd units required by the site.
5. Configure the HTTPS frontend and reverse tunnel with WebSocket support.
6. Run `bin/cops-sanity-check`, the test suite, a collection, notification
   test, report regeneration, and browser smoke test before exposure.

The complete procedures are in [`docs/installation.md`](docs/installation.md).

## Configuration overview

| Setting | Purpose |
|---|---|
| `COPS_CLUSTERS_CONFIG` | Live cluster, collector, and color configuration |
| `COPS_RACKS_FILE` | Rack/RU inventory |
| `COPS_BMC_MAP_FILE` | Node-to-BMC address map |
| `COPS_BMC_CREDS_FILE` | Root-only BMC credential profiles |
| `COPS_COLLECTION_DIR` / `COPS_COLLECTION_FILE` | Per-source data and merged snapshot |
| `COPS_SNAPSHOT_DB` | Bounded node history and compressed COPS restore points |
| `COPS_AUTH_DB` | Access state, password verifiers, sessions, invitations, and audit metadata |
| `COPS_REPORTS_DIR` | Published cached reports |
| `COPS_PUBLIC_DOCS_DIR` | Generated unauthenticated documentation site |
| `COPS_RETIRED_ASSETS_DIR` | Durable root-protected retired inventory and final node snapshots |
| `COPS_LIB_DIR` | Notification and operational databases |
| `COPS_TLS_HOSTNAME` | Public HTTPS hostname used for certificate/status checks |

Use `deploy/systemd/cops.env` as the environment template. See the full
reference in [`docs/configuration.md`](docs/configuration.md).

## Verification

The main local checks are:

```bash
for file in R/*.R app.R; do
  Rscript --vanilla -e "invisible(parse('$file'))"
done
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-rule-engine.R
Rscript --vanilla tests/test-service-rules.R
Rscript --vanilla tests/test-notifications.R
Rscript --vanilla tests/test-custom-rules.R
Rscript --vanilla tests/test-snapshot-history.R
Rscript --vanilla tests/test-capability-scope.R
Rscript --vanilla tests/test-collection-generation.R
Rscript --vanilla tests/test-console-security.R
Rscript --vanilla tests/test-power-safety.R
Rscript --vanilla tests/test-node-drawer-ui.R
Rscript --vanilla tests/test-network-tree.R
Rscript --vanilla tests/test-network-flow.R
Rscript --vanilla tests/test-report.R
Rscript --vanilla tests/test-network-report.R
Rscript --vanilla tests/test-docs.R
Rscript --vanilla tests/test-docs-security.R
node --check www/network-topology.js
node --check www/fetch-progress.js
Rscript --vanilla tests/test-https-security.R
Rscript --vanilla tests/test-https-ca-onboarding.R
./bin/cops-sanity-check
```

`cops-sanity-check` can report environment warnings on an undeployed
workstation. Test failures must be resolved before release.

## Documentation

| Document | Audience |
|---|---|
| [User Guide](docs/user-guide.md) | Operators and administrators |
| [Documentation Center](docs/documentation-center.md) | All users of the in-application knowledge base |
| [Feature Reference](docs/feature-reference.md) | Evaluators and maintainers |
| [Architecture](docs/architecture.md) | Operators and developers |
| [Installation](docs/installation.md) | Deployers |
| [Configuration](docs/configuration.md) | Administrators |
| [Collectors](docs/collectors.md) | Data-pipeline maintainers |
| [Network Topology](docs/network-topology.md) | Network operators |
| [Notifications](docs/notifications.md) | Alerting administrators |
| [Reports](docs/reports.md) | Operators and assessment reviewers |
| [Security](docs/security.md) | Security reviewers |
| [Troubleshooting](docs/troubleshooting.md) | Operators |
| [Production Readiness Review](docs/PRODUCTION_READINESS_REVIEW.md) | Release owners and maintainers |
| [Public Release Checklist](docs/public-release-checklist.md) | Release owners |
| [Changelog](CHANGELOG.md) | All users |

## Project status

COPS 1.0.0 is beta software intended for controlled data-center deployments.
Hardware coverage depends on BMC vendor behavior, OS tools, network access,
Slurm configuration, and collected evidence. Review and test all privileged
actions for the target environment. Passing offline tests is necessary but is
not a production-readiness claim; release still requires the environment and
operational verification in the public release checklist.

Current deliberate limitations include:

- rack/RU placement is operator-maintained;
- Redfish coverage is site/vendor dependent, with IPMI as the baseline;
- network discovery is read-only and does not configure hosts or switches;
- reports use current-snapshot evidence rather than long-term telemetry;
- sendmail acceptance is not proof of final mailbox delivery.

Recent UX improvements: in-dashboard and SOL/KVM/iDRAC console power
confirmations wait for the confirmed state; power and Slurm actions are
asynchronous, poll until the actual node state changes, and stay in the
Proxmox-style **JOBS** tab so the UI is not locked; a **JOBS** tab shows each
action with a status and inline progress bar; progress bars for collection/refresh
now close after the live snapshot is loaded into the UI.

See [`CHANGELOG.md`](CHANGELOG.md) for implementation history.

## Contributing and security

Read [`CONTRIBUTING.md`](CONTRIBUTING.md) before opening a change. Report
vulnerabilities privately as described in [`SECURITY.md`](SECURITY.md). Project
participation is governed by [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).

## License

COPS is available under the [MIT License](LICENSE).
