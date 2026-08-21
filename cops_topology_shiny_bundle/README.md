# COPS topology integration bundle

Prepared against `mostafaabuzaid25/ksl-hpc-ops` `master` on 2026-08-21.

This directory is intentionally isolated from the existing COPS source tree. Nothing in `app.R`, the existing `R/`, `www/`, `config/`, `docs/`, or deployment code is modified by this branch. The included patch is only a reference artifact and has **not** been applied.

The bundle converts the researched topology gallery into a reusable native Shiny node-drawer module. It follows the COPS cache-first architecture: the renderer consumes already-normalized node snapshots and does not execute IPMI, SSH, Slurm, or Redfish commands.

## Bundle contents

```text
R/topology_ui.R
www/topology.css
docs/TOPOLOGY_ENGINE.md
patches/cops-topology.patch
scripts/check-topology-deps.R
scripts/validate-topologies.R
tests/test-topology.R
.parts/topologies.xz.b64.00
.parts/topologies.xz.b64.01
scripts/assemble-topology-catalog.sh
```

The large `config/topologies.json` catalog is stored losslessly as two base64/XZ parts because the repository connector only accepts UTF-8 text-file writes. Reconstruct the original file with:

```bash
cd cops_topology_shiny_bundle
bash scripts/assemble-topology-catalog.sh
```

The assembler verifies the exact original SHA-256 before accepting the file:

```text
e0d16b8bdb398723236f3ab835385a0d79f5fee098fd142776e002fadedf0456
```

After assembly, the bundle contains the original `config/topologies.json` with 15 researched chassis definitions.

## Dependencies

No new R package is introduced. The module uses only:

- `shiny`
- `jsonlite`

These are already COPS dependencies. CSS animation/component rendering uses no external JavaScript library or CDN.

## Validation

Inside the bundle, after assembling the catalog:

```bash
Rscript scripts/check-topology-deps.R
Rscript scripts/validate-topologies.R
Rscript tests/test-topology.R
```

## Important

`patches/cops-topology.patch` documents the eventual integration points, but it is deliberately **not applied** in this branch. Existing COPS code remains unchanged.
