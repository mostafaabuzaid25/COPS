# COPS Profile Contract

`profile` is the ONE asset classification exposed across COPS. There is no
parallel "node type", "hardware type", "detected profile", "effective
profile", or "inventory profile" — those concepts were consolidated into a
single resolved `profile` value.

## Canonical model

```text
agent detection (internal) ─┐
operator override (policy) ─┼─> reconciliation ─> profile  (final answer)
inventory desired profile  ─┘
```

The operator-facing system shows exactly one answer: `Profile = gpu`.
Never render `Detected = GPU` next to `Effective = GPU` next to
`Type = GPU`.

## Canonical registry

`R/profile_registry.R` is the single source of truth.

Canonical keys, in contract order (this is also the operator selector
order, after the `auto` policy entry):

```text
gpu cpu smp vm-guest hypervisor generic cluster-head cluster-login
management controller dtn storage network pdu rack_pdu ups oob
environmental cooling
```

Display labels come from the registry only — `gpu`→GPU, `cpu`→CPU,
`smp`→SMP, `vm-guest`→VM Guest, `hypervisor`→Hypervisor,
`generic`→Generic, `cluster-head`→Cluster Head,
`cluster-login`→Cluster Login, `management`→Management,
`controller`→Controller, `dtn`→DTN, `storage`→Storage,
`network`→Network, `pdu`→Vertical PDU, `rack_pdu`→Rack PDU,
`ups`→UPS, `oob`→OOB, `environmental`→Environmental,
`cooling`→Cooling. No file may keep a second profile→label map —
the frontend receives `profileLabels` from `cops_profile_label_map()`.

- `COPS_PROFILES` — named list keyed by canonical profile; each entry
  carries `label`, `kind` (rack slot geometry class), `agent`
  (supports the Target Agent), `color` (default theme color), and
  `infra` (SNMP device class or NA).
- `COPS_PROFILE_KEYS` — canonical keys only (no `auto`, no aliases).
- `COPS_PROFILE_SELECTOR` — `auto` first, then canonical order, for
  surfaces where `auto` is a valid policy choice.
- `COPS_AGENT_PROFILES` — `auto` + agent=TRUE profiles only.
  Infrastructure profiles (`network`, `pdu`, `rack_pdu`, `ups`,
  `environmental`, `cooling`) are SNMP assets and never appear in
  agent install selectors.
- `COPS_PROFILE_ALIASES` — legacy token -> canonical key
  (`compute` -> `cpu`, `login` -> `cluster-login`,
  `headnode` -> `cluster-head`, `switch` -> `network`,
  `vm_guest` -> `vm-guest`, `cluster_head` -> `cluster-head`,
  `cluster_login` -> `cluster-login`, `rack-pdu` -> `rack_pdu`,
  `rackpdu`/`rackmountpdu`/`rackmountedpdu`/`horizontalpdu` ->
  `rack_pdu`, `verticalpdu` -> `pdu`, `rds` -> `storage`).
- `COPS_PROFILE_UNRESOLVABLE` — `infrastructure`/`infra`/`auto` are
  deliberately NOT aliased: infrastructure rows resolve by evidence
  (`bin/cops-inventory-migrate profiles`) or operator review, never by
  spelling.
- `cops_profile_normalize(x)` — the ONE boundary normalizer. Apply it at
  every ingest/read boundary (heartbeat, enrollment, inventory import,
  API params, color lookup). Never scatter inline `gsub`/alias fixes
  through UI code.
- `cops_profile_label(x)` / `cops_profile_label_map()` — the ONE
  display-label helper and the key->label payload served to JS/API.
- `cops_profile_is_known(x)`, `cops_profile_is_managed(x)` (server/
  head/storage kinds + `auto`), `cops_profile_is_infra(x)` (non-NA
  `infra` class) — the ONE membership predicates. Inventory validation
  delegates to these; never re-list profile tokens in a validator.
