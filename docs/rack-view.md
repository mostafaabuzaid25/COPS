# Rack View

> [← Back to README](../README.md)

## Overview

The Rack View is the default operational view in COPS. It renders physical
42U racks as visual columns, with every rack unit represented — including
empty ones — so the display reads like the physical rack in the data center.

Each rack also renders four zero-U vertical PDU bays — `1.1`, `1.2` (left
rail) and `1.3`, `1.4` (right rail). PDU bays are intentionally outside the
42U equipment column and do not consume horizontal RU capacity. Select a bay
to review or, with an administrator role, record its PDU asset, rated
current (for example 30A or 60A), voltage, phase, electrical feed, and
display label. COPS never guesses a missing electrical rating; an unset
value is displayed as `AMP —`.

Vertical-bay inventory rows use `TYPE=PDU` with an explicit bay in the RU
column (`1.1`–`1.4`). There is **no automatic bay assignment**: a PDU row
with a blank RU is an unverified placement — `PDU_BAY_REQUIRED`. It stays
in inventory, renders in its rack under a visible "PDU BAY REQUIRED"
notice (claiming no slot and producing no conflict), and remains there
until the operator physically confirms and sets `1.1`/`1.2`/`1.3`/`1.4`.
Two rows claiming the same bay surface a visible CONFLICT marker (first
claim wins) rather than silently reordering. `bin/cops-pdu-report` prints
the read-only placement table for every vertical PDU in a racks.csv —
bay values or `PDU_BAY_REQUIRED` — and `bin/cops-validate-inventory`
reports unverified bays as warnings. Per-bay electrical metadata is stored
separately in `rack_pdus.csv` beside the active `racks.csv` file, or at
`COPS_RACK_PDUS_FILE` when that environment override is set.

RU-mounted PDUs are modeled separately with `TYPE=RACK_PDU`. Their
configured RU (including character-suffixed RUs such as `24A`) and height
are rendered inside the rack, included in used/free RU capacity, checked for
physical overlap, and included in Rack View PDF output. Use `PDU` only for
the four vertical zero-U bays.

All inventory rows pass through one central placement parser
(`cops_parse_placement` in `R/rack_pdu.R`). A malformed row — an out-of-range
RU, an invalid bay, a bad height — is quarantined into the layout's
`bad_rows` with a visible issue message instead of taking the whole rack
offline.

Each rack header shows observed server draw and collection coverage directly
beside the rack name; there is no hidden power hover. The compact bar uses the
sum of complete configured PDU current, voltage, and phase ratings when that
evidence exists. If those fields are incomplete, the dashed bar uses a 30 kW
visual reference and does not claim that value as electrical capacity.

Cluster-scoped users see only the slots holding permitted nodes; rack-wide draw
and PDU/facilities values are redacted from their scope.

## Registry-backed layout

The rack layout comes from canonical `rack_placements` joined to registry assets
(see [Canonical Inventory](inventory-canonical.md)). `racks.csv` is the controlled
`hostname,KH,RU,H` export/import artifact, not placement authority.
Rack/RU placement remains operator-maintained inventory rather than something
COPS derives from Slurm or the node exporter.

- With no registered racks or placements, the view reports the corresponding empty state.
- `config/racks.example.csv` is development/sample data only.
- Scheduler nodes absent from the layout remain discoverable as not placed in a rack.

## RU placement

Each row specifies rack, RU, and height. A device at RU N with height H occupies
RU N down through RU N-H+1.

Multi-RU devices render as one tall asset. Overlap and duplicate validation
must remain fail-closed/visible rather than silently inventing physical state.

## Node and cluster identity

Node-type styling and cluster badges are presentation aids. Cluster color must
not override current health, power, or scheduler meaning, and color is never the
only signal.

## Operational modes

Rack tabs are different views over the same normalized snapshot, not separate
collectors.

| Mode | Evidence |
|---|---|
| Overview | Cross-source current summary |
| Thermal | Current BMC/thermal evidence |
| Power Draw | Current BMC power evidence where available |
| CPU | Node-exporter/current normalized CPU utilization |
| GPU | Node-exporter `nvidia-smi` evidence when GPUs are expected |
| Scheduler | Slurm exporter evidence |
| Health | Derived current BMC + node-exporter + Slurm evidence |
| Power State | Current BMC plus positive node-exporter/Slurm evidence |

### Powered-off and offline nodes

Physical availability has precedence in Overview. An explicit **current** BMC
`off` result can support an OFF display. Missing BMC evidence must not by itself
hide positive current evidence from another source.

Positive current evidence that prevents a false OFF classification includes:

- BMC `on`;
- a successful/current node-exporter OS observation (including compatibility
  records whose schema field is historically named `ssh`);
- an operational current Slurm state.

The default telemetry transport is HTTP exporter. Historical `ssh` / `ssh_status`
field names in the normalized snapshot are compatibility names and must not be
interpreted as proof that an SSH probe ran.

BMC failures remain visible in detail/tooltips. A separately labeled last-known
BMC state may be shown for context, but it never overrides the current
operating-state decision or authorizes a live action.

These are display semantics only. Power actions use independent fail-closed
server-side authorization and live safety/interlock checks.

## Scheduler state

Drain/down/allocated/idle states come from normalized Slurm exporter evidence.
After a successful drain/resume request the UI may optimistically reflect the
action while COPS re-reads the head exporter and triggers a fast scheduler
refresh. The confirmed scheduler snapshot remains authoritative.

Current resume execution on the head exporter uses `State=UNDRAIN`.

## Clickable nodes

Clicking a rack slot opens the node drawer. The rack/inventory name is resolved
to the normalized snapshot identity rather than assuming rack and Slurm names
are identical.

## PDU drawer versus configured inventory

Rack PDU bays and ratings remain inventory/configuration evidence.
**Physical device class decides the drawer/provider**: any name that
`cops_infra_resolve_asset()` classifies as infrastructure (racks.csv
`profile=pdu`/`network`/`ups`/…, an `snmp_assets.csv` row, a
`rack_pdus.csv` bay binding, or an identity-registry physical profile)
opens the dedicated infrastructure drawer — Overview, Phases & Banks,
Outlets, Environment, Events, and Source tabs — rendered from the
collector's normalized snapshot with explicit SNMP/profile provenance
and `collected_at` freshness. This holds even when a stale merged
`data$nodes` row exists with the same hostname: the resolver runs before
node resolution, so a PDU can never fall into the generic server drawer.

Classification is separate from SNMP configuration. A physical PDU with
no `snmp_assets.csv` row still opens the PDU drawer with
`SNMP_ASSET_NOT_CONFIGURED`; a configured asset that has never been
polled shows `awaiting_first_poll` and a `REFRESH PDU` action that runs
`cops-snmp-poll --asset <id> --cadence all --write` as a background job
through the API allowlist (never a blocking shell call from Shiny).
Unbound or unverified placements render `PDU BAY REQUIRED` and open the
bay editor.

Live drawer metrics always carry `source_type = "snmp"` provenance;
configured nameplate/rating metadata stays visually separate from polled
telemetry, and failed polls render as unavailable rather than fabricated
values.

## PDF export

Rack PDF exports render the current normalized rack view. They do not trigger
fresh infrastructure collection as part of PDF rendering.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Configuration](configuration.md)
- [Node Viewer](node-viewer.md)
- [GPU Monitoring](gpu.md)
- [Slurm](slurm.md)
- [Architecture](architecture.md)
