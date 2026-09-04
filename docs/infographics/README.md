# COPS Infographics & Graphical Abstracts

Visual documentation for the COPS platform. The top-level SVG infographics
render inline in GitHub Markdown and any modern browser. They should be treated
as hand-written diagrams; regenerate them from the Mermaid (`.mmd`), Graphviz
dot (`.dot`), or R sources in `regenerate/` when the architecture changes
significantly.

## Sources and portable SVGs

The `regenerate/` directory contains canonical sources and portable SVG
renderings for the diagrams used by the public and internal documentation. To
re-render Mermaid-based variants, install the Mermaid CLI and run `mmdc` with a
Puppeteer `--no-sandbox` configuration. To re-render dot-based variants, run
`dot -Tsvg`. To re-render the R-based fan-out sequence, run `Rscript`. See
[`regenerate/README.md`](regenerate/README.md) for the exact commands.

## Index

| Infographic | Description | Used In |
|---|---|---|
| [feature-overview.svg](feature-overview.svg) | Current product workspaces, collection, reports, notifications, and security | `README.md` |
| [architecture-overview.svg](architecture-overview.svg) | HTTPS frontend → tunnel → management services → managed infrastructure (Redfish / IPMI) | `README.md`, `docs/architecture.md`, `HANDOVER.md` |
| [architecture-stack.svg](architecture-stack.svg) | COPS three-layer architecture stack | `README.md`, `docs/architecture.md` |
| [data-flow.svg](data-flow.svg) | Independent Redfish/IPMI/SSH/Slurm collection → atomic merge → UI, reports, and notifications | `README.md`, `docs/architecture.md`, `docs/data-flow.md` |
| [collection-pipeline.svg](collection-pipeline.svg) | End-to-end collection sequence from inventory load to cache and consumers | `docs/data-flow.md` |
| [collection-fanout.svg](collection-fanout.svg) | Redfish/IPMI/SSH collection fan-out from management to workers to targets | `docs/collectors.md` |
| [redfish-collector-path.svg](redfish-collector-path.svg) | BMC collection path: Redfish first, legacy IPMI fallback | `docs/collectors.md` |
| [ssh-collector-path.svg](ssh-collector-path.svg) | SSH collection path from management host to compute nodes | `docs/collectors.md` |
| [slurm-collector-path.svg](slurm-collector-path.svg) | Slurm collection path from management host through head nodes | `docs/collectors.md` |
| [network-topology-flow.svg](network-topology-flow.svg) | Domain → subnet → group → node → detail navigation | `README.md`, `docs/user-guide.md`, `docs/feature-reference.md`, `docs/network-topology.md` |
| [network-cache-flow.svg](network-cache-flow.svg) | Network topology model/flow cache decision tree | `docs/data-flow.md`, `docs/CODEBASE_REFERENCE.md` |
| [rack-node-ui.svg](rack-node-ui.svg) | Rack view slots + node drawer tabs with CPU diagram | `README.md`, `docs/node-viewer.md` |
| [gpu-monitoring.svg](gpu-monitoring.svg) | GPU PCB cards, progress bars, dynamic badge states | `README.md`, `docs/gpu.md` |
| [security-model.svg](security-model.svg) | RBAC, credential isolation, drain interlock, audit | `README.md`, `docs/security.md`, `docs/ipmi.md` |
| [security-trust-boundaries.svg](security-trust-boundaries.svg) | Trust boundaries from browser through Nginx to management host and collectors | `docs/security.md` |
| [auth-chain.svg](auth-chain.svg) | Linux/SSSD → access state → password → capabilities authentication chain | `docs/auth.md` |
| [console-flow.svg](console-flow.svg) | SOL and SSH terminal connection + input handling | `README.md`, `docs/node-viewer.md`, `docs/security.md` |
| [notification-pipeline.svg](notification-pipeline.svg) | Metric/event/custom-rule batching, outbox, and sendmail | `README.md`, `docs/user-guide.md`, `docs/notifications.md` |
| [report-center.svg](report-center.svg) | Snapshot summarization and reusable HTML/PDF publishing | `README.md`, `docs/user-guide.md` |
| [codebase-architecture.svg](codebase-architecture.svg) | End-to-end data flow from browser to reverse tunnel, Shiny, collectors, and noVNC | `docs/CODEBASE_REFERENCE.md` |
| [node-record-tree.svg](node-record-tree.svg) | Canonical merged node record structure | `docs/CODEBASE_REFERENCE.md` |
| [service-monitoring-flow.svg](service-monitoring-flow.svg) | Service discovery and incident monitoring planes | `docs/architecture.md` |
| [runtime-architecture.svg](runtime-architecture.svg) | Production runtime architecture including collection and notification paths | `docs/PRODUCTION_READINESS_REVIEW.md` |

## In-document diagrams

All visual flow diagrams in the documentation are now SVG references. There are
no ` ```mermaid ` or inline ASCII flow diagrams in the current docs; any new
diagrams should be added as portable SVGs and listed above.

## Design System

All infographics use a consistent dark-theme palette:

| Color | Hex | Usage |
|---|---|---|
| Background | `#0d1117` / `#161b22` | Page background |
| Blue | `#45b9ea` / `#1b4d6b` | COPS app, SSH, viewer role |
| Green | `#3fb950` / `#2b5b2b` | Slurm, success, operator role |
| Orange | `#e7b84b` / `#5b3a1b` | OOB, warnings, IPMI fallback |
| Purple | `#bc8cff` / `#4a2b5b` | tmux, GPU, merge engine |
| Red | `#ed6b6b` / `#331616` | BMC, admin role, errors |
| Gray | `#8b949e` / `#343e4d` | Labels, borders, viewer role |
