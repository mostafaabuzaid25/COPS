# COPS — Codebase Reference

**Version:** 1.1 (generated from source audit, 2026-08-21)

This document is a reverse-engineered reference of the COPS (Cluster Operations Platform & Services) application as it exists today. It is based on the actual source files, configuration, scripts, deployment units, and runtime behavior, not on existing documentation.

---

## 1. Executive Summary

COPS is a single-host R/Shiny operations dashboard that runs on `<COPS_MGMT>` and is exposed to browsers through an nginx reverse proxy on `<COPS_FND>`. It collects telemetry from HPC compute nodes using three independent sources:

- **IPMI/BMC** — power state, sensors, FRU, SEL, MC info via local `ipmitool`.
- **SSH/pdsh** — OS, CPU, memory, GPU, filesystem, network, block-device inventory from powered-on nodes.
- **Slurm** — scheduler state, job queues, and node allocation from cluster head nodes.

The three source streams are merged into a canonical per-node JSON model, stored in `<COPS_COLLECTION_DIR>/`, and rendered in a browser as rack views, a node drawer, and operational actions (power, drain/resume, serial consoles, iDRAC).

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
    Browser -->|http://<COPS_FND>:<COPS_SHINY_PORT>| <COPS_FND>[COPS frontend nginx]
    <COPS_FND> -->|127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>| Tunnel[reverse SSH tunnel]
    Tunnel -->|127.0.0.1:<COPS_SHINY_PORT>| <COPS_MGMT>[COPS Shiny]
    <COPS_MGMT> -->|local| ipmitool[ipmitool to BMCs]
    <COPS_MGMT> -->|pdsh/ssh| Nodes[compute nodes]
    <COPS_MGMT> -->|ssh| SlurmHeads[configured head nodes]
    <COPS_MGMT> -->|127.0.0.1:<COPS_WEBSOCKIFY_PORT>| noVNC[noVNC / websockify]
