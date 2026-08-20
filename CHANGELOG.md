# Changelog

All notable changes to **COPS — Cluster Operations Platform & Services** are
documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [1.0.0] - 2026-08-19

### Added

- **Rack-based infrastructure visualization** — physical 42U rack layout with
  RU placement, node type colors, cluster color badges, and dynamic
  power/Slurm state indicators.
- **Node Viewer** — clickable node drawer with tabbed detail views:
  Overview, Slurm, Jobs, Sensors, SEL, BIOS/Hardware, Maintenance, and GPU.
- **IPMI/BMC collection** — out-of-band power-state discovery, SDR sensors,
  SEL events, FRU hardware inventory, and MC information via `ipmitool`.
- **SSH-based node collection** — gated OS/hardware telemetry collected only
  from powered-on nodes via a single-session probe.
- **Slurm integration** — `sinfo`, `scontrol`, and `squeue` parsing for node
  state, partitions, allocations, jobs, users, and GRES/GPU allocation.
- **GPU telemetry** — per-GPU `nvidia-smi` metrics: utilization, memory,
  temperature, power, fan speed, clocks, and P-state with visual card diagrams.
- **GPU test interface** — on-demand GPU health checks with progress tracking.
- **Dynamic status badges** — text badges for GPU utilization, memory,
  temperature, power, test status (Pass/Fail/Warning), and node state
  (Available/Busy/Offline).
- **Progress-bar visualization** — labeled bars with inline numeric values,
  responsive sizing, and high-contrast text at all fill levels.
- **Cluster configuration** — add/edit/remove Slurm clusters with display
  name, internal name, head node, and color identity.
- **Out-of-band configuration** — BMC credential profiles with root-only
  storage, `IPMI_PASSWORD` env + `-E` usage, and never `-P` exposure.
- **Data caching and refresh tooling** — atomic merged snapshots, independent
  collector state files, and `bin/ksl-refresh` daemon.
- **Fetch Missing Data workflow** — selectively runs only the collectors whose
  data is missing or stale.
- **Detachable SOL console** — Proxmox-style Serial-over-LAN terminal in a
  pop-up window, backed by node-keyed tmux sessions.
- **SSH terminal** — detachable SSH terminal pop-up for interactive shell
  access to compute nodes.
- **Drain-aware power control** — IPMI power actions are interlocked behind
  Slurm DRAIN state to prevent scheduling disruption.
- **Audit logging** — all state-changing operations logged to
  `/var/log/ksl-hpc-ops/audit.log` without exposing secrets.
- **Role-based authorization** — viewer (read-only), operator (drain/resume),
  admin (power, SEL, config) enforced server-side on every mutation handler.
- **Rack inventory CSV** — operator-supplied rack layout with commission,
  edit, and bulk-replace workflows.
- **Rack PDF export** — printable rack layout diagrams.

### Improved

- **Frontend consistency** — unified badge styling, progress bars, and card
  layout across GPU, Sensors, and other dynamic metric sections.
- **GPU metric visualization** — interactive GPU card diagrams with die,
  VRAM modules, fan animation, and PCIe fingers; CPU package diagrams with
  core grids.
- **Responsive progress bars** — value text stays inside containers at all
  fill levels; bars resize correctly on different screen sizes.
- **Data-source separation** — IPMI, SSH, and Slurm collectors are fully
  independent; one failure never blocks the others.
- **Collection reliability** — parallel fan-out via `xargs -P`, throttled
  progress writes, bounded SEL windows, and one-session SSH probes.
- **Node drawer stability** — snapshot-at-open rendering prevents refresh
  flicker; active tab is preserved across cache updates.
- **Documentation** — comprehensive README, architecture docs, installation
  guides, configuration reference, security guide, and troubleshooting.

### Security

- Reviewed configuration and repository for exposed credentials.
- BMC credentials stored in root-only file on OOB host, never in source,
  logs, command-line arguments, or browser responses.
- `ipmitool` uses `IPMI_PASSWORD` env + `-E`; `sshpass` uses `-e`.
- Drain reasons validated against shell metacharacters via `ksl_valid_drain_reason()`.
- Node names validated by allowlist and trusted inventory before use.
- Authentication enforced server-side; UI visibility is not authorization.
- Audit logging records all mutations without exposing passwords or secrets.

---

## [0.9.0] - 2026-08 (pre-release)

- Initial multi-cluster collection architecture.
- Migration from xCAT to IPMI-native collection.
- Detachable SOL console with tmux-backed sessions.
- GPU metric progress bars and badges.
- Cluster identity and display-name handling.
- Rack inventory replacement/editing flow.
