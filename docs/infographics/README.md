# COPS Infographics & Graphical Abstracts

Visual documentation for COPS. Diagram sources live in `regenerate/` and should be updated together with generated SVGs whenever architecture changes.

The canonical runtime model is documented in [`../data-acquisition.md`](../data-acquisition.md): node and Slurm telemetry are HTTP-exporter-first; BMC uses Redfish/LANplus; SSH collection is legacy/explicit fallback; SNMP infrastructure polling is future work.

## Current diagrams

| Infographic | Current meaning |
|---|---|
| [architecture-overview.svg](architecture-overview.svg) | Browser/frontend/management/infrastructure trust layers |
| [architecture-stack.svg](architecture-stack.svg) | Three-layer architecture stack |
| [data-flow.svg](data-flow.svg) | Published evidence → merge/cache → consumers; check labels against current provider model before regeneration |
| [collection-pipeline.svg](collection-pipeline.svg) | **Current API-first pipeline:** node HTTP exporter + BMC provider + Slurm head exporter → merge |
| [redfish-collector-path.svg](redfish-collector-path.svg) | BMC Redfish/LANplus path |
| [slurm-collector-path.svg](slurm-collector-path.svg) | Slurm provider path; normal runtime should be interpreted as HTTP exporter/local Slurm CLI |
| [network-topology-flow.svg](network-topology-flow.svg) | Network navigation/model flow |
| [network-cache-flow.svg](network-cache-flow.svg) | Network model/cache decisions |
| [rack-node-ui.svg](rack-node-ui.svg) | Rack/node UI concepts |
| [gpu-monitoring.svg](gpu-monitoring.svg) | GPU UI/metric concepts; collection is exporter-local `nvidia-smi` |
| [security-model.svg](security-model.svg) | Authorization, secrets, action guardrails |
| [security-trust-boundaries.svg](security-trust-boundaries.svg) | Browser/frontend/management/provider trust boundaries |
| [console-flow.svg](console-flow.svg) | Explicit SSH/SOL console workflows; not telemetry collection |
| [notification-pipeline.svg](notification-pipeline.svg) | Notification/incident/outbox pipeline |
| [report-center.svg](report-center.svg) | Snapshot → report publication |

## Legacy diagrams

The following filenames remain in the repository because they document or support legacy compatibility paths. They are **not** authoritative descriptions of the default runtime:

| Infographic | Status |
|---|---|
| `ssh-collector-path.svg` | Legacy SSH collector only; explicit fallback/transition |
| `collection-fanout.svg` | May contain SSH-era fan-out concepts; use `collection-pipeline.svg` for the current default |
| old sequence diagrams that show BMC power gating an SSH probe | Historical/legacy unless regenerated to the exporter model |

Do not link a legacy diagram from a current architecture guide without labeling it as legacy.

## Regeneration

Sources may be Mermaid (`.mmd`), Graphviz (`.dot`), or R scripts.

- Mermaid: render with Mermaid CLI according to site tooling.
- Graphviz: `dot -Tsvg`.
- R sources: `Rscript <source.R>`.

`collection-pipeline.mmd`, `collection-pipeline.dot`, and the generated collection-pipeline SVG have been reconciled to the API-first architecture.

## Diagram rules

When adding/updating diagrams:

1. Show node telemetry as `COPS_MGMT -> HTTP -> node exporter -> local commands`.
2. Show Slurm as `COPS_MGMT -> HTTP -> head exporter -> local Slurm CLI`.
3. Show BMC separately as Redfish/LANplus.
4. Label SSH collector paths as legacy/explicit fallback unless the diagram is an interactive-console diagram.
5. Do not show SNMP switch/PDU/UPS polling as current until `SnmpProvider` exists in code/tests.
6. Keep browser/frontend outside privileged collection execution.
7. Preserve current-failure/independent-source semantics when visualizing merge.

## Design system

Keep diagrams accessible in light/dark viewers, use text labels in addition to color, and provide SVG `<title>`/`<desc>` text where practical.
