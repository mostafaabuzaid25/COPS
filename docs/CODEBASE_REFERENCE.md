# COPS — Codebase Reference

> **Historical engineering snapshot (2026-08-28).** Function locations and
> implementation details in this file can lag current development. Use
> [`feature-reference.md`](feature-reference.md), [`user-guide.md`](user-guide.md),
> and the current source/tests for release behavior. The 2026-08-31 addendum
> below supersedes conflicting security, collection, console, and history
> descriptions in the historical body.

**Version:** 1.2 (source-audit snapshot, 2026-08-28)

This document is a reverse-engineered reference of the COPS (Cluster Operations Platform & Services) application as it exists today. It is based on the actual source files, configuration, scripts, deployment units, and runtime behavior, not on existing documentation.

---

## Current hardening addendum (2026-08-31)

| Boundary | Current implementation |
|---|---|
| Authorization | `cops_capability_allowed()` checks NORMAL mode, the authenticated username, a valid bearer-session row owned by that username, and the exact backend capability. `cops_guard_capability()` adds UI denial feedback around the same predicate. |
| Data scope | `cops_filter_snapshot_for_capabilities()` returns the whole snapshot only for global data viewers. Cluster-only grants receive matching nodes/rack slots; global issues/facilities fields are removed. |
| Custom rules | `cops-custom-rule-admin` owns `custom-rules:manage` and `custom-rules:execute`; notification administration alone cannot run fan-out scripts. The scheduler revalidates rule ownership. |
| Console | `cops_console_start()` requires a validated session belonging to the actor and embeds only a one-way session marker in the grant ID. Logout/revocation/session end removes matching grants and helpers; SOL never auto-attaches an existing pane. |
| Collection | `cops_collect_nodes()` uses `raw/<run-id>` staging and a bounded process tree. Missing workers receive explicit current failures and make IPMI/SSH `partial`. Full, recurring, single-node, and SEL publishers share the PID-owned collection lock. |
| Snapshot history | `cops_snapshot_semantic_id()` ignores collector bookkeeping timestamps but retains operational timestamps. Semantic reuse is bounded by restore interval; node changes/heartbeats remain recorded; existing payloads are not recompressed. |
| Power | `R/power_safety.R` requires exact authorization and LIVE fresh successful Slurm evidence with completed DRAINED and zero jobs. A one-shot confirmation is bound to actor, target, command, expiry, nonce, and evidence hash, which the executor rechecks. |
| Documentation | Markdown raw HTML is escaped and output passes server/browser tag, attribute, and URL allowlists. The unauthenticated site remains limited to the curated catalog and published assets. |

Focused regressions are `tests/test-capability-scope.R`,
`tests/test-collection-generation.R`, `tests/test-console-security.R`,
`tests/test-custom-rules.R`, `tests/test-docs-security.R`,
`tests/test-power-safety.R`, and `tests/test-snapshot-history.R`. They are
offline evidence, not a claim that a deployment is ready for production.

## 1. Executive Summary

COPS is a single-host R/Shiny operations dashboard that runs on `<COPS_MGMT>` and is exposed to browsers through an nginx reverse proxy on `<COPS_FND>`. It collects telemetry from HPC compute nodes using three independent sources:

- **IPMI/BMC** — power state, sensors, FRU, SEL, MC info via local `ipmitool`.
- **SSH/pdsh** — OS, CPU, memory, GPU, filesystem, network, block-device inventory from powered-on nodes.
- **Slurm** — scheduler state, job queues, and node allocation from cluster head nodes.

The three source streams are merged into a canonical per-node JSON model, stored in `<COPS_COLLECTION_DIR>/`, and rendered in a browser as rack views, a node drawer, and operational actions (power, drain/resume, serial consoles, iDRAC). Action and alert emails are rendered from branded HTML templates and sent through the local `sendmail` interface via a durable outbox.

---

## 2. System Purpose

COPS lets HPC operators:

- See a datacenter-wide rack view with per-node power, Slurm state, hardware type, and cluster membership.
- Open a node drawer to inspect sensors, Slurm details, jobs, SEL, BIOS/hardware, and consoles.
- Trigger authorized actions: power on/off/reset/cycle, Slurm drain/resume, SEL clear, and console (SSH/SOL/iDRAC/KVM) launch.
- Maintain a rack CSV, cluster JSON, and BMC credential map.
- Refresh data via a background collector loop that is IPMI-first and SSH-gated.

---

## 3. Architecture

```mermaid
flowchart LR
    Browser -->|HTTPS / WebSocket :443| <COPS_FND>[COPS frontend nginx]
    <COPS_FND> -->|127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>| Tunnel[reverse SSH tunnel]
    Tunnel -->|127.0.0.1:<COPS_SHINY_PORT>| <COPS_MGMT>[COPS Shiny]
    <COPS_MGMT> -->|local| ipmitool[ipmitool to BMCs]
    <COPS_MGMT> -->|pdsh/ssh| Nodes[compute nodes]
    <COPS_MGMT> -->|ssh| SlurmHeads[configured head nodes]
    <COPS_MGMT> -->|127.0.0.1:<COPS_WEBSOCKIFY_PORT>| noVNC[noVNC / websockify]
```

| Host | Role | Trust direction | Key files |
|------|------|-----------------|-----------|
| `<COPS_FND>` | Browser-facing nginx on port <COPS_SHINY_PORT>; also terminates noVNC websocket path. | Inbound only; outbound SSH not required. | `deploy/systemd/cops-hpc-ops-tunnel.service` (originates from <COPS_MGMT>) |
| `<COPS_MGMT>` | Shiny app, collectors, cache, merge engine, console sessions. | Initiates reverse SSH tunnel to <COPS_FND>. Runs `ipmitool` locally, SSH/pdsh to nodes, SSH to Slurm heads. | `<COPS_APP_DIR>`, `<COPS_COLLECTION_DIR>`, `<COPS_BMC_CREDS_FILE>` |
| BMCs | IPMI RMCP+ (`lanplus`) | <COPS_MGMT> connects to BMC IPs from `config/bmc_map.txt`. | `<COPS_BMC_CREDS_FILE>` |
| Compute nodes | SSH/pdsh target for inventory. | <COPS_MGMT> has SSH key; `StrictHostKeyChecking=accept-new`. | `~/.ssh/id_rsa`, `id_ed25519`, `id_ecdsa` |
| Slurm head nodes | SSH target for `sinfo`, `scontrol`, `squeue`, `sacct`. | <COPS_MGMT> SSH key trusted by head nodes. | `config/clusters.json` |

