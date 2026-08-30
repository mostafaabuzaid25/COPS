# Regenerating COPS Infographics

This directory contains the Mermaid source files used by `docs/user-guide.md`.
The matching `.svg` files are intentionally simple placeholders. They are valid
SVG and render in browsers, but they should be replaced by real Mermaid CLI
(`mmdc`) exports when the documentation is updated.

## Files

| Mermaid source | Placeholder SVG | Subject |
|---|---|---|
| `architecture-overview.mmd` | `architecture-overview.svg` | Three-layer COPS topology |
| `collection-pipeline.mmd` | `collection-pipeline.svg` | IPMI / SSH / Slurm collection flow |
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