- `COPS_PROFILE_IMPORT_SYNONYMS` — loose operator spellings accepted
  ONLY at the inventory-file boundary (`server`/`node`/`store`/`sw`/
  `verticalpdu`/...). Service boundaries (`agent.set_profile`, API)
  validate after `cops_profile_normalize` and never see this table.
- `COPS_TYPE_PROFILE` (`R/rack_config.R`) — legacy `type`-column fold
  derived FROM the registry (keys passthrough + aliases + import
  synonyms); read-compat only, never hand-edited.
- `COPS_PROFILE_KIND`, `COPS_PROFILE_DEFAULTS`, `COPS_INFRA_CLASS_MAP`,
  `COPS_RUNTIME_PHYSICAL` — derived vectors; rebuild from
  `COPS_PROFILES`, never maintain separate hand-written maps.
- `RACK_KINDS` (`R/rack_config.R`) — alias for `COPS_RACK_KINDS`, the
  rack-slot GEOMETRY vocabulary (server/head/storage/network/device/
  pdu/rack_pdu/empty/unknown). A kind is derived FROM a profile, never
  a second classification.

## Vertical PDU vs Rack PDU

They are different physical profiles — never merge them:

- `pdu` / kind `pdu` — zero-U vertical PDU. `ru` is a side bay
  `1.1`-`1.4`, never auto-assigned; blank bay loads as
  `PDU_BAY_REQUIRED`. Consumes no rack RU.
- `rack_pdu` / kind `rack_pdu` — RU-mounted PDU. Normal integer RU,
  consumes rack capacity, participates in overlap validation.
- Both may share the SNMP PDU telemetry provider (`infra = "pdu"`) —
  the physical inventory profile stays distinct.

## `auto` is policy, not a profile

`auto` appears only in configuration/policy positions: install profile
selector, batch "Apply Profile" picker, `profile_mode`, `desired_profile`.
A resolved asset never displays `Profile = AUTO` — after auto-detection
the stored `profile` is the detected result (`gpu`, `cpu`, ...).

## Internal provenance (compatibility fields)

These columns remain for audit/debug and are NOT parallel
classifications. They may be read by diagnostics and migrations but are
never rendered as competing answers in normal UI:

- `detected_profile` / `physical_profile` — raw detector result
- `profile_mode` — `auto` | `locked` policy flag
- `profile_source` — how the final profile was resolved
- `profile_previous` — last profile before a change
- `desired_profile` — operator-requested value awaiting agent apply

New application logic consumes `profile` unless it specifically needs
provenance.

## Invariants

1. Every write of an asset profile stores a canonical key (or `auto`
   only in `desired_profile`/policy fields).
2. Every read for display passes through `cops_profile_normalize()`.
3. `racks.csv` has `profile`; there is no `type`/`node_type` column.
4. Hostname patterns never infer `profile` (they may inform rack-slot
   *geometry* for un-agented devices, never the stored classification).
5. API list/detail payloads expose `profile` as the classification;
   provenance fields ride along only in detail payloads.
6. Reconciliation failures are named by the failure
   (`PROFILE_APPLY_FAILED`, `PROFILE_INVALID`), never by "detected !=
   effective".

## Anti-patterns

- Adding `node_type`, `hardware_type`, `effective_profile`, or
  `inventory_profile` fields/columns/labels.
- Rendering `detected_profile` and `profile` side-by-side as if they
  were competing answers.
- Per-caller alias tables that can disagree with `COPS_PROFILE_ALIASES`
  — including a second `synonyms`/spellings map inside an importer or
  validator. All token tables live in `R/profile_registry.R`.
- Treating `login`/`headnode`/`switch`/`infrastructure` as canonical —
  they are retired values that survive only as aliases/migration input.
- A canonical KEY resolving to a different key — canonical tokens
  always pass through unchanged.
- `Profile = AUTO` on a resolved asset.
- `infrastructure` as a final classification — evidence resolves it to
  `network`/`pdu`/`rack_pdu`/`ups`/`oob`/`environmental`/`cooling`/
  `generic`, or the row is flagged for operator review.
- Infrastructure profiles in Target Agent selectors — they are SNMP
  assets.

