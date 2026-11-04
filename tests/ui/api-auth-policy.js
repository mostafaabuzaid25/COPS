// /api/v1 authentication-policy parity, observed through the real fixture
// stack (httpuv -> app.R ui(req) -> cops_http_api) and the paged-table
// consumer.  Flips the isolated fixture's auth-mode control file and the
// fixture user's user_access row; never touches production state.
//
//   1. REST (driver-side fetch, before any Shiny session exists so the
//      15 s policy-revalidation timer cannot revoke the token mid-check):
//      NORMAL -> 200 + nosniff; MAINTENANCE / missing / corrupt control
//      file -> 503 auth_unavailable + Retry-After (anonymous too);
//      PENDING access row -> 403 access_denied naming the state; ALLOWED
//      -> 200 again — all without a restart.
//   2. Browser: the Fleet paged table renders the 503 from a live fetch
//      with the "paused for maintenance" copy in both themes, and Retry
//      recovers the rows once the file reads NORMAL again.  If the Shiny
//      revalidation timer fires inside the flip window it revokes the
//      session (documented parity behavior) — recorded as a branch, and
//      the recovery is then proven with a fresh session instead.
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
const OUT = path.join(RESULTS, 'api-auth-policy');
fs.mkdirSync(OUT, { recursive: true });
const results = [], errors = [], captures = [], rest = [];
function check(name, ok, detail = '') {
  results.push({ name, ok: !!ok, detail });
  console.log((ok ? 'PASS ' : 'FAIL ') + name + (detail ? ' — ' + detail : ''));
}
const setMode = m => fs.writeFileSync(MODE_FILE, JSON.stringify({ version: 1, mode: m }));
function setAccess(state) {
  const r = spawnSync('sqlite3', [AUTH_DB,
    "UPDATE user_access SET state='" + state + "' WHERE username='root';"],
    { encoding: 'utf8' });
  if (r.status !== 0) throw Error('sqlite3 access flip failed: ' + r.stderr);
}
function freshToken() {
  const r = spawnSync('Rscript', ['--vanilla', '-e',
    "for (f in c('utils.R','site.R','auth_config.R','auth_storage.R','auth_sessions.R'," +
    "'auth_identity.R','auth_permissions.R','auth_mode.R','auth_access.R'))" +
    " source(file.path('R', f)); cat('TOKEN=', cops_session_create('root'," +
    " source_ip='127.0.0.1', user_agent='api-auth-policy'), '\\n', sep='')"],
    { encoding: 'utf8', env: process.env, cwd: process.env.COPS_APP_DIR, timeout: 60000 });
  const m = /TOKEN=(\S+)/.exec(r.stdout || '');
  if (!m) throw Error('fresh token mint failed: ' + (r.stderr || r.stdout));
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

(async () => {
  let browser, context;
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
    const openFleet = async (tok) => {
      if (context) await context.close();
      context = await browser.newContext({ viewport: { width: 1440, height: 900 } });
      await configureContext(context, errors, 'api-auth-policy', { token: tok, appearance: 'light' });
      const page = await context.newPage();
      page.setDefaultTimeout(30000);
      await page.goto(BASE.replace(/\/$/, '') + '/?tab=Config&admin=agents-fleet', { waitUntil: 'domcontentloaded' });
      await page.waitForFunction(() => {
        const mount = document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount');
        const ctl = mount && window.CopsPagedTable?.lookup(mount);
        return ctl && !ctl.loading && ctl.rows.length > 0;
      }, null, { timeout: 90000 });
      return page;
    };
    const ctlState = page => page.evaluate(() => {
      const mount = document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount');
      const ctl = window.CopsPagedTable.lookup(mount);
      const banner = ctl.statusEl.querySelector('.cops-banner-error');
      return { loading: ctl.loading, rows: ctl.rows.length, hidden: ctl.statusEl.hidden,
               error: ctl.error ? { status: ctl.error.status, code: ctl.error.code } : null,
               banner: banner ? banner.textContent.trim() : '',
               retry: !!ctl.statusEl.querySelector('[data-cops-paged-retry]') };
    });
    let page = await openFleet(token);
    const baseline = await ctlState(page);
    check('Fleet table loads rows before the flip', baseline.rows > 0 && baseline.hidden, JSON.stringify(baseline));

    for (const mode of ['light', 'dark']) {
      if (await page.getAttribute('html', 'data-theme') !== mode) {
        await page.locator('#cops-account-menu').evaluate(d => { if (!d.open) d.querySelector('summary').click(); }).catch(() => {});
        await page.locator('#cops-theme-toggle').click();
        await page.waitForFunction(v => document.documentElement.dataset.theme === v, mode);
      }
      // Flip window kept as short as possible (see header).
      setMode('MAINTENANCE');
      await page.evaluate(() => {
        const mount = document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount');
        window.CopsPagedTable.lookup(mount).fetch(null);
      });
      await page.waitForFunction(() => {
        const mount = document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount');
        const ctl = window.CopsPagedTable.lookup(mount);
        return ctl && !ctl.loading && ctl.error;
      }, null, { timeout: 20000 });
      const failed = await ctlState(page);
      const dir = path.join(OUT, mode); fs.mkdirSync(dir, { recursive: true });
      await page.locator('[id$="fleet_api_table"]').scrollIntoViewIfNeeded().catch(() => {});
      await page.screenshot({ path: path.join(dir, 'fleet-503-banner.png'), fullPage: false });
      captures.push({ mode, width: 1440, path: mode + '/fleet-503-banner.png' });
      setMode('NORMAL');
      check(mode + ': live 503 reaches the paged table as auth_unavailable',
        failed.error && failed.error.status === 503 && failed.error.code === 'auth_unavailable', JSON.stringify(failed.error));
      check(mode + ': banner says what happened and what to do, with Retry',
        /HTTP 503/.test(failed.banner) && /paused for maintenance/.test(failed.banner) &&
        /administrator restores normal operation/.test(failed.banner) && failed.retry, failed.banner);
      check(mode + ': rows are not shown as empty/healthy during the failure',
        !failed.hidden && failed.rows === baseline.rows, JSON.stringify({ hidden: failed.hidden, rows: failed.rows }));

      // Recovery: Retry after NORMAL.  Branch on whether the Shiny
      // revalidation timer revoked the session inside the flip window.
      const stillIn = await page.evaluate(() => !!document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount'));
      if (stillIn) {
        await page.locator('[id$="fleet_api_table"] [data-cops-paged-retry]').click();
        await page.waitForFunction(() => {
          const mount = document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount');
          const ctl = mount && window.CopsPagedTable?.lookup(mount);
          return ctl && !ctl.loading && (ctl.statusEl.hidden || ctl.error);
        }, null, { timeout: 20000 });
        const after = await ctlState(page);
        if (after.error && after.error.status === 401) {
          // Timer fired during the window: parity path — session revoked.
          check(mode + ': revalidation revoked the session during MAINTENANCE (parity branch)', true, JSON.stringify(after.error));
          token = freshToken();
          page = await openFleet(token);
          const re = await ctlState(page);
          check(mode + ': fresh session loads rows once NORMAL is restored', re.rows > 0 && re.hidden, JSON.stringify(re));
        } else {
          check(mode + ': Retry recovers the rows without a reload', after.hidden && after.rows === baseline.rows && !after.error, JSON.stringify(after));
        }
      } else {
        check(mode + ': revalidation logged the session out during MAINTENANCE (parity branch)', true);
        token = freshToken();
        page = await openFleet(token);
        const re = await ctlState(page);
        check(mode + ': fresh session loads rows once NORMAL is restored', re.rows > 0 && re.hidden, JSON.stringify(re));
      }
      await page.screenshot({ path: path.join(dir, 'fleet-recovered.png'), fullPage: false });
      captures.push({ mode, width: 1440, path: mode + '/fleet-recovered.png' });
    }
  } catch (error) {
    check('API auth-policy workflow completes', false, error.stack || String(error));
  } finally {
    try { setMode('NORMAL'); setAccess('ALLOWED'); } catch (e) { /* fixture teardown */ }
    if (context) await context.close();
    if (browser) await browser.close();
    check('Zero browser console/page errors', errors.length === 0, JSON.stringify(errors));
    fs.writeFileSync(path.join(OUT, 'results.json'), JSON.stringify({
      results, errors, captures, rest,
      scope: 'Isolated fixture only: auth-mode control file + root user_access row flipped inside $WORK; REST observed through the live fixture HTTP stack; paged-table banner/recovery in light and dark. No production state, node, or BMC touched.'
    }, null, 2));
    console.log('API auth policy: ' + results.filter(r => r.ok).length + '/' + results.length);
    process.exitCode = results.every(r => r.ok) ? 0 : 1;
  }
})();