---

## 4. Repository Structure

| Path | Responsibility |
|------|----------------|
| `app.R` | Shiny UI/server, session state, polling, modals, action handlers, rack/slurm/jobs/config views. |
| `R/api_client.R` | Cluster config, node-name conversion, power/maintenance action wrappers, SSH/SOL console, transport abstraction, API-ish endpoints. |
| `R/auth.R` | Credential/role loading, `cops_audit_log`, `cops_guard`, input validators. |
| `R/cache.R` | Snapshot cache read, background refresh start. |
| `R/auth_audit.R`, `R/auth_email.R`, `R/auth_password.R`, `R/auth_permissions.R` | Authentication DB, audit, branded email, password lifecycle, access/capabilities. |
| `R/collect.R` | Full collector: IPMI, SSH, Slurm, merge, raw-node processing, state/progress files. |
| `R/inventory.R` | `cops_normalize_inventory()` merges SSH/BMC/derived data into a canonical hardware inventory. |
| `R/network.R` | Network model, CIDR math and memoized cache, interface classification, health findings, report, and `visNetwork` helpers. |
| `R/network_tree.R` | Stable tree IDs, `tree_index`, lazy child lookup, search, and detail helpers for the Network Topology tab. |
| `R/network_ui.R` | Network Topology tab UI: overview, toolbar, tree, tables, downloads. |
| `R/node_ui.R` | Node drawer tabs: Overview, Topology, Cluster/Groups (Slurm), Jobs, SEL, BIOS/Hardware, Maintenance. |
| `R/rack_config.R` | CSV loading, rack layout validation, overlap detection, add/edit/remove rack helpers. |
| `R/rack_pdf.R` | PDF rack export (color and B/W). |
| `R/rack_ui.R` | Rack rendering, slot appearance, color/state mapping, tooltips, legend. |
| `R/ssh.R` | `ssh` package remote sessions, local/pdsh command execution, banner stripping. |
| `R/metric_registry.R` | Metadata-driven sensor/metric catalog and rule metric choices. |
| `R/rule_engine.R`, `R/incident_engine.R`, `R/rule_ui.R`, `R/rule_server.R` | Stateful metric/service incident engine, notification policy, editor, and server handlers. |
| `R/service_catalog.R`, `R/service_monitor.R` | Persistent systemd discovery catalog and bounded read-only watched-service collection. |
| `R/rule_custom.R`, `R/rule_custom_server.R` | Privileged custom-command rules, scope resolution, CSV normalization, scheduling, and guarded server handlers. |
| `R/notification_config.R`, `R/notification_rules.R`, `R/notification_delivery.R`, `R/notification_engine.R` | Notification config, rule routing, delivery, outbox processing. |
| `R/notification_ui.R` | Config > Notifications tab UI. |
| `R/zzz_brand_email.R` | Branded HTML email template loading and fallback. |
| `R/fetch_progress_ui.R` | Collection progress panel with live log/stream. |
| `R/topology.R` | Node topology tab: `cops_build_layout()`, `cops_server_svg()`, `cops_tab_topology()`, and component detail renderers (`R/topology_detail.R`). |
| `R/zz_console.R` | Console token manager, Xvfb/x11vnc/xterm launcher for VNC/iDRAC/SSH/SOL. |
| `bin/cops-collect` | CLI dispatcher for `cops_collect_all()`. |
| `bin/cops-collect-one-node` | Python GNU-Parallel worker that does one node's IPMI+SSH. |
| `bin/cops-refresh` | Bash daemon: fast Slurm cycle + periodic full IPMI/SSH/Slurm. |
| `bin/cops-fetch-missing` | One-shot "FETCH DATA" wrapper. |
| `bin/cops-console-attach` | Attach to a per-session tmux console. |
| `bin/cops-rack-pdf` | CLI PDF export. |
| `bin/cops-sel-live` / `bin/cops-sync` / `bin/cops-parse-hosts` | Utility scripts. |
| `archive/python/` | Archived legacy Python collector stubs. The active collector is `bin/cops-collect-one-node`. |
| `config/` | `racks.csv`, `clusters.json`, `bmc_map.txt`. |
| `docs/` | Existing markdown docs and infographics (some drift from code). |
| `deploy/systemd/` | `shiny`, `refresh`, `tunnel`, `websockify` services. |
| `www/` | `styles.css`, `topology.css`, `network-topology.css`, `network-topology.js`, `sol_terminal.js`, brand assets. |

---

## 5. Startup Sequence

1. `systemctl start cops-hpc-ops-shiny.service` runs `R -e 'shiny::runApp(..., host="127.0.0.1", port=<COPS_SHINY_PORT>)'`.
2. `app.R` loads `shiny`, `jsonlite`, `digest`, sources all `R/*.R`.
3. `cops_auth_init()` initializes versioned password, session, access, and audit state.
4. `cops_cache_init()` ensures `<COPS_CACHE_DIR>` exists.
5. `cops_cache_start_refresh(15)` starts `bin/cops-refresh` if not running.
6. The user logs in via `output$login_page`; `authenticated` becomes `TRUE`.
7. `output$main_app` renders the rack view; `raw_snapshot` polls `merged/all.json` every 1 s.
8. `view_data` merges snapshot with `config/racks.csv` layout.

---

## 6. Application Lifecycle

