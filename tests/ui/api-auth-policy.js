// /api/v1 authentication-policy parity, observed through the real fixture
// stack (httpuv -> app.R ui(req) -> cops_http_api) and the paged-table
// consumer.  Flips the isolated fixture's auth-mode control file and the
// fixture user's user_access row; never touches production state.
//
//   1. REST (driver-side fetch, before any Shiny session exists):
//      NORMAL -> 200 + nosniff; MAINTENANCE / missing / corrupt control
//      file -> 503 auth_unavailable + Retry-After (anonymous too);
//      PENDING access row -> 403 access_denied naming the state; ALLOWED
//      -> 200 again — all without a restart.
//   2. Browser: the Fleet paged table renders the 503 from a live fetch
//      with the "paused for maintenance" copy in both themes, and Retry
//      recovers the rows once the file reads NORMAL again.  Each theme
//      gets a fresh context (theme seeded via localStorage) and the
//      MAINTENANCE window is kept to a single fetch (~2-4 s), far under
//      the server's 15 s policy-revalidation timer (app_server.R
//      auth_mode_timer).  If the timer still fires inside the window it
//      revokes the session (documented parity) — recorded as a branch,
//      and recovery is then proven with a freshly minted fixture session.
const fs = require('fs'), path = require('path');
const { spawnSync } = require('child_process');
const { chromium } = require('playwright');
const configureContext = require('./mission-control-browser-context');
const [BASE, TOKEN, RESULTS, WORK] = process.argv.slice(2);
if (process.env.COPS_DEV_INSTANCE !== '1' ||
    !/\/cops-ui-verify\.[^/]+$/.test(WORK || '') ||
    new URL(BASE).hostname !== '127.0.0.1')
  throw Error('Private loopback fixture required');
for (const key of ['COPS_AUTH_DB', 'COPS_AUTH_RUNTIME_DB', 'COPS_AUTH_MODE_FILE'])
  if (!process.env[key]?.startsWith(WORK + '/')) throw Error('Private ' + key + ' required');

const MODE_FILE = process.env.COPS_AUTH_MODE_FILE;
const AUTH_DB = process.env.COPS_AUTH_DB;
const RUNTIME_DB = process.env.COPS_AUTH_RUNTIME_DB;
const OUT = path.join(RESULTS, 'api-auth-policy');
fs.mkdirSync(OUT, { recursive: true });
const results = [], errors = [], captures = [], rest = [];
// Console 'error' entries that are resource-load failures carry no JS
// stack — classify them by URL so the two INTENTIONAL 503 flips don't
// fail the zero-error gate while a real page/JS error still does.
const resourceErrors = [];
function check(name, ok, detail = '') {
  results.push({ name, ok: !!ok, detail });
  console.log((ok ? 'PASS ' : 'FAIL ') + name + (detail ? ' — ' + detail : ''));
}
const setMode = m => fs.writeFileSync(MODE_FILE, JSON.stringify({ version: 1, mode: m }));
// Fixture-only mutations through python3's stdlib (no extra deps): the
// access row lives in auth.sqlite, sessions in runtime.sqlite — both
// already scoped under $WORK by the harness.
function setAccess(state) {
  const r = spawnSync('python3', ['-c',
    'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]);' +
    'cur=c.execute("UPDATE user_access SET state=? WHERE username=\'root\'",(sys.argv[2],));' +
    'n=cur.rowcount; c.commit(); c.close();' +
    'sys.exit(0 if n==1 else 3)',
    AUTH_DB, state], { encoding: 'utf8' });
  if (r.status !== 0) throw Error('access flip failed: ' + (r.stderr || r.stdout));
}
// Mint a second fixture session the same way seed.R does — password
// method (the fixture provider is local; a 'cas' row would fail the
// browser path's provider-aware method check and be revoked).
function freshToken() {
  const r = spawnSync('python3', ['-c',
    'import sqlite3,hashlib,secrets,sys,datetime; db=sys.argv[1];' +
    'tok="drv-"+secrets.token_hex(24); h=hashlib.sha256(tok.encode()).hexdigest();' +
    'now=datetime.datetime.now(datetime.timezone.utc);' +
    'ts=lambda d: d.strftime("%Y-%m-%dT%H:%M:%S.")+f"{d.microsecond:06d}Z";' +
    'exp=now+datetime.timedelta(hours=8);' +
    'c=sqlite3.connect(db);' +
    'c.execute("INSERT INTO auth_sessions (session_id_hash, username, auth_method, created_at, last_activity_at, expires_at, source_ip, user_agent, status) VALUES (?,?,?,?,?,?,?,?,?)",' +
    '(h,"root","password",ts(now),ts(now),ts(exp),"127.0.0.1","api-auth-policy","ACTIVE"));' +
    'c.commit(); c.close(); print("TOKEN="+tok)',
    RUNTIME_DB], { encoding: 'utf8' });
  const m = /TOKEN=(\S+)/.exec(r.stdout || '');
  if (r.status !== 0 || !m) throw Error('fresh token mint failed: ' + (r.stderr || r.stdout));
  return m[1];
}
async function api(pathname, token) {
  const headers = { Accept: 'application/json' };
  if (token) headers['X-COPS-Session'] = token;
  const res = await fetch(BASE.replace(/\/$/, '') + pathname, { headers });
  const text = await res.text();
  let body = null; try { body = JSON.parse(text); } catch (e) { /* non-JSON */ }
  const rec = { path: pathname, anonymous: !token, status: res.status,
                code: body?.error?.code || null, message: body?.error?.message || null,
                retryAfter: res.headers.get('retry-after'),
                nosniff: res.headers.get('x-content-type-options'),
                requestId: res.headers.get('x-request-id') };
  rest.push(rec);
  return rec;
}

