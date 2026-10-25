/* theme.js — COPS dark/light theme toggle and persistence */
(function() {
  var root = document.documentElement;
  var key = 'cops-theme';
  var toggleId = 'cops-theme-toggle';

  function validTheme(theme) {
    return theme === 'light' || theme === 'dark';
  }

  function applyTheme(theme, persist) {
    if (!validTheme(theme)) theme = 'light';
    if (root.getAttribute('data-theme') !== theme) {
      root.setAttribute('data-theme', theme);
    }
    if (persist) {
      try { localStorage.setItem(key, theme); } catch (e) {}
    }
    updateToggleLabel(theme);
  }

  function currentTheme() {
    var theme = root.getAttribute('data-theme');
    return validTheme(theme) ? theme : 'light';
  }

  function updateToggleLabel(theme) {
    var btn = document.getElementById(toggleId);
    if (!btn) return;
    var icon = theme === 'light' ? '☀' : '☾';
    var label = theme === 'light' ? 'Light' : 'Dark';
    var action = 'Switch to ' + (theme === 'light' ? 'dark' : 'light') + ' theme';
    var existing = btn.querySelector('.cops-theme-icon');
    if (existing) {
      existing.textContent = icon;
    } else {
      var span = document.createElement('span');
      span.className = 'cops-theme-icon';
      span.textContent = icon;
      span.setAttribute('aria-hidden', 'true');
      btn.insertBefore(span, btn.firstChild);
    }
    // Replace Shiny's initial adjust glyph, rather than accumulating two
    // appearance icons after each dynamically rendered appbar.
    var initialIcon = btn.querySelector('.fa-adjust, .fa-circle-half-stroke');
    if (initialIcon) initialIcon.parentNode.removeChild(initialIcon);
    btn.title = action;
    btn.setAttribute('aria-label', action);
    btn.setAttribute('aria-pressed', String(theme === 'dark'));
    var text = btn.querySelector('.cops-theme-label');
    if (text) text.textContent = label;
  }

  function toggleTheme() {
    applyTheme(currentTheme() === 'light' ? 'dark' : 'light', true);
  }

  // app.R restores the same preference before first paint. Also read it here
  // so a page loading this shared script without that bootstrap still works.
  // Initialisation never overwrites a saved preference.
  var initial = currentTheme();
  try {
    var saved = localStorage.getItem(key);
    if (validTheme(saved)) initial = saved;
  } catch (e) {}
  applyTheme(initial);

  // Bind the toggle button whenever it appears.
  function bindToggle() {
    var btn = document.getElementById(toggleId);
    if (btn && !btn._copsThemeBound) {
      btn.addEventListener('click', toggleTheme);
      btn._copsThemeBound = true;
      updateToggleLabel(currentTheme());
    }
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', bindToggle);
  } else {
    bindToggle();
  }
  // Shiny re-renders the appbar, so re-bind after each render.
  if (typeof jQuery !== 'undefined') {
    jQuery(document).on('shiny:value', function() { setTimeout(bindToggle, 0); });
  }
  // The appbar may arrive before jQuery/Shiny, or be replaced without a Shiny
  // value event. Inspect only added subtrees containing the actual control.
  var observer = new MutationObserver(function(records) {
    for (var i = 0; i < records.length; i++) {
      var added = records[i].addedNodes;
      for (var j = 0; j < added.length; j++) {
        var node = added[j];
        if (node.nodeType === 1 &&
            (node.id === toggleId || node.querySelector('#' + toggleId))) {
          bindToggle();
          return;
        }
      }
    }
  });
  observer.observe(root, { childList: true, subtree: true });
})();
