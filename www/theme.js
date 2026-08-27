/* theme.js — COPS dark/light theme toggle and persistence */
(function() {
  var root = document.documentElement;
  var key = 'cops-theme';

  function applyTheme(theme) {
    if (!theme) theme = 'dark';
    root.setAttribute('data-theme', theme);
    try { localStorage.setItem(key, theme); } catch (e) {}
    updateToggleLabel(theme);
  }

  function currentTheme() {
    return root.getAttribute('data-theme') ||
      (window.matchMedia('(prefers-color-scheme: light)').matches ? 'light' : 'dark');
  }

  function updateToggleLabel(theme) {
    var btn = document.getElementById('cops-theme-toggle');
    if (!btn) return;
    var icon = theme === 'light' ? '☀' : '☾';
    var label = theme === 'light' ? 'Light' : 'Dark';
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
    btn.title = label + ' theme';
    btn.setAttribute('aria-pressed', theme === 'light');
    var text = btn.querySelector('.cops-theme-label');
    if (text) text.textContent = label;
  }

  function toggleTheme() {
    applyTheme(currentTheme() === 'light' ? 'dark' : 'light');
  }

  // Initialise on load.
  var stored = null;
  try { stored = localStorage.getItem(key); } catch (e) {}
  var initial = stored || (window.matchMedia('(prefers-color-scheme: light)').matches ? 'light' : 'dark');
  applyTheme(initial);

  // Bind the toggle button whenever it appears.
  function bindToggle() {
    var btn = document.getElementById('cops-theme-toggle');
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
})();