```

| Host | Role | Trust direction | Key files |
|------|------|-----------------|-----------|
| `<COPS_FND>` | Browser-facing nginx on port <COPS_SHINY_PORT>; also terminates noVNC websocket path. | Inbound only; outbound SSH not required. | `deploy/systemd/ksl-hpc-ops-tunnel.service` (originates from <COPS_MGMT>) |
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
| `R/auth.R` | Credential/role loading, `ksl_guard`, input validators. |
| `R/cache.R` | Snapshot cache read, background refresh start. |
| `R/collect.R` | Full collector: IPMI, SSH, Slurm, merge, raw-node processing, state/progress files. |
| `R/inventory.R` | `ksl_normalize_inventory()` merges SSH/BMC/derived data into a canonical hardware inventory. |
| `R/node_ui.R` | Node drawer tabs: Overview, Sensors, Slurm, Jobs, SEL, BIOS/Hardware, Maintenance. |
| `R/rack_config.R` | CSV loading, rack layout validation, overlap detection, add/edit/remove rack helpers. |
| `R/rack_pdf.R` | PDF rack export (color and B/W). |
| `R/rack_ui.R` | Rack rendering, slot appearance, color/state mapping, tooltips, legend. |
| `R/ssh.R` | `ssh` package remote sessions, local/pdsh command execution, banner stripping. |
| `R/topology.R` | SVG helpers, sensor dashboard (`ksl_tab_sensors`), legacy topology layout (now mostly dead). |
| `R/zz_console.R` | Console token manager, Xvfb/x11vnc/xterm launcher for VNC/iDRAC/SSH/SOL. |
| `bin/ksl-collect` | CLI dispatcher for `ksl_collect_all()`. |
| `bin/ksl-collect-one-node` | Python GNU-Parallel worker that does one node's IPMI+SSH. |
| `bin/ksl-refresh` | Bash daemon: fast Slurm cycle + periodic full IPMI/SSH/Slurm. |
| `bin/ksl-fetch-missing` | One-shot "FETCH DATA" wrapper. |
| `bin/ksl-console-attach` | Attach to a per-session tmux console. |
| `bin/ksl-rack-pdf` | CLI PDF export. |
| `bin/ksl-sel-live` / `bin/ksl-sync` / `bin/ksl-parse-hosts` | Utility scripts. |
| `python/` | Legacy/disconnected Python collector (`ksl_api.py`, `ksl_collector.py`). Not referenced by current R flow. |
| `config/` | `racks.csv`, `clusters.json`, `bmc_map.txt`. |
| `docs/` | Existing markdown docs and infographics (some drift from code). |
| `deploy/systemd/` | `shiny`, `refresh`, `tunnel`, `websockify` services. |
| `www/` | `styles.css`, `topology.css`, `sol_terminal.js`, brand assets (after this audit). |

---

## 5. Startup Sequence

1. `systemctl start ksl-hpc-ops-shiny.service` runs `R -e 'shiny::runApp(..., host="127.0.0.1", port=<COPS_SHINY_PORT>)'`.
2. `app.R` loads `shiny`, `jsonlite`, `digest`, sources all `R/*.R`.
3. `ksl_load_auth()` reads `KSL_APP_PASSWORD`/`KSL_APP_PASSWORD_FILE` or `<COPS_AUTH_LEGACY_PASSWORD_FILE>`.
4. `ksl_cache_init()` ensures `<COPS_CACHE_DIR>` exists.
5. `ksl_cache_start_refresh(15)` starts `bin/ksl-refresh` if not running.
6. The user logs in via `output$login_page`; `authenticated` becomes `TRUE`.
7. `output$main_app` renders the rack view; `raw_snapshot` polls `merged/all.json` every 1 s.
8. `view_data` merges snapshot with `config/racks.csv` layout.

---

## 6. Application Lifecycle

- `server()` creates per-session reactive values: `authenticated`, `rack_mode`, `rack_page`, `raw_snapshot`, `cache_mtime`, `snapshot_hash`, `current_node`, `pending_action`, etc.
- `observe()` with `invalidateLater(1000)` polls cache file; `ksl_cache_read()` is mtime/text cached to avoid re-parsing.
- `view_data <- reactive({...})` merges snapshot with `rack_layout()`; the rack view, node drawer, jobs table, and issues view all depend on it.
- `observeEvent(input$node_click, ...)` resolves the clicked device to a snapshot key and renders the node drawer.
- `observeEvent(input$confirm_action, ...)` executes power/maintenance actions after `ksl_guard()`.
- No render function directly runs expensive collection; it only reads cache or triggers the background script.

---

## 7. Data Collection

### 7.1 IPMI

- `ksl_collect_ipmi()` reads `config/racks.csv` and extracts servers with `type %in% c("cpu","gpu","smp","headnode")` and a valid `bmc_ip`.
- `ksl_discover_ipmi_power()` uses `xargs -P <workers>` with a shell worker that runs `ipmitool -I lanplus -H <BMC> -U <user> -E -N 10 -R 2 -C 17 chassis power status`.
- Successful power results are remembered in `bmc_creds.json` via `ksl_remember_bmc_profiles()`.
- `ksl_collect_ipmi_details()` fetches SDR, temperature SDR, FRU, bounded SEL (last 50), and MC info for `on`/`off` nodes.
- `KSL_NODE_COLLECTOR=1` causes `ksl_collect_all()` to use `ksl_collect_nodes()` instead: a single Python worker per node (`bin/ksl-collect-one-node`) run by GNU Parallel.

### 7.2 SSH

- `ksl_collect_ssh()` calls `ksl_validate_powered_on_ssh()` once for all eligible nodes.
- Eligibility: `power == "on"`, `bmc_unreachable`, or `unknown`. Only `power == "off"` is skipped.
- The probe is a base64-encoded shell script (`KSL_SSH_PROBE`) passed to `pdsh` fan-out.
- `ksl_try_inband_ssh()` retries direct SSH failures through the node's Slurm head node (only for `power=on`).
- `ksl_collect_ssh()` then writes `collection/ssh/<host>.json` per node.
- `ksl_collect_nodes()` (Python worker path) does both IPMI and SSH in the same process and writes raw `collection/raw/<host>.json` files processed by `ksl_process_raw_node_file()`.

### 7.3 Slurm

- `ksl_collect_slurm()` SSHes to each cluster head node from `config/clusters.json`.
- It runs a batched command: `sinfo`, `scontrol show node`, `scontrol show partition`, `squeue`, `sacct`.
- Output is split by command section (`ksl_split_delimited_output`) and parsed into `collection/slurm/<cluster>/<node>.json`.
- Slurm is independent of IPMI/SSH.

---

## 8. Data Model (Canonical Node Structure)

After `ksl_merge_collection()` a node record contains:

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

`ksl_merge_collection()` (R/collect.R ~2251):

1. Loads `racks.csv` and builds `slurm_index` once.
2. For each racked device, reads `collection/ipmi/<host>.json`, `collection/ssh/<host>.json`, and the Slurm index.
3. Starts with a base record of rack CSV fields and `sources` placeholders.
4. Overlays IPMI fields (power is authoritative).
5. Overlays SSH fields (`hardware`, `os`, `gpu`, `inventory`, `node_telemetry`).
6. Overlays Slurm fields (`cluster`, state, allocation, jobs).
7. Creates the `bmc` and `ssh` frontend contract shapes.
8. Calls `ksl_update_inventory_facts()` to write discovered `bmc_ip`, `bmc_user`, `cluster`, `high_bw`, `low_bw` back to `racks.csv` (no passwords).
9. Writes `collection/nodes/<host>.json` and `collection/merged/all.json` atomically.

Atomic writes use `ksl_write_json_atomic()`: write to a temp file in the same directory, then `file.rename()`.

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
| `<COPS_CACHE_DIR>/snapshot.json` | Legacy cache fallback. |

Stale handling: `ksl_record_state()` compares `collected_at` to `max_age` (default `KSL_STALE_SECONDS`). UI uses `ksl_inventory_status()` and `look$stale` to gray out stale slots.

---

## 11. Rack System

- `config/racks.csv` is the source of truth for rack layout.
- `ksl_load_local_racks()` parses CSV, validates required columns, detects overlaps and duplicates, and computes rack/slot metadata.
- `ksl_build_local_rack_slots()` turns rack devices into slot list with multi-U handling.
- `ksl_merge_local_racks()` combines layout with snapshot nodes, computes power totals, and creates the `slots` data for rendering.
- `ksl_render_rack()` / `ksl_render_slot()` emit HTML with `ksl-slot-*` classes, cluster badges, state colors, and tooltips.

---

## 12. Node Drawer

`ksl_node_drawer()` (R/node_ui.R ~1404) creates tabs:

| Tab | Function | Main data |
|-----|----------|-----------|
| Overview | `ksl_tab_overview()` | Power, SSH, Slurm pills, CPU/memory summary, GPU mini-bars. |
| Sensors | `ksl_tab_sensors()` (R/node_ui.R ~867 and R/topology.R ~1044) | Fan RPM gauges, temperature bars, hardware summary graph. |
| Slurm | `ksl_tab_slurm()` | State, partition, GRES, CPU/memory allocation, reasons. |
| Jobs | `ksl_tab_jobs()` | Active and recent jobs table. |
| SEL | `ksl_tab_sel()` | System event log; on-demand refresh/clear/export. |
| BIOS/Hardware | `ksl_tab_bios()` | BIOS version, CPU/drive/network/DIMM tables. |
| Maintenance | `ksl_tab_console()` | Console buttons, power controls, drain/resume. |

---

## 13. Sensors

The current sensor dashboard lives in `R/topology.R` (`ksl_tab_sensors()` ~1044) and is rendered from `R/node_ui.R` (`ksl_tab_sensors()` ~867 currently calls the topology version).

- Fans: `ksl_gauge_svg()` semicircular arc. `ksl_pct_color()` color-ramp: green <50%, amber <75%, red.
- Temperatures: `ksl_temp_bar()` thermometer bar with same color ramp; `max()` derived from visible values.
- Power: `bmc$power_total` shown as a numeric card.
- Hardware summary: `ksl_hardware_graph()` horizontal bar counts of CPU, DIMM, GPU, NIC, FAN, PSU, DRIVE, PCIe.

`ksl_normalize_inventory()` (R/inventory.R ~47) is the source of counts; it still falls back to model-derived placeholder counts when real data is missing.

---

## 14. Slurm

- `config/clusters.json` maps `name -> public_name -> head_node`.
- `ksl_collect_one_slurm_cluster()` SSHes to the head node and runs a batched command.
- `ksl_build_slurm_index()` parses `scontrol show node` blocks, expands nodelists, and maps by all known name forms (Slurm, legacy, cluster naming convention).
- `ksl_slurm_lookup()` and `ksl_slurm_color()` handle compound states (`IDLE+DRAIN`, `MIXED+RESERVED`, etc.).

---

## 15. Jobs

- `ksl_collect_one_slurm_cluster()` includes `squeue` and `sacct`.
- `ksl_build_slurm_index()` attaches `active_jobs`, `users`, and `jobs` to each node record.
- `ksl_jobs_table()` and `ksl_job_runtime_meter()` render in the Jobs tab.

---

## 16. Authentication

`ksl_load_auth()` (R/auth.R ~28) reads:

1. `KSL_APP_PASSWORD` env var.
2. `KSL_APP_PASSWORD_FILE` env var.
3. `<COPS_AUTH_LEGACY_PASSWORD_FILE>`.
4. Falls back to unconfigured dev mode (warning, `role = "viewer"`).

Login in `app.R` ~193 uses SHA-256 comparison of the password. `session_role` is set at session start.

---

## 17. Authorization

Roles: `viewer`, `operator`, `admin`.

`ksl_guard()` (R/auth.R ~95) currently only checks `authenticated`; it does **not** enforce the required role (the role check is commented/bypassed as "DEV ONLY"). `ksl_require_role()` exists for future strict enforcement.

Server-side enforcement is visible in `app.R`:
- `refresh` requires `operator`.
- `refresh_full` requires `admin`.
- Power, maintenance, SEL clear, rack edit, cluster config require `admin`.

Because `ksl_guard()` is bypassed, in practice any authenticated user can reach most handlers. **This is a security finding (P0).**

---

## 18. Consoles

### SSH terminal

- `ksl_ssh_term_start()` (R/api_client.R ~742) creates a tmux session named `ksl-ssh-<node>` running `ssh -tt ... <target>`.
- `ksl_ssh_term_capture/send/stop()` manage the tmux pane.

### SOL

- `ksl_sol_start()` (R/api_client.R ~916) deactivates old SOL, activates new, runs inside tmux `ksl-sol-<node>`.
- `ksl_sol_stop()` sends `~.`, waits, kills tmux session.

### noVNC / iDRAC / KVM

- `ksl_console_start()` (R/zz_console.R ~13) writes a token to `<COPS_CONSOLE_TOKEN_FILE>`.
- `ksl_console_start_x_session()` launches Xvfb, xterm, x11vnc on a random high port.
- `ksl_console_start_x_session_idrac()` launches Chromium in kiosk mode against the iDRAC web UI.
- `www/sol_terminal.js` opens a `noVNC/vnc.html` window with `path=kvm/websockify?token=<session_id>`.

---

## 19. Configuration

| File | Format | Producer | Consumer | Notes |
|------|--------|----------|----------|-------|
| `config/clusters.json` | JSON | Admin | `ksl_load_clusters()`, collectors, UI | `clusters[].head_node`, `ipmi.creds_file`, `ssh.max_workers`, `bmc_map_file`. |
| `config/racks.csv` | CSV | Admin/merge engine | `ksl_read_inventory()`, rack view, merge | Columns: `hostname`/`device`, `rack`, `ru`, `height`, `cluster`, `high_bw`, `low_bw`, `type`, `bmc_ip`, `bmc_user`, `bmc_check`. |
| `config/bmc_map.txt` | `node:bmc_ip` | Admin | `ksl_resolve_bmc_ip()` | Legacy-name keys. |
| `<COPS_BMC_CREDS_FILE>` | JSON | Admin | `ksl_bmc_profile_reader()`, `ksl_ipmi_power()` | Root-only. Per-node `node_credentials` map. |
| `<COPS_AUTH_LEGACY_PASSWORD_FILE>` | JSON | Admin | `ksl_load_auth()` | Root-only. `password`, `role`. |
| `config/fetch_status.json` | JSON | `ksl-fetch-missing`, `ksl-refresh` | UI progress panel | State, current, total, message. |

**Precedence:**
- Node BMC IP: `racks.csv` `bmc_ip` -> `bmc_map.txt`.
- Cluster membership: rack CSV -> Slurm `cluster` -> heuristic prefix.
- Node name forms: rack CSV uses legacy; snapshot keys use Slurm; `ksl_resolve_node()` bridges them.

---

## 20. Deployment

- `ksl-hpc-ops-shiny.service`: run Shiny on `127.0.0.1:<COPS_SHINY_PORT>` as root, environment variables point to config/credentials.
- `ksl-hpc-ops-tunnel.service`: <COPS_MGMT> `ssh -NT -R 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>:127.0.0.1:<COPS_SHINY_PORT> -R 127.0.0.1:<COPS_WEBSOCKIFY_PORT>:127.0.0.1:<COPS_WEBSOCKIFY_PORT> root@<COPS_FND>`.
- `ksl-hpc-ops-refresh.service`: runs `bin/ksl-refresh` daemon.
- `ksl-hpc-ops-websockify.service`: noVNC/websockify for console VNC traffic.

---

## 21. Background Services

- `bin/ksl-refresh` loops every `INTERVAL` seconds (default 20). Fast cycle: `--slurm --force`. Full cycle every `FULL_INTERVAL` (default 900) seconds: `--ipmi --ssh --force`. Uses `flock` to avoid overlap and defers to interactive requests.
- `bin/ksl-collect` is the CLI dispatcher for `ksl_collect_all()`.
- `bin/ksl-collect-one-node` is the Python GNU-Parallel worker.
- `bin/ksl-fetch-missing` is the one-shot UI "FETCH DATA" wrapper.

---

## 22. Function Reference

### 22.1 Complete function catalog

| Function | File | Line | Purpose |
|----------|------|------|---------|
| `ksl_load_clusters` | api_client.R | 37 | Load `clusters.json`; environment override. |
| `ksl_cluster_display` | api_client.R | 81 | Display name from config. |
| `ksl_cluster_internal` | api_client.R | 107 | Internal normalized cluster name. |
| `ksl_cluster_identity` | api_client.R | 135 | Normalize cluster string. |
| `ksl_cluster_exists` | api_client.R | 142 | TRUE if configured. |
| `ksl_cluster_color` | api_client.R | 156 | Color for cluster badge. |
| `ksl_is_head_node` | api_client.R | 179 | Detect head/infrastructure hosts. |
| `ksl_save_clusters` | api_client.R | 195 | Save cluster JSON. |
| `ksl_setup_passwordless_ssh` | api_client.R | 226 | Initial key copy helper. |
| `ksl_valid_node` | api_client.R | 294 | Validate node name. |
| `ksl_valid_jobid` | api_client.R | 304 | Validate job ID. |
| `ksl_slurm_name` | api_client.R | 337 | Legacy -> Slurm name. |
| `ksl_legacy_name` | api_client.R | 351 | Slurm -> legacy name. |
| `ksl_apply_naming` | api_client.R | 365 | Apply cluster naming convention forward. |
| `ksl_apply_naming_reverse` | api_client.R | 408 | Reverse cluster naming. |
| `ksl_compress_ranges` | api_client.R | 459 | Compress node ranges. |
| `ksl_resolve_node` | api_client.R | 512 | Resolve a name to snapshot key. |
| `ksl_slurm_maintain` | api_client.R | 523 | Slurm drain/resume via ssh. |
| `ksl_ipmi_power` | api_client.R | 584 | Power action wrapper. |
| `ksl_b64` | api_client.R | 686 | Base64-encode shell command. |
| `ksl_ssh_bash` | api_client.R | 704 | Remote SSH with base64 script. |
| `ksl_ssh_term_session_name` | api_client.R | 728 | tmux session name. |
| `ksl_ssh_term_start` | api_client.R | 742 | Start SSH tmux. |
| `ksl_ssh_term_stop` | api_client.R | 798 | Stop SSH tmux. |
| `ksl_ssh_term_capture` | api_client.R | 809 | Capture tmux pane. |
| `ksl_ssh_term_send` | api_client.R | 821 | Send keys to tmux. |
| `ksl_sol_session_name` | api_client.R | 852 | SOL tmux name. |
| `ksl_sol_remote_command` | api_client.R | 871 | Build ipmitool SOL script. |
| `ksl_sol_start` | api_client.R | 916 | Start SOL tmux. |
| `ksl_sol_stop` | api_client.R | 966 | Stop SOL tmux. |
| `ksl_sol_capture` | api_client.R | 984 | Capture SOL tmux. |
| `ksl_sol_send` | api_client.R | 1000 | Send to SOL tmux. |
| `ksl_parse_sel_raw` | api_client.R | 1034 | Parse SEL text. |
| `ksl_sel_events` | api_client.R | 1078 | Get SEL events. |
| `ksl_extract_json` | api_client.R | 1094 | Extract JSON from banner. |
| `ksl_transport_ssh` | api_client.R | 1109 | SSH transport wrapper. |
| `ksl_transport_http` | api_client.R | 1123 | HTTP placeholder. |
| `ksl_error` / `ksl_call` / `ksl_api_*` | api_client.R | 1131+ | API client helpers. |
| `ksl_load_auth` | auth.R | 28 | Load credentials/role. |
| `ksl_require_authenticated` | auth.R | 67 | Reactive auth check. |
| `ksl_require_role` | auth.R | 78 | Role check. |
| `ksl_guard` | auth.R | 95 | UI guard (currently bypasses role). |
| `ksl_valid_hostname` | auth.R | 112 | Hostname validator. |
| `ksl_valid_node_name` | auth.R | 129 | Node-name validator. |
| `ksl_valid_drain_reason` | auth.R | 142 | Drain reason validator. |
| `ksl_valid_rack_name` | auth.R | 156 | Rack-name validator. |
| `ksl_cache_init` | cache.R | 26 | Ensure cache dir. |
| `ksl_cache_read` | cache.R | 35 | Read snapshot with mtime cache. |
| `ksl_cache_info` | cache.R | 70 | Cache metadata. |
| `ksl_cache_start_refresh` | cache.R | 82 | Start refresh daemon. |
| `ksl_cache_refresh_now` | cache.R | 103 | Trigger one refresh. |
| `ksl_source_max_age` | collect.R | 37 | Staleness threshold per source. |
| `ksl_ensure_collection_dirs` | collect.R | 53 | Create collection dirs. |
| `ksl_write_json_atomic` | collect.R | 60 | Atomic JSON write. |
| `ksl_write_text_atomic` | collect.R | 71 | Atomic text write. |
| `ksl_timestamp` | collect.R | 80 | ISO UTC timestamp. |
| `ksl_parse_timestamp` | collect.R | 82 | Parse ISO timestamp. |
| `ksl_record_state` | collect.R | 87 | Stale state classification. |
| `ksl_write_source_state` | collect.R | 102 | Write source state. |
| `ksl_fetch_progress_*` | collect.R | 167+ | Live progress tracking. |
| `ksl_process_raw_node_file` | collect.R | 291 | Convert raw worker JSON to ipmi/ssh files. |
| `ksl_collect_nodes` | collect.R | 481 | GNU-Parallel single-node collection. |
| `ksl_read_inventory` | collect.R | 649 | Read racks CSV. |
| `ksl_clean_scalar` | collect.R | 673 | Normalize scalar. |
| `ksl_inventory_servers` | collect.R | 679 | Filter to collectable servers. |
| `ksl_bmc_creds` | collect.R | 695 | Return BMC creds path. |
| `ksl_bmc_profile_reader` | collect.R | 706 | Python profile reader string. |
| `ksl_bmc_profile_usernames` | collect.R | 719 | Profile ID -> username. |
| `ksl_remember_bmc_profiles` | collect.R | 737 | Save per-node profile matches. |
| `ksl_ipmi_power_state` | collect.R | 760 | Parse power text. |
| `ksl_ipmi_cmd` | collect.R | 770 | Build ipmitool shell command. |
| `ksl_discover_ipmi_power` | collect.R | 784 | Parallel power discovery. |
| `ksl_collect_ipmi_details` | collect.R | 826 | Parallel BMC detail fetch. |
| `ksl_worker_count` | collect.R | 895 | Resolve worker count. |
| `ksl_resolve_bmc_ip` | collect.R | 918 | Resolve BMC IP from map. |
| `ksl_collect_ipmi` | collect.R | 936 | Full IPMI sweep. |
| `ksl_ipmi_sdr/sensors/fru/sel/mc_info` | collect.R | 1082+ | Individual ipmitool runners. |
| `ksl_ipmi_sensor_summary/temperatures/fans` | collect.R | 1117+ | SDR parsers. |
| `ksl_ipmi_for_node` | collect.R | 1178 | Read cached IPMI record. |
| `ksl_classify_ssh_error` | collect.R | 1185 | Map SSH status to text. |
| `ksl_group_pdsh_lines` | collect.R | 1232 | Group pdsh output. |
| `ksl_validate_powered_on_ssh` | collect.R | 1261 | pdsh reachability probe. |
| `ksl_try_inband_ssh` | collect.R | 1323 | Head-node SSH fallback. |
| `ksl_collect_ssh` | collect.R | 1346 | Full SSH sweep. |
| `ksl_parse_probe_sections` | collect.R | 1517 | Split SSH probe output. |
| `ksl_parse_os_release` | collect.R | 1534 | Parse `/etc/os-release`. |
| `ksl_parse_ssh_hardware` | collect.R | 1541 | Parse `free`/`uptime`/load. |
| `ksl_parse_node_detail` | collect.R | 1560 | Parse `sys_vendor`/`kernel`. |
| `ksl_inv_sub/value/mhz/mb` | collect.R | 1569+ | dmidecode/lscpu helpers. |
| `ksl_parse_ssh_inventory` | collect.R | 1605 | Parse full SSH inventory. |
| `ksl_parse_filesystems` | collect.R | 1817 | Parse `df`. |
| `ksl_parse_nvidia_smi` | collect.R | 1832 | Parse `nvidia-smi`. |
| `ksl_collect_one_slurm_cluster` | collect.R | 1894 | SSH to head and batch Slurm. |
| `ksl_split_delimited_output` | collect.R | 1957 | Split batched output. |
| `ksl_collect_slurm` | collect.R | 1993 | Full Slurm sweep. |
| `ksl_slurm_clusters_from_cache` | collect.R | 2026 | Derive clusters from cache. |
| `ksl_slurm_node_clusters` | collect.R | 2046 | Node -> cluster map. |
| `ksl_node_cluster` | collect.R | 2071 | Resolve node cluster. |
| `ksl_cluster_head_node` | collect.R | 2102 | Cluster -> head. |
| `ksl_read_ipmi/ssh/slurm` | collect.R | 2118+ | Read source files. |
| `ksl_slurm_field/display_state` | collect.R | 2154+ | Slurm field/label helpers. |
| `ksl_build_slurm_index` | collect.R | 2166 | Parse and index all Slurm data. |
| `ksl_merge_collection` | collect.R | 2251 | Merge all sources. |
| `ksl_update_inventory_facts` | collect.R | 2569 | Sync discovered facts to CSV. |
| `ksl_collect_all` | collect.R | 2626 | Top-level collector. |
| `ksl_vendor_short` | inventory.R | 6 | Vendor short name. |
| `ksl_merge_item` | inventory.R | 33 | Merge missing fields. |
| `ksl_normalize_inventory` | inventory.R | 47 | Canonical hardware inventory. |
| `ksl_or_empty/or_num` | inventory.R | 350+ | Safe coalesce. |
| UI helpers in `R/node_ui.R`, `R/rack_ui.R`, `R/topology.R`, `R/rack_pdf.R`, `R/zz_console.R` | — | — | See source grep. |

### 22.2 Detailed reference for critical functions

#### `ksl_collect_all()`

- **File:** `R/collect.R` ~2626
- **Inputs:** `sources` (`ipmi`/`ssh`/`slurm`), `force`
- **Outputs:** Invisible NULL; writes `collection/{ipmi,ssh,slurm}/`, `collection/nodes/`, `collection/merged/all.json`, `collection/state/*.json`.
- **Side effects:** Creates lock dir, runs collectors, merges.
- **Failure:** Stops if lock exists and owner alive.

#### `ksl_merge_collection()`

- **File:** `R/collect.R` ~2251
- **Inputs:** none
- **Outputs:** `all.json` and per-node JSON.
- **Side effects:** Reads all source files; updates `racks.csv` facts.
- **Failure:** Silently returns NULL if no racks.

#### `ksl_guard()`

- **File:** `R/auth.R` ~95
- **Inputs:** `authenticated`, `current_role`, `required`, `session`
- **Outputs:** TRUE/FALSE
- **Side effects:** `showNotification()` on auth failure.
- **Security note:** Does **not** enforce role (P0).

---

## 23. CLI Reference

| Script | Purpose | Caller | Key options |
|--------|---------|--------|-------------|
| `bin/ksl-collect` | Rscript dispatcher | `ksl-refresh`, `ksl-fetch-missing`, manual | `--ipmi`, `--ssh`, `--slurm`, `--all`, `--force` |
| `bin/ksl-collect-one-node` | Python GNU-Parallel worker | `ksl_collect_nodes()` | `<host> <bmc_ip> <ssh_target> <ssh_head> <type>` |
| `bin/ksl-refresh` | Daemon refresh loop | systemd | `<interval>`; `once`; `--slurm` |
| `bin/ksl-fetch-missing` | One-shot UI fetch | Shiny button | `--ipmi`, `--ssh`, `--slurm`, `--all`, `-v`, `-vv` |
| `bin/ksl-console-attach` | Attach to tmux console | operator shell | `<session_id>` |
| `bin/ksl-rack-pdf` | PDF export | `R/rack_pdf.R` | — |
| `bin/ksl-sel-live` / `ksl-sync` / `ksl-parse-hosts` | Utilities | ad-hoc | — |

---

## 24. Failure Modes

| Scenario | Expected behavior | Current code path |
|----------|-------------------|-------------------|
| IPMI unreachable | `power = "bmc_unreachable"`; SSH still attempted. | `ksl_ipmi_power_state()`, `ksl_collect_ssh()` ~1400. |
| IPMI says off | SSH skipped; record `ssh_status = "not_attempted_powered_off"`. | `ksl_collect_ssh()` ~1406. |
| SSH key rejected | `ssh_status = "authentication_failed"`; power preserved. | `ksl_classify_ssh_error()` ~1185. |
| Slurm head down | Source state `failed`; old data kept. | `ksl_collect_slurm()` ~1993. |
| Cache malformed | `ksl_cache_read()` returns NULL; rack view falls back to CSV. | `R/cache.R` ~35. |
| Lock present | `ksl_collect_all()` stops with "collection already running". | `R/collect.R` ~2629. |
| `ksl_parse_ssh_inventory()` called with NULL | `Error in if (!nzchar(txt))` (test failure, P1/P2). | `R/collect.R` ~1606. |

---

## 25. Security Model

- Credentials: loaded from root-only files, passed to `ipmitool` via `IPMI_PASSWORD`/`-E`, never command-line `-P`.
- SSH keys: pre-shared; no passwords in code.
- Node/power command validation: `ksl_valid_node()` and `ksl_valid_hostname()` reject shell metacharacters.
- Action gating: `ksl_node_power_control_allowed()` prevents power actions on non-drained nodes with jobs.
- Reverse tunnel: <COPS_MGMT> initiates to <COPS_FND>; <COPS_FND> has no SSH trust to <COPS_MGMT>.
- Shiny binds `127.0.0.1:<COPS_SHINY_PORT>` only.
- **Weakness:** `ksl_guard()` role bypass (P0); `ksl_ssh_bash()` constructs a remote shell string from base64 (safer but still shell); `ksl_ipmi_power()` writes a multi-line bash script to a temp file and executes it.

---

## 26. Testing

- `tests/test-collection.R` is the only test file.
- Currently **fails** at `ksl_collect_ssh()` -> `ksl_parse_ssh_inventory()` with `Error in if (!nzchar(txt)) : argument is of length zero`.
- Covers: IPMI parsing, SSH error classification, probe parsing, pdsh grouping, Slurm state lookup, inventory sync.
- Missing: auth, rack rendering, merge staleness, console lifecycle, Python worker, concurrency, UI reactivity, brand tokens.

---

## 27. Known Technical Debt

1. `R/topology.R` still named "topology" but now only contains sensor-dashboard and dead SVG layout code.
2. `ksl_guard()` does not enforce roles.
3. `ksl_normalize_inventory()` falls back to model-derived counts (PSU, DIMM, drive) and may present placeholders as data.
4. `ksl_collect_ssh()` and `ksl_process_raw_node_file()` have duplicate probe parsing logic.
5. `ksl_parse_ssh_inventory()` does not handle NULL input.
6. Python layer in `python/` and `bin/ksl-collect-one-node` is partially duplicated logic with R.
7. `app.R` is ~4600 lines and mixes UI, server, handlers, config, PDF, jobs.
8. Documentation drift: several docs still describe the old Topology tab; brand colors are not applied to CSS.

---

## 28. Troubleshooting

1. **Test failure:** run `Rscript tests/test-collection.R`; if it fails at `ksl_parse_ssh_inventory`, the probe `inventory` section is missing.
2. **No rack data:** check `KSL_RACKS` env var and `config/racks.csv`; run `ksl_load_local_racks()` in R.
3. **Stuck collection:** check `<COPS_COLLECTION_DIR>/.collect.lock` and stale PID.
4. **Empty node drawer:** verify `collection/merged/all.json` exists and has node key matching rack CSV name.
5. **Console not loading:** verify `ksl-hpc-ops-websockify.service` and `console-tokens` file.
