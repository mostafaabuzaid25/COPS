# COPS Infographics & Graphical Abstracts

Visual documentation for COPS. Published figures are **native SVG assets** under
`docs/infographics/` so GitHub, the in-application Documentation Center, and the
public documentation build all render the same files.

**Mermaid is not used or stored in this repository.** Do not add `.mmd` files or
Mermaid code blocks for COPS figures. Architecture and workflow figures should be
maintained as native SVG, Graphviz DOT, or a small deterministic generator that
produces native SVG without a browser/runtime dependency.

## Internal Documentation Center

The Shiny application exposes this directory at `/documentation-assets/`.
`R/docs_ui.R` rewrites Markdown image links such as
`infographics/data-flow.svg` to that static asset path, so replacing a
published SVG **at the same filename** updates both repository Markdown and the
internal Documentation Center without a second asset copy.

The API-first transport guide is also exposed directly in the Documentation
Center as **Data Acquisition & Command Execution** (`docs/data-acquisition.md`).

## Current architecture figure set

| Infographic | Current meaning |
|---|---|
| `cops-current-architecture.svg` | Current Core LXC/runtime, local stores, independent Agent/OOB/SNMP providers and appliance release boundary; paired dark variant |
| `architecture-overview.svg` | Browser → frontend → management → HTTP exporters / BMC boundaries; SSH shown only as an explicit limited-use path |
| `architecture-stack.svg` | Access, operations, and managed-infrastructure responsibilities |
| `data-flow.svg` | Node agent provider (OS telemetry) + management-side FreeIPMI OOB BMC sweep + Slurm agent provider → normalized merge → consumers |
| `collection-pipeline.svg` | Exporter-first target discovery, fan-out, normalization, publication, and consumption |
| `collection-fanout.svg` | Parallel node/BMC/Slurm provider fan-out with independent failure domains |
| `hardware-collector-path.svg` | Agent `GET /api/v1/hardware/*` → local OS-native sources; BMC data → management-side FreeIPMI OOB sweep to bound BMC endpoints |
| `slurm-collector-path.svg` | HTTP to the head-node exporter; Slurm CLI executes locally on the scheduler host |
| `ssh-collector-path.svg` | **Historical** — the SSH/pdsh collector path is deleted, not opt-in |
| `gpu-monitoring.svg` | HTTP exporter request with local `nvidia-smi`; Slurm GRES determines GPU expectation |
| `network-topology-data-flow.svg` | Exporter/OS network evidence + BMC/inventory enrichment → normalized topology model |
| `network-topology-flow.svg` | Lazy domain → subnet → group/node → detail navigation |
| `runtime-architecture.svg` | Production services and transport boundaries |
| `security-trust-boundaries.svg` | Browser/frontend/management/exporter/BMC trust zones |
| `service-monitoring-flow.svg` | HTTP service discovery/watch → cache → incident engine |
| `notification-pipeline.svg` | Snapshot/service/action evidence → stateful incident engine → durable outbox |
| `report-center.svg` | Published snapshot → report worker → HTML/PDF library |
| `feature-overview.svg` | Observe / manage / report / notify over shared provider and security boundaries |
| `codebase-architecture.svg` | UI → internal service layer → provider/transport → managed systems/state |

Other UI and sequence SVGs in this directory remain published assets and must
follow the same no-Mermaid rule.

## Color flowchart coverage

All text-only SVG diagrams and diagram fences in the maintained guides have
native color-flowchart replacements. The model inventory is
[`regenerate/flowcharts.json`](regenerate/flowcharts.json), with light/dark pairs
and accessible source/transition descriptions. It covers provider acquisition,
network and scheduler paths, workload policies, inventory authority/lifecycle,
request routing and target appliance/AI hierarchies. Real commands and schema
examples remain selectable text.

The standalone exports also include explicit paint and theme definitions; no
viewer script or external page CSS is required to render their backgrounds,
regions, nodes or arrows correctly.

## Regeneration

See [`regenerate/README.md`](regenerate/README.md). New figures should avoid
browser-dependent rendering toolchains. Keep labels concise, include a `<title>`
and `<desc>` for accessibility, and never embed secrets or site-specific live
addresses in documentation graphics.