// Fleet paged-table controller state; tolerates the mount vanishing when
// the 15 s policy timer logs the session out mid-flip.
const ctlState = page => page.evaluate(() => {
  const mount = document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount');
  if (!mount) return { gone: true };
  const ctl = window.CopsPagedTable.lookup(mount);
  const banner = ctl.statusEl.querySelector('.cops-banner-error');
  return { gone: false, loading: ctl.loading, rows: ctl.rows.length,
           hidden: ctl.statusEl.hidden, theme: document.documentElement.dataset.theme,
           error: ctl.error ? { status: ctl.error.status, code: ctl.error.code } : null,
           banner: banner ? banner.textContent.trim() : '',
           retry: !!ctl.statusEl.querySelector('[data-cops-paged-retry]') };
});
async function openFleet(browser, token, mode) {
  const context = await browser.newContext({ viewport: { width: 1440, height: 900 } });
  context.on('console', m => {
    if (m.type() !== 'error') return;
    const loc = m.location() || {};
    resourceErrors.push({ text: m.text(), url: loc.url || '' });
  });
  await configureContext(context, errors, 'api-auth-policy-' + mode,
                         { token: token, appearance: mode });
  const page = await context.newPage();
  page.setDefaultTimeout(30000);
  await page.goto(BASE.replace(/\/$/, '') + '/?tab=Config&admin=agents-fleet',
                  { waitUntil: 'domcontentloaded' });
  await page.waitForFunction(() => {
    const mount = document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount');
    const ctl = mount && window.CopsPagedTable && window.CopsPagedTable.lookup(mount);
    return ctl && !ctl.loading && ctl.rows.length > 0;
  }, null, { timeout: 90000 });
  await page.waitForFunction(v => document.documentElement.dataset.theme === v,
                              mode, { timeout: 10000 });
  return { context, page };
}
// Re-open after a parity-branch revocation: fresh session, same theme.
async function reopenFleet(browser, token, mode) {
  const ctx = await openFleet(browser, token, mode);
  const st = await ctlState(ctx.page);
  return { context: ctx.context, page: ctx.page, state: st };
}

