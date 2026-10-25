// admin-infra.js — Administration Center Phase C: Infrastructure section
// client helpers.
//
//   * Saved-filter chips on Infra > Assets (data-preset): drive the
//     EXISTING /api/v1/inventory params (placement / record / sort) where
//     the read model supports them, and current-page client filters for
//     the two views that have no server parameter (no agent, no BMC
//     credentials) — no invented backend filters.
//   * Fleet health chips on Infra > Agents > Fleet (data-fleet-chip):
//     set the bound Status select — the table's existing bindFilter does
//     the fetch.
//   * BMC bindings search (data-bmc-bind-filter): client-side row filter
//     over the server-rendered bindings list.
//
// Purely presentational — every state change still goes through the
// existing query params and Shiny inputs.
(function () {
  "use strict";

  function lookupCtl(rootId) {
    var el = document.getElementById(rootId);
    if (!el || !window.CopsPagedTable) return null;
    var mount = el.querySelector('.cops-admin-table-mount');
    return window.CopsPagedTable.lookup(mount || el) ||
           window.CopsPagedTable.lookup(el);
  }

  // Client-side row filter applied on top of the fetched page — used only
  // for presets with no server parameter.  Wraps the controller's
  // (possibly already chrome-decorated) renderRows exactly once.
  function setClientFilter(ctl, fn) {
    if (!ctl._invFilterWrapped) {
      var orig = ctl.renderRows.bind(ctl);
      ctl.renderRows = function (rows) {
        var out = ctl._invClientFilter ? rows.filter(ctl._invClientFilter)
                                       : rows;
        orig(out);
      };
      ctl._invFilterWrapped = true;
    }
    ctl._invClientFilter = fn;
    ctl.renderRows(ctl.rows || []);
  }

  var PRESETS = {
    all: function (ctl) {
      ctl._invClientFilter = null;
      ctl.sort = ctl.cfg.sort || ''; ctl.direction = ctl.cfg.direction || '';
      ctl.setFilters({ placement: '', record: '' });
    },
    not_placed: function (ctl) {
      ctl._invClientFilter = null;
      ctl.setFilters({ placement: 'not_placed', record: '' });
    },
    incomplete: function (ctl) {
      ctl._invClientFilter = null;
      ctl.setFilters({ record: 'incomplete_only', placement: '' });
    },
    recent: function (ctl) {
      ctl._invClientFilter = null;
      ctl.filters = {};
      ctl.sort = 'updated_at'; ctl.direction = 'desc';
      ctl.resetPage();
    },
    // Current-page filters — the API exposes no agent/BMC-credential
    // parameter, so the chip narrows the rows already fetched (the count
    // badge and paging still reflect the unfiltered page honestly).
    no_agent: function (ctl) {
      setClientFilter(ctl, function (r) { return !r.agent_id; });
    },
    no_bmc: function (ctl) {
      setClientFilter(ctl, function (r) {
        return !r.bmc_user || !String(r.bmc_user).trim();
      });
    }
  };

  function markActive(chip) {
    var row = chip.closest('.cops-admin-chip-row');
    if (!row) return;
    row.querySelectorAll('.cops-admin-chip').forEach(function (c) {
      c.classList.toggle('is-active', c === chip);
      c.setAttribute('aria-pressed', c === chip ? 'true' : 'false');
    });
  }

  // Shiny re-renders the assets body on its own schedule — the chip
  // choice persists in sessionStorage and is re-applied to each fresh
  // table controller (and re-marked on the re-rendered chips).
  var PRESET_STORE = 'cops.adminAssets.preset';
  function savedPreset() {
    try { return sessionStorage.getItem(PRESET_STORE) || 'all'; }
    catch (e) { return 'all'; }
  }
  function persistPreset(name) {
    try { sessionStorage.setItem(PRESET_STORE, name); } catch (e) {}
  }
  function remarkChips() {
    var saved = savedPreset();
    document.querySelectorAll(
      '.cops-admin-assets [data-preset]').forEach(function (c) {
      var on = c.getAttribute('data-preset') === saved;
      c.classList.toggle('is-active', on);
      c.setAttribute('aria-pressed', on ? 'true' : 'false');
    });
  }
  // The paged controller emits cops:paged-load after every fetch — a NEW
  // controller instance means the section re-rendered; re-apply once.
  document.addEventListener('cops:paged-load', function (ev) {
    var host = ev.target && ev.target.closest
      ? ev.target.closest('#cfg_inventory_api_table') : null;
    if (!host) return;
    var ctl = lookupCtl('cfg_inventory_api_table');
    if (!ctl || ctl._invPresetBoot) return;
    ctl._invPresetBoot = true;
    var name = savedPreset();
    if (name !== 'all' && PRESETS[name]) PRESETS[name](ctl);
    remarkChips();
  });
  // Chips can re-render without a table fetch — re-mark on DOM settle
  // via a cheap interval (no observer needed at this scale).
  setInterval(remarkChips, 1500);

  document.addEventListener('click', function (ev) {
    if (!ev.target || !ev.target.closest) return;

    // --- Assets saved-filter chips -------------------------------------
    var chip = ev.target.closest('[data-preset]');
    if (chip && chip.closest('.cops-admin-assets')) {
      var name = chip.getAttribute('data-preset');
      var ctl = lookupCtl('cfg_inventory_api_table');
      var preset = PRESETS[name];
      if (ctl && preset) { preset(ctl); }
      persistPreset(name);
      markActive(chip);
      return;
    }

    // --- Fleet health chips ---------------------------------------------
    var fchip = ev.target.closest('[data-fleet-chip]');
    if (fchip) {
      var sel = document.querySelector(fchip.getAttribute('data-target'));
      if (sel) {
        var val = fchip.getAttribute('data-fleet-chip');
        if (sel.selectize) {
          // selectize.js owns the control — go through its API so the
          // change event (and the table's bound filter) fires.
          sel.selectize.setValue(val, false);
        } else {
          sel.value = val;
          sel.dispatchEvent(new Event('change', { bubbles: true }));
        }
        markActive(fchip);
      }
      return;
    }
  });

  // --- BMC bindings client search ---------------------------------------
  document.addEventListener('input', function (ev) {
    var inp = ev.target && ev.target.closest
      ? ev.target.closest('[data-bmc-bind-filter]') : null;
    if (!inp) return;
    var scope = inp.closest('.cops-bmc-bindings');
    if (!scope) return;
    var q = (inp.value || '').toLowerCase();
    scope.querySelectorAll('tbody tr[data-asset]').forEach(function (tr) {
      var hit = !q || tr.textContent.toLowerCase().indexOf(q) >= 0;
      tr.hidden = !hit;
    });
  });
})();
