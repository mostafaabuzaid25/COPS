# Rack View

> [← Back to README](../README.md)

## Overview

The Rack View is the default operational view in COPS. It renders physical
42U racks as visual columns, with every rack unit represented — including
empty ones — so the display reads like the physical rack in the data center.

Each rack also renders four zero-U vertical PDU bays: two on the left rail and
two on the right. PDU bays are intentionally outside the 42U equipment column
and do not consume horizontal RU capacity. Select a bay to review or, with an
administrator role, record its PDU asset, rated current (for example 30A or
60A), voltage, phase, electrical feed, and display label. COPS never guesses a
missing electrical rating; an unset value is displayed as `AMP —`.

Legacy inventory rows with `TYPE=PDU` are assigned deterministically to open
vertical bays using their old RU value as an ordering hint. Explicit bay
metadata is stored separately in `rack_pdus.csv` beside the active `racks.csv`
file, or at `COPS_RACK_PDUS_FILE` when that environment override is set.

RU-mounted PDUs are modeled separately with `TYPE=RACK_PDU`. Their configured
RU and height are rendered inside the rack, included in used/free RU capacity,
checked for physical overlap, and included in Rack View PDF output. Use `PDU`
only for the four vertical zero-U bays.

Each rack header shows observed server draw and collection coverage directly
beside the rack name; there is no hidden power hover. The compact bar uses the
sum of complete configured PDU current, voltage, and phase ratings when that
evidence exists. If those fields are incomplete, the dashed bar uses a 30 kW
visual reference and does not claim that value as electrical capacity.

Cluster-scoped users (e.g. `cluster:pioneer:view`) see only the slots holding
permitted nodes; rack-wide draw and PDU/facilities values are redacted from
their scope, so those headers intentionally show no power total.

## CSV-driven layout

The rack layout is driven entirely by `racks.csv` (see
[Configuration](configuration.md)). There is no rack/RU data source on the
cluster (no xCAT, no genders attributes), so the file must be supplied by
operators.

- The app does **not** fall back to the example file. With no `racks.csv`,
  the Racks view states "rack layout not configured."
- `config/racks.example.csv` documents the schema and is for development
  only; its RU positions are invented.
- Nodes in Slurm but absent from the layout appear in the Inventory tab as
  "not in rack layout" rather than being hidden.

## RU placement

Each row in `racks.csv` specifies a device's rack and RU position. A device
at RU N with height H occupies RU N down through RU N−H+1.

- Multi-RU devices (e.g. a 2U R760xa) are drawn as **one tall box**, not
  repeated 1U rows. The `is_origin` flag marks the top RU so only one box
  is rendered.
- `height` is critical: an R760xa is 2U. Without it the drawing invents
  empty slots that do not exist in the room.
- Overlap detection: if two devices claim the same RU, the second is
  auto-resolved to height 1 and an issue is recorded.

## Node type colors

Each rack slot has a **left border bar** colored by node type:

| Type | Color | Hex |
|---|---|---|
| GPU | Green | `#10b981` |
| CPU | Blue | `#3b82f6` |
| Head Node | Gold | `#c9a227` |
| Storage / DTN | Purple | `#8b5cf6` |
| Infrastructure | Gray | `#6b7280` |
| Network / Switch | Steel | `#4a7fa8` |
| PDU | Brown | `#a16207` |
| Unknown | Dark gray | `#4A5160` |

A type legend is rendered above the rack grid.

## Cluster color badges

Each rack slot has a **right border** colored by cluster. Cluster colors are
configured per-cluster in `clusters.json` (`color` field). A cluster legend
with colored dots is rendered above the rack grid.

If a cluster has no configured color, COPS auto-assigns one from a palette
that deliberately avoids the green family (reserved for GPU/healthy/powered-on
indicators).

## Mode coloring

The rack workspace lands on **Overview**, which shows node name, current
`ON/OFF` state, compact server power such as `151W`, scheduler state, CPU
utilization, GPU utilization, and the cluster badge together. It groups the
remaining tabs by operator task:
**Operations** (Scheduler, Health, Power State), **Facilities** (Thermal, Power Draw), and
**Utilization** (CPU, GPU). These are recommended perspectives over the same
physical layout, not separate data sources. Each view fills the slot body with
a color derived from the node's telemetry:

