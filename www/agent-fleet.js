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
})();
