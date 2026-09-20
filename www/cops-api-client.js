// COPS — browser API client for the in-process /api/v1 read surface.
//
// One small wrapper owns the session header, query encoding, envelope
// decoding, ETag/304 handling and error extraction so the four paginated
// tables (Agents / Active Inventory / Unracked / Jobs) never duplicate
// fetch plumbing.  Same-origin only — paths are relative, so the client
// works under any reverse-proxy mount point or port.
//
// Session: the existing localStorage.cops_session_token contract written
// by the app shell — no second credential store is introduced.
(function () {
  'use strict';

  function sessionToken() {
    try { return localStorage.getItem('cops_session_token') || ''; }
    catch (e) { return ''; }
  }

  function CopsApiError(message, code, status) {
    var e = new Error(message || 'request failed');
    e.name = 'CopsApiError';
    e.code = code || 'api_error';
    e.status = status || 0;
    return e;
  }

  function encodeParams(params) {
    var qs = [];
    Object.keys(params || {}).forEach(function (k) {
      var v = params[k];
      if (v === null || v === undefined || v === '') return;
      qs.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(v)));
    });
    return qs.length ? '?' + qs.join('&') : '';
  }

  // fetch(path, params, opts) → Promise<{ok, data, page, meta, status, notModified}>
  //   opts.signal    AbortSignal (stale-request cancellation)
  //   opts.etag      send If-None-Match; a 304 resolves {notModified:true}
  //   opts.timeoutMs default 30000
  function apiFetch(path, params, opts) {
    opts = opts || {};
    var headers = { 'Accept': 'application/json' };
    var tok = sessionToken();
    if (tok) headers['X-COPS-Session'] = tok;
    if (opts.etag) headers['If-None-Match'] = opts.etag;
    var ctl = null, timer = null;
    var signal = opts.signal;
    if (!signal && typeof AbortController !== 'undefined') {
      ctl = new AbortController();
      signal = ctl.signal;
      var ms = opts.timeoutMs || 30000;
      timer = setTimeout(function () { ctl.abort(); }, ms);
    }
    return fetch(path + encodeParams(params), {
      method: 'GET', headers: headers, credentials: 'same-origin',
      signal: signal, cache: 'no-store'
    }).then(function (res) {
      if (timer) clearTimeout(timer);
      if (res.status === 304)
        return { ok: true, notModified: true, status: 304,
                 etag: res.headers.get('ETag') };
      return res.json().catch(function () {
        throw CopsApiError('invalid JSON response (HTTP ' + res.status + ')',
                           'bad_response', res.status);
      }).then(function (body) {
        var etag = res.headers.get('ETag');
        if (!res.ok || !body || body.ok !== true) {
          var err = (body && body.error) || {};
          throw CopsApiError(err.message || ('HTTP ' + res.status),
                             err.code || 'http_' + res.status, res.status);
        }
        return { ok: true, data: body.data, page: body.page || null,
                 meta: body.meta || {}, status: res.status,
                 etag: etag, notModified: false };
      });
    }).catch(function (e) {
      if (timer) clearTimeout(timer);
      if (e && e.name === 'AbortError') {
        var a = CopsApiError('request aborted', 'aborted', 0);
        a.aborted = true;
        throw a;
      }
      throw e;
    });
  }

  window.CopsApi = {
    fetch: apiFetch,
    encodeParams: encodeParams,
    sessionToken: sessionToken,
    error: CopsApiError
  };
})();
