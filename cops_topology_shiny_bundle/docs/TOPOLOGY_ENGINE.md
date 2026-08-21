# COPS Topology Engine — Agent Rules

## Purpose

The topology engine is a model-aware physical component view for the existing COPS node drawer. It is **not** a second app and it must never run infrastructure commands while rendering.

## Runtime contract

- Input is the existing drawer snapshot (`node`) from `view_data()` / `node_data()`.
- Hardware identity comes from `node$hardware$manufacturer`, `model`, `board`, and `board_model`.
- BMC temperatures come from `node$bmc$temperatures` (`name`/`sensor`, `value_c`).
- BMC fans come from `node$bmc$fans` (`name`, `rpm`).
- GPU data comes from `node$gpu$devices` (`index`, `brand`, `temperature_c`, `utilization_pct`, `power_w`, `fan_pct`, etc.).
- The renderer opens no SSH/IPMI/Redfish session and starts no collector.

## Selection rule

1. Normalize manufacturer/model identity.
2. Match the exact verified model or documented chassis family in `config/topologies.json`.
3. If no match exists, show **TOPOLOGY UNRESOLVED**.
4. Never infer a physical topology from rack height, GPU model, Slurm GRES, or a generic form factor.
5. A string such as `A100-SXM4-80GB` identifies a GPU, not a DGX chassis.

## Catalog changes

Topology definitions belong in `config/topologies.json`. Each entry requires:

- stable `id`
- vendor + model + family
- confidence (`VERIFIED`, `FAMILY`, `PROVISIONAL`)
- explicit model match patterns
- official/manual source URL(s)
- manual keywords used for research
- component geometry (`id`, `type`, `x`, `y`, `w`, `h`)

Do not encode a new server model in `R/topology_ui.R` unless a genuinely new rendering primitive is required.

## Visual layout

The renderer converts model geometry into exclusive horizontal zones:

`storage → cooling → compute → accelerator → service/I-O → power`

Zones have hard gaps and never overlap. Every functional component is remapped inside its own zone. Board/shroud rectangles are treated as structural context and are not allowed to draw across zone borders.

## Sensor behavior

- Preserve real values; never synthesize missing telemetry.
- Fan animation duration is derived from actual RPM. Missing/zero RPM means no rotation.
- GPU cards use actual `nvidia-smi` values when available.
- Unmatched BMC temperature sensors remain counted as unmapped; do not silently discard mapping debt.
- The topology tab uses the same snapshot stability rule as the existing node drawer.

## Validation

Run:

```bash
Rscript scripts/check-topology-deps.R
Rscript scripts/validate-topologies.R
Rscript tests/test-topology.R
for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done
```
