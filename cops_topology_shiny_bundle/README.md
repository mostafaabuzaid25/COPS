# COPS topology integration bundle

Prepared against `mostafaabuzaid25/ksl-hpc-ops` `master` on 2026-08-21.

This bundle converts the researched HTML topology gallery into a reusable **native Shiny node-drawer module**. It follows the current COPS cache-first architecture: the renderer consumes the already-normalized node snapshot and does not execute IPMI, SSH, Slurm, or Redfish commands.

## Files to add

```text
R/topology_ui.R
config/topologies.json
www/topology.css
scripts/check-topology-deps.R
scripts/validate-topologies.R
tests/test-topology.R
docs/TOPOLOGY_ENGINE.md
```

## Existing files to modify

`patches/cops-topology.patch` makes only three integration changes:

1. source `R/topology_ui.R`
2. load `www/topology.css`
3. add `Topology` to `ksl_node_drawer()`

## Dependencies

**No new R package is introduced.** The topology module uses only:

- `shiny` — already required by COPS
- `jsonlite` — already required by COPS

The CSS animation and component rendering require no JavaScript library and no CDN assets.

## Install into a COPS checkout

From `/opt/ksl-hpc-ops` on `hpcmgmt1`:

```bash
# copy the new files from this bundle, preserving directories
cp R/topology_ui.R /opt/ksl-hpc-ops/R/
cp config/topologies.json /opt/ksl-hpc-ops/config/
cp www/topology.css /opt/ksl-hpc-ops/www/
cp scripts/check-topology-deps.R scripts/validate-topologies.R /opt/ksl-hpc-ops/scripts/
cp tests/test-topology.R /opt/ksl-hpc-ops/tests/
cp docs/TOPOLOGY_ENGINE.md /opt/ksl-hpc-ops/docs/

git apply patches/cops-topology.patch

Rscript scripts/check-topology-deps.R
Rscript scripts/validate-topologies.R
Rscript tests/test-topology.R
for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done
```

Then run COPS using the project's existing loopback-only command:

```bash
R -e 'shiny::runApp(".", host="127.0.0.1", port=3838)'
```

## Current catalog

15 researched definitions are seeded: Dell R430, R440, R450, R730, R730xd, R760xa, XE9680, C6100; NVIDIA DGX A100; ASUS ESC8000-E11P; Supermicro SSG-6048R-E1CR60N, SSG-6049P-E1CR24L, SSG-540P-E1CTR36H, SSG-640P-E1CR36L; and VAST Ceres (provisional).

Unrecognized models deliberately render as **TOPOLOGY UNRESOLVED** instead of using a misleading generic 1U/2U/4U chassis.
