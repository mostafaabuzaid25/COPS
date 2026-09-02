# Regenerating COPS Infographics

This directory contains the source files used to regenerate the portable SVG
infographics. Most are Mermaid (`.mmd`) sources rendered with `mmdc`;
`collection-fanout.R` is a base-R script that draws the Collector fan-out
sequence. The matching `.svg` files are intentionally simple placeholders where
not yet regenerated.

## Files

| Mermaid source | Placeholder SVG | Subject |
|---|---|---|
| `architecture-overview.mmd` | `architecture-overview.svg` | Three-layer COPS topology |
| `collection-pipeline.mmd` | `collection-pipeline.svg` | IPMI / SSH / Slurm collection flow |
| `collection-fanout.R` | `collection-fanout.svg` | Collector fan-out sequence |
| `node-drawer-tabs.mmd` | `node-drawer-tabs.svg` | Current node drawer tab layout |
| `network-topology-flow.mmd` | `network-topology-flow.svg` | OS-first network discovery flow |
| `security-model.mmd` | `security-model.svg` | Authentication, authorization, and audit |

## Regenerate with mmdc

Install the Mermaid CLI if it is not already present:

```bash
npm install -g @mermaid-js/mermaid-cli
```

Then regenerate every diagram from its source:

```bash
cd /opt/COPS/docs/infographics/regenerate
for f in *.mmd; do
  mmdc -i "$f" -o "${f%.mmd}.svg" -b transparent
done
```

The generated SVGs can be committed to replace the placeholders. Do not remove
this `regenerate/` directory; it is the canonical source of the diagrams.

## Regenerate with R

The `collection-fanout.svg` sequence diagram is drawn by base R graphics so it
does not require the Mermaid CLI:

```bash
cd /opt/COPS/docs/infographics/regenerate
Rscript --vanilla collection-fanout.R
```

The script writes to `../collection-fanout.svg`.