| Mode | Data source | Color scale |
|---|---|---|
| Overview | Current cross-source summary | ON/OFF, compact watts, scheduler state, CPU/GPU, and cluster |
| Temperature | IPMI SDR inlet/exhaust | Dark green (cool) → amber → red (hot) |
| Power | IPMI SDR power consumption | Dark green (low) → amber → red (high) |
| CPU | IPMI SDR CPU usage % | Dark green → amber → red |
| GPU | nvidia-smi utilization % | Dark green → amber → red |
| Slurm | scontrol node state | Discrete colors per state |
| Health | Derived from power + SSH + Slurm | Discrete colors per health state |
| Power State | Current IPMI plus positive SSH/Slurm evidence | ON (green), OFF (dark) |

### Powered-off and offline nodes

Physical availability has precedence in Overview. An explicit current BMC
`off` result, or the absence of any positive BMC/SSH/scheduler evidence,
renders `OFF`; unavailable CPU and GPU badges are omitted. Metric
tabs show only node name, their selected current metric when available, and
cluster. They never add `MISSING`, `FAILED`, `N/A`, `NO DATA`, or unrelated
metric labels. Every node retains a cluster badge, including `UNASSIGNED`.

Positive current evidence prevents false OFF labels: BMC `on`, a successful or
authentication-reached SSH probe, or an operational Slurm state proves the
host is alive. BMC failures remain visible in the tooltip, and a separately
labelled last-known BMC state may be shown for context; it never overrides the
current operating-state decision.

These rules are display semantics only. Power actions continue to use the
independent fail-closed server-side authorization and Slurm maintenance
interlocks documented in [Security](security.md).

### Slurm state colors

| State | Color | Hex |
|---|---|---|
| IDLE | Green | `#2E7D4F` |
| MIXED / MIXED- | Blue | `#2F6E8F` |
| ALLOCATED | Blue | `#3A5FA8` |
| DRAIN / DRAINING / DRAINED | Amber | `#8A6D1F` |
| DOWN / FAIL / FAILING | Red | `#B23434` |
| RESERVED | Purple | `#6A5A9A` |
| COMPLETING | Teal | `#5A7A8A` |
| UNKNOWN | Dark gray | `#4A5160` |

### Health state colors

| State | Color | Hex |
|---|---|---|
| HEALTHY | Green | `#2E7D4F` |
| WARNING | Amber | `#A5741B` |
| CRITICAL | Red | `#B23434` |
| OFF | Dark | `#1a1d24` |
| SSH UNAVAILABLE | Purple | `#7A4A8A` |
| BMC UNAVAILABLE | Purple | `#6A5A9A` |
| GPU DRIVER ERROR | Magenta | `#A03A6A` |
| STALE | Gray | `#5A6070` |

> **Color is never the only signal.** Every available value also renders text.
> Unavailable metrics use neutral styling and remain explained in the tooltip,
> without adding failure-label clutter to the rack.

## Drain state

Nodes in a DRAIN/DRAINED/DRAINING state are visually distinct:

- The Slurm mode shows amber coloring
- The node drawer header shows a DRAIN pill
- The Maintenance tab shows "DRAIN — SAFE FOR MAINTENANCE" when no jobs are
  running, or "DRAINING — jobs still running" otherwise

After a successful **Drain** or **Resume** action in the drawer, the rack view
is updated optimistically before the next scheduled collection refresh. The
real state is reconciled when the scheduler collection completes.

## Clickable nodes

Clicking any rack slot opens the **node drawer** (see
[Node Viewer](node-viewer.md)). The click sends the node name to Shiny via
`Shiny.setInputValue('node_click', ...)`, which triggers the drawer modal.

Rack clicks carry the rack-CSV (legacy) name; snapshot keys are Slurm names.
The drawer resolves the name with `cops_resolve_node()` before loading data.

## Pagination

Page size choices are 2, 4, 6, or 8 racks, defaulting to 8. Each choice is
balanced across two rows (1×2, 2×2, 3×2, or 4×2). Search and pagination share
the same filtered rack list, so page counts remain correct when finding a rack
or node. The workspace shows:

- **<** / **>** buttons to navigate pages
- A page label: "Page 1/5 · KH01–KH09"
- A compact page-size selector; there is no separate row-layout toggle

## PDF export

The toolbar includes two PDF export buttons:

Both exports support the Overview mode, including ON/OFF state, compact watts,
scheduler state, available CPU/GPU values, and cluster text.

| Button | Output |
|---|---|
| Color PDF | Color rack layout with active-view coloring |
| Print PDF | Black-and-white layout for printing |

Both call `cops_export_racks_pdf()` in `R/rack_pdf.R`, passing either the
color or black-and-white theme list as the `theme` argument.

## Related documentation

- [Configuration](configuration.md) — racks.csv format
- [Node Viewer](node-viewer.md) — Node drawer opened from rack clicks
- [GPU](gpu.md) — GPU mode coloring
- [Slurm](slurm.md) — Slurm state colors and drain
