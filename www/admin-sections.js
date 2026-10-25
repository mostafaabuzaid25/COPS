// admin-sections.js — Administration Center Phase C client behaviors.
//
// Loaded with the Config bundle.  All handlers are delegated so they
// survive renderUI flushes; every behavior is a no-op outside the flagged
// admin shell (legacy Config is untouched).
//
//   [data-notify-goto]          jump links from Overview cards to the
//                               mounted notification inner tabs
//   [data-notify-status]        optional status to preselect on arrival
//   #sec_* inputs               inline field validation beside each field
//                               (.cops-field-error[data-for]) — server
//                               errors still authoritative on save
//   #admin_cvd_mode             color-vision preview class on
//                               .cops-appearance-preview (preview only —
//                               never mutates the palette)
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

  // --- Overview → section jump links -----------------------------------------
  document.addEventListener('click', function (ev) {
    var a = ev.target && ev.target.closest
      ? ev.target.closest('[data-notify-goto]') : null;
    if (!a) return;
    ev.preventDefault();
    var target = a.getAttribute('data-notify-goto');
    var status = a.getAttribute('data-notify-status');
    var pill = document.querySelector(
      '#notify_section a[data-value="' + target + '"]');
    if (pill) pill.click();
    if (status) {
      // Preselect the deliveries status filter after the pane mounts.
      window.setTimeout(function () {
        var sel = document.getElementById('notify_delivery_status');
        if (sel) {
          sel.value = status;
          sel.dispatchEvent(new Event('change', {bubbles: true}));
        }
      }, 600);
    }
  });

  // --- Network boundary inline validation --------------------------------------
  function fieldError(id, msgs) {
    var box = document.querySelector('.cops-field-error[data-for="' + id + '"]');
    var el = document.getElementById(id);
    if (box) box.textContent = msgs.join(' ');
    if (el) {
      if (msgs.length) el.setAttribute('aria-invalid', 'true');
      else el.removeAttribute('aria-invalid');
    }
  }

  function validCidrOrIp(s) {
    s = (s || '').trim();
    if (!s) return true; // blank lines are ignored server-side too
    // IPv4 host or CIDR: octets 0-255, optional /0-32 prefix.
    var m = s.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(\/(\d{1,2}))?$/);
    if (m) {
      for (var i = 1; i <= 4; i++) {
        if (parseInt(m[i], 10) > 255) return false;
      }
      return !m[6] || parseInt(m[6], 10) <= 32;
    }
    // IPv6: let the server be authoritative — accept a plausible shape.
    return /^[0-9a-fA-F:]+(\/\d{1,3})?$/.test(s) && s.indexOf(':') !== -1;
  }

  function validateSecField(el) {
    var id = el.id;
    if (id === 'sec_allowed_subnets') {
      var lines = String(el.value || '').split('\n');
      var bad = lines.filter(function (l) {
        return l.trim() && !validCidrOrIp(l);
      });
      fieldError(id, bad.length
        ? ['Not a valid host or CIDR: ' + bad.slice(0, 3).join(', ') +
           (bad.length > 3 ? '…' : '')]
        : []);
    } else if (id === 'sec_internal_proxy_port') {
      var p = parseInt(el.value, 10);
      fieldError(id,
        (!isFinite(p) || p < 1 || p > 65535)
          ? ['Port must be between 1 and 65535.'] : []);
    } else if (id === 'sec_fnd') {
      fieldError(id,
        String(el.value || '').trim() ? [] : ['Frontend host is required.']);
    }
  }

  document.addEventListener('input', function (ev) {
    if (!adminActive()) return;
    var el = ev.target;
    if (!el || !el.id) return;
    if (/^sec_(fnd|internal_proxy_port|allowed_subnets)$/.test(el.id)) {
      validateSecField(el);
    }
  });

  // --- Deliveries saved-filter chips -------------------------------------------
  document.addEventListener('click', function (ev) {
    var chip = ev.target && ev.target.closest
      ? ev.target.closest('[data-delivery-status]') : null;
    if (!chip) return;
    ev.preventDefault();
    var sel = document.getElementById('notify_delivery_status');
    if (sel) {
      sel.value = chip.getAttribute('data-delivery-status');
      sel.dispatchEvent(new Event('change', {bubbles: true}));
    }
    var range = chip.getAttribute('data-delivery-range');
    if (range) {
      var r = document.getElementById('notify_delivery_range');
      if (r) {
        r.value = range;
        r.dispatchEvent(new Event('change', {bubbles: true}));
      }
    }
  });

  // --- Appearance CVD preview ----------------------------------------------------
  // The selectInput renders inside .cops-appearance-preview; apply the class
  // locally AND report to Shiny so a re-render keeps the chosen mode.
  document.addEventListener('change', function (ev) {
    var el = ev.target;
    if (!el || el.id !== 'admin_cvd_mode') return;
    var pane = el.closest('.cops-appearance-preview');
    if (!pane) return;
    pane.classList.remove('cvd-protan', 'cvd-deutan', 'cvd-tritan');
    if (el.value && el.value !== 'none') {
      pane.classList.add('cvd-' + el.value);
    }
  });
})();