- `server()` creates per-session reactive values: `authenticated`, `rack_mode`, `rack_page`, `raw_snapshot`, `cache_mtime`, `snapshot_hash`, `current_node`, `pending_action`, etc.
- `observe()` with `invalidateLater(1000)` polls cache file; `cops_cache_read()` is mtime/text cached to avoid re-parsing.
- `view_data <- reactive({...})` merges snapshot with `rack_layout()`, then
  applies the current session's capability scope before the rack view, node
  drawer, jobs table, issues, and network outputs consume it.
- `observeEvent(input$node_click, ...)` resolves the clicked device to a snapshot key and renders the node drawer.
- `observeEvent(input$confirm_action, ...)` consumes staged actions once;
  power confirmation and live evidence are revalidated before the executor,
  while maintenance uses its exact capability guard.
- No render function directly runs expensive collection; it only reads cache or triggers the background script.

---

## 7. Data Collection

### 7.1 IPMI

- `cops_collect_ipmi()` reads `config/racks.csv` and extracts servers with `type %in% c("cpu","gpu","smp","headnode")` and a valid `bmc_ip`.
- `cops_discover_ipmi_power()` uses `xargs -P <workers>` with a shell worker that runs `ipmitool -I lanplus -H <BMC> -U <user> -E -N 10 -R 2 -C 17 chassis power status`.
- Successful power results are remembered in `bmc_creds.json` via `cops_remember_bmc_profiles()`.
- `cops_collect_ipmi_details()` fetches SDR, temperature SDR, FRU, bounded SEL (last 50), and MC info for `on`/`off` nodes.
- `COPS_NODE_COLLECTOR=1` causes `cops_collect_all()` to use `cops_collect_nodes()` instead: a single Python worker per node (`bin/cops-collect-one-node`) run by GNU Parallel.

### 7.2 SSH

- `cops_collect_ssh()` calls `cops_validate_powered_on_ssh()` once for all eligible nodes.
- Eligibility: `power == "on"`, `bmc_unreachable`, or `unknown`. Only `power == "off"` is skipped.
- The probe is a base64-encoded shell script (`COPS_SSH_PROBE`) passed to `pdsh` fan-out.
- `cops_try_inband_ssh()` retries direct SSH failures through the node's Slurm head node (only for `power=on`).
- `cops_collect_ssh()` then writes `collection/ssh/<host>.json` per node.
- `cops_collect_nodes()` (Python worker path) does both IPMI and SSH in the same process and writes raw `collection/raw/<host>.json` files processed by `cops_process_raw_node_file()`.

### 7.3 Slurm

- `cops_collect_slurm()` SSHes to each cluster head node from `config/clusters.json`.
- It runs a batched command: `sinfo`, `scontrol show node`, `scontrol show partition`, `squeue`, `sacct`.
- Output is split by command section (`cops_split_delimited_output`) and parsed into `collection/slurm/<cluster>/<node>.json`.
- Slurm is independent of IPMI/SSH.

---

## 8. Data Model (Canonical Node Structure)

After `cops_merge_collection()` a node record contains:

```text
node
  hostname, node, rack, ru, type, cluster, high_bw, low_bw, bmc_ip, bmc_user
  power          <- IPMI
  ssh_status     <- SSH
  sources
    ipmi, ssh, slurm  (state, collected_at, raw data)
  bmc
    status, power_state, bmc_ip, temperatures, sensors, sdr, fans, fru, sel, mc_info
  ssh
    state, status, os, hardware, gpu
  inventory        <- normalized hardware inventory
  slurm
    state, reason, partition, gres, cpus, real_memory, alloc_cpus, alloc_mem, active_jobs, jobs, users, raw
  health
    state, reason
  modes
    power_state, health, temperature, utilization, etc.  (for rack rendering)
```

---

## 9. Merge Engine

`cops_merge_collection()` (R/collect.R ~2251):

1. Loads `racks.csv` and builds `slurm_index` once.
2. For each racked device, reads `collection/ipmi/<host>.json`, `collection/ssh/<host>.json`, and the Slurm index.
3. Starts with a base record of rack CSV fields and `sources` placeholders.
4. Overlays IPMI fields (power is authoritative).
5. Overlays SSH fields (`hardware`, `os`, `gpu`, `inventory`, `services`, `node_telemetry`).
6. Overlays Slurm fields (`cluster`, state, allocation, jobs).
7. Creates the `bmc` and `ssh` frontend contract shapes.
8. Calls `cops_update_inventory_facts()` to write discovered `bmc_ip`, `bmc_user`, `cluster`, `high_bw`, `low_bw` back to `racks.csv` (no passwords).
9. Writes `collection/nodes/<host>.json` and `collection/merged/all.json` atomically.

Atomic writes use `cops_write_json_atomic()`: write to a temp file in the same directory, then `file.rename()`.

---

## 10. Cache Model

| Path | Purpose |
|------|---------|
| `<COPS_COLLECTION_DIR>/ipmi/<host>.json` | Last IPMI record. |
| `<COPS_COLLECTION_DIR>/ssh/<host>.json` | Last SSH record. |
| `<COPS_COLLECTION_DIR>/slurm/<cluster>/<node>.json` | Slurm `scontrol`/`sinfo`/`squeue`/`sacct` blocks. |
| `<COPS_COLLECTION_DIR>/nodes/<host>.json` | Per-node merged record. |
| `<COPS_COLLECTION_FILE>` | Full merged snapshot consumed by Shiny. |
| `<COPS_COLLECTION_DIR>/state/<source>.json` | State/progress for each collector. |
| `<COPS_COLLECTION_DIR>/services/watched.json` | Atomic lightweight status cache for services referenced by enabled rules. |
| `<COPS_CACHE_DIR>/snapshot.json` | Legacy cache fallback. |

Stale handling: `cops_record_state()` compares `collected_at` to `max_age` (default `COPS_STALE_SECONDS`). UI uses `cops_inventory_status()` and `look$stale` to gray out stale slots.

---

