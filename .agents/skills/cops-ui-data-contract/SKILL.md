# COPS UI Data Contract

Operational UI shows final answers; provenance belongs in diagnostics.

## Fleet table (Agent Management)

Rendered grid columns, in order (post-Phase-D slim grid):

```text
Node | Profile | Location | State | Version | Last Seen | Cluster |
Certificate | (row-actions)
```

- `Version` merges Installed→Release into one cell (muted `→ release`
  suffix only when they differ). Running agent state lives in the
  State cell's agent pill.
- Slurm Name, SSH Host, Agent version, and the Identities blob are
  NOT grid columns — they remain in `cops_agent_fleet_display()` output
  (searchable, detail-rendered) per test-agent-ui's spec-column
  assertion. Channel/Policy parallel columns are retired entirely.
- Row actions (`Update`, `View`) collapse into the shared `⋯` menu
  when ≥2 buttons are present (`rowMenuMin=2`).

The full display-model field set (unchanged — search/detail/API):

```text
Node | Profile | Location | State | Agent | Installed | Release |
Last Seen | Cluster | Slurm Name | SSH Host | Certificate |
Update | Identities
```

- `Profile` — the resolved canonical profile (`assets.profile`), one
  column. Enrolled rows render the change-profile `<select>`; `auto`
  exists there as a policy action ("Auto"), never as a displayed result.
- `Location` — `RACK / U<ru>` when a valid placement exists, else
  `Not placed`. Server-resolved on the API row (`location` field): the
  authoritative `inventory_rows` placement wins, then the mirrored
  `assets.rack`/`ru` — consistent with the placement-truth predicate.

## Active Inventory table

Single inventory surface — there is no separate Unracked table/tab:

```text
[check] | HOSTNAME | LOCATION | PROFILE | BMC IP | BMC USER |
BMC CHECK | CLUSTER | ACTIONS
```

- `LOCATION` — `RACK / U<ru>` (+ optional height) or a `Not placed`
  pill for blank/partial placement. Placed/Not-placed filtering is a
  server-side `placement` filter on `/api/v1/inventory`.
- Live-agent rows carry identity badges (agent state); profile selects
  render only when the agent is live. One PROFILE column.
- Live agents with no canonical row are appended to racks.csv by
  `cops_inventory_live_sync()` with blank placement — they appear here
  as `Not placed`, not in a separate table.
- Commission binds an unplaced row to a slot through the modal's
  bounded row search (`cops_inventory_unplaced_search`) — never an
  embedded fleet picker, and placed assets are never offered.

## Detail card

Agent card: `Profile` (final), optional `Profile source`, optional
`Previous profile`. Detection evidence (`detected_profile`,
`profile_mode`, `detector_schema`) lives in the Identity card's
`PROFILE DIAGNOSTICS` group — never as a second visible classification.
A reconciliation failure badges `PROFILE APPLY FAILED`.

## Labels

UI says `Profile`, `Profiles`, `Profile Colors`, `Location`,
`Not placed`. It never says `Node Type`, `Node Types`, `Hardware Type`,
`Detected`, `Effective`, `Profile Mode`, or `Identity Conflict` in
operator surfaces (the conflict concept is retired — BMC collisions
are audited sync diagnostics).

## API contract

`/api/v1/assets` rows expose `profile` as the canonical classification
and `location` as the resolved placement. `detected_profile`,
`profile_mode`, `profile_source`, `desired_profile` remain in the
payload for API consumers and diagnostics but are never rendered as
competing answers. Filters: `profile=` only (no `type=` / `detected=`
filters); `scope=unracked` returns live managed assets with no valid
placement (fail closed — retired assets excluded).

## Invariants

1. One PROFILE column in every asset table.
2. `cops_profile_label()` is the only display-label helper.
3. Profile filters read canonical keys from `COPS_PROFILE_KEYS` (+`auto`
   only where a policy choice is legitimate).
4. Any UI showing a location must agree with the placement predicate —
   a displayed `RACK / U<ru>` implies the asset is placed.
5. No UI element may present `detected_profile` and `profile` as
   alternatives of the same question.
6. Unplaced reads "Not placed" — the separate Unracked surface is
   retired; do not re-add it.

## Files to inspect

- `www/cops-paged-table.js` — `agents`/`inventory` renderers
- `R/agent_ui.R` — fleet table column config, detail card, filters
- `R/app_server.R` — Active Inventory panel, batch bar, placement filter
- `R/read_models.R` — `/api/v1/assets` + `/api/v1/inventory` field
  lists, `COPS_ASSET_SORTS`, placement predicate usage
- `R/inventory_live_sync.R` — live sync + unplaced search
- `R/node_ui.R` — commission modal

## Required tests

- `tests/ui/verify.js` — asserts PROFILE column exists and
  DETECTED/EFFECTIVE/MODE do not; LOCATION rendering; Not-placed
  filtering; Unracked tab absence.
- `tests/test-http-api.R` — payload fields.
- grep-guard in `tests/test-profile-contract.R` — no `Node Type` /
  `Detected`/`Effective` labels in normal UI renderers.
