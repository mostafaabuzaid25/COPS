// cops-admin-table.js — Phase B unified admin table chrome.
//
// A thin wrapper OVER window.CopsPagedTable (www/cops-paged-table.js) — it
// does not fork pagination/fetch/render logic.  It adds the shared chrome
// every admin table wants:
//   * caption / description / result-count / freshness header
//   * column-visibility dropdown (data-priority honored at <=560px)
//   * density toggle (comfortable/compact -> data-density attr)
//   * named saved filters (localStorage, per table key)
//   * row-actions "..." menu (>=2 inline actions collapse; first item is
//     always "View details" when cfg.detailInput is set)
//   * mobile card mode at <=560px via cfg.card(row) -> {title,status,
//     freshness,fields[],primaryAction} with a full-screen detail sheet
//   * state shells (empty/error/stale/partial) via CopsAdminTable.state()
//
// Usage:
//   CopsAdminTable.create(el, cfg)   // same cfg as CopsPagedTable + extras
//     cfg.key          storage namespace (required for saved cols/filters)
//     cfg.caption      visible caption (falls back to Paged caption)
//     cfg.description  one-line "what is this" under the caption
//     cfg.card         optional row->card renderer (enables card mode)
//     cfg.detailInput  Shiny input id for "View details" (row key from
//                      tr[data-asset|data-job-id|data-host])
(function () {
  "use strict";

  function esc(s) {
    if (s === null || s === undefined) return '';
    return String(s).replace(/[&<>"']/g, function (c) {
      return {'&': '&amp;', '<': '&lt;', '>': '&gt;',
              '"': '&quot;', "'": '&#39;'}[c];
    });
  }
  function ls(key, val) {
    try {
      if (val === undefined) return localStorage.getItem(key);
      localStorage.setItem(key, val);
    } catch (e) { return null; }
    return null;
  }
  function lsJSON(key, fallback) {
    try {
      var v = ls(key);
      return v ? JSON.parse(v) : fallback;
    } catch (e) { return fallback; }
  }
  function storeKey(kind, key) {
    return 'cops.adminTable.' + kind + '.' + (key || 'default');
  }

  // ---------- chrome ----------------------------------------------------------
  function buildChrome(el, cfg) {
    var root = document.createElement('div');
    root.className = 'cops-admin-table';
    root.setAttribute('data-density', 'comfortable');
    root.innerHTML =
      '<div class="cops-admin-table-head">' +
        '<div class="cops-admin-table-copy">' +
          (cfg.caption
            ? '<div class="cops-admin-table-caption">' + esc(cfg.caption) + '</div>' : '') +
          (cfg.description
            ? '<div class="cops-admin-table-desc">' + esc(cfg.description) + '</div>' : '') +
        '</div>' +
        '<div class="cops-admin-table-meta">' +
          '<span class="cops-admin-table-count" role="status"></span>' +
          '<span class="cops-admin-table-fresh cops-muted"></span>' +
        '</div>' +
        '<div class="cops-admin-table-tools">' +
          '<details class="cops-table-tool cops-table-cols">' +
            '<summary><i class="fa fa-table-columns" aria-hidden="true"></i> Columns</summary>' +
            '<div class="cops-table-tool-menu" role="group" aria-label="Column options"></div>' +
          '</details>' +
          '<div class="cops-table-density" role="group" aria-label="Row density">' +
            '<button type="button" class="btn btn-xs btn-default" data-density="comfortable" title="Comfortable density"><i class="fa fa-arrows-up-down"></i></button>' +
            '<button type="button" class="btn btn-xs btn-default" data-density="compact" title="Compact density"><i class="fa fa-compress"></i></button>' +
          '</div>' +
          '<div class="cops-table-view" role="group" aria-label="Table view">' +
            '<button type="button" class="btn btn-xs btn-default" data-admin-view="table" aria-pressed="false" title="Complete table — every column, native horizontal scroll"><i class="fa fa-table"></i> Complete</button>' +
            '<button type="button" class="btn btn-xs btn-default" data-admin-view="cards" aria-pressed="false" title="Card list — primary fields per row"><i class="fa fa-id-card"></i> Cards</button>' +
          '</div>' +
          '<details class="cops-table-tool cops-table-filters">' +
            '<summary><i class="fa fa-bookmark" aria-hidden="true"></i> Filters</summary>' +
            '<div class="cops-table-tool-menu" role="group" aria-label="Saved filters">' +
              '<div class="cops-table-filter-list"></div>' +
              '<div class="cops-table-filter-save">' +
                '<input type="text" placeholder="Filter name" aria-label="Filter name" />' +
                '<button type="button" class="btn btn-xs btn-default" data-filter-save>Save current</button>' +
              '</div>' +
            '</div>' +
          '</details>' +
        '</div>' +
      '</div>' +
      '<div class="cops-admin-table-mount"></div>' +
      '<div class="cops-card-list" role="list"></div>';
    el.appendChild(root);
    return root;
  }

  // ---------- column visibility ------------------------------------------------
  function columnMenu(root, ctl, cfg) {
    var menu = root.querySelector('.cops-table-cols .cops-table-tool-menu');
    var hidden = lsJSON(storeKey('cols', cfg.key), {});
    var cols = ctl.cfg.columns || [];
    menu.innerHTML = cols.map(function (c, i) {
      var key = c.key || c.sort || c.label || String(i);
      var pri = c.secondary ? 'secondary' : 'primary';
      return '<label class="cops-table-col-item" role="menuitemcheckbox">' +
        '<input type="checkbox" data-col="' + esc(key) + '" data-idx="' + i +
        '" data-priority="' + pri + '"' +
        (hidden[key] ? '' : ' checked') + '> ' + esc(c.label || key) +
        '</label>';
    }).join('');
    ctl._hiddenCols = hidden;
    menu.addEventListener('change', function (ev) {
      var cb = ev.target;
      if (!cb || !cb.hasAttribute('data-col')) return;
      hidden[cb.getAttribute('data-col')] = !cb.checked;
      ctl._hiddenCols = hidden;
      ls(storeKey('cols', cfg.key), JSON.stringify(hidden));
      applyColumnVisibility(ctl);
      renderCards(ctl);
    });
    applyColumnVisibility(ctl);
  }

  function applyColumnVisibility(ctl) {
    var hidden = ctl._hiddenCols || {};
    var cols = ctl.cfg.columns || [];
    var hideIdx = {};
    cols.forEach(function (c, i) {
      var key = c.key || c.sort || c.label || String(i);
      if (hidden[key]) hideIdx[i] = true;
    });
    ctl.thead.querySelectorAll('th').forEach(function (th, i) {
      th.classList.toggle('cops-col-off', !!hideIdx[i]);
    });
    ctl.tbody.querySelectorAll('tr').forEach(function (tr) {
      Array.prototype.forEach.call(tr.children, function (td, i) {
        td.classList.toggle('cops-col-off', !!hideIdx[i]);
      });
    });
  }

  // ---------- density -------------------------------------------------------------
  function bindDensity(root) {
    var btns = root.querySelectorAll('.cops-table-density [data-density]');
    function mark(v) {
      root.setAttribute('data-density', v);
      btns.forEach(function (b) {
        b.classList.toggle('is-active',
          b.getAttribute('data-density') === v);
      });
    }
    btns.forEach(function (b) {
      b.addEventListener('click', function () {
        mark(b.getAttribute('data-density'));
      });
    });
    mark('comfortable');
  }

  // ---------- view (complete table <-> cards) ------------------------------------
  // The pressed button always reflects the EFFECTIVE view.  Without a saved
  // choice the <=560px breakpoint decides (cards on phones, table otherwise)
  // and the matching button shows pressed; an explicit click pins
  // data-view=table|cards at any width so a phone user can reach the
  // complete table (every column, native horizontal scroll) and a desktop
  // user can opt into cards.  Persisted per table key.
  function bindView(root, cfg) {
    var btns = root.querySelectorAll('.cops-table-view [data-admin-view]');
    if (!btns.length) return;
    var key = cfg.key ? storeKey('view', cfg.key) : null;
    var pinned = null;
    function autoView() {
      var mq = window.matchMedia && window.matchMedia('(max-width: 560px)');
      return mq && mq.matches ? 'cards' : 'table';
    }
    function paint() {
      var v = pinned || autoView();
      if (pinned) root.setAttribute('data-view', pinned);
      else root.removeAttribute('data-view');
      btns.forEach(function (b) {
        var on = b.getAttribute('data-admin-view') === v;
        b.classList.toggle('is-active', on);
        b.setAttribute('aria-pressed', on ? 'true' : 'false');
      });
    }
    btns.forEach(function (b) {
      b.addEventListener('click', function () {
        pinned = b.getAttribute('data-admin-view');
        paint();
        if (key) ls(key, pinned);
      });
    });
    var saved = key ? ls(key) : null;
    if (saved === 'table' || saved === 'cards') pinned = saved;
    paint();
    // Viewport crossings re-evaluate the auto choice (pinned stays pinned).
    if (window.matchMedia) {
      var mql = window.matchMedia('(max-width: 560px)');
      var onChange = function () { if (!pinned) paint(); };
      if (mql.addEventListener) mql.addEventListener('change', onChange);
      else if (mql.addListener) mql.addListener(onChange);
    }
  }

  // ---------- saved filters ---------------------------------------------------------
  function bindSavedFilters(root, ctl, cfg) {
    if (!cfg.key) return;
    var listEl = root.querySelector('.cops-table-filter-list');
    var nameEl = root.querySelector('.cops-table-filter-save input');
    var saveBtn = root.querySelector('[data-filter-save]');
    function all() { return lsJSON(storeKey('filters', cfg.key), {}); }
    function render() {
      var sets = all();
      var names = Object.keys(sets);
      listEl.innerHTML = names.length
        ? names.map(function (n) {
            return '<div class="cops-table-filter-item">' +
              '<button type="button" role="menuitem" data-filter-apply="' +
              esc(n) + '">' + esc(n) + '</button>' +
              '<button type="button" class="cops-table-filter-del" ' +
              'data-filter-del="' + esc(n) + '" aria-label="Delete filter ' +
              esc(n) + '">&times;</button></div>';
          }).join('')
        : '<div class="cops-muted" style="padding:6px 10px;">No saved filters.</div>';
    }
    listEl.addEventListener('click', function (ev) {
      var ap = ev.target.closest ? ev.target.closest('[data-filter-apply]') : null;
      var del = ev.target.closest ? ev.target.closest('[data-filter-del]') : null;
      if (del) {
        var sets = all();
        delete sets[del.getAttribute('data-filter-del')];
        ls(storeKey('filters', cfg.key), JSON.stringify(sets));
        render();
        return;
      }
      if (ap) {
        var f = all()[ap.getAttribute('data-filter-apply')];
        if (f) ctl.setFilters(f);
        var dd = ap.closest('details');
        if (dd) dd.removeAttribute('open');
      }
    });
    if (saveBtn) saveBtn.addEventListener('click', function () {
      var name = (nameEl.value || '').trim();
      if (!name) { nameEl.focus(); return; }
      var sets = all();
      sets[name] = Object.assign({}, ctl.filters);
      ls(storeKey('filters', cfg.key), JSON.stringify(sets));
      nameEl.value = '';
      render();
    });
    render();
  }

  // ---------- row actions menu ------------------------------------------------------
  function rowKey(tr, ctl) {
    // cfg.detailAttr overrides the default precedence — the assets table
    // keys "View details" by hostname (data-host) because node_click
    // resolves names, not asset ids.
    var attr = ctl && ctl.cfg && ctl.cfg.detailAttr;
    if (attr && tr.getAttribute(attr)) return tr.getAttribute(attr);
    return tr.getAttribute('data-asset') || tr.getAttribute('data-job-id') ||
           tr.getAttribute('data-host') || '';
  }
  // A sticky action cell and an overflow scroller each establish boundaries
  // an absolute menu cannot escape. Keep the real controls in their row, but
  // float the open list in the viewport (top layer where supported).
  function closeRowMenu(menu, focus) {
    var list = menu.querySelector('.cops-row-menu-list');
    if (list) {
      if (typeof list.hidePopover === 'function') {
        try { list.hidePopover(); } catch (e) {}
      }
      list.removeAttribute('popover');
      list.classList.remove('is-floating');
      ['left', 'top', 'right', 'bottom'].forEach(function (key) {
        list.style.removeProperty(key);
      });
    }
    var cell = menu.closest('td');
    if (cell) cell.classList.remove('cops-row-menu-host');
    menu.removeAttribute('open');
    var summary = menu.querySelector('summary');
    if (summary) {
      summary.setAttribute('aria-expanded', 'false');
      if (focus) summary.focus();
    }
  }
  function positionRowMenu(menu) {
    if (!menu.open) return;
    var list = menu.querySelector('.cops-row-menu-list');
    var summary = menu.querySelector('summary');
    if (!list || !summary) return;
    var anchor = summary.getBoundingClientRect();
    if (anchor.bottom < 0 || anchor.top > window.innerHeight ||
        anchor.right < 0 || anchor.left > window.innerWidth) {
      closeRowMenu(menu);
      return;
    }
    var box = list.getBoundingClientRect();
    var left = Math.max(8, Math.min(anchor.right - box.width,
                                   window.innerWidth - box.width - 8));
    var top = anchor.bottom + 2;
    if (top + box.height > window.innerHeight - 8)
      top = anchor.top - box.height - 2;
    top = Math.max(8, Math.min(top, window.innerHeight - box.height - 8));
    list.style.left = left + 'px';
    list.style.top = top + 'px';
  }
  function openRowMenu(menu) {
    var list = menu.querySelector('.cops-row-menu-list');
    if (!list) return;
    document.querySelectorAll('.cops-row-menu[open]').forEach(function (other) {
      if (other !== menu) closeRowMenu(other);
    });
    // Idempotent: setting .open queues a 'toggle' event that reaches this
    // function a second time — a repeated showPopover() would throw and the
    // old catch dropped the popover attribute, losing the top layer.
    if (!list.classList.contains('is-floating')) {
      list.classList.add('is-floating');
      var cell = menu.closest('td');
      if (cell) cell.classList.add('cops-row-menu-host');
      if (typeof list.showPopover === 'function' && !list.matches(':popover-open')) {
        list.setAttribute('popover', 'manual');
        try { list.showPopover(); } catch (e) { /* already showing */ }
      }
    }
    menu.querySelector('summary').setAttribute('aria-expanded', 'true');
    positionRowMenu(menu);
  }
  function closeRowMenus() {
    document.querySelectorAll('.cops-row-menu[open]').forEach(function (menu) {
      closeRowMenu(menu);
    });
  }
  function collapseRowMenus(ctl) {
    var detailInput = ctl.cfg.detailInput;
    var min = ctl.cfg.rowMenuMin || 2;   // design rule: >=2 actions collapse
    ctl.tbody.querySelectorAll('.cops-asset-action-buttons').forEach(function (box) {
      if (box.getAttribute('data-cops-menu-done')) return;
      var btns = Array.prototype.slice.call(
        box.querySelectorAll(':scope > button, :scope > a.btn'));
      if (btns.length < min) return;        // below threshold stays inline
      box.setAttribute('data-cops-menu-done', '1');
      var menu = document.createElement('details');
      menu.className = 'cops-row-menu';
      menu.innerHTML =
        '<summary class="btn btn-xs btn-default" aria-haspopup="menu" ' +
          'aria-expanded="false" aria-label="Row actions">&#8943;</summary>' +
        '<div class="cops-row-menu-list" role="menu"></div>';
      var list = menu.querySelector('.cops-row-menu-list');
      if (detailInput) {
        // No duplicate: a row button already bound to the detail input
        // keeps its own label ("View") instead of a second entry.
        var dup = btns.some(function (b) {
          return b.getAttribute('data-cops-input') === detailInput;
        });
        if (!dup) {
          var tr = box.closest('tr');
          var first = document.createElement('button');
          first.type = 'button';
          first.className = 'cops-row-menu-item';
          first.setAttribute('role', 'menuitem');
          first.setAttribute('data-cops-input', detailInput);
          first.setAttribute('data-cops-value', rowKey(tr, ctl));
          first.textContent = 'View details';
          list.insertBefore(first, list.firstChild);
        }
      }
      btns.forEach(function (b) {
        b.classList.add('cops-row-menu-item');
        b.setAttribute('role', 'menuitem');
        list.appendChild(b);
      });
      box.textContent = '';
      box.appendChild(menu);
      menu.addEventListener('toggle', function () {
        if (menu.open) openRowMenu(menu);
        else closeRowMenu(menu);
      });
    });
  }
  // Menu keyboard roving + click-out close (delegated once).
  // A <details> opened in this task does not render its items until the next
  // style/layout update — focusing synchronously right after `open = true`
  // is a silent no-op, so defer the focus one task (the queued 'toggle'
  // event runs openRowMenu before then; setTimeout does not depend on frame
  // production the way requestAnimationFrame does).
  function focusRowMenuItem(menu, item) {
    if (menu.open) { item.focus(); return; }
    menu.open = true;   // 'toggle' handler calls openRowMenu
    setTimeout(function () { item.focus(); }, 0);
  }
  document.addEventListener('keydown', function (ev) {
    var menu = ev.target && ev.target.closest
      ? ev.target.closest('.cops-row-menu') : null;
    if (!menu) return;
    var items = menu.querySelectorAll('.cops-row-menu-item');
    if (!items.length) return;
    var idx = Array.prototype.indexOf.call(items, ev.target);
    if (ev.key === 'ArrowDown') {
      ev.preventDefault();
      focusRowMenuItem(menu, items[(idx + 1) % items.length]);
    } else if (ev.key === 'ArrowUp') {
      ev.preventDefault();
      focusRowMenuItem(menu, items[idx <= 0 ? items.length - 1 : idx - 1]);
    } else if (ev.key === 'Escape') {
      closeRowMenu(menu, true);
    }
  });
  document.addEventListener('click', function (ev) {
    if (ev.target.closest && ev.target.closest('.cops-row-menu')) return;
    closeRowMenus();
  });
  // Close before the existing delegated Shiny action can mount its modal;
  // top-layer lists must never remain above a node drawer or editor.
  document.addEventListener('click', function (ev) {
    var item = ev.target.closest && ev.target.closest('.cops-row-menu-item');
    var menu = item && item.closest('.cops-row-menu');
    if (menu) closeRowMenu(menu);
  }, true);
  function repositionRowMenus() {
    document.querySelectorAll('.cops-row-menu[open]').forEach(positionRowMenu);
  }
  document.addEventListener('scroll', repositionRowMenus, true);
  window.addEventListener('resize', repositionRowMenus);
  if (window.jQuery) {
    jQuery(document).on('show.bs.modal.copsRowMenu', closeRowMenus);
  }

  // ---------- mobile card mode -----------------------------------------------------
  function renderCards(ctl) {
    var list = ctl._cardsEl;
    if (!list || !ctl.cfg.card) return;
    var rows = ctl.rows || [];
    if (!rows.length) {
      list.innerHTML =
        '<div class="cops-state cops-state-empty" role="status">' +
          '<div class="cops-state-copy"><div class="cops-state-title">' +
          esc(ctl.cfg.emptyText || 'No rows') + '</div></div></div>';
      return;
    }
    list.innerHTML = '';
    rows.forEach(function (r, i) {
      var c;
      try { c = ctl.cfg.card(r, ctl); } catch (e) { c = null; }
      if (!c) return;
      var card = document.createElement('div');
      card.className = 'cops-card';
      card.setAttribute('role', 'listitem');
      card.setAttribute('tabindex', '0');
      card.innerHTML =
        '<div class="cops-card-head">' +
          '<strong class="cops-card-title">' + esc(c.title) + '</strong>' +
          (c.status ? '<span class="cops-card-status">' + c.status + '</span>' : '') +
        '</div>' +
        (c.freshness ? '<div class="cops-card-fresh cops-muted">' +
          esc(c.freshness) + '</div>' : '') +
        '<dl class="cops-card-fields">' +
          (c.fields || []).map(function (f) {
            return '<div class="cops-card-field"><dt>' + esc(f.label) +
              '</dt><dd>' + esc(f.value) + '</dd></div>';
          }).join('') +
        '</dl>' +
        (c.primaryAction
          ? '<button type="button" class="btn btn-xs btn-primary cops-card-action">' +
            esc(c.primaryAction.label || 'Open') + '</button>'
          : '');
      card.addEventListener('click', function () { openSheet(ctl, r, c, card); });
      card.addEventListener('keydown', function (ev) {
        if (ev.key === 'Enter') { ev.preventDefault(); openSheet(ctl, r, c, card); }
      });
      list.appendChild(card);
    });
  }

  // Full-screen detail sheet — <div role=dialog> overlay; Esc/backdrop
  // close; focus returns to the card that opened it.
  var openSheetEl = null, sheetReturnFocus = null;
  function openSheet(ctl, row, card, cardEl) {
    closeSheet();
    sheetReturnFocus = cardEl;
    var sheet = document.createElement('div');
    sheet.className = 'cops-table-sheet';
    sheet.setAttribute('role', 'dialog');
    sheet.setAttribute('aria-modal', 'true');
    sheet.setAttribute('aria-label', String(card.title || 'Details'));
    var fields = (card.fields || []).map(function (f) {
      return '<div class="cops-card-field"><dt>' + esc(f.label) +
        '</dt><dd>' + esc(f.value) + '</dd></div>';
    }).join('');
    var actions = '';
    // cfg.rowKey is not serialisable — derive the detail target exactly as
    // the row menu does: the data row's tr carries data-asset/data-host (or
    // cfg.detailAttr), so resolve the key from the matching tr.
    var rowIdx = ctl.rows ? ctl.rows.indexOf(row) : -1;
    var rowTr = (rowIdx >= 0 && ctl.tbody) ? ctl.tbody.rows[rowIdx] : null;
    var detailKey = rowTr ? rowKey(rowTr, ctl) : '';
    if (ctl.cfg.detailInput && detailKey) {
      actions = '<button type="button" class="btn btn-sm btn-primary" ' +
        'data-cops-input="' + esc(ctl.cfg.detailInput) + '" ' +
        'data-cops-value="' + esc(detailKey) + '">View details</button>';
    }
    sheet.innerHTML =
      '<div class="cops-table-sheet-body">' +
        '<div class="cops-table-sheet-head">' +
          '<strong>' + esc(card.title || 'Details') + '</strong>' +
          '<button type="button" class="btn btn-xs btn-default" ' +
          'data-sheet-close aria-label="Close details">&#10005;</button>' +
        '</div>' +
        (card.freshness ? '<div class="cops-card-fresh cops-muted">' +
          esc(card.freshness) + '</div>' : '') +
        '<dl class="cops-card-fields">' + fields + '</dl>' +
        (actions ? '<div class="cops-table-sheet-actions">' + actions + '</div>' : '') +
      '</div>';
    sheet.addEventListener('click', function (ev) {
      if (ev.target === sheet ||
          (ev.target.closest && ev.target.closest('[data-sheet-close]')) ||
          // Action buttons dispatch through the document-level
          // [data-cops-input] delegation — the sheet must not stay as a
          // modal overlay once an action is committed.
          (ev.target.closest && ev.target.closest('[data-cops-input]'))) {
        closeSheet();
      }
    });
    document.body.appendChild(sheet);
    openSheetEl = sheet;
    var x = sheet.querySelector('[data-sheet-close]');
    if (x) x.focus();
  }
  function closeSheet() {
    if (openSheetEl && openSheetEl.parentNode) {
      openSheetEl.parentNode.removeChild(openSheetEl);
    }
    openSheetEl = null;
    if (sheetReturnFocus && sheetReturnFocus.focus) sheetReturnFocus.focus();
    sheetReturnFocus = null;
  }
  document.addEventListener('keydown', function (ev) {
    if (ev.key === 'Escape' && openSheetEl) closeSheet();
  });
  window.addEventListener('popstate', function () {
    if (openSheetEl) closeSheet();
  });

  // ---------- state shells -----------------------------------------------------------
  var STATE_ICON = {
    loading: 'fa-circle-notch fa-spin', empty: 'fa-circle-check',
    error: 'fa-triangle-exclamation', stale: 'fa-clock',
    partial: 'fa-circle-half-stroke'};
  function stateHTML(kind, context, detail, retryAttr) {
    var role = (kind === 'error') ? 'alert' : 'status';
    return '<div class="cops-state cops-state-' + esc(kind) +
      ' cops-table-' + esc(kind) + '" role="' + role + '">' +
      '<div class="cops-state-icon"><i class="fa ' +
      esc(STATE_ICON[kind] || 'fa-circle-info') + '"></i></div>' +
      '<div class="cops-state-copy">' +
        '<div class="cops-state-title">' + esc(context) + '</div>' +
        (detail ? '<div class="cops-state-detail">' + esc(detail) + '</div>' : '') +
      '</div>' +
      (retryAttr ? '<div class="cops-state-actions"><button type="button" ' +
        'class="btn btn-xs btn-default" ' + retryAttr + '>Retry</button></div>'
        : '') +
      '</div>';
  }

  // ---------- public API ----------------------------------------------------------------
  window.CopsAdminTable = {
    create: function (el, cfg) {
      cfg = cfg || {};
      var root = buildChrome(el, cfg);
      var mount = root.querySelector('.cops-admin-table-mount');
      var ctl = window.CopsPagedTable.create(mount, cfg);
      ctl._rootEl = root;
      ctl._cardsEl = root.querySelector('.cops-card-list');

      // Post-render decoration: column visibility + row menus + cards +
      // header counts.  Paged owns the rows; we only annotate them.
      var origRenderRows = ctl.renderRows.bind(ctl);
      ctl.renderRows = function (rows) {
        origRenderRows(rows);
        collapseRowMenus(ctl);
        applyColumnVisibility(ctl);
        renderCards(ctl);
        var countEl = root.querySelector('.cops-admin-table-count');
        if (countEl) {
          countEl.textContent = rows.length
            ? rows.length + ' row' + (rows.length === 1 ? '' : 's') +
              (ctl.hasMore ? ' (more)' : '') : '';
        }
        var freshEl = root.querySelector('.cops-admin-table-fresh');
        if (freshEl) {
          freshEl.textContent = 'updated ' +
            new Date().toLocaleTimeString();
        }
      };

      if (cfg.key || (ctl.cfg.columns || []).length) {
        columnMenu(root, ctl, cfg);
      }
      bindDensity(root);
      bindView(root, cfg);
      bindSavedFilters(root, ctl, cfg);
      return ctl;
    },
    state: stateHTML,
    closeSheet: closeSheet
  };
})();