## 11. Rack System

- `config/racks.csv` is the source of truth for rack layout.
- `cops_load_local_racks()` parses CSV, validates required columns, detects overlaps and duplicates, and computes rack/slot metadata.
- `cops_build_local_rack_slots()` turns rack devices into slot list with multi-U handling.
- `cops_merge_local_racks()` combines layout with snapshot nodes, computes power totals, and creates the `slots` data for rendering.
- `cops_render_rack()` / `cops_render_slot()` emit HTML with `cops-slot-*` classes, cluster badges, state colors, and tooltips.

---

## 12. Node Drawer

`cops_node_drawer()` (R/node_ui.R ~1404) creates tabs:

| Tab | Function | Main data |
|-----|----------|-----------|
| Overview | `cops_tab_overview()` | Power, SSH, Slurm pills, CPU/memory summary, GPU mini-bars. |
| Topology | `cops_tab_topology()` (R/topology.R) | Interactive SVG hardware layout with component counts and detail callouts. |
| Cluster / Groups (Slurm) | `cops_tab_slurm()` | State, partition, GRES, CPU/memory allocation, reasons. |
| Jobs | `cops_tab_jobs()` | Active and recent jobs table. |
| Services | `cops_tab_services()` | Read-only discovered systemd units and structured state. |
| SEL | `cops_tab_sel()` | System event log; on-demand refresh/clear/export. |
| BIOS/Hardware | `cops_tab_bios()` | BIOS version, CPU/drive/network/DIMM tables. |
| Maintenance | `cops_tab_console()` | Console buttons, power controls, drain/resume. |

---

## 13. Node Topology

The node topology tab is implemented by `R/topology.R` and `R/topology_detail.R`.

- `cops_build_layout()` converts live and capacity inventory into SVG component groups.
- `cops_server_svg()` renders the chassis layout.
- `cops_tab_topology()` builds the tab UI, including a source-aware status bar and click handling.
- `cops_hardware_graph()` shows a horizontal bar count of CPU, DIMM, GPU, NIC, FAN, PSU, DRIVE, and PCIe.
- Capacity-only counts are marked with `*` or muted styling so they are not mistaken for live telemetry.

`cops_normalize_inventory()` (R/inventory.R) is the source of counts; live lists remain empty when no telemetry is collected, and model-derived estimates are stored separately under `inv$capacity`.

---

## 14. Slurm

- `config/clusters.json` maps `name -> public_name -> head_node`.
- `cops_collect_one_slurm_cluster()` SSHes to the head node and runs a batched command.
- `cops_build_slurm_index()` parses `scontrol show node` blocks, expands nodelists, and maps by all known name forms (Slurm, legacy, cluster naming convention).
- `cops_slurm_lookup()` and `cops_slurm_color()` handle compound states (`IDLE+DRAIN`, `MIXED+RESERVED`, etc.).

---

## 15. Jobs

- `cops_collect_one_slurm_cluster()` includes `squeue` and `sacct`.
- `cops_build_slurm_index()` attaches `active_jobs`, `users`, and `jobs` to each node record.
- `cops_jobs_table()` and `cops_job_runtime_meter()` render in the Jobs tab.

---

## 16. Authentication

`cops_auth_init()` initializes the versioned SQLite authentication schema once
at process startup. Linux/SSSD establishes identity eligibility, while
`COPS_AUTH_DB` stores salted libsodium password verifiers, access state,
single-use forced-change tokens, sessions, invitations, and audit records.

First-time setup and reset deliver an expiring temporary password out of band.
Temporary-password verification opens only the mandatory change screen; a
normal application session is created after the permanent password is stored.

---

## 17. Authorization

The UI retains viewer/operator/admin presentation roles for compatibility, but
sensitive server behavior is capability-based. `cops_guard_capability()` wraps
`cops_capability_allowed()`, which validates NORMAL auth mode, the bearer-row
owner, and the exact current backend capability. It rejects unauthorized
requests with an error notification. The older `cops_guard()` role hierarchy
remains only as a compatibility shim and is not an authorization bypass.

Cluster grants are data scopes rather than global roles. `view_data()` passes
the layout-enriched snapshot through
`cops_filter_snapshot_for_capabilities()` before dependent outputs render.
Power, maintenance, SEL, collection, inventory, notifications, custom rules,
downloads, and consoles each require their corresponding exact capability.

---

## 18. Consoles

### SSH terminal

- `cops_ssh_term_start()` (R/api_client.R ~742) creates a tmux session named `cops-ssh-<node>` running `ssh -tt ... <target>`.
- `cops_ssh_term_capture/send/stop()` manage the tmux pane.

### SOL

- `cops_sol_start()` (R/api_client.R ~916) deactivates old SOL, activates new, runs inside tmux `cops-sol-<node>`.
- `cops_sol_stop()` sends `~.`, waits, kills tmux session.

### noVNC / iDRAC / KVM

- `cops_console_start()` (R/zz_console.R ~13) writes a token to `<COPS_CONSOLE_TOKEN_FILE>`.
- `cops_console_start_x_session()` launches Xvfb, xterm, x11vnc on a random high port.
- `cops_console_start_x_session_idrac()` launches Chromium in kiosk mode against the iDRAC web UI.
- `www/sol_terminal.js` opens a `noVNC/vnc.html` window with `path=kvm/websockify?token=<session_id>`.

---

## 19. Configuration