## AUTO-DETECTION (detector v3)

- Hardware facts, never hostnames — `profile_detect.py` reads sysfs,
  lspci, nvidia-smi, /proc/driver/nvidia, DMI, block devices and
  process marks; a node named `gpu01` is `gpu` only when accelerator
  hardware is actually present.
- NVIDIA H100/H200/DGX/HGX must resolve `gpu` from real evidence —
  no device-ID allowlists, no model-string rules.
- Evidence hierarchy: numeric sysfs PCI (primary) → numeric
  `lspci -Dn` → `nvidia-smi -L` + query → `/proc/driver/nvidia/gpus` →
  NVIDIA DGX/HGX DMI platform → textual lspci fallback.
- GPU PCI class gate: NVIDIA `0x10de` / AMD `0x1002` vendor AND
  display/3D/processing-accelerator class (`0x03xxxx`, `0x12xxxx`).
  Vendor alone is never evidence — NVSwitch/bridge/NIC devices are
  excluded. Matrox `0x102b` / ASPEED `0x1a03` are
  `display_devices` inventory, never GPU candidates.
- `nvidia-smi -L` output that enumerates `GPU n:` records is strong
  evidence; a binary that exists but errors is NOT evidence.
- Dedup: one physical GPU seen via several providers is one device —
  keyed by normalized PCI bus ID (`norm_pci_bus`), then UUID.
- A verified NVIDIA DGX/HGX platform classifies `gpu` even when PCI
  enumeration is unavailable — `gpu_pci_inventory_unavailable` reports
  the missing evidence rather than hiding it.
- GPU outranks storage in auto precedence: a DGX with occupied NVMe
  bays is `gpu`, not `storage`. (Operator-locked storage is unaffected
  — locks bypass detection entirely.)
- Driver failure cannot demote physical hardware — sysfs PCI evidence
  alone classifies `gpu`.
- Transient probe failure is NOT a negative result: when every GPU
  provider fails, confidence drops to `low` and hysteresis
  (`PROFILE_HYSTERESIS_COUNT`) keeps a known-GPU node `gpu`.
- `DETECTOR_SCHEMA_VERSION` (currently 3,
  `detector_v3_gpu_evidence_h200_dgx`) must bump whenever detection
  rules materially change — stale schema invalidates persisted
  detected/effective state at startup, preserves identity + operator
  locks, and re-runs live detection.

## Files to inspect when touching classification

- `R/profile_registry.R` — registry + normalize + label
- `R/agent_store.R` — heartbeat/enrollment ingest boundary
- `R/agent_ui.R` — selectors, detail card, fleet filters
- `R/read_models.R` — `/api/v1/assets` payload + filters
- `R/rack_config.R` — `cops_inventory_derive`, `COPS_TYPE_PROFILE`
  (legacy `type` migration map — derived from the registry, read-compat
  only)
- `R/inventory_validator.R`, `R/inventory_import.R` — file-boundary
  normalization; delegates to registry tables, owns no token maps
- `R/inventory_migrate.R` + `bin/cops-inventory-migrate` —
  `cops_inventory_migrate_profiles()` + `profiles [--check|--apply]`,
  the evidence-based one-time profile migration
- `R/services/identity_reconcile.R` — profile reconciliation
- `agent/cops_agent/config.py` — agent-side `PROFILES`/`ROLE_PROFILE`
- `www/cops-paged-table.js` — fleet/unracked row renderers

## Required tests

- `tests/test-profile-contract.R` — canonical set/order, exact labels,
  normalize aliases, registry shape, `auto` handling, agent-vs-infra
  capability, evidence resolver.
- `tests/test-inventory-profile-migrate.R` — migration: alias folds,
  evidence-based infrastructure resolution, ambiguous flagging, `auto`
  clearing, idempotency, row preservation.
- `tests/test-identity-reconcile.R` — profile apply/reconcile outcomes.
- `tests/test-http-api.R` — canonical `profile` in list payload.
- `tests/ui/verify.js` — one PROFILE column; no Detected/Effective/Mode.
