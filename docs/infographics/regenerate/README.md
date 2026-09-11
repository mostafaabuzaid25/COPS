# Regenerating COPS Infographics

This directory contains Mermaid (`.mmd`), Graphviz (`.dot`), and base-R (`.R`) sources for committed SVG documentation.

Before regenerating architecture/collection visuals, read [`../../data-acquisition.md`](../../data-acquisition.md). The current default is HTTP exporter-first for node/Slurm telemetry, Redfish/LANplus for BMC, explicit legacy SSH fallback only, and no production SNMP provider yet.

## Current source guidance

| Source | Output | Status / subject |
|---|---|---|
| `collection-pipeline.mmd` | `../collection-pipeline.svg` | **Current API-first collection pipeline** |
| `collection-pipeline.dot` | `../collection-pipeline.svg` | **Current API-first collection pipeline** |
| `architecture-overview.mmd` | `../architecture-overview.svg` | Architecture overview; verify labels against current provider model before regeneration |
| `architecture-stack.dot` | `../architecture-stack.svg` | Layer stack |
| `network-topology-flow.mmd` | `../network-topology-flow.svg` | Network navigation/model flow |
| `network-cache-flow.dot` | `../network-cache-flow.svg` | Network cache/model flow |
| `network-topology-data-flow.R` | `../network-topology-data-flow.svg` | Node **HTTP exporter** network evidence flow |
| `redfish-collector-path.dot` | `../redfish-collector-path.svg` | BMC Redfish/LANplus provider path |
| `slurm-collector-path.dot` | `../slurm-collector-path.svg` | Slurm path; should show HTTP head exporter + local Slurm CLI |
| `service-monitoring-flow.dot` | `../service-monitoring-flow.svg` | Service monitoring; current default is exporter HTTP |
| `ssh-collector-path.dot` | `../ssh-collector-path.svg` | **Legacy collector only** — do not present as normal runtime |
| `collection-fanout.R` | `../collection-fanout.svg` | Historical/fan-out visual; reconcile before using in current architecture docs |
| `sequence-diagrams.R` | sequence SVGs | Contains multiple workflows; any telemetry sequence must distinguish current exporter flow from legacy SSH |

Other UI/auth/report diagrams are independent of collector transport but should still be reviewed when their owning feature changes.

## Mermaid

Install Mermaid CLI if needed:

```bash
npm install -g @mermaid-js/mermaid-cli
```

When running Chromium in a constrained/root environment, use an approved Puppeteer configuration appropriate to the host. Example development configuration:

```json
{
  "args": ["--no-sandbox", "--disable-setuid-sandbox"]
}
```

Regenerate a reviewed source explicitly rather than blindly regenerating every historical diagram:

```bash
cd /opt/COPS/docs/infographics/regenerate
mmdc -i collection-pipeline.mmd -o ../collection-pipeline.svg -b transparent --puppeteerConfigFile /tmp/puppeteer.json
```

## Graphviz

```bash
cd /opt/COPS/docs/infographics/regenerate
dot -Tsvg collection-pipeline.dot -o ../collection-pipeline.svg
```

For other `.dot` files, first confirm the source itself reflects the current architecture.

## R sources

Example:

```bash
cd /opt/COPS/docs/infographics/regenerate
Rscript --vanilla network-topology-data-flow.R
```

Do not assume every older R diagram source is current merely because it still executes.

## Review checklist

Before committing a regenerated operational diagram:

1. Node telemetry must show HTTP exporter/local execution.
2. Slurm telemetry/actions must show the head exporter/local Slurm execution.
3. BMC must be a separate Redfish/LANplus boundary.
4. SSH telemetry must be labeled legacy/explicit opt-in.
5. Interactive SSH/SOL console diagrams may show SSH/IPMI because those are intentional console workflows.
6. Switch/PDU/UPS SNMP must be labeled future/not implemented until the provider exists.
7. Generated SVG should include accessible title/description text where practical.
8. Update the infographic index and owning Markdown doc together.
