/* cops-assets.js — deferred authenticated-asset loader + perf marks.
 *
 * The unauthenticated login page ships only the minimal bundle.  After the
 * server sends cops:ui-ready{authenticated:true} the COMMON bundle loads
 * (parallel, versioned URLs — strongly cacheable); each tab-specific bundle
 * loads once on first activation of that main_nav tab.  Readiness is
 * explicit: window.CopsAssets.when(name) resolves when that bundle's JS
 * has executed, so a tab never races ahead of its own assets.
 *
 * Browser performance marks (surfaced by fixture diagnostics):
 *   cops_html_loaded, cops_shiny_connected, cops_login_visible,
 *   cops_login_submit, cops_authenticated_shell, cops_landing_summary,
 *   cops_first_rack_paint, cops_interactive
 */
(function () {
  "use strict";

  var mark = function (name) {
    try {
      if (window.performance && performance.mark) performance.mark(name);
    } catch (e) {}
  };
  window.CopsMark = mark;
  mark("cops_html_loaded");

  var manifest = window.COPS_ASSET_MANIFEST || { common: { css: [], js: [] }, tabs: {} };
  var pending = {};   // bundle name -> Promise
  var loadedCss = {}; // url -> true

  function loadCss(url) {
    if (loadedCss[url]) return Promise.resolve();
    loadedCss[url] = true;
    return new Promise(function (resolve) {
      var l = document.createElement("link");
      l.rel = "stylesheet";
      l.type = "text/css";
      l.href = url;
      l.onload = function () { resolve(); };
      l.onerror = function () { resolve(); }; // non-fatal: content still usable
      document.head.appendChild(l);
    });
  }

  function loadJs(url) {
    return new Promise(function (resolve) {
      var s = document.createElement("script");
      s.src = url;
      s.async = false; // preserve manifest order within a bundle
      s.onload = function () { resolve(); };
      s.onerror = function () { resolve(); }; // non-fatal
      document.head.appendChild(s);
    });
  }

  function loadBundle(bundle) {
    if (!bundle) return Promise.resolve();
    var css = Promise.all((bundle.css || []).map(loadCss));
    var js = (bundle.js || []).reduce(function (p, u) {
      return p.then(function () { return loadJs(u); });
    }, Promise.resolve());
    return Promise.all([css, js]);
  }

  function when(name) {
    if (pending[name]) return pending[name];
    var bundle = name === "common" ? manifest.common : (manifest.tabs || {})[name];
    if (!bundle) return Promise.resolve();
    pending[name] = loadBundle(bundle);
    return pending[name];
  }

  var commonRequested = false;
  function requestCommon() {
    if (commonRequested) return;
    commonRequested = true;
    mark("cops_authenticated_shell");
    when("common").then(function () {
      mark("cops_interactive");
      // Idle-preload likely-next bundles; never blocks first paint.
      var idle = window.requestIdleCallback || function (fn) {
        return window.setTimeout(fn, 2000);
      };
      idle(function () {
        Object.keys(manifest.tabs || {}).forEach(function (k) { when(k); });
      }, { timeout: 8000 });
    });
  }

  // Tab activation: Shiny reports main_nav changes as input events.
  if (window.jQuery) {
    jQuery(document).on("shiny:inputchanged", function (ev) {
      if (ev && ev.name === "main_nav") when(ev.value);
      if (ev && ev.name === "cops_login_btn") mark("cops_login_submit");
    });
  }

  // cops:ui-ready already has a single registered handler (the splash
  // script); it calls CopsAssets.onUiReady(msg) when present.  Shiny keeps
  // one handler per message type, so this module must NOT re-register it.
  if (window.Shiny && Shiny.addCustomMessageHandler) {
    Shiny.addCustomMessageHandler("cops:landing", function (msg) {
      mark("cops_landing_summary");
    });
    Shiny.addCustomMessageHandler("cops:first-rack-paint", function (msg) {
      mark("cops_first_rack_paint");
    });
  }
  if (window.jQuery) {
    jQuery(document).one("shiny:connected", function () {
      mark("cops_shiny_connected");
    });
  }

  window.CopsAssets = {
    when: when,
    mark: mark,
    onUiReady: function (msg) {
      if (msg && msg.authenticated) requestCommon();
      else mark("cops_login_visible");
    }
  };
})();
