# COPS Theme Persistence

Selected color themes and custom colors must survive save/reload exactly,
and preset changes must repaint immediately.

## Model

Each categorical section stores:

```text
color_scheme$<section>$theme   -- preset key ("dark3") or "custom"
color_scheme$<section>$colors  -- named list of hex colors
```

Sections: `slurm`, `health`, `profiles` (asset profiles — the canonical
name; `node_types` and legacy `colors$hardware` are read-compat only),
plus `metrics$<mode>` for continuous palettes.

## Invariants

1. A preset section saves `theme != "custom"` AND the exact generated
   palette for that theme.
2. On load, a stored palette is compared to the generated preset AFTER
   normalization — key order, hex letter case, and legacy alias keys
   (e.g. `compute` -> `cpu`) never flip a preset to `custom`.
3. Manual edit of one color -> `theme = "custom"` and the edited values
   are what gets saved.
4. Selecting a preset after a custom edit replaces the whole palette
   with the generated preset.
5. SAVE persists the dropdown value — reload restores the same theme.
6. `cops_save_clusters()` must invalidate the `cops_load_clusters()`
   mtime cache before re-reading — a same-second write must not return
   the pre-write config.
7. Runtime color globals (`COPS_PROFILE_COLOURS`, slurm/health vectors,
   `COPS_METRIC_PALETTE_CACHE`) refresh on every theme change AND save;
   views repaint via `cfg_color_preview_trigger()` — any new
   color-consuming render must take that dependency.
8. Profile palette generation is NAME-anchored, not positional: each
   canonical profile gets a stable color; adding/removing profiles must
   not reshuffle unrelated colors.
9. The editor writes `color_scheme$profiles` only — never `node_types`
   or `colors$hardware`.
10. Paired color/hex inputs sync client-side with equality guards —
    handlers must never trigger `input`/`change` on the counterpart
    whose value already matches (synchronous ping-pong overflows the
    call stack before the custom-flip code runs).
11. A manual edit ships the whole visible palette to the server as
    `cfg_color_pending_<section>` BEFORE flipping the theme to
    `custom`; `cops_cfg_pending_colors()` prefers that payload over
    `input$` reads because debounced `_hex` text inputs can still be
    in flight when the immediate select `change` arrives.

## Root causes this skill prevents

### Stale mtime cache

`cops_save_clusters` wrote the config then called
`cops_load_clusters()`, whose mtime cache could return the PRE-WRITE
JSON when the write landed inside the same mtime tick. The stale read
refreshed `COPS_CLUSTERS_CFG` and the color globals from the old scheme:
theme appeared saved but reverted on reload. The cache is now busted
before re-read.

### Input ping-pong recursion

The native `type="color"` input and its paired `_hex` text input each
triggered `input`/`change` on the other unconditionally — synchronous
recursion (`Maximum call stack size exceeded`) aborted the handler
before the theme flipped to `custom`, so save wrote the preset palette
and manual edits reverted. Handlers now bail when the counterpart
already holds the target value, and the flip sends the pending palette
explicitly so the server never depends on stale debounced inputs.

`cops_save_clusters` wrote the config then called
`cops_load_clusters()`, whose mtime cache could return the PRE-WRITE
JSON when the write landed inside the same mtime tick. The stale read
refreshed `COPS_CLUSTERS_CFG` and the color globals from the old scheme:
theme appeared saved but reverted on reload. The cache is now busted
before re-read.

## Anti-patterns

- Comparing palettes with `identical()` before normalizing names/case.
- Positional `qualitative_hcl(n)` indexing over a defaults vector that
  contains aliases (`compute`, `auto`, `custom`, `unknown` rows) —
  palette length must equal canonical profile count.
- `auto`/`custom`/`unknown` shown as editable profile color rows.
- Reading `COPS_CLUSTERS_CFG` colors without depending on a reactive
  trigger — the global is not reactive.
- Writing legacy color keys on save (read-compat only).

## Files to inspect

- `R/color_scheme.R` — `COPS_PROFILE_DEFAULTS`, `cops_profile_palette`,
  `cops_load_color_scheme`, `cops_save_color_scheme`,
  `cops_refresh_color_globals`, `cops_profile_color`
- `R/api_client.R` — `cops_load_clusters` (mtime cache),
  `cops_save_clusters` (cache bust + global refresh)
- `R/app_server.R` — `cfg_color_state`, `output$cfg_color_scheme`,
  theme/reset/save observers, `cfg_color_preview_trigger`
- `R/rack_ui.R` — `cops_profile_color` consumers (slot borders)
- `R/rack_pdf.R` — PDF export colors
- `tests/test-theme-state.R` — engine + persistence coverage

## Required tests

- select preset -> colors change -> save -> reload -> preset still
  selected, colors identical (`tests/test-theme-state.R` round-trip via
  a temp config file).
- manual edit -> custom -> save -> reload -> custom + edited value kept.
- preset after custom replaces palette.
- legacy `color_scheme$node_types` / `colors$hardware` load correctly
  and save back as `color_scheme$profiles`.
- alias keys in stored colors normalize instead of flipping to custom.
- browser: `tests/ui/verify.js` PROFILE COLORS block (preset preview,
  save, reload persistence).
