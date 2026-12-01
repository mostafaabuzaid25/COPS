// COPS — server-paginated table controller (Phase 3).
//
// One reusable controller backs the four hot tables — Agents, Active
// Inventory, Unracked Assets, Jobs.  The browser fetches ONE page of rows
// from /api/v1 with SQL-side filters + keyset cursors; no full-fleet or
// full-history loads exist on this path.
//
// Page model per table (spec Parts 4-6):
//   cursor        cursor that produced the CURRENT page (null = page 1)
//   stack         cursor history for Previous — stack[i] fetched page i+1
//   nextCursor    server-provided keyset for the next page
//   hasMore       server-provided continuation flag
//   page          1-based page number
//   limit/filters/sort/direction
//   loading/error stale-response generation + AbortController
//
// Previous-page contract (no offset emulation):
//   page 1 cursor=null → next → stack=[null], cursor=C1
//   page 3 → stack=[null,C1], cursor=C2; Prev pops → cursor=C1.
(function () {
  'use strict';

  // ---------- small helpers -------------------------------------------------
  function esc(s) {
    if (s === null || s === undefined) return '';
    return String(s).replace(/[&<>"']/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;',
               '"': '&quot;', "'": '&#39;' }[c];
    });
  }
  function s(v, dash) {
    v = (v === null || v === undefined) ? '' : String(v);
    return v === '' ? (dash === undefined ? '—' : dash) : v;
  }
  // JS-string literal for inline onclick payloads (single-quoted context).
  function jsq(v) {
    return String(v === null || v === undefined ? '' : v)
      .replace(/\\/g, '\\\\').replace(/'/g, "\\'")
      .replace(/\n/g, ' ').replace(/\r/g, ' ');
  }
  // cops_humanize_id() port — snake_case/kebab enum tokens render as
  // English with the shared acronym table (AI, CPU, GPU, Slurm…).
  function copsHumanize(x) {
    var t = String(x === null || x === undefined ? '' : x)
      .replace(/[_-]+/g, ' ').replace(/\s+/g, ' ').trim();
    if (!t) return '';
    var acr = { ai: 'AI', cpu: 'CPU', gpu: 'GPU', hpc: 'HPC', io: 'I/O',
                ssh: 'SSH', api: 'API', uid: 'UID', gid: 'GID',
                bmc: 'BMC', vnc: 'VNC', sel: 'SEL', slurm: 'Slurm',
                rcci: 'RCCI', cops: 'COPS', ldap: 'LDAP', ipmi: 'IPMI',
                snmp: 'SNMP', cas: 'CAS', ram: 'RAM', sql: 'SQL',
                http: 'HTTP', https: 'HTTPS', tls: 'TLS', dns: 'DNS',
                id: 'ID', pid: 'PID', oob: 'OOB', pdu: 'PDU', os: 'OS' };
    return t.split(' ').map(function (w) {
      var low = w.toLowerCase();
      return acr[low] || low.charAt(0).toUpperCase() + low.slice(1);
    }).join(' ');
  }
  function pill(text, kind) {
    return '<span class="cops-ds-pill ' + esc(kind || 'neutral') + '">' +
      esc(text) + '</span>';
  }
  function copsPill(text, kind) {
    return '<span class="cops-pill cops-pill-' + esc(kind || 'neutral') +
      '">' + esc(text) + '</span>';
  }
  // cops_agent_state_kind() port — label → pill kind.
  function agentStateKind(label) {
    var t = String(label || '').toLowerCase();
    if (['healthy', 'ok'].indexOf(t) >= 0) return 'good';
    if (['warning', 'stale', 'certificate expiring', 'update available',
         'updating'].indexOf(t) >= 0) return 'warn';
    if (['offline', 'update failed', 'identity conflict', 'incompatible',
         'expired', 'revoked'].indexOf(t) >= 0) return 'bad';
    if (['enrollment pending', 'not enrolled', 'unplaced',
         'uncommissioned'].indexOf(t) >= 0) return 'neutral';
    if (t === 'retired / inventory present') return 'warn';
    return 'muted';
  }
  // cops_agent_pill() port — "AGENT <SHORT>" badge.
  function agentPill(label) {
    var txt = String(label || '').replace(/[_-]+/g, ' ');
    if (!txt) return '';
    var short = ({
      'healthy': 'OK', 'stale': 'STALE', 'offline': 'OFFLINE',
      'update available': 'UPDATE', 'updating': 'UPDATING',
      'update failed': 'UPD FAIL', 'certificate expiring': 'CERT',
      'enrollment pending': 'PENDING', 'incompatible': 'INCOMPAT'
    })[txt.toLowerCase()] || copsHumanize(txt).toUpperCase();
    return pill('AGENT ' + short, agentStateKind(txt));
  }
  // Profile labels come from the server-rendered cfg.profileLabels map —
  // the canonical registry is the single label source; JS keeps only a
  // title-case fallback for forward-compatible unknown tokens.
  function profileLabel(p, labels) {
    var t = String(p || 'auto').toLowerCase() || 'auto';
    if (labels && labels[t]) return labels[t];
    return t.replace(/[-_]/g, ' ').replace(/\b\w/g, function (c) {
      return c.toUpperCase(); });
  }
  function isoParse(ts) {
    if (!ts) return NaN;
    var d = Date.parse(String(ts).replace(' ', 'T'));
    return isNaN(d) ? NaN : d;
  }
  // cops_agent_seen_age() port.
  function seenAge(ts) {
    var t = isoParse(ts);
    if (isNaN(t)) return 'never';
    var sec = (Date.now() - t) / 1000;
    if (sec < 60) return Math.max(0, Math.round(sec)) + ' sec ago';
    if (sec < 3600) return Math.round(sec / 60) + ' min ago';
    if (sec < 86400) return (sec / 3600).toFixed(1) + ' h ago';
    return (sec / 86400).toFixed(1) + ' d ago';
  }
  // cops_agent_cert_state() port.
  function certState(r) {
    var exp = s(r.certificate_expiry, ''), ser = s(r.certificate_serial, '');
    if (!exp && !ser) return { label: 'Not Enrolled', kind: 'muted' };
    var t = isoParse(exp);
    if (isNaN(t)) return { label: 'Unknown', kind: 'muted' };
    var days = (t - Date.now()) / 86400000;
    if (days < 0) return { label: 'Expired', kind: 'bad' };
    if (days < 30)
      return { label: 'Expires in ' + Math.ceil(days) + ' days',
               kind: 'warn' };
    return { label: 'Valid — ' + Math.ceil(days) + ' days left',
             kind: 'good' };
  }
  // cops_cluster_node_link() port — opens the node drawer by hostname.
  function nodeLink(name) {
    var n = s(name, '—');
    if (n === '—') return '—';
    return '<button type="button" class="cops-cluster-node-link" onclick="' +
      "Shiny.setInputValue('node_click','" + jsq(n) + "',{priority:'event'});" +
      '"><i class="fa fa-server" role="presentation"></i> ' +
      esc(n) + '</button>';
  }
  // cops_agent_profile_select() port — per-row profile dropdown that the
  // delegated data-agent-profile change handler forwards to Shiny.
  // `current` arrives pre-normalized server-side (canonical key).
  function profileSelect(assetId, current, profiles, labels) {
    var cur = String(current || '').toLowerCase();
    var opts = profiles.slice();
    if (cur && opts.indexOf(cur) < 0) opts.push(cur);
    var html = '';
    if (!cur)
      html += '<option value="" selected disabled>Assign profile…</option>';
    opts.forEach(function (p) {
      html += '<option value="' + esc(p) + '"' +
        (p === cur ? ' selected' : '') + '>' +
        esc(profileLabel(p, labels)) + '</option>';
    });
    return '<select class="cops-profile-select" data-agent-profile="' +
      esc(assetId) + '" title="Assign agent profile — installs on the node"' +
      ' aria-label="Assign agent profile for ' + esc(assetId) + '">' +
      html + '</select>';
  }
  function jobPillKind(st) {
    var t = String(st || '').toLowerCase();
    if (t === 'done') return 'good';
    if (['failed', 'cancelled', 'timeout'].indexOf(t) >= 0) return 'bad';
    if (['running', 'queued', 'pending', 'dispatched', 'verifying']
        .indexOf(t) >= 0) return 'info';
    return 'warn';
  }
  function jobProgress(pct, status) {
    var color = status === 'done' ? '#10b981' :
      status === 'failed' ? '#ef4444' : '#3b82f6';
    var w = Math.max(0, Math.min(100, (pct || 0) * 100));
    return '<div role="progressbar" aria-valuemin="0" aria-valuemax="100" ' +
      'aria-valuenow="' + w.toFixed(0) + '" ' +
      'aria-label="Job progress, ' + w.toFixed(0) + ' percent" ' +
      'style="width:120px;height:8px;background:#e5e7eb;' +
      'border-radius:4px;overflow:hidden;"><div style="width:' +
      w.toFixed(0) + '%;height:100%;background-color:' + color + ';"></div></div>';
  }
  function fmtTs(x) {
    var v = s(x, '');
    if (!v) return '—';
    return String(v).replace('T', ' ').replace(/\..*$/, '');
  }
  function dashCell(v, mono) {
    var t = s(v, '');
    return '<span class="cops-asset-cell' + (mono ? ' is-mono' : '') + '">' +
      (t ? esc(t) : '—') + '</span>';
  }

  // ---------- controller ----------------------------------------------------
  function Paged(el, cfg) {
    this.el = el;
    this.cfg = cfg;
    this.cursor = null;
    this.stack = [];
    this.nextCursor = null;
    this.hasMore = false;
    this.page = 1;
    this.limit = cfg.limit || 50;
    this.filters = {};
    this.sort = cfg.sort || '';
    this.direction = cfg.direction || '';
    this.loading = false;
    this.error = null;
    this.gen = 0;
    this.aborter = null;
    this.pageCache = new Map();   // query-string -> {data,page,etag}
    this.selected = new Set();    // asset_id set — survives page changes
    this.rows = [];
    this.autoBacked = false;
    this.pollTimer = null;
    this.build();
    this.bind();
    (cfg.bindFilters || []).forEach(function (f) {
      this.bindFilter(f.param, f.sel, f);
    }, this);
    this.fetch(null);
  }

  Paged.prototype.queryParams = function (cursor) {
    var p = {};
    // cfg.params accepts a static map (e.g. {placement:"not_placed"} ) or a
    // function returning one — R serializes list() to a plain object.
    var base = (typeof this.cfg.params === 'function')
      ? this.cfg.params() : (this.cfg.params || {});
    Object.keys(base).forEach(function (k) { p[k] = base[k]; });
    Object.keys(this.filters).forEach(function (k) {
      var v = this.filters[k];
      if (v !== null && v !== undefined && v !== '') p[k] = v;
    }, this);
    p.limit = this.limit;
    if (this.sort) p.sort = this.sort;
    if (this.direction) p.direction = this.direction;
    if (cursor) p.cursor = cursor;
    return p;
  };

  Paged.prototype.cacheKey = function (params) {
    return this.cfg.endpoint + '?' + window.CopsApi.encodeParams(params);
  };

  Paged.prototype.build = function () {
    var cfg = this.cfg;
    this.el.classList.add('cops-paged');
    this.el.innerHTML =
      '<div class="cops-paged-status" hidden></div>' +
      '<div class="cops-paged-wrap">' +
        '<table class="table table-condensed cops-paged-table ' +
          esc(cfg.tableClass || '') + '">' +
          '<caption class="sr-only">' +
          esc(cfg.caption || (cfg.kind ? cfg.kind + ' table' : 'data table')) +
          '</caption>' +
          '<thead></thead><tbody></tbody>' +
        '</table>' +
        '<div class="cops-paged-veil" hidden>' +
          '<span class="cops-paged-veil-spin"></span> Loading…</div>' +
      '</div>' +
      '<div class="cops-paged-foot">' +
        '<button type="button" class="btn btn-xs btn-default cops-paged-prev"' +
          ' title="Previous page"><i class="fa fa-chevron-left"></i> Prev</button>' +
        '<span class="cops-paged-page"></span>' +
        '<button type="button" class="btn btn-xs btn-default cops-paged-next"' +
          ' title="Next page">Next <i class="fa fa-chevron-right"></i></button>' +
        '<span class="cops-paged-showing"></span>' +
        '<label class="cops-paged-size">Rows <select>' +
          (cfg.pageSizes || [25, 50, 100]).map(function (n) {
            return '<option value="' + n + '"' +
              (n === this.limit ? ' selected' : '') + '>' + n + '</option>';
          }, this).join('') +
        '</select></label>' +
        '<span class="cops-paged-selected" hidden></span>' +
      '</div>';
    this.statusEl = this.el.querySelector('.cops-paged-status');
    this.thead = this.el.querySelector('thead');
    this.tbody = this.el.querySelector('tbody');
    this.veil = this.el.querySelector('.cops-paged-veil');
    this.prevBtn = this.el.querySelector('.cops-paged-prev');
    this.nextBtn = this.el.querySelector('.cops-paged-next');
    this.pageEl = this.el.querySelector('.cops-paged-page');
    this.showingEl = this.el.querySelector('.cops-paged-showing');
    this.sizeSel = this.el.querySelector('.cops-paged-size select');
    this.selEl = this.el.querySelector('.cops-paged-selected');
    // Header cells — sortable columns carry data-sort; `secondary` columns
    // are the first to collapse under narrow viewports (data-priority).
    this.thead.innerHTML = '<tr>' + cfg.columns.map(function (c) {
      var th = '<th scope="col"';
      if (c.secondary) th += ' data-priority="secondary"';
      if (c.sort) th += ' class="cops-paged-sort" data-sort="' + esc(c.sort) +
        '" tabindex="0" aria-sort="none"' +
        ' title="Sort by ' + esc(c.label) + '"';
      if (c.width) th += ' style="width:' + esc(c.width) + '"';
      return th + '>' + esc(c.label) + '</th>';
    }).join('') + '</tr>';
  };

  Paged.prototype.bind = function () {
    var self = this;
    this.prevBtn.addEventListener('click', function () { self.prev(); });
    this.nextBtn.addEventListener('click', function () { self.next(); });
    this.sizeSel.addEventListener('change', function () {
      self.setLimit(parseInt(self.sizeSel.value, 10));
    });
    this.thead.addEventListener('click', function (e) {
      var th = e.target && e.target.closest
        ? e.target.closest('th[data-sort]') : null;
      if (th) self.setSort(th.getAttribute('data-sort'));
    });
    // Keyboard sort activation — sortable headers are real focus targets.
    this.thead.addEventListener('keydown', function (e) {
      if (e.key !== 'Enter' && e.key !== ' ') return;
      var th = e.target && e.target.closest
        ? e.target.closest('th[data-sort]') : null;
      if (!th) return;
      e.preventDefault();
      self.setSort(th.getAttribute('data-sort'));
    });
    // Checkbox selection is controller-owned (a JS Set keyed by asset_id)
    // so it survives cursor navigation — DOM checkboxes only REFLECT it.
    this.tbody.addEventListener('change', function (e) {
      var t = e.target;
      if (!t || !t.matches || !t.matches('[data-profile-check]')) return;
      var id = t.getAttribute('data-profile-check');
      if (t.checked) self.selected.add(id); else self.selected.delete(id);
      self.syncSelection();
    });
    // Batch-bar controls live OUTSIDE the table container, inside the
    // same [data-batch-scope] panel — bind them once at init.
    var scope = this.el.closest('[data-batch-scope]');
    if (scope && this.cfg.selectable) {
      var all = scope.querySelector('[data-checkall]');
      if (all) all.addEventListener('change', function () {
        self.selectPage(!!all.checked);   // current page only
      });
      var clr = scope.querySelector('[data-batch-clear]');
      if (clr) clr.addEventListener('click', function () {
        self.clearSelection();
      });
      var apply = scope.querySelector('[data-batch-apply]');
      if (apply) apply.addEventListener('click', function () {
        var assets = self.selectedIds();
        if (!assets.length || !window.Shiny || !Shiny.setInputValue) return;
        var input = scope.getAttribute('data-check-input');
        var profSel = scope.querySelector('select[id$="batch_profile"]');
        if (!input) return;
        Shiny.setInputValue(input, {
          assets: assets,
          profile: profSel ? profSel.value : 'auto',
          scope: apply.getAttribute('data-batch-apply') || ''
        }, { priority: 'event' });
      });
    }
    // Jobs row selection is a client-side class — the server only sees
    // the lazy detail fetch.  The highlight survives same-cursor polls.
    this.tbody.addEventListener('click', function (e) {
      var tr = e.target && e.target.closest
        ? e.target.closest('tr[data-job-id]') : null;
      if (!tr) return;
      self.tbody.querySelectorAll('tr.cops-job-selected').forEach(
        function (r) { r.classList.remove('cops-job-selected'); });
      tr.classList.add('cops-job-selected');
      self.selectedJob = tr.getAttribute('data-job-id');
      window.CopsPagedTable._selectedJob = self.selectedJob;
    });
  };

  // External Shiny filter inputs bind by selector; any change resets the
  // cursor stack to page 1 (an old cursor must never follow a new filter).
  // Delegated on document: a renderUI flush can REPLACE the input element,
  // and a one-shot element binding would die with it — delegation keeps
  // working across re-renders.  jQuery delegation is preferred because
  // selectize drives selectInput changes via $input.trigger('change') —
  // a jQuery-only event a native addEventListener never sees.
  Paged._nsSeq = 0;
  Paged.prototype.bindFilter = function (param, selector, opts) {
    opts = opts || {};
    var self = this, debT = null;
    var evt = opts.debounce ? 'input' : 'change';
    var apply = function (el) {
      var v = el.value;
      if (v === 'All') v = '';
      self.setFilter(param, v);
    };
    var handler = function (el) {
      if (opts.debounce) {
        clearTimeout(debT);
        debT = setTimeout(function () { apply(el); }, opts.debounce);
      } else apply(el);
    };
    if (window.jQuery) {
      // Namespaced so a detached (re-rendered) table can unsubscribe its own
      // handler without clobbering listeners other instances registered on
      // the same event/selector.
      var ns = evt + '.copsPaged' + (++Paged._nsSeq);
      var jqFn = function () {
        if (!document.documentElement.contains(self.el)) {
          window.jQuery(document).off(ns);   // table gone — self-clean
          return;
        }
        handler(this);
      };
      window.jQuery(document).on(ns, selector, jqFn);
    } else {
      var fn = function (e) {
        if (!document.documentElement.contains(self.el)) {
          document.removeEventListener(evt, fn);
          return;
        }
        var el = e.target;
        if (el && el.matches && el.matches(selector)) handler(el);
      };
      document.addEventListener(evt, fn);
    }
    // Seed from the input's CURRENT value — a recreated table (renderUI
    // flush, tab re-open) must inherit the filters the user still sees,
    // not fetch unfiltered until they re-touch the control.
    var seedEl = document.querySelector(selector);
    if (seedEl && seedEl.value !== undefined && seedEl.value !== null) {
      var sv = seedEl.value;
      if (sv === 'All') sv = '';
      self.filters[param] = sv;
    }
  };

  Paged.prototype.setFilter = function (param, value) {
    this.filters[param] = value;
    this.resetPage();
  };
  Paged.prototype.setFilters = function (obj) {
    var self = this;
    Object.keys(obj).forEach(function (k) { self.filters[k] = obj[k]; });
    this.resetPage();
  };
  Paged.prototype.setLimit = function (n) {
    if (!n || n === this.limit) return;
    this.limit = n;
    this.resetPage();
  };
  Paged.prototype.setSort = function (name) {
    if (this.sort === name)
      this.direction = this.direction === 'desc' ? 'asc' : 'desc';
    else { this.sort = name; this.direction = this.cfg.sortDir || 'asc'; }
    this.resetPage();
  };
  Paged.prototype.resetPage = function () {
    this.cursor = null; this.stack = []; this.page = 1;
    this.autoBacked = false;
    this.pageCache.clear();
    this.fetch(null);
  };

  Paged.prototype.next = function () {
    if (this.loading || !this.hasMore || !this.nextCursor) return;
    this.stack.push(this.cursor);
    this.cursor = this.nextCursor;
    this.page += 1;
    this.autoBacked = false;
    this.fetch(this.cursor);
  };
  Paged.prototype.prev = function () {
    if (this.loading || !this.stack.length) return;
    this.cursor = this.stack.pop();
    this.page -= 1;
    this.autoBacked = false;
    this.fetch(this.cursor);
  };
  // Same-cursor revalidation — live refresh for pages holding active jobs
  // or post-mutation re-reads.  Never resets position.
  Paged.prototype.refresh = function () {
    if (this.loading) return;
    this.fetch(this.cursor);
  };

  Paged.prototype.fetch = function (cursor) {
    // Orphaned instance (container replaced by a renderUI flush): stop.
    if (!document.documentElement.contains(this.el)) return;
    var self = this;
    var gen = ++this.gen;
    if (this.aborter) { try { this.aborter.abort(); } catch (e) {} }
    this.aborter = (typeof AbortController !== 'undefined')
      ? new AbortController() : null;
    var params = this.queryParams(cursor);
    var key = this.cacheKey(params);
    var cached = this.pageCache.get(key);
    this.setLoading(true);
    window.CopsApi.fetch(this.cfg.endpoint, params, {
      signal: this.aborter ? this.aborter.signal : undefined,
      etag: cached ? cached.etag : undefined
    }).then(function (res) {
      if (gen !== self.gen) return;   // stale response — newest wins
      var rows, page;
      if (res.notModified && cached) {
        rows = cached.data; page = cached.page;
        self.lastMeta = cached.meta || {};
      } else {
        rows = (self.cfg.dataKey && res.data ? res.data[self.cfg.dataKey]
                                             : res.data) || [];
        page = res.page || {};
        self.lastMeta = res.meta || {};
        if (res.etag) {
          self.pageCache.delete(key);
          self.pageCache.set(key, { data: rows, page: page,
                                    meta: self.lastMeta, etag: res.etag });
          if (self.pageCache.size > 20)
            self.pageCache.delete(self.pageCache.keys().next().value);
        }
      }
      self.error = null;
      // A successful fetch retires any earlier error banner — pagination,
      // poll refreshes and server pushes recover without a manual Retry.
      self.statusEl.hidden = true;
      self.rows = rows;
      self.nextCursor = page.next_cursor || null;
      self.hasMore = !!page.has_more;
      // Empty page deep in the stack (rows deleted between page fetches):
      // step back to the nearest non-empty page once — no loop, no panic.
      if (!rows.length && self.stack.length && !self.autoBacked) {
        self.autoBacked = true;
        self.cursor = self.stack.pop();
        self.page -= 1;
        self.fetch(self.cursor);
        return;
      }
      self.setLoading(false);
      self.renderRows(rows);
      self.renderFoot(rows);
      self.maybePoll();
      if (self.cfg.onLoad) self.cfg.onLoad(rows, page, self);
      self.el.dispatchEvent(new CustomEvent('cops:paged-load', {
        bubbles: true,
        detail: { kind: self.cfg.kind, page: self.page, rows: rows.length }
      }));
    }).catch(function (e) {
      if (gen !== self.gen || (e && e.aborted)) return;
      self.setLoading(false);
      if (e && (e.code === 'invalid_cursor' || e.status === 400)) {
        // A stale/forged cursor never wedges the table — reset to page 1
        // once; if page 1 itself errors, surface it instead of looping.
        if (cursor !== null) {
          self.cursor = null; self.stack = []; self.page = 1;
          self.pageCache.clear();
          self.fetch(null);
          return;
        }
      }
      self.error = e;
      self.renderError(e);
    });
  };

  // Active-row refresh (spec 26): while the CURRENT page holds a job in a
  // non-terminal state, revalidate the same cursor after pollMs.  This is
  // one bounded page fetch — not a full-history reload — and it stops the
  // moment every visible job goes terminal.
  Paged.prototype.maybePoll = function () {
    var self = this;
    if (this.pollTimer) { clearTimeout(this.pollTimer); this.pollTimer = null; }
    if (!this.cfg.pollMs || !this.cfg.activeStates) return;
    var active = this.cfg.activeStates;
    var live = this.rows.some(function (r) {
      return active.indexOf(
        String(r.status || r.state || '').toLowerCase()) >= 0;
    });
    if (!live) return;
    this.pollTimer = setTimeout(function () {
      self.pollTimer = null;
      if (!self.loading) self.fetch(self.cursor);
    }, this.cfg.pollMs);
  };

  Paged.prototype.setLoading = function (on) {
    this.loading = on;
    this.veil.hidden = !on;
    this.el.classList.toggle('is-loading', !!on);
  };

  Paged.prototype.renderRows = function (rows) {
    var self = this;
    if (!rows.length) {
      this.tbody.innerHTML =
        '<tr class="cops-paged-empty"><td colspan="20">' +
          '<div class="cops-asset-empty is-filtered">' +
            '<div class="cops-asset-empty-icon">' +
              '<i class="fa fa-' + esc(this.cfg.emptyIcon || 'circle-check') +
              '"></i></div>' +
            '<strong>' + esc(this.cfg.emptyText || 'No rows') + '</strong>' +
            (this.cfg.emptyHint
              ? '<p>' + esc(this.cfg.emptyHint) + '</p>' : '') +
          '</div></td></tr>';
      return;
    }
    this.tbody.innerHTML = rows.map(function (r) {
      return self.cfg.renderRow(r, self);
    }).join('');
    // Compact viewports: mirror the header's `secondary` column flags onto
    // body cells so the CSS priority collapse works without touching every
    // row renderer.
    var secondary = [];
    this.thead.querySelectorAll('th').forEach(function (th, i) {
      if (th.getAttribute('data-priority') === 'secondary') secondary.push(i);
    });
    if (secondary.length) {
      this.tbody.querySelectorAll('tr').forEach(function (tr) {
        secondary.forEach(function (i) {
          var td = tr.children[i];
          if (td) td.setAttribute('data-priority', 'secondary');
        });
      });
    }
    if (this.selectedJob) {
      var sel = this.tbody.querySelector(
        'tr[data-job-id="' + this.selectedJob + '"]');
      if (sel) sel.classList.add('cops-job-selected');
    }
    this.syncSelection();
  };

  Paged.prototype.renderFoot = function (rows) {
    var from = rows.length ? ((this.page - 1) * this.limit + 1) : 0;
    var to = (this.page - 1) * this.limit + rows.length;
    this.pageEl.textContent = 'Page ' + this.page;
    this.showingEl.textContent = rows.length
      ? ('showing ' + from + '–' + to +
         (this.hasMore ? ' · more' : '')) : '';
    this.prevBtn.disabled = this.loading || !this.stack.length;
    this.nextBtn.disabled = this.loading || !this.hasMore;
    this.thead.querySelectorAll('th[data-sort]').forEach(function (th) {
      var on = th.getAttribute('data-sort') === this.sort;
      th.classList.toggle('is-sorted', on);
      th.setAttribute('data-dir', on ? (this.direction || 'asc') : '');
      th.setAttribute('aria-sort',
        on ? (this.direction === 'desc' ? 'descending' : 'ascending')
           : 'none');
    }, this);
    this.syncSelection();
  };

  // Failure copy says what happened AND what to do next; the server's
  // structured code picks the sentence, never a bare status number alone.
  Paged.prototype.renderError = function (e) {
    var code = (e && e.status) ? 'HTTP ' + e.status : 'request failed';
    var msg = (e && e.message) ? e.message : 'unknown error';
    var ecode = (e && e.code) || '';
    if (!e || !e.status)
      msg = 'Network error — the request did not reach the server. ' +
            'Check connectivity, then retry.';
    else if (e.status === 401)
      msg = 'Session expired — reload the page and sign in again.';
    else if (ecode === 'access_denied')
      // Policy revalidation: the account was demoted after sign-in.  The
      // server message names the state and the next step.
      msg = msg.charAt(0).toUpperCase() + msg.slice(1) + '.';
    else if (e && e.status === 403)
      msg = 'Not permitted to read this data.';
    else if (ecode === 'auth_unavailable' || e && e.status === 503)
      msg = 'COPS is paused for maintenance — data returns when an ' +
            'administrator restores normal operation. ' + msg;
    else if (e && e.status === 429)
      msg = 'Too many requests — wait a moment, then retry.';
    this.statusEl.hidden = false;
    this.statusEl.innerHTML =
      '<div class="cops-banner cops-banner-error"><strong>' +
      esc(code) + '.</strong> ' + esc(msg) +
      ' <button type="button" class="btn btn-xs btn-default" ' +
      'data-cops-paged-retry>Retry</button></div>';
    var btn = this.statusEl.querySelector('[data-cops-paged-retry]');
    if (btn) {
      var self = this;
      btn.addEventListener('click', function () {
        self.statusEl.hidden = true;
        self.fetch(self.cursor);
      });
    }
  };

  // Selection contract: the Set is the truth; DOM checkboxes only reflect
  // it.  Select-all applies to the CURRENT PAGE ONLY (spec Part 20) — it
  // never implies rows that were never fetched.
  Paged.prototype.syncSelection = function () {
    if (!this.cfg.selectable) return;
    var self = this;
    var scope = this.el.closest('[data-batch-scope]');
    this.tbody.querySelectorAll('[data-profile-check]').forEach(function (c) {
      c.checked = self.selected.has(c.getAttribute('data-profile-check'));
    });
    var n = this.selected.size;
    if (this.selEl) {
      this.selEl.hidden = !n;
      this.selEl.textContent = 'Selected: ' + n;
    }
    if (scope) {
      var lab = scope.querySelector('[data-batch-count]');
      if (lab) lab.textContent = 'Selected: ' + n;
      var all = scope.querySelector('[data-checkall]');
      if (all) {
        var boxes = Array.prototype.slice.call(
          this.tbody.querySelectorAll('[data-profile-check]:not([disabled])'));
        all.checked = boxes.length > 0 &&
          boxes.every(function (c) {
            return self.selected.has(c.getAttribute('data-profile-check')); });
      }
    }
  };
  Paged.prototype.selectPage = function (on) {
    var self = this;
    this.tbody.querySelectorAll('[data-profile-check]:not([disabled])')
      .forEach(function (c) {
        var id = c.getAttribute('data-profile-check');
        if (on) self.selected.add(id); else self.selected.delete(id);
      });
    this.syncSelection();
  };
  Paged.prototype.clearSelection = function () {
    this.selected.clear();
    this.syncSelection();
  };
  Paged.prototype.selectedIds = function () {
    return Array.from(this.selected);
  };

  // ---------- per-table row renderers ---------------------------------------
  // Render an attributed username as a profile link when the viewer holds
  // user:profile:view — carries "username|node" via the row-input contract.
  function userCell(r, ctl) {
    var u = s(r.user, '—');
    if (ctl && ctl.cfg && ctl.cfg.canProfile && ctl.cfg.profileInput &&
        u && u !== '—') {
      return '<button type="button" class="btn btn-link btn-xs ' +
        'cops-finding-user" data-cops-input="' + esc(ctl.cfg.profileInput) +
        '" data-cops-value="' + esc(u + '|' + s(r.node, '')) + '" ' +
        'title="Open user profile">' + esc(u) + '</button>';
    }
    return esc(u);
  }

  var renderers = {
    agents: function (r, ctl) {
      var aid = s(r.asset_id, '');
      var node = s(r.inventory_name || r.canonical_hostname ||
                   r.os_hostname || r.fqdn || r.ssh_host || r.asset_id, '—');
      var st = s(r.agent_state, '');
      var hasAgent = !!s(r.agent_id, '');
      var enrolled = hasAgent && st !== 'enrollment_pending';
      var cs = certState(r);
      var rel = r.desired_version === 'latest'
        ? s(ctl.lastMeta && ctl.lastMeta.latest_published, 'latest')
        : s(r.desired_version);
      var inst = s(r.installed_version);
      // One Version cell: installed (pinned release appended when it
      // differs).  Running agent_version + release pins live in detail.
      var installedDiffers =
        inst !== '—' && rel !== '—' && inst !== rel;
      return '<tr data-asset="' + esc(aid) + '">' +
        '<td class="cops-asset-identity-cell"><div class="cops-asset-identity">' +
          '<span class="cops-asset-device-icon">' +
            '<i class="fa fa-server"></i></span>' +
          '<div><strong>' + nodeLink(node) + '</strong>' +
          (hasAgent ? agentPill(s(r.state_label || st)) : '') +
          '</div></div></td>' +
        '<td>' + (enrolled && ctl.cfg.canProfile
                  ? profileSelect(aid, r.desired_profile || r.profile,
                                  ctl.cfg.profiles,
                                  ctl.cfg.profileLabels)
                  : esc(profileLabel(r.desired_profile || r.profile,
                                     ctl.cfg.profileLabels))) + '</td>' +
        '<td><span class="cops-asset-cell">' +
          esc(s(r.location, 'Unracked')) + '</span></td>' +
        '<td>' + pill(s(r.state_label || st), agentStateKind(s(r.state_label || st))) + '</td>' +
        '<td><span class="cops-asset-cell">' + esc(inst) +
          '</span>' + (installedDiffers
            ? ' <small class="cops-muted">&rarr; ' + esc(rel) + '</small>'
            : '') + '</td>' +
        '<td>' + esc(seenAge(r.last_seen)) + '</td>' +
        '<td>' + esc(s(r.cluster)) + '</td>' +
        '<td>' + pill(cs.label, cs.kind) + '</td>' +
        '<td class="cops-asset-row-actions"><div class="cops-asset-action-buttons">' +
          (enrolled
            ? '<button type="button" class="btn btn-xs btn-primary" ' +
              'data-agent-update="' + esc(aid) + '">Update</button>'
            : '<span class="cops-muted">—</span>') +
          '<button type="button" class="btn btn-xs btn-default" ' +
            'data-cops-input="' + esc(ctl.cfg.detailInput) + '" ' +
            'data-cops-value="' + esc(aid) + '">View</button>' +
        '</div></td>' +
      '</tr>';
    },

    inventory: function (r, ctl) {
      var host = s(r.hostname, '—');
      var aid = s(r.asset_id, '');
      var agentLive = !!s(r.agent_id, '');
      var canProfile = ctl.cfg.canProfile && agentLive;
      // BMC display is assigned-first (schema v16): the operator's
      // canonical assignment (r.bmc_ip_assigned, mirrored into r.bmc_ip)
      // renders as the primary value; the agent-reported address
      // (r.agent_bmc_ip) shows as a smaller "detected" annotation.  An
      // unassigned row keeps the detected value as muted metadata —
      // never silently promoted to configured state.
      var bmcAssigned = s(r.bmc_ip_assigned, '');
      var bmcEffective = s(r.bmc_ip, '');
      var bmcDisc = s(r.agent_bmc_ip, '');
      var bmcVerified = !!s(r.bmc_ip_verified_at, '');
      var bmcCell;
      if (bmcAssigned) {
        bmcCell = '<span class="cops-asset-cell is-mono">' +
          esc(bmcAssigned) + '</span>' +
          (bmcVerified
            ? '<small class="cops-asset-verified" title="Agent reports this address — verified"><i class="fa fa-check"></i></small>'
            : '') +
          (bmcDisc && bmcDisc !== bmcAssigned
            ? '<small class="cops-asset-discovered" ' +
              'title="Agent-reported (detected)">' +
              esc(bmcDisc) + '</small>'
            : '');
      } else if (bmcDisc) {
        bmcCell = '<span class="cops-asset-cell is-mono">—</span>' +
          '<small class="cops-asset-discovered" ' +
          'title="Agent-reported — no operator assignment">' +
          esc(bmcDisc) + '</small>';
      } else {
        bmcCell = bmcEffective
          ? '<span class="cops-asset-cell is-mono">' +
            esc(bmcEffective) + '</span>'
          : dashCell('');
      }
      var rack = s(r.rack, ''), ru = s(r.ru, '');
      var locCell = (rack && ru)
        ? '<span class="cops-asset-cell is-mono">' + esc(rack) + ' / U' +
          esc(ru) + '</span>' + (s(r.height,'')
            ? ' <small class="cops-muted">' + esc(s(r.height)) + 'U</small>' : '')
        : pill('Not placed', 'muted');
      return '<tr data-asset="' + esc(aid) + '" data-host="' + esc(host) + '">' +
        '<td class="cops-inv-check">' +
          '<input type="checkbox" class="cops-inv-check" ' +
          'data-profile-check="' + esc(aid || host) + '"' +
          ' aria-label="Select ' + esc(host) + ' for batch actions"' +
          (canProfile ? '' : ' disabled') + '></td>' +
        '<td class="cops-asset-identity-cell"><div class="cops-asset-identity">' +
          '<span class="cops-asset-device-icon"><i class="fa fa-server"></i></span>' +
          '<div><strong>' + nodeLink(host) + '</strong>' +
          (agentLive ? agentPill(s(r.agent_state)) : '') +
          '</div></div></td>' +
        '<td>' + locCell + '</td>' +
        '<td>' + (canProfile
                  ? profileSelect(aid, r.desired_profile ||
                                  r.agent_profile || r.profile,
                                  ctl.cfg.profiles, ctl.cfg.profileLabels)
                  : dashCell(profileLabel(r.desired_profile || r.profile,
                                          ctl.cfg.profileLabels),
                             true)) + '</td>' +
        '<td>' + bmcCell + '</td>' +
        '<td>' + dashCell(r.bmc_user, true) + '</td>' +
        '<td>' + dashCell(r.bmc_check, true) + '</td>' +
        '<td>' + dashCell(r.cluster, true) + '</td>' +
        '<td class="cops-asset-row-actions"><div class="cops-asset-action-buttons">' +
          '<button type="button" class="btn btn-xs btn-default" ' +
            'data-cops-input="' + esc(ctl.cfg.editInput) + '" ' +
            'data-cops-value="' + esc(host) + '">' +
            '<i class="fa fa-pen"></i> Edit</button>' +
          (ctl.cfg.profileActionInput && aid
            ? '<button type="button" class="btn btn-xs btn-default" ' +
              'data-cops-input="' + esc(ctl.cfg.profileActionInput) + '" ' +
              'data-cops-value="' + esc(aid + '|' + host) + '" ' +
              'title="Stage a profile change for review">' +
              '<i class="fa fa-id-badge"></i> Profile</button>'
            : '') +
          (ctl.cfg.canBmcAssign && aid
            ? '<button type="button" class="btn btn-xs btn-default" ' +
              'data-cops-input="' + esc(ctl.cfg.bmcAssignInput) + '" ' +
              'data-cops-value="' + esc(aid) + '" ' +
              'title="Assign the canonical BMC address">' +
              '<i class="fa fa-network-wired"></i> BMC</button>'
            : '') +
          '<button type="button" class="btn btn-xs btn-danger" ' +
            'data-cops-input="' + esc(ctl.cfg.delInput) + '" ' +
            'data-cops-value="' + esc(host) + '">' +
            '<i class="fa fa-trash"></i> Remove</button>' +
        '</div></td>' +
      '</tr>';
    },

    jobs: function (r, ctl) {
      var jid = s(r.id || r.job_id, '');
      var st = String(r.status || 'unknown').toLowerCase();
      return '<tr data-job-id="' + esc(jid) + '" class="cops-job-row" ' +
          'tabindex="0" data-cops-input="' + esc(ctl.cfg.detailInput) + '" ' +
          'data-cops-value="' + esc(jid) + '">' +
        '<td>' + esc(fmtTs(r.started_at)) + '</td>' +
        '<td>' + esc(fmtTs(s(r.finished_at, '') ? r.finished_at
                                                : r.updated_at)) + '</td>' +
        '<td>' + esc(s(r.actor || r.requested_by, '')) + '</td>' +
        '<td>' + esc(copsHumanize(String(r.type || 'job'))) + '</td>' +
        '<td>' + esc(s(r.target, '')) + '</td>' +
        '<td>' + esc(s(r.command, '')) + '</td>' +
        '<td>' + copsPill(copsHumanize(st) || st.toUpperCase(), jobPillKind(st)) + '</td>' +
        '<td>' + jobProgress(Number(r.progress) || 0, st) + '</td>' +
        '<td>' + esc(s(r.message, '')) + '</td>' +
      '</tr>';
    },

  // Render an attributed username as a profile link when the viewer holds
  // user:profile:view — carries "username|node" via the row-input contract.
    workload_users: function (r, ctl) {
      var cpu = Number(r.cpu_pct) || 0;
      var rss = (Number(r.rss_bytes) || 0) / 1073741824;
      var user = userCell(r, ctl);
      return '<tr>' +
        '<td>' + user + '</td>' +
        '<td>' + esc(s(r.node, '')) + '</td>' +
        '<td>' + esc(s(r.sessions, '—')) + '</td>' +
        '<td>' + esc(s(r.processes, '0')) + '</td>' +
        '<td>' + esc(cpu.toFixed(0)) + '%</td>' +
        '<td>' + esc((cpu / 100).toFixed(1)) + '</td>' +
        '<td>' + esc(rss.toFixed(1)) + '</td>' +
      '</tr>';
    },

    workload_processes: function (r, ctl) {
      var cls = s(r.classification, 'unknown');
      var conf = s(r.confidence, '');
      var clsPill = cls === 'ai_candidate'
        ? '<span class="cops-pill cops-pill-warn" ' +
          'title="Possible AI workload — review required">' +
          'Possible AI workload' +
          (conf ? ' · ' + esc(conf) : '') + '</span>'
        : pill(copsHumanize(cls) || cls, cls === 'compute' ? 'info' : 'muted');
      var st = s(r.finding_state, '');
      var stPill = st
        ? pill(st, st === 'firing' ? 'bad' :
               st === 'acknowledged' ? 'info' :
               st === 'suppressed' ? 'muted' : 'warn')
        : '<span class="cops-muted">—</span>';
      var rss = (Number(r.rss_bytes) || 0) / 1073741824;
      var secs = Number(r.elapsed_s) || 0;
      var rt = secs >= 86400 ? Math.floor(secs / 86400) + 'd ' +
               Math.floor((secs % 86400) / 3600) + 'h'
             : secs >= 3600 ? Math.floor(secs / 3600) + 'h ' +
               Math.floor((secs % 3600) / 60) + 'm'
             : secs >= 60 ? Math.floor(secs / 60) + 'm'
             : Math.floor(secs) + 's';
      // Merged cells keep the row inside the 9-cell density budget:
      // pid rides under the command; workload under the class pill.
      var procCell = esc(s(r.comm, '')) +
        (s(r.pid, '') ? ' <span class="cops-muted">(pid ' +
         esc(s(r.pid)) + ')</span>' : '');
      var clsCell = clsPill +
        (s(r.workload, '') ? ' <span class="cops-muted">' +
         esc(s(r.workload)) + '</span>' : '');
      return '<tr>' +
        '<td>' + userCell(r, ctl) + '</td>' +
        '<td>' + esc(s(r.node, '')) + '</td>' +
        '<td>' + procCell + '</td>' +
        '<td>' + esc((Number(r.cpu_pct) || 0).toFixed(0)) + '%</td>' +
        '<td>' + esc(rss.toFixed(1)) + ' GiB</td>' +
        '<td>' + esc(rt) + '</td>' +
        '<td>' + clsCell + '</td>' +
        '<td>' + stPill + '</td>' +
        '<td><button type="button" class="btn btn-xs btn-default" ' +
          'data-cops-input="' + esc(ctl.cfg.detailInput) + '" ' +
          'data-cops-value="' + esc(s(r.node, '') + ':' + s(r.pid, '')) +
          '">View</button></td>' +
      '</tr>';
    },

    workload_findings: function (r, ctl) {
      var sev = s(r.severity, 'WARNING');
      var sevKind = { INFO: 'info', WARNING: 'warn', HIGH: 'bad',
                      CRITICAL: 'bad' }[sev] || 'warn';
      var ev = {};
      try { ev = JSON.parse(s(r.evidence_json, '{}')); } catch (e) {}
      var measured = s(r.measure_label, '');
      if (!measured && ev.measured !== undefined)
        measured = esc(String(ev.measured)) +
          (ev.threshold !== undefined ? ' / ' + esc(String(ev.threshold)) : '');
      if (!measured) measured = '—'; else measured = esc(measured);
      var subject = userCell(r, ctl);
      if (s(r.comm, ''))
        subject += ' ' + esc(s(r.comm)) +
          (s(r.pid, '') ? ' (pid ' + esc(s(r.pid)) + ')' : '');
      var dur = '—';
      try {
        var t0 = Date.parse(s(r.first_seen, ''));
        var t1 = Date.parse(s(r.resolved_at || r.last_seen, ''));
        if (isFinite(t0) && isFinite(t1)) {
          var d = Math.max(0, (t1 - t0) / 1000);
          dur = d >= 86400 ? Math.floor(d / 86400) + 'd'
              : d >= 3600 ? Math.floor(d / 3600) + 'h'
              : d >= 60 ? Math.floor(d / 60) + 'm' : Math.floor(d) + 's';
        }
      } catch (e) {}
      var st = s(r.state, '');
      var stKind = { pending: 'muted', firing: 'bad', recovering: 'warn',
                     acknowledged: 'info', suppressed: 'muted',
                     resolved: 'good' }[st] || 'muted';
      var stLabel = copsHumanize(st) || '—';
      var fid = s(r.finding_id, '');
      var actions = '';
      if (ctl.cfg.canManage) {
        if (st === 'pending' || st === 'firing' || st === 'recovering')
          actions += '<button type="button" class="btn btn-xs btn-default" ' +
            'data-cops-input="' + esc(ctl.cfg.ackInput) + '" ' +
            'data-cops-value="' + esc(fid) + '">Acknowledge</button>';
        if (st !== 'resolved' && st !== 'suppressed')
          actions += '<button type="button" class="btn btn-xs btn-default" ' +
            'data-cops-input="' + esc(ctl.cfg.suppressInput) + '" ' +
            'data-cops-value="' + esc(fid) + '">Suppress</button>';
        if (st === 'suppressed')
          actions += '<button type="button" class="btn btn-xs btn-default" ' +
            'data-cops-input="' + esc(ctl.cfg.unsuppressInput) + '" ' +
            'data-cops-value="' + esc(fid) + '">Unsuppress</button>';
      }
      if (ctl.cfg.canNotify && s(r.user, '') &&
          (st === 'pending' || st === 'firing' || st === 'recovering'))
        actions += '<button type="button" class="btn btn-xs btn-default" ' +
          'data-cops-input="' + esc(ctl.cfg.notifyInput) + '" ' +
          'data-cops-value="' + esc(fid) + '">Notify user</button>';
      return '<tr>' +
        '<td>' + pill(sev, sevKind) + '</td>' +
        '<td>' + esc(s(ev.label || r.policy_id, '—')) + '</td>' +
        '<td>' + esc(s(r.node, '')) + '</td>' +
        '<td>' + subject + '</td>' +
        '<td>' + esc(s(r.workload_label, '') || s(ev.workload, '—')) + '</td>' +
        '<td>' + measured + '</td>' +
        // First Seen carries duration as muted subordinate text — one
        // merged cell keeps the row inside the 9-cell density budget.
        '<td>' + esc(s(r.first_seen, '')) +
          (dur !== '—' ? ' <span class="cops-muted">· ' +
           esc(dur) + '</span>' : '') + '</td>' +
        '<td>' + pill(stLabel, stKind) + '</td>' +
        '<td class="cops-asset-row-actions"><div class="cops-asset-action-buttons">' +
          '<button type="button" class="btn btn-xs btn-default" ' +
          'data-cops-input="' + esc(ctl.cfg.detailInput) + '" ' +
          'data-cops-value="' + esc(fid) + '">View</button>' +
          actions + '</div></td>' +
      '</tr>';
    }
  };

  // ---------- public API ------------------------------------------------------
  window.CopsPagedTable = {
    create: function (el, cfg) {
      cfg.renderRow = cfg.renderRow || renderers[cfg.kind];
      cfg.columns = cfg.columns || (window.CopsPagedTableColumns || {})[cfg.kind];
      var ctl = new Paged(el, cfg);
      // Job-row selection survives a jobs_view re-render: the server redraws
      // the detail panel (and the table container) when jobs_row lands, so a
      // fresh instance inherits the highlight.
      if (cfg.kind === 'jobs' && window.CopsPagedTable._selectedJob)
        ctl.selectedJob = window.CopsPagedTable._selectedJob;
      el._copsTable = ctl;
      return ctl;
    },
    lookup: function (el) {
      return el && el._copsTable ? el._copsTable : null;
    },
    renderers: renderers,
    _fmt: { esc: esc, s: s, pill: pill, agentPill: agentPill,
            seenAge: seenAge, fmtTs: fmtTs }
  };

  // Server-triggered same-cursor revalidation — a mutation (row update,
  // profile set, inventory write) tells affected tables to re-read the
  // current page WITHOUT resetting position or selection.
  if (window.Shiny && Shiny.addCustomMessageHandler) {
    Shiny.addCustomMessageHandler('cops:paged-refresh', function (m) {
      var el = m && m.id ? document.getElementById(m.id) : null;
      var ctl = el && window.CopsPagedTable.lookup(el);
      if (ctl) ctl.refresh();
    });
  }
})();
