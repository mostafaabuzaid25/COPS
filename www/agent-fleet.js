// COPS — Agent fleet per-row actions.
// The fleet, inventory and unracked tables are rendered by the shared
// cops-paged-table controller (server-side cursor pagination).  Row
// Update buttons carry data-agent-update="<asset_id>", profile selects
// carry data-agent-profile="<asset_id>", and unracked Assign-to-Rack
// buttons carry data-unracked-assign="<asset_id>".  Wrapping containers
// carry data-update-input / data-profile-input / data-assign-input with
// the namespaced Shiny input id so events resolve regardless of module
// namespace.
//
// Checkbox selection is NOT handled here: cops-paged-table.js owns the
// selected-asset_id Set so batch profile survives page navigation.
(function () {
  'use strict';
  document.addEventListener('click', function (ev) {
    var btn = ev.target && ev.target.closest
      ? ev.target.closest('[data-agent-update]') : null;
    if (!btn || !window.Shiny || !Shiny.setInputValue) return;
    var host = btn.closest('[data-update-input]');
    if (!host) return;
    var input = host.getAttribute('data-update-input');
    var asset = btn.getAttribute('data-agent-update');
    if (!input || !asset) return;
    Shiny.setInputValue(input, asset, { priority: 'event' });
  });
  document.addEventListener('change', function (ev) {
    var sel = ev.target && ev.target.closest
      ? ev.target.closest('select[data-agent-profile]') : null;
    if (!sel || !window.Shiny || !Shiny.setInputValue) return;
    var host = sel.closest('[data-profile-input]');
    if (!host) return;
    var input = host.getAttribute('data-profile-input');
    var asset = sel.getAttribute('data-agent-profile');
    var profile = sel.value;
    if (!input || !asset || !profile) return;
    Shiny.setInputValue(input, { asset: asset, profile: profile },
                        { priority: 'event' });
  });

  // --- Unracked per-row Assign to Rack ---------------------------------------
  // Delegated click → the wrapping panel's data-assign-input names the
  // Shiny input; the value is the stable asset_id, never a row index.
  document.addEventListener('click', function (ev) {
    var t = ev.target && ev.target.closest ? ev.target : null;
    if (!t) return;
    var assign = t.closest && t.closest('[data-unracked-assign]');
    if (assign && window.Shiny && Shiny.setInputValue) {
      var ascope = assign.closest('[data-batch-scope]');
      var ainput = ascope && ascope.getAttribute('data-assign-input');
      if (ainput) Shiny.setInputValue(ainput,
        assign.getAttribute('data-unracked-assign'), { priority: 'event' });
    }
  });
})();
