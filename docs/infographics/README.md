# COPS Infographics & Graphical Abstracts

Visual documentation for the COPS platform. The top-level SVG infographics
render inline in GitHub Markdown and any modern browser. They should be treated
as hand-written diagrams; regenerate them from Mermaid sources when the
architecture changes significantly.

## Mermaid source and placeholders

The `regenerate/` directory contains the canonical Mermaid `.mmd` sources and
simple placeholder SVGs for the diagrams used by `docs/user-guide.md`. To
re-render them, install the Mermaid CLI and run the script in
[`regenerate/README.md`](regenerate/README.md).

## Index

| Infographic | Description | Used In |
|---|---|---|
| [feature-overview.svg](feature-overview.svg) | 3x3 feature card grid with scale and tech stack | `README.md` |
| [architecture-overview.svg](architecture-overview.svg) | Three-layer topology: Browser → <COPS_FND> → tunnel → <COPS_MGMT> → BMCs/Compute/Slurm | `README.md`, `docs/architecture.md` |
| [data-flow.svg](data-flow.svg) | Parallel collection → atomic merge → cache → render | `README.md`, `docs/data-flow.md` |
| [rack-node-ui.svg](rack-node-ui.svg) | Rack view slots + node drawer tabs with CPU diagram | `README.md`, `docs/node-viewer.md` |
| [gpu-monitoring.svg](gpu-monitoring.svg) | GPU PCB cards, progress bars, dynamic badge states | `README.md`, `docs/gpu.md` |
| [security-model.svg](security-model.svg) | RBAC, credential isolation, drain interlock, audit | `README.md`, `docs/security.md`, `docs/ipmi.md` |
| [console-flow.svg](console-flow.svg) | SOL and SSH terminal connection + input handling | `README.md`, `docs/node-viewer.md`, `docs/security.md` |

## Mermaid Diagrams

In addition to SVG infographics, the documentation includes Mermaid sequence
and flowchart diagrams in these files:

- `README.md` — Architecture flowchart, Data flow flowchart
- `docs/architecture.md` — SSH terminal connection sequence
- `docs/data-flow.md` — Full collection sequence
- `docs/node-viewer.md` — Drawer open sequence, Power control sequence
- `docs/ipmi.md` — IPMI collection sequence, SOL console sequence
- `docs/gpu.md` — GPU data collection sequence
- `docs/security.md` — Authorization check sequence

## Design System

All infographics use a consistent dark-theme palette:

| Color | Hex | Usage |
|---|---|---|
| Background | `#0d1117` / `#161b22` | Page background |
| Blue | `#45b9ea` / `#1b4d6b` | COPS app, SSH, viewer role |
| Green | `#3fb950` / `#2b5b2b` | Slurm, success, operator role |
| Orange | `#e7b84b` / `#5b3a1b` | OOB, warnings, IPMI |
| Purple | `#bc8cff` / `#4a2b5b` | tmux, GPU, merge engine |
| Red | `#ed6b6b` / `#331616` | BMC, admin role, errors |
| Gray | `#8b949e` / `#343e4d` | Labels, borders, viewer role |
