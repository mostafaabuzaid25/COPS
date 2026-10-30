// Keyboard-activation parity for pointer-only surfaces.
//
// Clickable non-interactive elements (div/td/tr/card rows firing
// Shiny.setInputValue through inline onclick or [data-cops-input])
// are unreachable from the keyboard: they carry no tabindex, no role,
// and no key handler.  Rather than editing ~30 call sites across the
// UI files, this module does it once, delegated:
//
//   scan     -> adds tabindex="0" + role="button" to any [onclick] or
//               [data-cops-input] element that is not a natively
//               interactive control (button/a/input/select/textarea/
//               summary/option) — existing and dynamically rendered
//               nodes (drawers, tables, lazily loaded tab bodies).
//   keydown  -> Enter/Space on such an element dispatches el.click(),
//               which flows through the same inline onclick / delegated
//               input path the pointer uses — identical input events,
//               identical server semantics.
//
// Elements that already manage their own keys (onkeydown attribute,
// contenteditable, native controls, or a nested interactive descendant
// being typed in) are left alone.  role="button" is only added when no
// role exists — explicit roles (row, tab, option) are never overridden.
(function () {
  'use strict';

  var INTERACTIVE = /^(BUTTON|A|INPUT|SELECT|TEXTAREA|SUMMARY|OPTION|AREA)$/;
  var SELF_INTERACTIVE =
    'button,a,input,select,textarea,summary,[contenteditable="true"]';

  function isActivatable(el) {
    if (!el || el.nodeType !== 1) return false;
    if (INTERACTIVE.test(el.tagName)) return false;
    if (el.isContentEditable) return false;
    if (!(el.hasAttribute('onclick') || el.hasAttribute('data-cops-input')))
      return false;
    return true;
  }

  function upgrade(el) {
    if (!isActivatable(el)) return;
    if (!el.hasAttribute('tabindex')) el.setAttribute('tabindex', '0');
    if (!el.hasAttribute('role')) el.setAttribute('role', 'button');
  }

  function scan(root) {
    if (!root || !root.querySelectorAll) return;
    if (root.hasAttribute &&
        (root.hasAttribute('onclick') || root.hasAttribute('data-cops-input')))
      upgrade(root);
    var list = root.querySelectorAll('[onclick],[data-cops-input]');
    for (var i = 0; i < list.length; i++) upgrade(list[i]);
  }

  scan(document.documentElement);

  // Dynamic surfaces: drawers, renderUI bodies, paged tables arrive after
  // first paint — watch for inserted nodes and upgrade in place.
  if (window.MutationObserver) {
    new MutationObserver(function (muts) {
      for (var i = 0; i < muts.length; i++) {
        var added = muts[i].addedNodes;
        for (var j = 0; j < added.length; j++) scan(added[j]);
      }
    }).observe(document.documentElement, { childList: true, subtree: true });
  }

  // Enter/Space actuation.  Capture phase so a delegated handler sees the
  // event before any inner focusable swallows it; skip when the real event
  // target is inside a native control (typing a space in an input must not
  // click its row).
  document.addEventListener('keydown', function (e) {
    if (e.key !== 'Enter' && e.key !== ' ') return;
    var t = e.target;
    if (!t || !t.closest) return;
    if (t.closest(SELF_INTERACTIVE) && t.closest(SELF_INTERACTIVE) !==
        t.closest('[onclick],[data-cops-input]')) return;
    var el = t.closest('[onclick],[data-cops-input]');
    if (!isActivatable(el)) return;
    if (el.hasAttribute('onkeydown')) return;
    e.preventDefault();
    el.click();
  }, true);
})();
