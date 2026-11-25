/* ==========================================================================
   cops-shell.js — shared shell primitive behavior (cops_menu / disclosures).
   Loaded in the common post-auth bundle.  All handlers are delegated on
   document so renderUI-inserted menus need no rebinding, and every listener
   is registered once via the data-cops-shell guard.
   ========================================================================== */
(function () {
  'use strict';
  if (window.__copsShellInit) return;
  window.__copsShellInit = true;

  /* The shared menu contract covers both details.cops-menu and the
     compact-viewport nav menu (details.cops-nav-menu) — same disclosure
     shape, same keyboard/ARIA obligations. */
  var MENU_SEL = 'details.cops-menu, details.cops-nav-menu';
  var OPEN_MENU_SEL = 'details.cops-menu[open], details.cops-nav-menu[open]';
  var ITEM_SEL = '.cops-menu-list button, .cops-menu-list a[href], ' +
    '.cops-menu-list [tabindex], .cops-nav-menu-list a[href], ' +
    '.cops-nav-menu-list [tabindex]';

  function menus() {
    return document.querySelectorAll(OPEN_MENU_SEL);
  }

  function closeMenu(menu, refocus) {
    if (!menu || !menu.open) return;
    menu.removeAttribute('open');
    if (refocus) {
      var trigger = menu.querySelector('summary');
      if (trigger) trigger.focus();
    }
  }

  function fitCompactNavigation() {
    var list = document.querySelector('.cops-nav-menu[open] .cops-nav-menu-list');
    if (!list) return;
    list.style.maxHeight = Math.max(0, window.innerHeight - list.getBoundingClientRect().top) + 'px';
  }
  window.addEventListener('resize', fitCompactNavigation);
  window.addEventListener('scroll', fitCompactNavigation, {passive: true});

  function closeAll(except) {
    menus().forEach(function (m) {
      if (m !== except) closeMenu(m, false);
    });
  }

  /* Outside click / focus-away closes open menus.  Selectize and
     bootstrap-datepicker popups are parented on <body> (see app.R), so a
     pick inside one is technically "outside" the <details> — treat those
     chrome elements as menu content so the panel survives the pick. */
  document.addEventListener('pointerdown', function (ev) {
    var inPopup = ev.target.closest && ev.target.closest(
      '.selectize-dropdown, .datepicker, .ui-autocomplete, .ui-datepicker');
    menus().forEach(function (m) {
      if (!m.contains(ev.target) && !inPopup) closeMenu(m, false);
    });
  }, true);

  /* Opening one menu closes the others; item activation dismisses.  The
     'toggle' event fires on both transitions, so aria-expanded is synced
     here — covering programmatic closes too.  Item children are ordinary
     Shiny buttons/links; decorate them with the menuitem role the
     role="menu" parent contract requires. */
  document.addEventListener('toggle', function (ev) {
    var m = ev.target;
    if (!(m instanceof HTMLElement) || !m.matches(MENU_SEL)) return;
    var trigger = m.querySelector('summary');
    if (trigger) trigger.setAttribute('aria-expanded', m.open ? 'true' : 'false');
    if (!m.open) {
      // Selection can close the native disclosure before this listener runs.
      // Do not leave keyboard focus on an item in the now-hidden menu.
      if (trigger && m.contains(document.activeElement) && document.activeElement !== trigger) {
        trigger.focus({preventScroll: true});
      }
      return;
    }
    closeAll(m);
    if (m.classList.contains('cops-nav-menu')) fitCompactNavigation();
    m.querySelectorAll('.cops-menu-list > button, .cops-menu-list > a[href], ' +
                       '.cops-nav-menu-list > a[href]')
      .forEach(function (el) { el.setAttribute('role', 'menuitem'); });
  }, true);

  document.addEventListener('click', function (ev) {
    var menu = ev.target.closest && ev.target.closest(OPEN_MENU_SEL);
    if (!menu) return;
    /* Clicks on actionable children (buttons/links/downloads) dismiss the
       menu AFTER the click dispatches so Shiny still receives the event.
       data-cops-keep marks panels whose controls (date pickers, selects)
       must not dismiss it mid-interaction. */
    if (menu.hasAttribute('data-cops-keep')) return;
    var actionable = ev.target.closest(
      '.cops-menu-list button, .cops-menu-list a, .cops-menu-list input[type="submit"], .cops-nav-menu-list a');
    if (actionable) {
      window.setTimeout(function () { closeMenu(menu, false); }, 0);
    }
  }, true);

  /* Keyboard: Escape closes + refocuses trigger; arrow keys rove items. */
  document.addEventListener('keydown', function (ev) {
    var drawer = ev.target.closest && ev.target.closest('.cops-admin-nav-drawer[open]');
    if (drawer && ev.key === 'Escape') {
      ev.preventDefault();
      drawer.removeAttribute('open');
      drawer.querySelector(':scope > summary').focus({preventScroll: true});
      return;
    }
    var menu = ev.target.closest && ev.target.closest(MENU_SEL);
    if (!menu) return;
    if (ev.key === 'Escape' && menu.open) {
      ev.preventDefault();
      closeMenu(menu, true);
      return;
    }
    if (!menu.open || (ev.key !== 'ArrowDown' && ev.key !== 'ArrowUp')) return;
    var items = Array.prototype.slice.call(menu.querySelectorAll(ITEM_SEL))
      .filter(function (el) { return !el.disabled && el.offsetParent !== null; });
    if (!items.length) return;
    ev.preventDefault();
    var idx = items.indexOf(document.activeElement);
    var next = ev.key === 'ArrowDown'
      ? (idx < 0 ? 0 : (idx + 1) % items.length)
      : (idx <= 0 ? items.length - 1 : idx - 1);
    items[next].focus();
  }, true);

  /* Wide operational tables must not be pointer-only.  DataTables and
     custom wraps become horizontally scrollable depending on viewport and
     data density, so the server cannot always know when a keyboard stop is
     required.  Measure the rendered region and expose it as a labelled
     focusable region only while overflow exists. */
  var SCROLL_REGION_SEL = '.cops-table-wrap, .cops-job-children-wrap, ' +
    '.dataTables_wrapper, .dataTables_scrollBody';

  function scrollRegionLabel(el) {
    var table = el.querySelector('table');
    var caption = table && table.querySelector('caption');
    if (caption && caption.textContent.trim()) {
      return caption.textContent.trim() + ' — scrollable table region';
    }
    var scope = el.closest('.cops-ds-card, .panel, .cops-admin-section, .tab-pane');
    var heading = scope && scope.querySelector(
      '.cops-ds-card-header, .cops-card-title, .panel-title, h1, h2, h3, h4');
    if (heading && heading.textContent.trim()) {
      return heading.textContent.trim() + ' — scrollable table region';
    }
    return 'Scrollable table region';
  }

  function syncScrollRegions() {
    document.querySelectorAll(SCROLL_REGION_SEL).forEach(function (el) {
      var overflowing = el.scrollWidth > el.clientWidth + 1;
      var owned = el.getAttribute('data-cops-scroll-region') === '1';
      if (!overflowing) {
        if (owned) {
          el.removeAttribute('tabindex');
          el.removeAttribute('role');
          el.removeAttribute('aria-label');
          el.removeAttribute('data-cops-scroll-region');
        }
        return;
      }
      if (owned || !el.hasAttribute('tabindex')) {
        el.setAttribute('tabindex', '0');
        el.setAttribute('data-cops-scroll-region', '1');
      }
      if (owned || !el.hasAttribute('role')) el.setAttribute('role', 'region');
      if (!el.hasAttribute('aria-label') && !el.hasAttribute('aria-labelledby')) {
        el.setAttribute('aria-label', scrollRegionLabel(el));
      }
    });
  }

  var scrollScanQueued = false;
  function queueScrollRegionScan() {
    if (scrollScanQueued) return;
    scrollScanQueued = true;
    window.setTimeout(function () {
      scrollScanQueued = false;
      syncScrollRegions();
    }, 60);
  }
  window.addEventListener('resize', queueScrollRegionScan);
  var scrollObserver = new MutationObserver(queueScrollRegionScan);
  scrollObserver.observe(document.documentElement, {
    childList: true, subtree: true, attributes: true,
    attributeFilter: ['class', 'style']});
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', syncScrollRegions);
  } else {
    syncScrollRegions();
  }

  /* Exclusive disclosures: opening one details.cops-exclusive in a group
     closes its siblings — used where the spec wants one editor at a time
     (e.g. the workload rule rows).  Scope is the nearest
     [data-cops-exclusive-group] ancestor, or the parent element. */
  document.addEventListener('toggle', function (ev) {
    var d = ev.target;
    if (!(d instanceof HTMLElement) || d.tagName !== 'DETAILS' ||
        !d.open || !d.classList.contains('cops-exclusive')) return;
    var scope = d.closest('[data-cops-exclusive-group]') || d.parentElement;
    if (!scope) return;
    scope.querySelectorAll('details.cops-exclusive[open]').forEach(function (o) {
      if (o !== d) o.removeAttribute('open');
    });
  }, true);

  /* Segmented view switch: buttons with data-cops-view-for="<input id>"
     write their data-cops-view value into a hidden input and fire change,
     which CopsPagedTable bindFilters picks up.  aria-pressed + .active
     follow the clicked button inside its data-cops-view-group. */
  document.addEventListener('click', function (ev) {
    var btn = ev.target.closest && ev.target.closest('[data-cops-view-for]');
    if (!btn) return;
    var input = document.getElementById(btn.getAttribute('data-cops-view-for'));
    if (!input) return;
    input.value = btn.getAttribute('data-cops-view') || '';
    input.dispatchEvent(new Event('change', { bubbles: true }));
    var group = btn.closest('[data-cops-view-group]');
    if (group) {
      group.querySelectorAll('[data-cops-view-for]').forEach(function (b) {
        var on = b === btn;
        b.classList.toggle('active', on);
        b.setAttribute('aria-pressed', on ? 'true' : 'false');
      });
    }
  }, true);

  /* Text filter: an input with data-cops-filter="selector" hides every
     matching element whose text does not contain the query.  All DOM-side
     and renderUI-safe; empty restores everything. */
  document.addEventListener('input', function (ev) {
    var el = ev.target;
    if (!(el instanceof HTMLInputElement)) return;
    var sel = el.getAttribute('data-cops-filter');
    if (!sel) return;
    var q = (el.value || '').toLowerCase();
    document.querySelectorAll(sel).forEach(function (row) {
      row.hidden = q.length > 0 &&
        (row.textContent || '').toLowerCase().indexOf(q) < 0;
    });
  }, true);
})();
