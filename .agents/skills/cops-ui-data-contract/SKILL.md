# COPS UI Data Contract

Operational UI shows final answers; provenance belongs in diagnostics.

## Fleet table (Agent Management)

Primary columns, in order (browser renderer + server config agree):

```text
Node | Profile | Location | State | Agent | Installed | Release |
Channel | Policy | Last Seen | Cluster | Slurm Name | SSH Host |
Certificate | Update | View
```

- `Profile` — the resolved canonical profile (`assets.profile`), one
  column. Enrolled rows render the change-profile `<select>`; `auto`
  exists there as a policy action ("Auto"), never as a displayed result.
- `Location` — `RACK / U<ru>` when a valid placement exists, else
  `Unracked`. Server-resolved on the API row (`location` field): the
  authoritative `inventory_rows` placement wins, then the reconciled
  `assets.rack`/`ru` mirror — consistent with the placement-truth
  predicate.

## Unracked table

```text
[check] | HOSTNAME | BMC IP | AGENT STATUS | PROFILE | LAST SEEN |
VERSION | IDENTITY | ACTION (Assign to Rack)
```

Same single `PROFILE` column. `Assign to Rack` appears only on assets
with no valid placement (see cops-placement-truth).

## Detail card

Agent card: `Profile` (final), optional `Profile source`, optional
`Previous profile`. Detection evidence (`detected_profile`,
`profile_mode`, `detector_schema`) lives in the Identity card's
`PROFILE DIAGNOSTICS` group — never as a second visible classification.
A reconciliation failure badges `PROFILE APPLY FAILED`.

## Labels

UI says `Profile`, `Profiles`, `Profile Colors`, `Location`,
`Unracked`. It never says `Node Type`, `Node Types`, `Hardware Type`,
`Detected`, `Effective`, `Profile Mode` in operator surfaces.

Unracked description: "Reporting managed assets with no current rack/RU
placement."

## API contract

`/api/v1/assets` rows expose `profile` as the canonical classification.
`detected_profile`, `profile_mode`, `profile_source`, `desired_profile`
remain in the payload for API consumers and diagnostics but are never
rendered as competing answers. Filters: `profile=` only (no `type=` /
`detected=` filters).

## Invariants

1. One PROFILE column in every asset table.
2. `cops_profile_label()` is the only display-label helper.
3. Profile filters read canonical keys from `COPS_PROFILE_KEYS` (+`auto`
   only where a policy choice is legitimate).
4. Any UI showing a location must agree with the unracked predicate —
   a displayed `RACK / U<ru>` implies the asset is not unracked.
5. No UI element may present `detected_profile` and `profile` as
   alternatives of the same question.

## Files to inspect

- `www/cops-paged-table.js` — `agents`/`unracked` renderers
- `R/agent_ui.R` — `output$fleet_table_ui` column config, detail card
- `R/app_server.R` — `output$cfg_unracked_table` columns, batch bar
- `R/read_models.R` — `/api/v1/assets` field list, `COPS_ASSET_SORTS`
- `R/unracked_ui.R` — picker labels/prefill
- `R/node_ui.R` — commission modal

## Required tests

- `tests/ui/verify.js` — asserts PROFILE column exists and
  DETECTED/EFFECTIVE/MODE do not; LOCATION rendering; unracked action
  gating.
- `tests/test-http-api.R` — payload fields.
- grep-guard in `tests/test-profile-contract.R` — no `Node Type` /
  `Detected`/`Effective` labels in normal UI renderers.
