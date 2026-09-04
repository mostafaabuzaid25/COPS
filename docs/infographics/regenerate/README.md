# Regenerating COPS Infographics

This directory contains the source files used to regenerate the portable SVG
infographics. Sources are Mermaid (`.mmd`), Graphviz dot (`.dot`), or base R
(`.R`) scripts. The matching `.svg` files are committed alongside the sources;
regenerate them when the architecture or collection flow changes.

## Mermaid sources

| Mermaid source | SVG | Subject |
|---|---|---|
| `architecture-overview.mmd` | `../architecture-overview.svg` | Three-layer COPS topology |
| `collection-pipeline.mmd` | `../collection-pipeline.svg` | Redfish / IPMI / SSH / Slurm collection flow |
| `node-drawer-tabs.mmd` | `../node-drawer-tabs.svg` | Current node drawer tab layout |
| `network-topology-flow.mmd` | `../network-topology-flow.svg` | OS-first network discovery flow |
| `security-model.mmd` | `../security-model.svg` | Authentication, authorization, and audit |

## Graphviz dot sources

| Dot source | SVG | Subject |
|---|---|---|
| `architecture-stack.dot` | `../architecture-stack.svg` | COPS three-layer architecture stack |
| `codebase-architecture.dot` | `../codebase-architecture.svg` | Browser → tunnel → Shiny → collectors → noVNC |
| `collection-pipeline.dot` | `../collection-pipeline.svg` | Collection sequence from inventory to cache |
| `network-cache-flow.dot` | `../network-cache-flow.svg` | Network model/flow cache decision tree |
| `node-record-tree.dot` | `../node-record-tree.svg` | Canonical merged node record structure |
| `redfish-collector-path.dot` | `../redfish-collector-path.svg` | BMC path: Redfish first, IPMI fallback |
| `runtime-architecture.dot` | `../runtime-architecture.svg` | Production runtime architecture |
| `security-trust-boundaries.dot` | `../security-trust-boundaries.svg` | Security trust boundary flow |
| `service-monitoring-flow.dot` | `../service-monitoring-flow.svg` | Service discovery and incident monitoring |
| `auth-chain.dot` | `../auth-chain.svg` | Authentication chain |
| `ssh-collector-path.dot` | `../ssh-collector-path.svg` | SSH collector path |
| `slurm-collector-path.dot` | `../slurm-collector-path.svg` | Slurm collector path |

## R sources

| R source | SVG | Subject |
|---|---|---|
| `collection-fanout.R` | `../collection-fanout.svg` | Collector fan-out sequence |

## Regenerate with mmdc

Install the Mermaid CLI if it is not already present:

```bash
npm install -g @mermaid-js/mermaid-cli
```

Mermaid CLI uses Chromium. When running as root, Chromium requires
`--no-sandbox`. Create a Puppeteer config file:

```bash
cat > /tmp/puppeteer.json <<'EOF'
{
  "args": ["--no-sandbox", "--disable-setuid-sandbox"]
}
EOF
```

Then regenerate every Mermaid diagram from its source:

```bash
cd /opt/COPS/docs/infographics/regenerate
for f in *.mmd; do
  mmdc -i "$f" -o "../${f%.mmd}.svg" -b transparent --puppeteerConfigFile /tmp/puppeteer.json
done
```

The generated SVGs can be committed. Do not remove this `regenerate/`
directory; it is the canonical source of the diagrams.

## Regenerate with dot

Graphviz `dot` is installed on the management host. Regenerate dot-based
infographics with:

```bash
cd /opt/COPS/docs/infographics/regenerate
for f in *.dot; do
  dot -Tsvg "$f" -o "../${f%.dot}.svg"
done
```

## Regenerate with R

The `collection-fanout.svg` sequence diagram is drawn by base R graphics so it
does not require the Mermaid CLI:

```bash
cd /opt/COPS/docs/infographics/regenerate
Rscript --vanilla collection-fanout.R
```

The script writes to `../collection-fanout.svg`.
