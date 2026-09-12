// COPS — Agent fleet per-row actions.
// The fleet table is rendered server-side (DT); row Update buttons carry
// data-agent-update="<asset_id>".  The wrapping div carries
// data-update-input="<namespaced input id>" so the click can be reported
// to Shiny regardless of module namespace.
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
})();
