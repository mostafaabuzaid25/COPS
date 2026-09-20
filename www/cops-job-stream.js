// COPS — job event stream client (P5).
//
// Primary transport: the authenticated Shiny websocket.  The server
// module (R/jobs/stream_server.R) polls job_events for subscribed jobs
// and pushes `cops-job-event` custom messages — auth is bound to the
// session itself, so no token ever rides a URL (spec §39-A).
//
// Fallback (spec §41): REST polling of GET /api/v1/jobs/<id>/events
// ?after=<last_id> with bounded backoff — the exact same delta contract.
// The SSE-framed /events/stream variant is also accepted (spec §40):
// the fetch body is parsed for id:/event:/data: records when the
// response Content-Type is text/event-stream.
//
// Usage:
//   var s = CopsJobStream.subscribe(jobId, {
//     onEvent:    function (ev) {},   // each {id,event,stage,message,data}
//     onState:    function (st) {},   // {state,status,stage,progress,...}
//     onTerminal: function (st) {}    // sealed — stream closed
//   });
//   s.close();                        // unsubscribe
//
// A subscription may resume mid-stream: pass lastId to continue after a
// reconnect — never a full-history reload.
(function () {
  'use strict';

  var TERMINAL = ['completed', 'completed_with_errors', 'failed',
                  'cancelled', 'canceled', 'interrupted', 'done',
                  'success', 'timeout', 'unconfirmed', 'rolled_back',
                  'partial'];

  function isTerminal(state) {
    return TERMINAL.indexOf(String(state || '').toLowerCase()) >= 0;
  }

  // Parse a text/event-stream body chunk.  Handles partial TCP frames:
  // leftover bytes are returned for the next read (spec §40).
  function sseParse(buffer) {
    var out = { events: [], rest: '' };
    var idx = buffer.lastIndexOf('\n\n');
    if (idx < 0) { out.rest = buffer; return out; }
    out.rest = buffer.slice(idx + 2);
    var block = buffer.slice(0, idx + 2);
    block.split('\n\n').forEach(function (rec) {
      rec = rec.replace(/^\n+|\n+$/g, '');
      if (!rec) return;
      var ev = { id: null, event: 'message', data: '' };
      rec.split('\n').forEach(function (line) {
        if (line.charAt(0) === ':') return;             // comment/keepalive
        var c = line.indexOf(':');
        var f = c < 0 ? line : line.slice(0, c);
        var v = c < 0 ? '' : line.slice(c + 1).replace(/^ /, '');
        if (f === 'id') ev.id = v;
        else if (f === 'event') ev.event = v;
        else if (f === 'data') ev.data += (ev.data ? '\n' : '') + v;
      });
      if (ev.id === null && !ev.data) return;
      try { ev.data = JSON.parse(ev.data); } catch (e) {}
      out.events.push(ev);
    });
    return out;
  }

  function JobStream(jobId, opts) {
    this.jobId = jobId;
    this.opts = opts || {};
    this.lastId = Math.max(0, parseInt(this.opts.lastId || 0, 10) || 0);
    this.closed = false;
    this.wsLive = false;         // any WS message seen for this job
    this.pollTimer = null;
    this.pollDelay = 2000;
    this.msgHandler = null;
    this.watchdog = null;
  }

  JobStream.prototype._emitEvent = function (ev) {
    var id = parseInt(ev.id, 10);
    if (!isNaN(id) && id <= this.lastId) return;   // dedupe overlap
    if (!isNaN(id)) this.lastId = id;
    if (this.opts.onEvent) {
      try { this.opts.onEvent(ev); } catch (e) {}
    }
    var name = String(ev.event || '');
    if (isTerminal(name) || (ev.data && isTerminal(ev.data.state))) {
      this._seal(ev.data || { state: name });
    }
  };

  JobStream.prototype._seal = function (job) {
    if (this.closed) return;
    this.closed = true;
    this._stopPolling();
    if (this.watchdog) { clearTimeout(this.watchdog); this.watchdog = null; }
    delete JobStream._subs[this.jobId];
    if (this.opts.onTerminal) {
      try { this.opts.onTerminal(job); } catch (e) {}
    }
  };

  // --- Shiny WS subscription -------------------------------------------------
  JobStream.prototype._subscribeWS = function () {
    var self = this;
    if (typeof Shiny === 'undefined' || !Shiny.addCustomMessageHandler)
      return false;
    if (!JobStream._handlerInstalled) {
      Shiny.addCustomMessageHandler('cops-job-event', function (msg) {
        if (!msg || !msg.job_id) return;
        var s = JobStream._subs[msg.job_id];
        if (!s || s.closed) return;
        s.wsLive = true;
        if (msg.type === 'events' && msg.events)
          msg.events.forEach(function (ev) { s._emitEvent(ev); });
        else if (msg.type === 'state' && msg.job) {
          if (s.opts.onState) { try { s.opts.onState(msg.job); } catch (e) {} }
          if (isTerminal(msg.job.state)) s._seal(msg.job);
        } else if (msg.type === 'terminal') s._seal(msg.job || {});
      });
      JobStream._handlerInstalled = true;
    }
    JobStream._subs[this.jobId] = this;
    try {
      Shiny.setInputValue('cops_job_stream_sub', {
        job_id: this.jobId, last_id: this.lastId,
        t: Date.now()
      }, { priority: 'event' });
    } catch (e) { return false; }
    // Watchdog: if no WS message arrives quickly, fall back to REST
    // polling (proxy without WS, older runtime, detached session).
    this.watchdog = setTimeout(function () {
      if (!self.closed && !self.wsLive) self._startPolling();
    }, 4000);
    return true;
  };

  // --- REST fallback polling -------------------------------------------------
  JobStream.prototype._pollOnce = function () {
    var self = this;
    if (this.closed) return;
    // Relative path — the app may be mounted under a reverse-proxy
    // sub-path; a leading slash would escape the mount.
    var path = 'api/v1/jobs/' + encodeURIComponent(this.jobId) +
      '/events?after=' + this.lastId + '&limit=500';
    var headers = { 'Accept': 'application/json' };
    var tok = (window.CopsApi && CopsApi.sessionToken &&
               CopsApi.sessionToken()) || '';
    if (tok) headers['X-COPS-Session'] = tok;
    fetch(path, { headers: headers, credentials: 'same-origin',
                  cache: 'no-store' })
      .then(function (res) {
        var ctype = res.headers.get('Content-Type') || '';
        if (res.status === 401 || res.status === 403) {
          self._seal({ state: 'failed',
                       message: 'stream authorization lost' });
          return null;
        }
        if (!res.ok) throw new Error('HTTP ' + res.status);
        if (ctype.indexOf('text/event-stream') >= 0)
          return res.text().then(function (t) {
            var parsed = sseParse(t);
            parsed.events.forEach(function (ev) { self._emitEvent(ev); });
            return 'sse';
          });
        return res.json().then(function (body) {
          if (body && body.ok && body.data)
            body.data.forEach(function (ev) { self._emitEvent(ev); });
          return 'json';
        });
      })
      .then(function () {
        self.pollDelay = 2000;   // healthy — reset backoff
        if (!self.closed && !self.wsLive) self._schedule();
      })
      .catch(function () {
        // Bounded backoff 2s -> 30s max; never a hot loop.
        self.pollDelay = Math.min(self.pollDelay * 1.6, 30000);
        if (!self.closed) self._schedule();
      });
  };

  JobStream.prototype._schedule = function () {
    var self = this;
    if (this.closed) return;
    this.pollTimer = setTimeout(function () { self._pollOnce(); },
                                this.pollDelay);
  };

  JobStream.prototype._startPolling = function () {
    if (this.pollTimer || this.closed) return;
    this._pollOnce();
  };

  JobStream.prototype._stopPolling = function () {
    if (this.pollTimer) { clearTimeout(this.pollTimer); this.pollTimer = null; }
  };

  JobStream.prototype.close = function () {
    this.closed = true;
    this._stopPolling();
    if (this.watchdog) { clearTimeout(this.watchdog); this.watchdog = null; }
    delete JobStream._subs[this.jobId];
    try {
      if (typeof Shiny !== 'undefined' && Shiny.setInputValue)
        Shiny.setInputValue('cops_job_stream_unsub', {
          job_id: this.jobId, t: Date.now()
        }, { priority: 'event' });
    } catch (e) {}
  };

  JobStream._subs = {};
  JobStream._handlerInstalled = false;

  // Global active-jobs indicator — the server pushes an aggregate count
  // (no per-row payloads); the tab badge just reflects it.
  if (typeof Shiny !== 'undefined' && Shiny.addCustomMessageHandler) {
    Shiny.addCustomMessageHandler('cops-jobs-active', function (msg) {
      var el = document.getElementById('cops-jobs-active-badge');
      if (!el) return;
      var n = parseInt((msg && msg.active) || 0, 10) || 0;
      el.textContent = n > 0 ? String(n) : '';
      el.classList.toggle('is-active', n > 0);
    });
  }

  // The badge enters the DOM with the main UI (post-login), which can be
  // long after the server's first push — ping once when it appears so a
  // stable non-zero count is reflected without waiting for a change.
  if (window.jQuery) {
    jQuery(document).on('shiny:connected', function () {
      var tries = 0;
      var t = setInterval(function () {
        if (++tries > 60) { clearInterval(t); return; }
        if (!document.getElementById('cops-jobs-active-badge')) return;
        clearInterval(t);
        try {
          Shiny.setInputValue('cops_jobs_active_ping', Date.now(),
                              { priority: 'event' });
        } catch (e) {}
      }, 1500);
    });
  }

  window.CopsJobStream = {
    subscribe: function (jobId, opts) {
      // Same-job re-subscribe (detail re-render) — retire the old
      // subscription first so it cannot keep polling in the background.
      var prev = JobStream._subs[jobId];
      if (prev) { try { prev.close(); } catch (e) {} }
      var s = new JobStream(jobId, opts);
      var ok = false;
      try { ok = s._subscribeWS(); } catch (e) { ok = false; }
      if (!ok) s._startPolling();      // no Shiny context — REST only
      return s;
    },
    isTerminal: isTerminal,
    _sseParse: sseParse                // exposed for tests
  };
})();