| File | Format | Producer | Consumer | Notes |
|------|--------|----------|----------|-------|
| `config/clusters.json` | JSON | Admin | `cops_load_clusters()`, collectors, UI | `clusters[].head_node`, `ipmi.creds_file`, `ssh.max_workers`, `bmc_map_file`. |
| `config/racks.csv` | CSV | Admin/merge engine | `cops_read_inventory()`, rack view, merge | Columns: `hostname`/`device`, `rack`, `ru`, `height`, `cluster`, `high_bw`, `low_bw`, `type`, `bmc_ip`, `bmc_user`, `bmc_check`. `type=PDU` is vertical zero-U; `type=RACK_PDU` occupies its configured RU/height. |
| `rack_pdus.csv` / `COPS_RACK_PDUS_FILE` | CSV | Admin via Racks workspace | Four-bay vertical PDU rails | Rack, slot (1–4), device, rated amps, voltage, phase, feed, display label. |
| `config/bmc_map.txt` | `node:bmc_ip` | Admin | `cops_resolve_bmc_ip()` | Legacy-name keys. |
| `<COPS_BMC_CREDS_FILE>` | JSON | Admin | `cops_bmc_profile_reader()`, `cops_ipmi_power()` | Root-only. Per-node `node_credentials` map. |
| `<COPS_AUTH_DB>` | SQLite | Auth service | `cops_auth_init()` | Root/service-owned; password verifiers, access, sessions, and audit state. |
| `config/fetch_status.json` | JSON | `cops-fetch-missing`, `cops-refresh` | UI progress panel | State, current, total, message. |

**Precedence:**
- Node BMC IP: `racks.csv` `bmc_ip` -> `bmc_map.txt`.
- Cluster membership: rack CSV -> Slurm `cluster` -> heuristic prefix.
- Node name forms: rack CSV uses legacy; snapshot keys use Slurm; `cops_resolve_node()` bridges them.

---

## 20. Deployment

- `cops-hpc-ops-shiny.service`: run Shiny on `127.0.0.1:<COPS_SHINY_PORT>` as root, environment variables point to config/credentials.
- `cops-hpc-ops-tunnel.service`: <COPS_MGMT> `ssh -NT -R 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>:127.0.0.1:<COPS_SHINY_PORT> -R 127.0.0.1:<COPS_WEBSOCKIFY_PORT>:127.0.0.1:<COPS_WEBSOCKIFY_PORT> root@<COPS_FND>`.
- `cops-hpc-ops-refresh.service`: runs `bin/cops-refresh` daemon.
- `cops-hpc-ops-websockify.service`: noVNC/websockify for console VNC traffic.

---

## 21. Background Services

- `bin/cops-refresh` loops every `INTERVAL` seconds (default 120). Fast cycle: `--slurm --force`. Full cycle every `FULL_INTERVAL` (default 900) seconds: `--ipmi --ssh --force`. Uses `flock` to avoid overlap and defers to interactive requests.
- `bin/cops-collect` is the CLI dispatcher for `cops_collect_all()`.
- `bin/cops-collect-one-node` is the Python GNU-Parallel worker.
- `bin/cops-fetch-missing` is the one-shot UI "FETCH DATA" wrapper.

---

## 22. Function Reference

### 22.1 Complete function catalog

| Function | File | Line | Purpose |
|----------|------|------|---------|
| `cops_load_clusters` | api_client.R | 37 | Load `clusters.json`; environment override. |
| `cops_cluster_display` | api_client.R | 81 | Display name from config. |
| `cops_cluster_internal` | api_client.R | 107 | Internal normalized cluster name. |
| `cops_cluster_identity` | api_client.R | 135 | Normalize cluster string. |
| `cops_cluster_exists` | api_client.R | 142 | TRUE if configured. |
| `cops_cluster_color` | api_client.R | 156 | Color for cluster badge. |
| `cops_is_head_node` | api_client.R | 179 | Detect head/infrastructure hosts. |
| `cops_save_clusters` | api_client.R | 195 | Save cluster JSON. |
| `cops_setup_passwordless_ssh` | api_client.R | 226 | Initial key copy helper. |
| `cops_validate_node` | api_client.R | 294 | Validate node name. |
| `cops_validate_jobid` | api_client.R | 304 | Validate job ID. |
| `cops_slurm_name` | api_client.R | 337 | Legacy -> Slurm name. |
| `cops_legacy_name` | api_client.R | 351 | Slurm -> legacy name. |
| `cops_apply_naming` | api_client.R | 365 | Apply cluster naming convention forward. |
| `cops_apply_naming_reverse` | api_client.R | 408 | Reverse cluster naming. |
| `cops_compress_ranges` | api_client.R | 459 | Compress node ranges. |
| `cops_resolve_node` | api_client.R | 512 | Resolve a name to snapshot key. |
| `cops_slurm_maintain` | api_client.R | 523 | Slurm drain/resume via ssh. |
| `cops_ipmi_power` | api_client.R | 584 | Power action wrapper. |
| `cops_b64` | api_client.R | 686 | Base64-encode shell command. |
| `cops_ssh_bash` | api_client.R | 704 | Remote SSH with base64 script. |
| `cops_ssh_term_session_name` | api_client.R | 728 | tmux session name. |
| `cops_ssh_term_start` | api_client.R | 742 | Start SSH tmux. |
| `cops_ssh_term_stop` | api_client.R | 798 | Stop SSH tmux. |
| `cops_ssh_term_capture` | api_client.R | 809 | Capture tmux pane. |
| `cops_ssh_term_send` | api_client.R | 821 | Send keys to tmux. |
| `cops_sol_session_name` | api_client.R | 852 | SOL tmux name. |
| `cops_sol_remote_command` | api_client.R | 871 | Build ipmitool SOL script. |
| `cops_sol_start` | api_client.R | 916 | Start SOL tmux. |
| `cops_sol_stop` | api_client.R | 966 | Stop SOL tmux. |
| `cops_sol_capture` | api_client.R | 984 | Capture SOL tmux. |
| `cops_sol_send` | api_client.R | 1000 | Send to SOL tmux. |
| `cops_parse_sel_raw` | api_client.R | 1034 | Parse SEL text. |
| `cops_sel_events` | api_client.R | 1078 | Get SEL events. |
| `cops_extract_json` | api_client.R | 1094 | Extract JSON from banner. |
| `cops_transport_ssh` | api_client.R | 1109 | SSH transport wrapper. |
| `cops_transport_http` | api_client.R | 1123 | HTTP placeholder. |
| `cops_error` / `cops_call` / `cops_api_*` | api_client.R | 1131+ | API client helpers. |
| `cops_load_auth` | auth.R | 28 | Load credentials/role. |
| `cops_require_authenticated` | auth.R | 67 | Reactive auth check. |
| `cops_require_role` | auth.R | 78 | Role check. |
| `cops_guard` | auth.R | 95 | UI guard (currently bypasses role). |


