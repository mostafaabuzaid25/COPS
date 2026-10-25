// cops-url-state.js — shareable URL state for the main navigation.
//
// Contract:
//   ?tab=<data-value>     restores the top-level tab on load; wins over the
//                         cops.navigation.v1 localStorage fallback.
//   ?node=<hostname>      deep link — opens the node drawer once (param is
//                         then stripped from the URL).
//   ?job=<job_id>         deep link — opens Jobs and selects the record once.
// Tab switches push a history entry, so browser back/forward walks tabs.
//
// Part of the common (post-auth) bundle — registered in
// cops_asset_manifest() (R/cache.R).
(function () {
  "use strict";

  function params() {
    try { return new URLSearchParams(window.location.search); }
    catch (e) { return new URLSearchParams(); }
  }

  function urlTab() {
    var t = params().get('tab');
    return t && t.length ? t : null;
  }

  function findTabLink(value) {
    return document.querySelector(
      '#main_nav a[data-value="' + String(value).replace(/"/g, '\\"') + '"]');
  }

  var restoring = false;
  function showTab(value) {
    var link = findTabLink(value);
    if (!link) return false;
    if (!link.parentNode.classList.contains('active')) {
      restoring = true;
      try { link.click(); } finally { restoring = false; }
    }
    return true;
  }

  // Replace ?tab= while preserving unrelated params (CAS tickets are already
  // consumed server-side; node/job are stripped after consumption).
  function writeTab(value, replace) {
    try {
      var u = new URL(window.location.href);
      u.searchParams.set('tab', value);
      history[replace ? 'replaceState' : 'pushState']({copsTab: value}, '', u);
    } catch (e) {}
  }

  // Deep links: dispatch once, then strip the param so reloads/shares do
  // not re-fire the action.
  function consumeDeepLinks() {
    var p = params();
    var node = p.get('node'), job = p.get('job');
    if (!node && !job) return;
    var u = new URL(window.location.href);
    u.searchParams.delete('node');
    u.searchParams.delete('job');
    try { history.replaceState(null, '', u); } catch (e) {}
    if (job && typeof Shiny !== 'undefined' && Shiny.setInputValue) {
      showTab('Jobs');
      Shiny.setInputValue('jobs_row', String(job), {priority: 'event'});
    }
    if (node && typeof Shiny !== 'undefined' && Shiny.setInputValue) {
      Shiny.setInputValue('node_click', String(node), {priority: 'event'});
    }
  }

  // Wait for the post-auth shell to exist, then restore: URL param first,
  // localStorage fallback stays in network-topology.js (it skips when the
  // tab param already drove the restore — see __copsUrlTabHandled).
  function restoreWhenReady(attempt) {
    var tab = urlTab();
    var navReady = !!document.querySelector('#main_nav a[data-value]');
    if (!navReady && (attempt || 0) < 40) {
      window.setTimeout(function () { restoreWhenReady((attempt || 0) + 1); }, 100);
      return;
    }
    if (!navReady) return;
    if (tab && showTab(tab)) {
      window.__copsUrlTabHandled = true;   // localStorage restore must defer
    }
    consumeDeepLinks();
  }

  // Track selection: push a history entry per manual tab switch (skip the
  // programmatic restore so Back returns to the entry page, not a loop).
  if (window.jQuery) {
    jQuery(document).on('shown.bs.tab', '#main_nav a[data-toggle="tab"]',
      function (event) {
        var v = jQuery(event.target).attr('data-value');
        if (!v) return;
        if (restoring) { writeTab(v, true); return; }
        writeTab(v, false);
      });
  }

  window.addEventListener('popstate', function () {
    var tab = urlTab();
    if (tab) showTab(tab);
  });

  // The menu mirrors main_nav — mark the current item after each switch.
  function syncNavMenu() {
    var active = document.querySelector('#main_nav .nav-tabs li.active a');
    var val = active ? active.getAttribute('data-value') : null;
    document.querySelectorAll('.cops-nav-menu-list a[data-nav-value]')
      .forEach(function (a) {
        a.classList.toggle('is-active',
          a.getAttribute('data-nav-value') === val);
      });
  }
  if (window.jQuery) {
    jQuery(document).on('shown.bs.tab', '#main_nav a[data-toggle="tab"]',
      syncNavMenu);
    jQuery(document).on('shiny:value', function () { syncNavMenu(); });
  }

  if (window.jQuery) {
    jQuery(document).on('shiny:connected', function () {
      window.setTimeout(restoreWhenReady, 60);
    });
    jQuery(document).on('shiny:value', function (event) {
      if (event && event.name === 'main_app' && !window.__copsUrlInit) {
        window.__copsUrlInit = true;
        window.setTimeout(restoreWhenReady, 60);
      }
    });
  } else {
    restoreWhenReady(0);
  }
})();
