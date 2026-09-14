// Delegated rack/node interaction layer.
//
// Rack slots, commissioning cells and job rows mark themselves with
//   data-cops-input  = Shiny input id (e.g. "node_click")
//   data-cops-value  = payload value (e.g. node hostname)
// One document-level listener delivers the click to Shiny in the bubble
// phase, and Enter/Space provide keyboard activation on focusable elements.
(function () {
  var SELECTOR = '[data-cops-input]';

  function fire(el) {
    var input = el.getAttribute('data-cops-input');
    var value = el.getAttribute('data-cops-value') || '';
    if (!input || !window.Shiny || !Shiny.setInputValue) return;
    Shiny.setInputValue(input, value, { priority: 'event' });
  }

  document.addEventListener('click', function (e) {
    var el = e.target && e.target.closest ? e.target.closest(SELECTOR) : null;
    if (!el || el.hasAttribute('disabled') || el.getAttribute('aria-disabled') === 'true') return;
    fire(el);
  }, false);

  document.addEventListener('keydown', function (e) {
    if (e.key !== 'Enter' && e.key !== ' ') return;
    var el = e.target && e.target.closest ? e.target.closest(SELECTOR) : null;
    if (!el) return;
    var tag = el.tagName;
    if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'BUTTON') return;
    e.preventDefault();
    fire(el);
  }, false);
})();