| `cops_validate_drain_reason` | auth.R | 142 | Drain reason validator. |

| `cops_cache_init` | cache.R | 26 | Ensure cache dir. |
| `cops_cache_read` | cache.R | 35 | Read snapshot with mtime cache. |
| `cops_cache_info` | cache.R | 70 | Cache metadata. |
| `cops_cache_start_refresh` | cache.R | 82 | Start refresh daemon. |
| `cops_cache_refresh_now` | cache.R | 103 | Trigger one refresh. |
| `cops_source_max_age` | collect.R | 37 | Staleness threshold per source. |
| `cops_ensure_collection_dirs` | collect.R | 53 | Create collection dirs. |
| `cops_write_json_atomic` | collect.R | 60 | Atomic JSON write. |
| `cops_write_text_atomic` | collect.R | 71 | Atomic text write. |
| `cops_timestamp` | collect.R | 80 | ISO UTC timestamp. |
| `cops_parse_timestamp` | collect.R | 82 | Parse ISO timestamp. |
| `cops_record_state` | collect.R | 87 | Stale state classification. |
| `cops_write_source_state` | collect.R | 102 | Write source state. |
| `cops_fetch_progress_*` | collect.R | 167+ | Live progress tracking. |
| `cops_process_raw_node_file` | collect.R | 291 | Convert raw worker JSON to ipmi/ssh files. |
| `cops_collect_nodes` | collect.R | 481 | GNU-Parallel single-node collection. |
| `cops_read_inventory` | collect.R | 649 | Read racks CSV. |
| `cops_clean_scalar` | collect.R | 673 | Normalize scalar. |
| `cops_inventory_servers` | collect.R | 679 | Filter to collectable servers. |
| `cops_bmc_creds` | collect.R | 695 | Return BMC creds path. |
| `cops_bmc_profile_reader` | collect.R | 706 | Python profile reader string. |
| `cops_bmc_profile_usernames` | collect.R | 719 | Profile ID -> username. |
| `cops_remember_bmc_profiles` | collect.R | 737 | Save per-node profile matches. |
| `cops_ipmi_power_state` | collect.R | 760 | Parse power text. |
| `cops_ipmi_cmd` | collect.R | 770 | Build ipmitool shell command. |
| `cops_discover_ipmi_power` | collect.R | 784 | Parallel power discovery. |
| `cops_collect_ipmi_details` | collect.R | 826 | Parallel BMC detail fetch. |
| `cops_worker_count` | collect.R | 895 | Resolve worker count. |
| `cops_resolve_bmc_ip` | collect.R | 918 | Resolve BMC IP from map. |
| `cops_collect_ipmi` | collect.R | 936 | Full IPMI sweep. |
| `cops_ipmi_sdr/sensors/fru/sel/mc_info` | collect.R | 1082+ | Individual ipmitool runners. |
| `cops_ipmi_sensor_summary/temperatures/fans` | collect.R | 1117+ | SDR parsers. |
| `cops_ipmi_for_node` | collect.R | 1178 | Read cached IPMI record. |
| `cops_classify_ssh_error` | collect.R | 1185 | Map SSH status to text. |
| `cops_group_pdsh_lines` | collect.R | 1232 | Group pdsh output. |
| `cops_validate_powered_on_ssh` | collect.R | 1261 | pdsh reachability probe. |
| `cops_try_inband_ssh` | collect.R | 1323 | Head-node SSH fallback. |
| `cops_collect_ssh` | collect.R | 1346 | Full SSH sweep. |
| `cops_parse_probe_sections` | collect.R | 1517 | Split SSH probe output. |
| `cops_parse_os_release` | collect.R | 1534 | Parse `/etc/os-release`. |
| `cops_parse_ssh_hardware` | collect.R | 1541 | Parse `free`/`uptime`/load. |
| `cops_parse_node_detail` | collect.R | 1560 | Parse `sys_vendor`/`kernel`. |
| `cops_inv_sub/value/mhz/mb` | collect.R | 1569+ | dmidecode/lscpu helpers. |
| `cops_parse_ssh_inventory` | collect.R | 1605 | Parse full SSH inventory. |
| `cops_parse_filesystems` | collect.R | 1817 | Parse `df`. |
| `cops_parse_nvidia_smi` | collect.R | 1832 | Parse `nvidia-smi`. |
| `cops_collect_one_slurm_cluster` | collect.R | 1894 | SSH to head and batch Slurm. |
| `cops_split_delimited_output` | collect.R | 1957 | Split batched output. |
| `cops_collect_slurm` | collect.R | 1993 | Full Slurm sweep. |
| `cops_slurm_clusters_from_cache` | collect.R | 2026 | Derive clusters from cache. |
| `cops_slurm_node_clusters` | collect.R | 2046 | Node -> cluster map. |
| `cops_node_cluster` | collect.R | 2071 | Resolve node cluster. |
| `cops_cluster_head_node` | collect.R | 2102 | Cluster -> head. |
| `cops_read_ipmi/ssh/slurm` | collect.R | 2118+ | Read source files. |
| `cops_slurm_field/display_state` | collect.R | 2154+ | Slurm field/label helpers. |
| `cops_build_slurm_index` | collect.R | 2166 | Parse and index all Slurm data. |
| `cops_merge_collection` | collect.R | 2251 | Merge all sources. |
| `cops_update_inventory_facts` | collect.R | 2569 | Sync discovered facts to CSV. |
| `cops_collect_all` | collect.R | 2626 | Top-level collector. |
| `cops_vendor_short` | inventory.R | 6 | Vendor short name. |
| `cops_merge_item` | inventory.R | 33 | Merge missing fields. |
| `cops_normalize_inventory` | inventory.R | 47 | Canonical hardware inventory. |
| `cops_or_empty/or_num` | inventory.R | 350+ | Safe coalesce. |
| UI helpers in `R/node_ui.R`, `R/rack_ui.R`, `R/topology.R`, `R/rack_pdf.R`, `R/zz_console.R` | — | — | See source grep. |

