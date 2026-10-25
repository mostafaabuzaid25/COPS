// admin-pending.js — Phase B draft-staging client (pairs with
// R/admin_draft.R).  Loaded with the Config bundle.
//
// Controls opt in two ways:
//   data-cops-draft="<page>:<field>"   on one control
//   data-cops-draft-scope="<page>"     on a container — every input inside
//                                      stages with field = its input id
// Staging NEVER suppresses the control's own input: values still reach
// Shiny normally, so the page's existing save button applies the live
// values verbatim.  The draft layer only adds review + revert + the
// pending bar.
//
// Server messages:
//   cops:pending-sync     {count}            authoritative pending count
//   cops:pending-apply    {triggers:[ids]}   activate the registered save
//                                            controls (same observers)
//   cops:pending-discard  {values:{id:orig}} revert controls to originals
//
// Outbound input:
//   cops_draft_stage  {page,field,value,id,orig}   generic stager
(function () {
  "use strict";

  function adminActive() {
    return !!document.querySelector('.cops-admin-root');
  }

  function shinySet(id, value) {
    if (typeof Shiny !== 'undefined' && Shiny.setInputValue) {
      Shiny.setInputValue(id, value, {priority: 'event'});
    }
  }

  // Resolve page+field for a changed control.
  function draftSpec(el) {
    var d = el.closest ? el.closest('[data-cops-draft]') : null;
    if (d) {
      var spec = d.getAttribute('data-cops-draft') || '';
      var i = spec.indexOf(':');
      if (i > 0) return {page: spec.slice(0, i), field: spec.slice(i + 1)};
    }
    var scope = el.closest ? el.closest('[data-cops-draft-scope]') : null;
    if (scope && el.id) {
      return {page: scope.getAttribute('data-cops-draft-scope'),
              field: el.id};
    }
    return null;
  }

  function controlValue(el) {
    if (el.type === 'checkbox' || el.type === 'radio') return el.checked;
    return el.value;
  }

  function restoreControl(id, value) {
    var el = document.getElementById(id);
    if (!el) return;
    if (el.type === 'checkbox' || el.type === 'radio') {
      el.checked = !!value && value !== 'false' && value !== 'FALSE';
    } else {
      el.value = (value === null || value === undefined) ? '' : value;
    }
    // Shiny only sees the revert if the control fires its own change.
    try {
      el.dispatchEvent(new Event('change', {bubbles: true}));
    } catch (e) {}
  }

  // --- staging binder (delegated: survives renderUI flushes) -----------------
  document.addEventListener('change', function (ev) {
    if (!adminActive()) return;      // legacy Config keeps its direct saves
    var el = ev.target;
    if (!el || !el.tagName) return;
    if (!/^(INPUT|SELECT|TEXTAREA)$/.test(el.tagName)) return;
    var spec = draftSpec(el);
    if (!spec) return;
    // The pre-edit value is remembered on the control itself so a later
    // discard can restore it even across re-stages.
    if (!el.hasAttribute('data-cops-draft-orig')) {
      // First stage: the ORIGINAL is the server-rendered value, which for
      // a live change is the value BEFORE this event — recoverable only
      // from the control's initial state captured at bind time.  For
      // checkboxes the initial checked-ness was the defaultChecked.
      var orig;
      if (el.type === 'checkbox' || el.type === 'radio') {
        orig = el.defaultChecked;
      } else if (el.tagName === 'SELECT') {
        var sel = el.querySelector('option[selected]');
        orig = sel ? sel.value : '';
      } else {
        orig = (el.getAttribute('value') !== null
          ? el.getAttribute('value') : el.defaultValue);
      }
      el.setAttribute('data-cops-draft-orig',
        orig === null || orig === undefined ? '' : orig);
    }
    shinySet('cops_draft_stage', {
      page: spec.page,
      field: spec.field,
      value: controlValue(el),
      id: el.id || spec.field,
      orig: el.getAttribute('data-cops-draft-orig')
    });
  }, true);

  // --- unsaved-changes guards -------------------------------------------------
  // Hard navigation: warn before the tab closes/reloads with staged work.
  window.addEventListener('beforeunload', function (ev) {
    if (window.CopsPending && window.CopsPending.count() > 0) {
      ev.preventDefault();
      ev.returnValue = '';
      return '';
    }
    return undefined;
  });

  // --- server message handlers ------------------------------------------------
  function onMessage(name, fn) {
    if (window.Shiny && Shiny.addCustomMessageHandler) {
      Shiny.addCustomMessageHandler(name, fn);
    } else if (window.jQuery) {
      jQuery(document).on('shiny:connected', function () {
        if (window.Shiny && Shiny.addCustomMessageHandler) {
          Shiny.addCustomMessageHandler(name, fn);
        }
      });
    }
  }

  onMessage('cops:pending-sync', function (m) {
    if (window.CopsPending) window.CopsPending.set(m && m.count ? m.count : 0);
  });

  onMessage('cops:pending-apply', function (m) {
    var ids = (m && m.triggers) || [];
    ids.forEach(function (id) {
      var el = document.getElementById(id);
      if (el && el.click) { el.click(); return; }
      // The control may be detached (inside a replaced modal); fall back
      // to a direct input event — observeEvent keys on the value change.
      shinySet(id, Date.now());
    });
  });

  onMessage('cops:pending-discard', function (m) {
    var values = (m && m.values) || {};
    Object.keys(values).forEach(function (id) {
      restoreControl(id, values[id]);
    });
    if (window.CopsPending) window.CopsPending.clear();
  });
})();
