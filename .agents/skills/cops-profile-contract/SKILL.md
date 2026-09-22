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

`R/profile_registry.R` is the single source of truth:

- `COPS_PROFILES` — named list keyed by canonical profile; each entry
  carries `label`, `kind` (rack slot geometry class), `agent`
  (supports the Target Agent), `color` (default theme color), and
  `infra` (SNMP device class or NA).
- `COPS_PROFILE_KEYS` — canonical keys only (no `auto`, no aliases).
- `COPS_PROFILE_ALIASES` — legacy token -> canonical key
  (`compute` -> `cpu`, `vm_guest` -> `vm-guest`, `cluster_head` ->
  `cluster-head`, `cluster_login` -> `cluster-login`, `rack-pdu` ->
  `rack_pdu`, `rds` -> `storage`, `infra` -> `infrastructure`).
- `cops_profile_normalize(x)` — the ONE boundary normalizer. Apply it at
  every ingest/read boundary (heartbeat, enrollment, inventory import,
  API params, color lookup). Never scatter inline `gsub`/`switch` alias
  fixes through UI code.
- `cops_profile_label(x)` — the ONE display label helper.
- `cops_profile_is_known(x)`, `cops_profile_is_managed(x)` (server/
  headnode/storage kinds + `auto`), `cops_profile_is_infra(x)` (non-NA
  `infra` class) — the ONE membership predicates. Inventory validation
  delegates to these; never re-list profile tokens in a validator.
- `COPS_PROFILE_IMPORT_SYNONYMS` — loose operator spellings accepted
  ONLY at the inventory-file boundary (`server`/`node`/`store`/`sw`/
  `verticalpdu`/...). Service boundaries (`agent.set_profile`, API)
  validate after `cops_profile_normalize` and never see this table.
- `COPS_TYPE_PROFILE` (`R/rack_config.R`) — legacy `type`-column fold
  derived FROM the registry (keys passthrough + aliases + import
  synonyms); read-compat only, never hand-edited.
- `COPS_PROFILE_KIND`, `COPS_PROFILE_DEFAULTS`, `COPS_INFRA_CLASS_MAP` —
  derived vectors; rebuild from `COPS_PROFILES`, never maintain separate
  hand-written maps.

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
- A canonical KEY resolving to a different key (e.g. mapping literal
  `headnode`/`switch` to `cluster-head`/`network`) — canonical tokens
  always pass through unchanged.
- `Profile = AUTO` on a resolved asset.
- `switch` in agent profile selectors — it is an inventory-only profile
  (no Target Agent support; `network` is the agent-capable fabric role).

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
- `R/services/identity_reconcile.R` — profile reconciliation
- `agent/cops_agent/config.py` — agent-side `PROFILES`/`ROLE_PROFILE`
- `www/cops-paged-table.js` — fleet/unracked row renderers

## Required tests

- `tests/test-profile-contract.R` — normalize aliases, registry shape,
  label coverage, `auto` handling.
- `tests/test-identity-reconcile.R` — profile apply/reconcile outcomes.
- `tests/test-http-api.R` — canonical `profile` in list payload.
- `tests/ui/verify.js` — one PROFILE column; no Detected/Effective/Mode.