### 22.2 Detailed reference for critical functions

#### `cops_collect_all()`

- **File:** `R/collect.R` ~2626
- **Inputs:** `sources` (`ipmi`/`ssh`/`slurm`), `force`
- **Outputs:** Invisible NULL; writes `collection/{ipmi,ssh,slurm}/`, `collection/nodes/`, `collection/merged/all.json`, `collection/state/*.json`.
- **Side effects:** Creates lock dir, runs collectors, merges.
- **Failure:** Stops if lock exists and owner alive.

#### `cops_merge_collection()`

- **File:** `R/collect.R` ~2251
- **Inputs:** none
- **Outputs:** `all.json` and per-node JSON.
- **Side effects:** Reads all source files; updates `racks.csv` facts.
- **Failure:** Silently returns NULL if no racks.

#### `cops_capability_allowed()` / `cops_guard_capability()`

- **File:** `R/auth.R`
- **Inputs:** authentication state, username, exact capability, bearer token,
  and (for UI feedback) session
- **Outputs:** TRUE/FALSE
- **Side effects:** the predicate is silent; the guard shows a denial
  notification.
- **Security note:** Rechecks NORMAL mode, token ownership, and exact backend
  capability without extending the session.

---

## 23. CLI Reference

| Script | Purpose | Caller | Key options |
|--------|---------|--------|-------------|
| `bin/cops-collect` | Rscript dispatcher | `cops-refresh`, `cops-fetch-missing`, manual | `--ipmi`, `--ssh`, `--slurm`, `--all`, `--force` |
| `bin/cops-collect-one-node` | Python GNU-Parallel worker | `cops_collect_nodes()` | Validated node fields, paths, probe, and collection run ID |
| `bin/cops-refresh` | Daemon refresh loop | systemd | `<interval>`; `once`; `--slurm` |
| `bin/cops-fetch-missing` | One-shot UI fetch | Shiny button | `--ipmi`, `--ssh`, `--slurm`, `--all`, `-v`, `-vv` |
| `bin/cops-console-attach` | Attach to tmux console | operator shell | `<session_id>` |
| `bin/cops-rack-pdf` | PDF export | `R/rack_pdf.R` | — |
| `bin/cops-sel-live` / `cops-sync` / `cops-parse-hosts` | Utilities | ad-hoc | — |

---

## 24. Failure Modes

| Scenario | Expected behavior | Current code path |
|----------|-------------------|-------------------|
| IPMI unreachable | `power = "bmc_unreachable"`; SSH still attempted. | `cops_ipmi_power_state()`, `cops_collect_ssh()` ~1400. |
| IPMI says off | SSH skipped; record `ssh_status = "not_attempted_powered_off"`. | `cops_collect_ssh()` ~1406. |
| SSH key rejected | `ssh_status = "authentication_failed"`; power preserved. | `cops_classify_ssh_error()` ~1185. |
| Slurm head down | Source state is non-success and must retain independent provenance. | `cops_collect_slurm()` |
| Cache malformed | `cops_cache_read()` returns NULL; rack view falls back to CSV. | `R/cache.R` ~35. |
| Lock owned by a live publisher | Another publisher stops with "collection already running". | `cops_collection_lock_acquire()` |
| Node worker missing or timed out | Current failed IPMI/SSH records are written and generation state is `partial`. | `cops_collect_nodes()` |
| `cops_parse_ssh_inventory()` called with NULL/empty | Returns an empty inventory structure; no error. | `cops_parse_ssh_inventory()` |

---

## 25. Security Model

- Credentials: loaded from root-only files, passed to `ipmitool` via `IPMI_PASSWORD`/`-E`, never command-line `-P`.
- SSH keys: pre-shared; no passwords in code.
- Node/power command validation: `cops_validate_node()` rejects shell metacharacters.
- Action gating: `R/power_safety.R` requires current trusted Slurm provenance,
  completed DRAINED, zero jobs, an exact capability, and evidence-bound
  confirmation before IPMI execution.
- Reverse tunnel: <COPS_MGMT> initiates to <COPS_FND>; <COPS_FND> has no SSH trust to <COPS_MGMT>.
- Shiny binds `127.0.0.1:<COPS_SHINY_PORT>` only.
- Custom-rule Bash/Python is deliberate remote code execution and is isolated
  behind dedicated manage/execute capabilities. `cops_ipmi_power()` resolves
  canonical live evidence and uses the collector credential/executor boundary;
  it does not construct a browser-influenced temporary Bash script.

---

## 26. Testing

- Test files under `tests/` include collection, authentication, authorization,
  power, notification, console, snapshot, documentation, network, report, and
  UI regressions.
- Test status must be established from the current commit in an isolated
  environment; this historical document does not assert a production result.
- Run: `for f in tests/test-*.R; do Rscript --vanilla "$f"; done`
- `Rscript --vanilla -e 'res <- parse("R/network.R"); cat("network.R parses OK\n")'` (also for `R/network_tree.R`, `R/network_ui.R`, `app.R`).
- `./bin/cops-sanity-check` validates repository, security, configuration, services, ports, and parse status.
- Remaining verification is primarily browser-level interaction, live
  transport/infrastructure behavior, and repeatable performance baselines;
  offline structural UI/security regressions now cover the major boundaries.

---

## 27. Known Technical Debt

1. `R/topology.R` now contains the active node topology SVG layout and detail renderers (`R/topology_detail.R`).
2. Exact capability guards are the current boundary; new outputs and handlers
   still require review so no unguarded data or action path is introduced.
