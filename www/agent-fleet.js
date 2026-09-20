// COPS — Agent fleet per-row actions.
// The fleet table and the inventory table are rendered server-side; row
// Update buttons carry data-agent-update="<asset_id>" and profile selects
// carry data-agent-profile="<asset_id>".  Wrapping containers carry
// data-update-input / data-profile-input with the namespaced Shiny input
// id so events resolve regardless of module namespace.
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

  // --- Unracked Assets / batch profile -------------------------------------
  // Checkbox selection is client-side only (no per-check round trip); the
  // APPLY button reports the checked asset_ids + chosen profile in one
  // input event.  data-check-input / data-assign-input on the wrapping
  // container resolve the namespaced Shiny inputs.
  function copsBatchScope(el) {
    return el && el.closest ? el.closest('[data-batch-scope]') : null;
  }
  function copsBatchCount(scope) {
    if (!scope) return;
    var n = scope.querySelectorAll('[data-profile-check]:checked').length;
    var lab = scope.querySelector('[data-batch-count]');
    if (lab) lab.textContent = 'Selected: ' + n;
    var all = scope.querySelector('[data-checkall]');
    var boxes = scope.querySelectorAll('[data-profile-check]:not([disabled])');
    if (all) all.checked = boxes.length > 0 && n === boxes.length;
  }
  document.addEventListener('change', function (ev) {
    var t = ev.target;
    if (!t) return;
    if (t.matches && t.matches('[data-profile-check]')) {
      copsBatchCount(copsBatchScope(t));
      return;
    }
    if (t.matches && t.matches('[data-checkall]')) {
      var scope = copsBatchScope(t);
      if (!scope) return;
      scope.querySelectorAll('[data-profile-check]:not([disabled])').forEach(function (c) {
        c.checked = t.checked;
      });
      copsBatchCount(scope);
    }
  });
  document.addEventListener('click', function (ev) {
    var t = ev.target && ev.target.closest ? ev.target : null;
    if (!t) return;
    var assign = t.closest && t.closest('[data-unracked-assign]');
    if (assign && window.Shiny && Shiny.setInputValue) {
      var ascope = copsBatchScope(assign);
      var ainput = ascope && ascope.getAttribute('data-assign-input');
      if (ainput) Shiny.setInputValue(ainput,
        assign.getAttribute('data-unracked-assign'), { priority: 'event' });
      return;
    }
    var apply = t.closest && t.closest('[data-batch-apply]');
    if (!apply || !window.Shiny || !Shiny.setInputValue) return;
    var scope = copsBatchScope(apply);
    if (!scope) return;
    var assets = [];
    scope.querySelectorAll('[data-profile-check]:checked')
      .forEach(function (c) {
        assets.push(c.getAttribute('data-profile-check'));
      });
    if (!assets.length) return;
    var input = scope.getAttribute('data-check-input');
    var profSel = scope.querySelector('select[id$="batch_profile"]');
    if (!input) return;
    Shiny.setInputValue(input, {
      assets: assets,
      profile: profSel ? profSel.value : 'auto',
      scope: apply.getAttribute('data-batch-apply') || ''
    }, { priority: 'event' });
  });
})();
