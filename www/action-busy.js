// Immediate action feedback: disable the clicked action button and attach a
// spinner the instant it is pressed, before the server round-trip completes.
//
// Convention: any action control opts in by carrying data-cops-busy="action".
// R emits it via cops_action_button(); JS-rendered controls can set the same
// attribute.  No per-button id list is maintained here — new buttons get busy
// feedback for free.
//
// The server's busy-state re-render (cops_set_busy) replaces the button and
// is authoritative for the operation lifecycle; this handler only covers the
// click -> server gap.  If no re-render happens (e.g. a confirm dialog was
// cancelled) a safety timer restores the button.
//
// Event ordering: the listener runs in the BUBBLE phase and the disable is
// deferred to a microtask, so Shiny's delegated input binding always observes
// the click before the control is disabled — disabling first can swallow the
// event on some browsers and the click never reaches the server.
(function () {
  var SELECTOR = '[data-cops-busy="action"]';
  var RESTORE_MS = 30000;

  function spinner() {
    var s = document.createElement('span');
    s.className = 'cops-ds-spinner info cops-action-click-spinner';
    s.setAttribute('aria-hidden', 'true');
    s.style.cssText = 'width:14px;height:14px;margin-left:6px;display:inline-block;vertical-align:middle;';
    return s;
  }

  function markBusy(btn) {
    if (!document.contains(btn) || btn.dataset.copsBusy) return;
    btn.dataset.copsBusy = '1';
    btn.disabled = true;
    btn.setAttribute('aria-busy', 'true');
    var sp = spinner();
    if (btn.parentNode) btn.parentNode.insertBefore(sp, btn.nextSibling);
    setTimeout(function () {
      if (!document.contains(btn)) return;
      btn.disabled = false;
      btn.removeAttribute('aria-busy');
      delete btn.dataset.copsBusy;
      if (sp.parentNode) sp.parentNode.removeChild(sp);
    }, RESTORE_MS);
  }

  document.addEventListener('click', function (e) {
    var btn = e.target && e.target.closest ? e.target.closest(SELECTOR) : null;
    if (!btn || btn.disabled || btn.dataset.copsBusy) return;
    // Defer past the full event dispatch so the Shiny input binding fires first.
    if (window.queueMicrotask) queueMicrotask(function () { markBusy(btn); });
    else setTimeout(function () { markBusy(btn); }, 0);
  }, false);
})();