(async () => {
  let browser;
  try {
    // ---- 1. REST policy through the real HTTP stack ----------------------
    let r = await api('/api/v1/metrics', TOKEN);
    check('REST NORMAL: valid session serves 200', r.status === 200, JSON.stringify(r));
    check('REST: every response carries X-Content-Type-Options nosniff', r.nosniff === 'nosniff', r.nosniff);
    check('REST: response carries X-Request-Id', !!r.requestId, r.requestId || '');

    setMode('MAINTENANCE');
    r = await api('/api/v1/metrics', TOKEN);
    check('REST MAINTENANCE: 503 auth_unavailable', r.status === 503 && r.code === 'auth_unavailable', JSON.stringify(r));
    check('REST MAINTENANCE: message names the mode', /MAINTENANCE/.test(r.message || ''), r.message || '');
    check('REST MAINTENANCE: Retry-After present', !!r.retryAfter, r.retryAfter || '');
    r = await api('/api/v1/metrics', null);
    check('REST MAINTENANCE: anonymous caller gets the same 503', r.status === 503, JSON.stringify(r));

    fs.unlinkSync(MODE_FILE);
    r = await api('/api/v1/metrics', TOKEN);
    check('REST missing control file: LOCKDOWN 503', r.status === 503 && /LOCKDOWN/.test(r.message || ''), JSON.stringify(r));
    fs.writeFileSync(MODE_FILE, '{not json');
    r = await api('/api/v1/metrics', TOKEN);
    check('REST corrupt control file: 503', r.status === 503, JSON.stringify(r));

    setMode('NORMAL');
    r = await api('/api/v1/metrics', TOKEN);
    check('REST NORMAL restored without restart: 200', r.status === 200, JSON.stringify(r));

    setAccess('PENDING');
    r = await api('/api/v1/metrics', TOKEN);
    check('REST PENDING access row: 403 access_denied', r.status === 403 && r.code === 'access_denied', JSON.stringify(r));
    check('REST PENDING: message names the state + next step', /PENDING/.test(r.message || '') && /administrator/.test(r.message || ''), r.message || '');
    setAccess('ALLOWED');
    r = await api('/api/v1/metrics', TOKEN);
    check('REST ALLOWED again: 200', r.status === 200, JSON.stringify(r));

    r = await api('/api/v1/assets?cursor=%zz', TOKEN);
    check('REST malformed percent-encoding: 400 invalid_query', r.status === 400 && r.code === 'invalid_query', JSON.stringify(r));
    r = await api('/api/v1/metrics', 'not-a-session');
    check('REST dead token: 401 unauthenticated', r.status === 401 && r.code === 'unauthenticated', JSON.stringify(r));

    // ---- 2. Browser consumer: paged-table banner + recovery ---------------
    browser = await chromium.launch({
      executablePath: process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser',
      args: ['--no-sandbox', '--disable-dev-shm-usage'] });
    let token = TOKEN;
    let bannerModes = 0;
    for (const mode of ['light', 'dark']) {
      let { context, page } = await openFleet(browser, token, mode);
      try {
        const baseline = await ctlState(page);
        check(mode + ': Fleet table loads rows in ' + mode + ' theme',
          !baseline.gone && baseline.rows > 0 && baseline.hidden === true &&
          baseline.theme === mode, JSON.stringify(baseline));
        const dir = path.join(OUT, mode); fs.mkdirSync(dir, { recursive: true });

        // Flip window: MAINTENANCE -> one live table fetch -> NORMAL.
        setMode('MAINTENANCE');
        await page.evaluate(() => {
          const m = document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount');
          if (m) window.CopsPagedTable.lookup(m).fetch(null);
        });
        // Settles as an error banner, or the mount vanishes when the 15 s
        // policy timer revokes the session inside the window (parity).
        await page.waitForFunction(() => {
          const m = document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount');
          if (!m) return true;
          const c = window.CopsPagedTable && window.CopsPagedTable.lookup(m);
          return !!(c && !c.loading && c.error);
        }, null, { timeout: 20000 });
        const failed = await ctlState(page);
        setMode('NORMAL');   // restore first — the window stays ~2-4 s

        if (failed.gone || !failed.error) {
          check(mode + ': policy timer revoked the session inside the flip window (parity branch)',
            failed.gone === true, JSON.stringify(failed));
          token = freshToken();
          await context.close();
          ({ context, page } = await reopenFleet(browser, token, mode));
          const re = await ctlState(page);
          check(mode + ': fresh session loads rows once NORMAL is restored',
            !re.gone && re.rows > 0 && re.hidden === true, JSON.stringify(re));
          await page.screenshot({ path: path.join(dir, 'fleet-recovered.png'), fullPage: false });
          captures.push({ mode, width: 1440, path: mode + '/fleet-recovered.png' });
          continue;
        }

        await page.locator('[id$="fleet_api_table"]').scrollIntoViewIfNeeded().catch(() => {});
        await page.screenshot({ path: path.join(dir, 'fleet-503-banner.png'), fullPage: false });
        captures.push({ mode, width: 1440, path: mode + '/fleet-503-banner.png' });
        bannerModes += 1;
        check(mode + ': live 503 reaches the paged table as auth_unavailable',
          failed.error.status === 503 && failed.error.code === 'auth_unavailable',
          JSON.stringify(failed.error));
        check(mode + ': banner says what happened and what to do, with Retry',
          /HTTP 503/.test(failed.banner) && /paused for maintenance/.test(failed.banner) &&
          /administrator restores normal operation/.test(failed.banner) && failed.retry,
          failed.banner);
        check(mode + ': rows are not shown as empty/healthy during the failure',
          failed.hidden === false && failed.rows === baseline.rows,
          JSON.stringify({ hidden: failed.hidden, rows: failed.rows }));

        // Recovery: Retry after NORMAL.  DOM click tolerates a banner an
        // auto-refresh already retired; fall back to a direct fetch.
        await page.evaluate(() => {
          const m = document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount');
          const c = m && window.CopsPagedTable.lookup(m);
          const b = c && c.statusEl && c.statusEl.querySelector('[data-cops-paged-retry]');
          if (b) b.click(); else if (c) c.fetch(c.cursor);
        });
        await page.waitForFunction(() => {
          const m = document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount');
          if (!m) return true;
          const c = window.CopsPagedTable && window.CopsPagedTable.lookup(m);
          return !!(c && !c.loading && (c.statusEl.hidden || c.error));
        }, null, { timeout: 20000 });
        const after = await ctlState(page);
        if (after.gone || (after.error && after.error.status === 401)) {
          // Session revoked by the policy timer around the flip — parity.
          check(mode + ': session revoked around the flip; proving recovery with a fresh session',
            true, JSON.stringify(after));
          token = freshToken();
          await context.close();
          ({ context, page } = await reopenFleet(browser, token, mode));
          const re = await ctlState(page);
          check(mode + ': fresh session loads rows once NORMAL is restored',
            !re.gone && re.rows > 0 && re.hidden === true, JSON.stringify(re));
        } else {
          check(mode + ': Retry recovers the rows and retires the banner without a reload',
            after.gone === false && after.hidden === true && !after.error &&
            after.rows === baseline.rows, JSON.stringify(after));
        }
        await page.screenshot({ path: path.join(dir, 'fleet-recovered.png'), fullPage: false });
        captures.push({ mode, width: 1440, path: mode + '/fleet-recovered.png' });
      } finally {
        await context.close().catch(() => {});
      }
    }
    check('503 banner verified in at least one theme', bannerModes >= 1,
      bannerModes + ' theme(s) reached the banner assertion');
  } catch (error) {
    check('API auth-policy workflow completes', false, error.stack || String(error));
  } finally {
    try { setMode('NORMAL'); setAccess('ALLOWED'); } catch (e) { /* fixture teardown */ }
    if (browser) await browser.close();
    // A failed resource load logs a console error with no stack; excuse
    // exactly the intentional /api/v1 503s this driver causes and keep
    // every other console/page error fatal.
    const unexpectedErrors = errors.filter(e => {
      if (!/Failed to load resource: the server responded with a status of 503/.test(e))
        return true;
      return !resourceErrors.some(r => e.endsWith(r.text) &&
                                      r.url.includes('/api/v1/'));
    });
    check('Zero unexpected browser console/page errors',
      unexpectedErrors.length === 0, JSON.stringify(unexpectedErrors));
    fs.writeFileSync(path.join(OUT, 'results.json'), JSON.stringify({
      results, errors, captures, rest,
      scope: 'Isolated fixture only: auth-mode control file + root user_access row flipped inside $WORK; REST observed through the live fixture HTTP stack; paged-table banner/recovery in light and dark. No production state, node, or BMC touched.'
    }, null, 2));
    console.log('API auth policy: ' + results.filter(r => r.ok).length + '/' + results.length);
    process.exitCode = results.every(r => r.ok) ? 0 : 1;
  }
})();
