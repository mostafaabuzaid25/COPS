// Request-correlated global busy contract — replaces the old blind 30s
// restore timer.
//
// Convention: any action control opts in by carrying data-cops-busy="action"
// (R emits it via cops_action_button()); delegated server-action elements
// carry data-cops-input (rack slots, table rows, menu items — fired by
// rack-interactions.js / the paged-table delegator).
//
// Lifecycle:
//   click      -> mark(): disable + spinner + pending entry (microtask-deferred
//                 so Shiny's binding dispatches the input first)
//   server     -> 'cops:action-state' {id, state, job_id, message, seq}:
//                 busy/staged keep the control disabled (job owns it);
//                 a terminal state restores it.  Messages for controls that
//                 are not pending are ignored; stale seq values are ignored.
//   flush      -> 'cops:flush-ack': the server processed the input batch —
//                 every still-unclaimed pending entry is restored.  Synchronous
//                 handlers therefore get click->flush busy for free.
//   confirm    -> cops_confirm claims the most recent pending control
//                 (claimPending); cancel restores it, confirm hands it back
//                 to the pending pool so the job's terminal message (or the
//                 post-dispatch flush) owns the release.
//   120s mute  -> a control that saw NO server contact at all is restored but
//                 flagged data-cops-unconfirmed + an explanatory caption —
//                 an honest "unknown" state, never a silent re-enable of a
//                 possibly-dispatched mutation.
//
// The server's busy-state re-render (cops_set_busy) remains authoritative
// for node-level visuals; this module owns the per-control contract.
//
// Event ordering: the mark listener runs in the BUBBLE phase and disables in
// a microtask so Shiny's delegated input binding always observes the click
// first; a separate CAPTURE-phase guard swallows repeat activation while a
// control is pending (covers delegated handlers and keyboard/programmatic
// activation that pointer-events alone would miss).
(function () {
  var BUSY_SELECTOR = '[data-cops-busy="action"]';
  var INPUT_SELECTOR = '[data-cops-input]';
  var UNCONFIRMED_MS = 120000;

  // Job/action statuses that release a control.  Session jobs use
  // done/failed/timeout; the jobs engine adds completed/interrupted/etc —
  // all spellings are treated as terminal here.
  var TERMINAL = {
    done: 1, failed: 1, timeout: 1, cancelled: 1, canceled: 1,
    rejected: 1, interrupted: 1, completed: 1, completed_with_errors: 1,
    success: 1, rolled_back: 1, partial: 1, unconfirmed: 1
  };

  var orderSeq = 0;
  // control id -> entry {
  //   els: [Element], order: int, claimed: null|'server'|'confirm',
  //   lastSeq: int, timer: timeout id
  // }
  var pending = Object.create(null);

  function spinner() {
    var s = document.createElement('span');
    s.className = 'cops-ds-spinner info cops-action-click-spinner';
    s.setAttribute('aria-hidden', 'true');
    s.style.cssText = 'width:14px;height:14px;margin-left:6px;display:inline-block;vertical-align:middle;';
    return s;
  }

  function controlId(el) {
    if (!el) return null;
    if (el.id) return el.id;
    var v = el.getAttribute && el.getAttribute('data-cops-input');
    return v && v.length ? v : null;
  }

  function isDisableable(el) {
    return ('disabled' in el) &&
      /^(BUTTON|INPUT|SELECT|TEXTAREA|OPTGROUP|OPTION|FIELDSET)$/.test(el.tagName);
  }

  function removeNote(el, cls) {
    var n = el.__copsBusyNodes && el.__copsBusyNodes[cls];
    if (n && n.parentNode) n.parentNode.removeChild(n);
    if (el.__copsBusyNodes) delete el.__copsBusyNodes[cls];
  }

  function insertAfter(el, node) {
    if (el.parentNode) el.parentNode.insertBefore(node, el.nextSibling);
  }

  function addNote(el, cls, node) {
    if (!el.__copsBusyNodes) el.__copsBusyNodes = {};
    removeNote(el, cls);
    el.__copsBusyNodes[cls] = node;
    insertAfter(el, node);
  }

  function clearUnconfirmed(el) {
    if (!el) return;
    if (el.dataset && el.dataset.copsUnconfirmed)
      delete el.dataset.copsUnconfirmed;
    removeNote(el, 'unconfirmed');
  }

  function setCaption(entry, text) {
    var el = entry.els[entry.els.length - 1];
    if (!el || !document.contains(el)) return;
    var cap = el.__copsBusyCaption;
    if (!cap) {
      cap = document.createElement('span');
      cap.className = 'cops-muted cops-action-status-caption';
      cap.style.cssText = 'margin-left:6px;font-size:11px;vertical-align:middle;';
      el.__copsBusyCaption = cap;
      insertAfter(el, cap);
    }
    cap.textContent = text || '';
  }

  function beginPending(el) {
    if (!el || !document.contains(el)) return null;
    var id = controlId(el);
    if (!id) return null;
    clearUnconfirmed(el);
    if (el.__copsBusyId && pending[el.__copsBusyId]) return null;
    var e = pending[id];
    if (!e) {
      e = pending[id] = {
        els: [], order: ++orderSeq, claimed: null, lastSeq: 0, timer: 0,
        at: Date.now()
      };
      e.timer = setTimeout(function () { unconfirmed(id); }, UNCONFIRMED_MS);
    }
    e.els.push(el);
    el.__copsBusyId = id;
    return id;
  }

  function mark(id) {
    var e = id && pending[id];
    if (!e) return false;  // released before visuals ran — nothing to do
    for (var i = 0; i < e.els.length; i++) {
      var el = e.els[i];
      if (!document.contains(el)) continue;
      if (isDisableable(el)) el.disabled = true;
      el.setAttribute('aria-busy', 'true');
      if (!isDisableable(el)) {
        el.setAttribute('aria-disabled', 'true');
        el.classList.add('cops-busy-pending');
      }
      addNote(el, 'spinner', spinner());
    }
    return true;
  }

  function unmarkElement(el) {
    el.__copsBusyId = null;
    removeNote(el, 'spinner');
    if (el.__copsBusyCaption && el.__copsBusyCaption.parentNode)
      el.__copsBusyCaption.parentNode.removeChild(el.__copsBusyCaption);
    el.__copsBusyCaption = null;
    if (isDisableable(el)) el.disabled = false;
    el.removeAttribute('aria-busy');
    el.removeAttribute('aria-disabled');
    el.classList.remove('cops-busy-pending');
  }

  function restore(idOrEl) {
    var id = (typeof idOrEl === 'string') ? idOrEl : controlId(idOrEl);
    if (!id) return false;
    var e = pending[id];
    if (!e) return false;
    if (e.timer) { clearTimeout(e.timer); e.timer = 0; }
    for (var i = 0; i < e.els.length; i++) unmarkElement(e.els[i]);
    delete pending[id];
    return true;
  }

  // A control that received NO server contact at all — the input may never
  // have been processed.  Restore the visuals but flag the honest unknown:
  // the operator must verify in Jobs before assuming the action did not run.
  function unconfirmed(id) {
    var e = pending[id];
    if (!e) return;
    if (e.claimed !== null) {
      // The server acknowledged this control (busy/staged) — the owning
      // job's terminal message is the only honest release.  Keep it
      // disabled rather than silently re-arming a dispatched mutation.
      e.timer = 0;
      return;
    }
    var els = e.els.slice();
    restore(id);
    for (var i = 0; i < els.length; i++) {
      var el = els[i];
      if (!el || !document.contains(el)) continue;
      el.dataset.copsUnconfirmed = '1';
      var note = document.createElement('span');
      note.className = 'cops-muted cops-unconfirmed-note';
      note.style.cssText = 'margin-left:6px;font-size:11px;vertical-align:middle;';
      note.textContent = 'response unconfirmed — verify in Jobs before retrying';
      addNote(el, 'unconfirmed', note);
    }
  }

  function applyState(m) {
    if (!m || !m.id) return;
    var e = pending[m.id];
    if (!e) return;                     // never accept unknown controls
    var seq = (typeof m.seq === 'number') ? m.seq : 0;
    if (seq && e.lastSeq && seq <= e.lastSeq) return;  // stale message
    if (seq) e.lastSeq = seq;
    var st = (m.state || '').toString().toLowerCase();
    if (TERMINAL[st]) { restore(m.id); return; }
    // busy / staged / any non-terminal state: the server owns the release.
    e.claimed = 'server';
    if (m.message) setCaption(e, m.message);
  }

  function flushAck() {
    // The input batch was processed — anything the server did not claim by
    // an action-state message or a confirm binding is free to re-arm.
    for (var id in pending) {
      if (pending[id] && pending[id].claimed === null) restore(id);
    }
  }

  function claimPending() {
    var best = null, fallback = null, now = Date.now();
    for (var id in pending) {
      var e = pending[id];
      if (!e) continue;
      if (e.claimed === null && (!best || e.order > best.order)) best = e;
      // A control whose busy/staged state already arrived (claimed 'server')
      // milliseconds ago is still the staging control for THIS overlay —
      // distinguish it from an old running-job claim by its freshness.
      else if (e.claimed === 'server' && (now - (e.at || 0)) < 3000 &&
               (!fallback || e.order > fallback.order)) fallback = e;
    }
    best = best || fallback;
    if (!best) return null;
    best.claimed = 'confirm';
    return best.id;
  }

  function unclaim(id) {
    var e = pending[id];
    if (e && e.claimed === 'confirm') e.claimed = null;
  }

  // Newest pending entry, optionally age-bounded — used as the cancel-time
  // fallback when the claim correlation missed (server busy/staged state
  // claimed the staging control before cops_confirm arrived).
  function newestPending(maxAgeMs) {
    var best = null, now = Date.now();
    for (var id in pending) {
      var e = pending[id];
      if (!e || (maxAgeMs && (now - (e.at || 0)) > maxAgeMs)) continue;
      if (!best || e.order > best.order) best = e;
    }
    if (!best) return null;
    for (var id2 in pending) if (pending[id2] === best) return id2;
    return null;
  }

  window.CopsActionBusy = {
    mark: mark,
    beginPending: beginPending,
    restore: restore,
    claimPending: claimPending,
    newestPending: newestPending,
    unclaim: unclaim,
    pending: pending
  };

  // CAPTURE-phase duplicate guard: a pending control must never re-fire —
  // delegated handlers (data-cops-input rows, dynamically bound observers)
  // cannot race a second activation through while the first is unanswered.
  document.addEventListener('click', function (e) {
    var t = e.target && e.target.closest ?
      e.target.closest(BUSY_SELECTOR + ',' + INPUT_SELECTOR) : null;
    if (t && t.__copsBusyId && pending[t.__copsBusyId]) {
      e.preventDefault();
      e.stopImmediatePropagation();
    }
  }, true);

  document.addEventListener('click', function (e) {
    var el = e.target && e.target.closest ?
      e.target.closest(BUSY_SELECTOR) : null;
    if (!el && e.target && e.target.closest)
      el = e.target.closest(INPUT_SELECTOR);
    if (!el || el.__copsBusyId || el.disabled) return;
    // Register the pending entry synchronously — the server can flush-ack
    // within milliseconds on localhost, and an entry that only exists
    // after the ack is never released.  The entry itself is invisible:
    // it does NOT disable/flag the element, so delegated document
    // listeners that run later in this same dispatch (rack-interactions.js
    // et al.) still see an enabled control and post their input.
    var id = beginPending(el);
    if (!id) return;
    // Visuals (disabled + spinner) are deferred to a macrotask so they
    // land strictly after the full event dispatch — a microtask would run
    // BETWEEN listener callbacks on this event and swallow the delegated
    // setInputValue (verified live against the fixture).
    setTimeout(function () { mark(id); }, 0);
  }, false);

  if (window.Shiny && Shiny.addCustomMessageHandler) {
    Shiny.addCustomMessageHandler('cops:action-state', applyState);
    Shiny.addCustomMessageHandler('cops:flush-ack', function (msg) { flushAck(); });
  }
})();