3. `cops_normalize_inventory()` now separates live records from model-derived capacity estimates (`inv$capacity`).
4. Duplicate SSH probe parsing was consolidated into `cops_parse_probe_sections()`.
5. `cops_parse_ssh_inventory()` handles NULL/empty input as of 2026-08-21.
6. The disconnected Python stubs in `python/` were archived under `archive/python/`.
7. `app.R` source-loading logic was extracted to `R/app_sources.R`.
8. Brand colors are not fully applied to CSS.

---

## 28. Troubleshooting

1. **Tests:** run the documented offline suite from the current commit; do not
   infer current status from this historical reference.
2. **Network flow not populating:** verify `collection/merged/all.json` exists and the network model/flow modules parse.
3. **No rack data:** check `COPS_RACKS` env var and `config/racks.csv`; run `cops_load_local_racks()` in R.
3. **Stuck collection:** check `<COPS_COLLECTION_DIR>/.collect.lock` and stale PID.
4. **Empty node drawer:** verify `collection/merged/all.json` exists and has node key matching rack CSV name.

---

## 29. Notifications and Action-Triggered Email

COPS sends branded HTML/plain-text email through the local `sendmail` interface.

- Configuration: `config/notifications.yml` loaded by `R/notification_config.R`.
- Outbox and delivery: `R/notification_delivery.R`, `R/notification_engine.R`,
  `R/notification_rules.R`, plus `bin/cops-notify process`.
- User rule path: cached metric/watched-service evidence → `R/rule_engine.R`
  evaluator → `R/incident_engine.R` persistent lifecycle → grouping/optional
  aggregation → durable outbox. Evaluation remains in the single background
  worker and never runs from a passive Shiny session.
- Service discovery: the full SSH probe enumerates units into
  `service_catalog`; enabled service rules produce one bounded read-only
  `systemctl show` fanout and atomically publish `services/watched.json`.
- Incident state persists trigger/recovery qualification, active incident ID,
  repeat count, escalation, suppression, and missing-data state. Node
  connectivity/staleness suppresses dependent service rules instead of
  reporting every service as failed.
- Event routing:
  - `MAINT` (drain/resume) → `maintenance_actions` rule →
    `www/brand/email/maintenance-alert.html`
  - `POWER` (IPMI ON/OFF/Reset) → `power_actions` rule →
    `www/brand/email/power-alert.html`
  - `AUDIT` (state-changing actions) → `audit_alerts` rule →
    `www/brand/email/audit-alert.html`
- `cops_audit_log()` (R/auth.R) records every action; it queues an `AUDIT` event
  when `audit_alerts` is enabled, except for login/logout, rule triggers, and
  mail transport events.
- `app.R` calls `cops_notify_process_outbox()` immediately after a successful
  maintenance or power action so confirmation email is sent without waiting for
  the next refresh cycle.
- Branded templates include enrollment, reset, access, critical, recovery, SEL,
  Slurm, maintenance, power, audit, daily digest, and weekly report.

---

## 30. UI Counter Removal

Live per-second counters were removed from the collection progress panel,
node sensor freshness line, and the top-bar cache-refresh badge. The remaining
indicators are static or periodic status markers.
5. **Console not loading:** verify `cops-hpc-ops-websockify.service` and `console-tokens` file.

---

## 29. Network Topology

The Network Topology tab is implemented by `R/network.R`, `R/network_tree.R`, `R/network_ui.R`, `www/network-topology.js`, and `www/network-topology.css`.

### Data flow

```text
cops_cache_read() -> view_data()
                         ├── model structural key -> cops_network_build() -> NETWORK_MODEL_CACHE
                         └── flow structural key  -> cops_network_flow_model() -> NETWORK_FLOW_CACHE
                                                        ↓
                                      Mounted NOC flow + unchanged table tabs
```

Both structural keys exclude CPU/GPU/memory/job/temperature/fan data. The flow
key also excludes rack-only fields, so normal polling and layout edits cannot
replace the flow DOM unnecessarily.

### Key data structures

- `interfaces` — flat list of normalized interface records (one per NIC per node).
- `subnets` — CIDR-keyed subnet records with classification, gateway, counts,
  capacity, and interface membership.
- `indexes` — `host_to_ifaces`, `iface_to_subnets`, `hostiface_to_subnets`,
  `ip_to_ifaces`, `ip_to_subnets`, `cidr_cache`, plus first-subnet mappings.
- `findings_by_subnet` / `findings_by_host` / `findings_by_iface` — precomputed
  counts and finding samples.
- `tree_index` — retained stable IDs, child/search indexes, `flow_rows`, and
  search-aligned CIDR/host vectors.
- `network_flow_model` — compact domains/subnets plus lazy `nodes_by_subnet`;
  the initial browser payload excludes node children.

### Client interaction

- `cops:flow-model` sends the root and domain/subnet summaries only when the
  structural fingerprint changes.
- `cops_network_flow_expand` requests one subnet's node children;
  `cops:flow-nodes` appends them in place.
- `cops:flow-focus` emphasizes search/filter results without rebuilding the
  flow model.
- Subnet body selection opens the existing detail modal; the `+` control
  expands its nodes inline.
- Zoom buttons, `Ctrl`/`Cmd` wheel, Fit, pointer drag, and scrollbars control the
  mounted canvas.
- `main_nav` and `network_tabs` are persisted separately in browser storage and
  restored after authentication/UI reconstruction.

### Performance notes

- CIDR parse/containment uses `COPS_CIDR_CACHE` with bounded pruning.
- Interface normalization and findings remain vectorized and indexed.
- On the 512-node snapshot: network build ~4.55 s, warm flow projection ~53 ms,
  initial shell/payload preparation ~23 ms, representative Chromium DOM render
  ~26 ms, search ~1 ms, payload ~4.5 KB.
- The historical nested findings/infographic path measured ~17.47 s on the same
  snapshot and is not used by the active Topology tab.
