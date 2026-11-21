// Shared COPS confirmation overlay — the browser half of
// cops_browser_confirm() (R/browser_confirm.R).
//
// The node drawer is itself a Shiny modal, so a second showModal() would
// replace it.  This module renders a dedicated overlay element ABOVE the
// existing page — dimmed backdrop, dialog, severity strip — and echoes the
// server-generated request nonce back in the confirm payload so stale or
// forged inputs are no-ops server-side.
//
// Double-submit: CONFIRM disables both buttons and shows a spinner; the
// server drives dismissal via cops_confirm_dismiss once the staged action
// is consumed, or re-enables the buttons via cops_confirm_reenable when a
// validation check rejects the request (so the operator can retry).
//
// Busy-contract correlation: when the cops_confirm message arrives the most
// recent pending action control (the button that staged this confirm) is
// claimed via CopsActionBusy.claimPending() and recorded on the spec as
// source_control.  sendConfirm echoes it back as payload.source so the
// server can attach the dispatched job to the originating control; a
// dismiss/cancel without CONFIRM restores it (www/action-busy.js).
(function () {
  var overlay = null;
  var suspendedModal = null;
  var returnFocus = null;

  var ICONS = {
    info: 'fa-circle-info',
    warning: 'fa-triangle-exclamation',
    danger: 'fa-circle-exclamation'
  };
  var CONFIRM_CLASS = {
    info: 'btn-primary',
    warning: 'btn-warning',
    danger: 'btn-danger'
  };

  function el(tag, cls) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    return e;
  }

  function setBusyState(busy) {
    if (!overlay) return;
    var btns = overlay.querySelectorAll('.cops-confirm-foot button');
    for (var i = 0; i < btns.length; i++) {
      btns[i].disabled = busy;
      btns[i].setAttribute('aria-busy', busy ? 'true' : 'false');
    }
    var yes = overlay.querySelector('.cops-confirm-yes');
    if (!yes) return;
    var sp = overlay.querySelector('.cops-confirm-spinner');
    if (busy && !sp) {
      sp = el('span', 'cops-confirm-spinner cops-ds-spinner info');
      sp.setAttribute('aria-hidden', 'true');
      sp.style.cssText = 'width:14px;height:14px;margin-left:8px;' +
        'display:inline-block;vertical-align:middle;';
      yes.parentNode.appendChild(sp);
    } else if (!busy && sp) {
      sp.parentNode.removeChild(sp);
    }
  }

  // Bootstrap's modal enforceFocus binds focusin.bs.modal on document in
  // the jQuery capture shim, which runs before any handler inside this
  // overlay — it forcibly refocuses the drawer modal, so inputs here could
  // never be typed in.  Suspend it for the overlay's lifetime and restore
  // it on dismiss so the drawer keeps its normal focus trap afterwards.
  function suspendModalFocusGuard() {
    suspendedModal = null;
    if (!window.jQuery) return;
    var modals = window.jQuery('.modal').filter(function () {
      var inst = window.jQuery(this).data('bs.modal');
      return inst && inst.isShown;
    });
    if (!modals.length) return;
    suspendedModal = modals.last().data('bs.modal');
    window.jQuery(document).off('focusin.bs.modal');
  }

  function restoreModalFocusGuard() {
    var inst = suspendedModal;
    suspendedModal = null;
    if (inst && inst.isShown && typeof inst.enforceFocus === 'function') {
      try { inst.enforceFocus(); } catch (e) { /* modal already gone */ }
    }
  }

  function dismiss() {
    var spec = overlay ? overlay._copsSpec : null;
    var opener = returnFocus;
    var active = document.activeElement;
    var restoreFocus = overlay && (!active || active === document.body ||
      overlay.contains(active));
    returnFocus = null;
    if (overlay && overlay.parentNode) overlay.parentNode.removeChild(overlay);
    overlay = null;
    document.removeEventListener('keydown', onKey, true);
    restoreModalFocusGuard();
    // Dismissed without CONFIRM — release the staging control; on a confirm
    // path the dispatched job (or the post-dispatch flush) owns the release.
    // When the claim correlation missed (server busy/staged state reached
    // the control before cops_confirm), fall back to the newest fresh
    // pending entry — that IS the control that staged this overlay.
    if (spec && !spec.confirmSent && window.CopsActionBusy) {
      var sc = spec.source_control ||
        (CopsActionBusy.newestPending ? CopsActionBusy.newestPending(5000) : null);
      if (sc && CopsActionBusy.restore) CopsActionBusy.restore(sc);
    }
    // A remounted drawer may have removed the opener; another dialog may
    // already own focus. Restore only the still-visible original control.
    var otherDialog = Array.prototype.some.call(document.querySelectorAll(
      '.modal, [role="dialog"][aria-modal="true"]'), function (dialog) {
      return dialog.getClientRects().length && !dialog.contains(opener);
    });
    if (restoreFocus && opener && opener.isConnected && !opener.disabled &&
        opener.getClientRects().length && !otherDialog) opener.focus();
  }

  function syncScrollableBodyFocus() {
    if (!overlay) return;
    var body = overlay.querySelector('.cops-confirm-body');
    var overflow = getComputedStyle(body).overflowY;
    // Native scrolling containers can enter the browser's Tab order. Give
    // this one an explicit entry so our boundary trap uses the same order,
    // including when there are no editable controls in the details body.
    if (body.scrollHeight > body.clientHeight && /^(auto|scroll)$/.test(overflow)) {
      body.setAttribute('tabindex', '0');
    } else body.removeAttribute('tabindex');
  }

  function onKey(ev) {
    if (!overlay) return;
    var active = document.activeElement;
    var activeDialog = active && active.closest &&
      active.closest('.modal, [role="dialog"][aria-modal="true"]');
    // A newly opened dialog can supersede this one before the server's
    // dismiss arrives. Let that dialog retain its own keyboard handling.
    if (activeDialog && !overlay.contains(activeDialog) &&
        !(returnFocus && activeDialog.contains(returnFocus))) return;
    if (ev.key === 'Escape') {
      ev.preventDefault();
      ev.stopPropagation();
      sendCancel();
      return;
    }
    if (ev.key !== 'Tab') return;
    syncScrollableBodyFocus();
    var controls = Array.prototype.filter.call(overlay.querySelectorAll(
      'a[href], button, input, select, textarea, [tabindex]'), function (control) {
      return !control.matches(':disabled') && control.tabIndex >= 0 &&
        control.getClientRects().length &&
        getComputedStyle(control).visibility !== 'hidden';
    });
    var index = controls.indexOf(active);
    if (!controls.length || index < 0 ||
        (ev.shiftKey ? index === 0 : index === controls.length - 1)) {
      ev.preventDefault();
      var next = controls.length ? controls[ev.shiftKey ? controls.length - 1 : 0] :
        overlay.querySelector('.cops-confirm-modal');
      next.focus();
    }
  }

  function sendCancel() {
    var spec = overlay ? overlay._copsSpec : null;
    if (!spec) return;
    setBusyState(true);
    Shiny.setInputValue(spec.cancel_id,
      { nonce: spec.request_id || '' }, { priority: 'event' });
    // Dismiss locally instead of waiting for the server echo — the staging
    // control's busy-pending release must not wait a round-trip, or the
    // duplicate-guard swallows a fast reopen click.  The server's own
    // cops_confirm_dismiss is idempotent (dismiss() guards on overlay).
    dismiss();
  }

  function sendConfirm() {
    var spec = overlay ? overlay._copsSpec : null;
    if (!spec) return;
    var values = {};
    (spec.capture || []).forEach(function (id) {
      var f = document.getElementById(id);
      if (!f) return;
      values[id] = (f.type === 'checkbox') ? !!f.checked : f.value;
    });
    setBusyState(true);
    spec.confirmSent = true;
    Shiny.setInputValue(spec.confirm_id,
      { nonce: spec.request_id || '', values: values,
        source: spec.source_control || null },
      { priority: 'event' });
    // Hand the staging control back to the pending pool: the dispatched
    // job's busy/terminal messages own it from here, or the post-dispatch
    // flush-ack frees a synchronous confirm.
    if (spec.source_control && window.CopsActionBusy && CopsActionBusy.unclaim)
      CopsActionBusy.unclaim(spec.source_control);
  }

  function build(spec) {
    var ov = el('div', 'cops-confirm-overlay cops-sev-' + spec.severity);
    ov._copsSpec = spec;
    ov.setAttribute('role', 'presentation');

    var dlg = el('div', 'cops-confirm-modal cops-sev-' + spec.severity);
    dlg.setAttribute('role', 'dialog');
    dlg.setAttribute('aria-modal', 'true');
    dlg.setAttribute('tabindex', '-1');
    dlg.setAttribute('aria-label', spec.title || 'Confirm');

    var head = el('div', 'cops-confirm-head');
    var ic = el('i', 'fa ' + (ICONS[spec.severity] || ICONS.warning));
    ic.setAttribute('aria-hidden', 'true');
    head.appendChild(ic);
    var ttl = el('span', 'cops-confirm-title');
    ttl.textContent = spec.title || 'Confirm';
    head.appendChild(ttl);
    var x = el('button', 'cops-confirm-x');
    x.setAttribute('type', 'button');
    x.setAttribute('aria-label', 'Cancel');
    x.textContent = '×';
    x.addEventListener('click', sendCancel);
    head.appendChild(x);
    dlg.appendChild(head);

    var body = el('div', 'cops-confirm-body');
    if (spec.message) {
      var msg = el('p', 'cops-confirm-msg');
      msg.textContent = spec.message;
      body.appendChild(msg);
    }
    var det = spec.details || {};
    var keys = Object.keys(det);
    if (keys.length) {
      var box = el('div', 'cops-confirm-details');
      keys.forEach(function (k) {
        var row = el('div', 'cops-kv');
        var lab = el('div', 'cops-kv-key');
        lab.textContent = k;
        var val = el('div', 'cops-kv-val');
        val.textContent = String(det[k]);
        row.appendChild(lab);
        row.appendChild(val);
        box.appendChild(row);
      });
      body.appendChild(box);
    }
    if (spec.body) {
      var extra = el('div', 'cops-confirm-extra');
      extra.innerHTML = spec.body;  // server-rendered trusted markup
      body.appendChild(extra);
    }
    dlg.appendChild(body);

    var foot = el('div', 'cops-confirm-foot');
    var cancel = el('button',
      'btn btn-sm btn-default cops-confirm-cancel');
    cancel.setAttribute('type', 'button');
    cancel.id = spec.cancel_id;
    cancel.textContent = spec.cancel_label || 'Cancel';
    cancel.addEventListener('click', sendCancel);
    foot.appendChild(cancel);
    var confirm = el('button',
      'btn btn-sm ' + (CONFIRM_CLASS[spec.severity] || 'btn-warning') +
      ' cops-confirm-yes');
    confirm.setAttribute('type', 'button');
    confirm.id = spec.confirm_id;
    confirm.textContent = spec.confirm_label || 'Confirm';
    confirm.addEventListener('click', sendConfirm);
    foot.appendChild(confirm);
    dlg.appendChild(foot);

    // Backdrop click aborts like CANCEL — the staged server-side action is
    // always cleared via the cancel input, never left armed.
    ov.addEventListener('mousedown', function (ev) {
      if (ev.target === ov) sendCancel();
    });
    // The node drawer is a Bootstrap modal, whose focusin.bs.modal guard
    // redirects focus back into .modal whenever anything outside it gains
    // focus.  jQuery binds that guard on document in the CAPTURE phase,
    // so it sees the event before it descends to this overlay — a
    // bubble-phase stopPropagation inside the overlay can never block it.
    // Suspend the guard while the overlay is open (see cops_confirm
    // handler) and restore it on dismiss.
    ov.addEventListener('focusin', function (ev) {
      ev.stopPropagation();
    });
    ov.appendChild(dlg);
    return ov;
  }

  Shiny.addCustomMessageHandler('cops_confirm', function (spec) {
    dismiss();
    returnFocus = document.activeElement;
    // Correlate the staged confirm with the control that was clicked to
    // stage it — the confirm payload echoes it back as `source`.
    spec.source_control = (window.CopsActionBusy && CopsActionBusy.claimPending) ?
      CopsActionBusy.claimPending() : null;
    // Disabling the staging button can move browser focus to <body> before
    // the server responds. Recover its existing busy identity when available.
    if ((!returnFocus || returnFocus === document.body) && spec.source_control) {
      returnFocus = document.getElementById(spec.source_control) || returnFocus;
    }
    overlay = build(spec);
    document.body.appendChild(overlay);
    syncScrollableBodyFocus();
    suspendModalFocusGuard();
    document.addEventListener('keydown', onKey, true);
    var yes = overlay.querySelector('.cops-confirm-yes');
    if (yes) yes.focus();
  });

  // Server consumed/cleared the staged action — drop the overlay.
  // NOTE: Shiny validates handler.length === 1 — keep the (unused) arg.
  Shiny.addCustomMessageHandler('cops_confirm_dismiss', function (msg) {
    dismiss();
  });

  // A validation check rejected the request — re-enable so the operator
  // can correct inputs and retry without losing what they entered.
  Shiny.addCustomMessageHandler('cops_confirm_reenable', function (msg) {
    setBusyState(false);
  });
})();
