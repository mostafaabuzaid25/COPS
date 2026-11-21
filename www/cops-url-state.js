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
    var node = p.get('node'), job = p.get('job'), nodeTab = p.get('nodeTab');
    if (!node && !job && !nodeTab) return;
    var u = new URL(window.location.href);
    u.searchParams.delete('node');
    u.searchParams.delete('job');
    u.searchParams.delete('nodeTab');
    try { history.replaceState(null, '', u); } catch (e) {}
    if (job && typeof Shiny !== 'undefined' && Shiny.setInputValue) {
      showTab('Jobs');
      Shiny.setInputValue('jobs_row', String(job), {priority: 'event'});
    }
    if (node && typeof Shiny !== 'undefined' && Shiny.setInputValue) {
      // Tab target arrives first — same flush, so the drawer renders
      // with it already selected.  Only sent alongside node (a bare
      // nodeTab would leak into the next manual open).
      if (nodeTab) Shiny.setInputValue('cops_node_deep_tab',
        String(nodeTab), {priority: 'event'});
      Shiny.setInputValue('node_click', String(node), {priority: 'event'});
    }
  }

  // Retired main-nav values → closest replacement. The redirect rewrites
  // the current history entry (replaceState) so Back/Forward keep working
  // and a retired URL never produces a dead pane. `section` deep-links the
  // replacement inside Config — the admin shell resolves it through
  // ADMIN_LEGACY_MAP, the legacy config tabset through applyLegacySection.
  var RETIRED_TAB_REDIRECTS = {
    'reports': {tab: 'Config', section: 'Reports'}
  };

  function retireTabIfNeeded() {
    var t = urlTab();
    var hit = t ? RETIRED_TAB_REDIRECTS[String(t).toLowerCase()] : null;
    if (!hit) return t;
    try {
      var u = new URL(window.location.href);
      u.searchParams.set('tab', hit.tab);
      u.searchParams.set('section', hit.section);
      history.replaceState({copsTab: hit.tab, copsSection: hit.section}, '', u);
    } catch (e) {}
    return hit.tab;
  }

  // Wait for the post-auth shell to exist, then restore: URL param first,
  // localStorage fallback stays in network-topology.js (it skips when the
  // tab param already drove the restore — see __copsUrlTabHandled).
  function restoreWhenReady(attempt) {
    var tab = retireTabIfNeeded();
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
    syncNavMenu();
    applyLegacySection(0);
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
    var tab = retireTabIfNeeded();
    if (tab) showTab(tab);
    applyLegacySection(0);
  });

  // The menu mirrors main_nav — mark the current item after each switch.
  function syncNavMenu() {
    var active = document.querySelector('#main_nav li.active > a[data-value]');
    var val = active ? active.getAttribute('data-value') : null;
    var label = '';
    document.querySelectorAll('.cops-nav-menu-list a[data-nav-value]')
      .forEach(function (a) {
        var selected = a.getAttribute('data-nav-value') === val;
        a.classList.toggle('is-active', selected);
        if (selected) {
          a.setAttribute('aria-current', 'page');
          label = a.textContent.trim();
        } else a.removeAttribute('aria-current');
      });
    var trigger = document.querySelector('.cops-nav-toggle');
    var current = trigger && trigger.querySelector('[data-cops-nav-current]');
    if (current && label) current.textContent = label;
    if (trigger && label) trigger.setAttribute('aria-label', 'Open navigation menu: ' + label);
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

  // --- Administration Center --------------------------------------------------
  // ?tab=Config&admin=<section-key> is the deep-linkable section state.
  // Legacy ?section=<old config_tabs value> resolves through the same map
  // the server uses (COPS_ADMIN_LEGACY_MAP, R/admin_shell.R).

  var ADMIN_LEGACY_MAP = {
    'Infrastructure': 'collection',
    'Backup & Restore': 'backups',
    'Auth Status': 'auth-status',
    'Security': 'network-boundary',
    'Users & Access': 'users-capabilities',
    'User Activity': 'activity-audit',
    'Notifications': 'comms-overview',
    'API Health': 'api-health',
    'Time Machine': 'time-machine',
    'Reports': 'reports',
    'Color Scheme': 'appearance-status'
  };

  function adminFromUrl() {
    var a = params().get('admin');
    if (a && a.length) return a;
    var s = params().get('section');
    if (s && s.length) return ADMIN_LEGACY_MAP[s] || null;
    return null;
  }

  function adminShellActive() {
    return !!document.querySelector('.cops-admin-root');
  }

  // ?section=<config_tabs value> also deep-links the LEGACY config tabset —
  // retired-tab redirects rely on it when the admin shell is disabled.  Only
  // retry while Config is the selected main tab (the tabset mounts lazily
  // on first activation); a stale section param on another tab inertly
  // expires instead of hijacking navigation.
  function applyLegacySection(attempt) {
    var sec = params().get('section');
    if (!sec || adminShellActive()) return;
    var link = document.querySelector(
      '#config_tabs a[data-value="' + String(sec).replace(/"/g, '\\"') + '"]');
    if (!link) {
      if (urlTab() === 'Config' && (attempt || 0) < 60) {
        window.setTimeout(function () {
          applyLegacySection((attempt || 0) + 1);
        }, 250);
      }
      return;
    }
    var active = document.querySelector('#config_tabs li.active a');
    var cur = active ? active.getAttribute('data-value') : null;
    if (cur !== sec) {
      // Bootstrap's tab plugin — same reasoning as applyAdminSectionHints.
      if (window.jQuery && jQuery.fn && jQuery.fn.tab) {
        jQuery(link).tab('show');
      } else {
        link.click();
      }
    }
  }

  function setAdminSection(key, opts, attempt) {
    opts = opts || {};
    if (typeof Shiny === 'undefined' || !Shiny.setInputValue ||
        (Shiny.shinyapp && !Shiny.shinyapp.isConnected())) {
      // Pre-connect inputs are lost — retry until Shiny is ready (deep
      // links race hydration; the shell DOM can precede the session).
      if ((attempt || 0) < 80) {
        window.setTimeout(function () {
          setAdminSection(key, opts, (attempt || 0) + 1);
        }, 250);
      }
      return;
    }
    var link = document.querySelector(
      '.cops-admin-root a[data-admin-section="' + String(key).replace(/"/g, '\\"') + '"]');
    var legacy = link ? (link.getAttribute('data-admin-legacy') || '') : '';
    // config_tabs mirror keeps server-side req(input$config_tabs == ...) and
    // legacy internal callers working under the new shell.
    if (legacy) Shiny.setInputValue('config_tabs', legacy);
    Shiny.setInputValue('admin_section', String(key), {priority: 'event'});
    markAdminCurrent(key);
    if (!opts.skipUrl) writeAdminUrl(key);
    // Inner-tab/anchor hints re-apply across the section's bind window —
    // the mounted legacy body can re-render once after the section swap.
    [300, 1200, 3000].forEach(function (ms) {
      window.setTimeout(function () { applyAdminSectionHints(0); }, ms);
    });
  }

  function markAdminCurrent(key) {
    // A section switch ends any filter session — otherwise a typed query
    // keeps hiding items while the accordion re-closes around it.
    document.querySelectorAll('.cops-admin-nav-filter').forEach(function (f) {
      if (f.value) { f.value = ''; applyAdminNavFilter(f); }
    });
    // One aria-current per rendered navigation (desktop and mobile):
    // every non-active link drops the attribute AND the class.
    document.querySelectorAll('.cops-admin-root a[data-admin-section]')
      .forEach(function (a) {
        var on = a.getAttribute('data-admin-section') === key;
        a.classList.toggle('is-active', on);
        if (on) {
          a.setAttribute('aria-current', 'page');
          // Collapsible nav groups: reveal the group holding the active
          // section, close the rest — one-open accordion keeps the rail
          // at ~7 visible rows instead of the full 27-link wall.
          var grp = a.closest('details.cops-admin-nav-group-details');
          // Both responsive nav trees contain the active link. Updating one
          // tree must not close the other tree's current group.
          var scope = a.closest('.cops-admin-nav, .cops-admin-nav-drawer-list');
          if (scope) scope.querySelectorAll(
            '.cops-admin-nav-group-details').forEach(function (d) {
            d.open = (d === grp);
          });
        } else a.removeAttribute('aria-current');
      });
  }

  // Client-side nav filter — recognition over recall for 27 destinations.
  // Scoped to the input's own nav container so the desktop rail and the
  // mobile drawer filter independently (the nav list renders twice).
  function applyAdminNavFilter(input) {
    var scope = input.closest('.cops-admin-nav, .cops-admin-nav-drawer-list');
    if (!scope) return;
    var q = (input.value || '').toLowerCase().trim();
    // 1) per-link items: hide the wrapping <li>
    scope.querySelectorAll('a[data-admin-section]').forEach(function (a) {
      var hit = !q || a.textContent.toLowerCase().indexOf(q) !== -1;
      var li = a.closest('li');
      if (li) li.classList.toggle('cops-nav-filtered-out', !hit);
    });
    // 2) containers (subgroup li + group li): hide when no descendant
    //    link survives; open matching details while filtering, restore
    //    the one-open accordion when cleared.
    scope.querySelectorAll(
      'li.cops-admin-nav-subgroup, li.cops-admin-nav-group'
    ).forEach(function (li) {
      var any = false;
      li.querySelectorAll('a[data-admin-section]').forEach(function (a) {
        var pli = a.closest('li');
        if (pli && !pli.classList.contains('cops-nav-filtered-out')) any = true;
      });
      li.classList.toggle('cops-nav-filtered-out', !!q && !any);
      var d = li.querySelector(':scope > details.cops-admin-nav-group-details');
      if (d) {
        if (q && any) d.open = true;
        else if (!q) d.open = !!d.querySelector('a.is-active');
      }
    });
  }
  document.addEventListener('input', function (e) {
    if (e.target && e.target.classList &&
        e.target.classList.contains('cops-admin-nav-filter'))
      applyAdminNavFilter(e.target);
  });
  document.addEventListener('keydown', function (e) {
    if (e.key !== 'Escape' || !e.target || !e.target.classList ||
        !e.target.classList.contains('cops-admin-nav-filter')) return;
    e.target.value = '';
    applyAdminNavFilter(e.target);
  });

  function writeAdminUrl(key, replace) {
    try {
      var u = new URL(window.location.href);
      u.searchParams.set('tab', 'Config');
      u.searchParams.set('admin', key);
      u.searchParams.delete('section');
      history[replace ? 'replaceState' : 'pushState'](
        {copsTab: 'Config', copsAdmin: key}, '', u);
    } catch (e) {}
  }

  // Inner-tab / anchor hints ride data attributes on the rendered section;
  // applied after each admin_body flush.
  function applyAdminSectionHints(attempt) {
    var sec = document.querySelector('.cops-admin-section');
    if (!sec) return;
    var pending = false;
    var tabset = sec.getAttribute('data-admin-inner-tabset');
    var value = sec.getAttribute('data-admin-inner-value');
    if (tabset && value) {
      var holder = document.querySelector('[id$="' + tabset + '"]');
      var link = holder && holder.querySelector(
        'a[data-value="' + String(value).replace(/"/g, '\\"') + '"]');
      // Judge by the ACTIVE VALUE, not link state — the mounted legacy
      // tabset can be re-bound/re-rendered after the first hint, resetting
      // the active pill back to its first tab.
      var activeLink = holder && holder.querySelector('li.active a');
      var activeVal = activeLink ? activeLink.getAttribute('data-value') : null;
      if (activeVal !== value) {
        if (link) {
          // Bootstrap's tab plugin is the deterministic path — a bare
          // click() can race the delegated data-api handler right after a
          // renderUI swap inserted the tabset.
          if (window.jQuery && jQuery.fn && jQuery.fn.tab) {
            jQuery(link).tab('show');
          } else {
            link.click();
          }
        }
        pending = true;
      }
    }
    var anchor = sec.getAttribute('data-admin-anchor');
    if (anchor) {
      var heads = sec.querySelectorAll('.cops-color-section h4, h4');
      var hit = null;
      for (var i = 0; i < heads.length; i++) {
        if (heads[i].textContent.trim().indexOf(anchor) === 0) {
          hit = heads[i];
          break;
        }
      }
      if (hit) hit.scrollIntoView({block: 'start'});
      else pending = true;
    }
    if (pending && (attempt || 0) < 10) {
      window.setTimeout(function () {
        applyAdminSectionHints((attempt || 0) + 1);
      }, 400);
    }
  }

  document.addEventListener('click', function (ev) {
    // Sections carry the same metadata for lazy rendering. Only the actual
    // navigation links may dispatch navigation: input/button clicks inside
    // a section must not remount its body and discard the operator's values.
    var a = ev.target.closest
      ? ev.target.closest('a[data-admin-section]') : null;
    if (a && adminShellActive()) {
      ev.preventDefault();
      var target = a.getAttribute('data-admin-section');
      var cur = document.querySelector('.cops-admin-section');
      var curKey = cur ? cur.getAttribute('data-admin-section') : null;
      // Unsaved-changes guard (Phase B): staged drafts would be orphaned by
      // a section switch, so confirm before leaving the page.
      if (target !== curKey && window.CopsPending &&
          window.CopsPending.count() > 0) {
        var leave = window.confirm(
          'You have ' + window.CopsPending.count() +
          ' unsaved staged change(s). Discard them and leave this section?');
        if (!leave) return;
        // Route through the server discard observer so the draft registry
        // clears and controls revert — not just the client counter.
        if (typeof Shiny !== 'undefined' && Shiny.setInputValue) {
          Shiny.setInputValue('cops_pending_discard', Date.now(),
            {priority: 'event'});
        }
        window.CopsPending.clear();
      }
      // Close the mobile drawer, not its nested navigation group. The
      // selected group remains expanded for the next visit.
      var d = a.closest('.cops-admin-nav-drawer') ||
        a.closest('details:not(.cops-admin-nav-group-details)');
      if (d) {
        d.removeAttribute('open');
        var trigger = d.querySelector(':scope > summary');
        if (trigger) trigger.focus({preventScroll: true});
      }
      setAdminSection(target);
      return;
    }
    var ov = ev.target.closest
      ? ev.target.closest('[data-admin-overflow]') : null;
    if (ov) {
      ev.preventDefault();
      var dd = ov.closest('details');
      if (dd) dd.removeAttribute('open');
      if (typeof Shiny !== 'undefined' && Shiny.setInputValue) {
        Shiny.setInputValue('admin_overflow_refresh',
          Date.now(), {priority: 'event'});
      }
      return;
    }
    var pb = ev.target.closest
      ? ev.target.closest('[data-cops-pending]') : null;
    if (pb) {
      ev.preventDefault();
      if (typeof Shiny === 'undefined' || !Shiny.setInputValue) return;
      var act = pb.getAttribute('data-cops-pending');
      if (act === 'apply') {
        Shiny.setInputValue('cops_pending_apply', Date.now(),
          {priority: 'event'});
      } else if (act === 'discard') {
        // Phase A: no server-side draft store exists yet — discarding the
        // client counter IS the discard; phase-B observers take the input.
        Shiny.setInputValue('cops_pending_discard', Date.now(),
          {priority: 'event'});
        Shiny.setInputValue('cops_pending_count', 0);
      }
    }
  }, true);

  // Pending-changes counter API for Phase B+ pages:
  //   CopsPending.set(n) / .add(k) / .clear() / .count()
  window.CopsPending = {
    _n: 0,
    set: function (n) {
      this._n = Math.max(0, parseInt(n, 10) || 0);
      if (typeof Shiny !== 'undefined' && Shiny.setInputValue) {
        Shiny.setInputValue('cops_pending_count', this._n);
      }
    },
    add: function (k) { this.set(this._n + (parseInt(k, 10) || 1)); },
    clear: function () { this.set(0); },
    count: function () { return this._n; }
  };

  if (window.jQuery) {
    jQuery(document).on('shiny:value', function (event) {
      if (event && event.name === 'admin_body') {
        window.setTimeout(applyAdminSectionHints, 30);
      }
    });
  }

  // Deep-link / popstate restore for the admin section.
  function restoreAdmin(attempt) {
    var key = adminFromUrl();
    if (!key || !adminShellActive()) {
      if (key && (attempt || 0) < 60) {
        window.setTimeout(function () { restoreAdmin((attempt || 0) + 1); }, 250);
      }
      return;
    }
    var cur = document.querySelector('.cops-admin-section');
    var curKey = cur ? cur.getAttribute('data-admin-section') : null;
    if (curKey !== key) setAdminSection(key, {skipUrl: true});
    else markAdminCurrent(key);
  }
  window.addEventListener('popstate', function () {
    if (adminShellActive()) restoreAdmin(0);
  });
  if (window.jQuery) {
    jQuery(document).on('shiny:value', function (event) {
      if (event && event.name === 'config_view') {
        restoreAdmin(0);
        if (!adminShellActive()) applyLegacySection(0);
      }
      if (event && event.name === 'admin_body' && adminFromUrl()) {
        // Keep the nav marker honest on deep-link restores.
        markAdminCurrent(adminFromUrl());
      }
    });
  }

  // Bootstrap: this file rides the post-auth COMMON bundle — shiny:connected
  // and the first main_app shiny:value may already have fired by the time it
  // evaluates, so the event handlers above can miss the only restore window.
  // Poll idempotently until the URL state is actually applied (or ~60s).
  (function bootstrapUrlState() {
    var tries = 0;
    var iv = window.setInterval(function () {
      tries++;
      restoreWhenReady(0);
      restoreAdmin(0);
      var want = adminFromUrl();
      var settled = !want ||
        (adminShellActive() &&
         document.querySelector('.cops-admin-section') &&
         document.querySelector('.cops-admin-section')
           .getAttribute('data-admin-section') === want);
      if (settled || tries > 120) window.clearInterval(iv);
    }, 500);
  })();
})();
