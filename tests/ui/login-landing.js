// tests/ui/login-landing.js — Playwright driver for the login + landing fast path.
//
//   node tests/ui/login-landing.js <base_url> <results_dir> [username] [password]
//
// Runs against the cops-ui-verify fixture (seeded root / UiVerify!23456).
// Measures the full sign-in -> shell -> Racks-landing timeline with
// performance.mark/measure, captures the request waterfall, and fails on any
// console or page error.  Read-only: it signs in, waits for the Racks
// landing, opens one rack card, then leaves — no state-changing controls.

const { chromium } = require('playwright');
const path = require('path');
const fs = require('fs');

const BASE = process.argv[2] || 'http://127.0.0.1:43838';
const OUT = process.argv[3] || 'tests/ui/results';
const USER = process.argv[4] || process.env.COPS_TEST_USER || 'root';
const PASS = process.argv[5] || process.env.COPS_TEST_PASSWORD || 'UiVerify!23456';
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';

// Performance budgets — regression ceilings, not aspirational targets.
// Generous enough for slow CI machines but tight enough to catch the
// stuck-loading/blank-screen class of bug (e.g. the session-restore
// byte-compile stall that pushed cops_authenticated_shell past 11s).
// Scaled runs (COPS_SEED_NODES) can relax them via env.
const BUDGET = {
  shell_ms: parseInt(process.env.COPS_UI_BUDGET_SHELL_MS || '10000', 10),
  rack_ms: parseInt(process.env.COPS_UI_BUDGET_RACK_MS || '15000', 10),
  restore_ms: parseInt(process.env.COPS_UI_BUDGET_RESTORE_MS || '15000', 10)
};

const results = [];
const errors = [];
const waterfall = [];
function check(name, ok, extra) {
  results.push({ name, ok: !!ok });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}
function step(msg) { console.log('[step] ' + msg); }

(async () => {
  fs.mkdirSync(OUT, { recursive: true });
  const browser = await chromium.launch({
    executablePath: BROWSER,
    args: ['--no-sandbox', '--disable-dev-shm-usage']
  });
  const page = await browser.newPage();
  // Shiny-internal output-state race: a renderUI that produces two quick
  // flushes (skeleton -> hydrated) can make the client receive the
  // "recalculating"/"progress" pair out of order.  The output still paints;
  // track it as a warning, not a failure.
  const SHINY_QUIRK = /unexpected state of: (running|idle)|unexpected state of: '(idle|running)'/;
  const quirks = [];
  page.on('console', m => {
    if (m.type() !== 'error') return;
    if (SHINY_QUIRK.test(m.text())) { quirks.push(m.text()); return; }
    errors.push('console: ' + m.text());
  });
  page.on('pageerror', e => errors.push('page: ' + e.message));
  page.on('request', r => waterfall.push({ url: r.url(), t: Date.now() }));
  page.on('response', r => {
    const w = waterfall.findLast(x => x.url === r.url() && x.status === undefined);
    if (w) { w.status = r.status(); w.ms = Date.now() - w.t; }
  });

  // --- 1. Anonymous first paint ------------------------------------------
  step('open app (anonymous)');
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('#cops_login_username', { timeout: 30000 });
  const loginVisibleMs = await page.evaluate(() => {
    performance.mark('cops_login_visible');
    const nav = performance.getEntriesByType('navigation')[0];
    return nav ? Math.round(nav.responseEnd) : -1;
  });
  check('login shell visible', true, `nav responseEnd=${loginVisibleMs}ms`);
  await page.screenshot({ path: path.join(OUT, 'login-landing-01-login.png') });

  // --- 2. Submit -> pending state -> authenticated shell ------------------
  step('submit credentials');
  await page.fill('#cops_login_username', USER);
  await page.fill('#cops_login_password', PASS);
  await page.click('#cops_login_btn');
  // Immediate pending state: button disabled + label swapped before the
  // server round-trip completes.
  const pending = await page.evaluate(() => {
    const b = document.getElementById('cops_login_btn');
    return b && (b.disabled || /signing in/i.test(b.textContent || ''));
  });
  check('login submit enters pending state immediately', pending);

  await page.waitForSelector('.cops-appbar, #cops_appbar, header',
                             { timeout: 30000 });
  await page.waitForFunction(
    () => !document.getElementById('cops_login_username'), { timeout: 30000 });
  check('authenticated shell replaced login', true);
  await page.screenshot({ path: path.join(OUT, 'login-landing-02-shell.png') });

  // --- 3. Racks landing ---------------------------------------------------
  step('racks landing');
  await page.waitForSelector('#main_nav .active, .navbar .active',
                             { timeout: 15000 }).catch(() => {});
  const activeTab = await page.evaluate(() => {
    const a = document.querySelector('#main_nav .active a, .nav-tabs .active a');
    return a ? a.textContent.trim() : '';
  });
  check('RACKS is the active tab', /rack/i.test(activeTab), `active="${activeTab}"`);

  // Skeleton or summary must render quickly; then rack cards hydrate.
  await page.waitForSelector(
    '.cops-racks-skeleton, .cops-racks-kpi-strip *, .cops-rack-wrap',
    { timeout: 30000 });
  check('racks skeleton/summary rendered', true);
  await page.waitForSelector('.cops-rack-wrap, .cops-rack',
                             { timeout: 60000 });
  check('first rack cards painted', true);
  await page.screenshot({ path: path.join(OUT, 'login-landing-03-racks.png') });

  // --- 3b. Session restore: reload must skip the login form ---------------
  step('reload — session restore fast path');
  await page.evaluate(() => performance.mark('cops_restore_nav'));
  const restoreT0 = Date.now();
  const restored = await Promise.race([
    page.reload({ waitUntil: 'domcontentloaded' }).then(() => 'nav'),
    new Promise(r => setTimeout(() => r('timeout'), 30000))
  ]);
  if (restored !== 'nav') throw new Error('reload did not complete');
  await page.waitForSelector('.cops-appbar, #cops_appbar, header, #cops_login_username',
                             { timeout: 30000 });
  const restoreMs = Date.now() - restoreT0;
  const landedOn = await page.evaluate(() =>
    document.getElementById('cops_login_username') ? 'login' : 'shell');
  check('restored session lands on shell (no login form)', landedOn === 'shell',
        `landed=${landedOn}`);
  check('restored shell within budget', restoreMs <= BUDGET.restore_ms,
        `${restoreMs}ms vs ${BUDGET.restore_ms}ms`);
  await page.waitForSelector('.cops-rack-wrap, .cops-rack, .cops-racks-skeleton, .cops-racks-kpi-strip *',
                             { timeout: 60000 });
  check('restored session rehydrates racks landing', true);

  // --- 4. Marks + waterfall -----------------------------------------------
  const marks = await page.evaluate(() =>
    performance.getEntriesByType('mark').map(m => ({ name: m.name, t: Math.round(m.startTime) })));
  const perfPath = path.join(OUT, 'login-landing-perf.json');
  fs.writeFileSync(perfPath, JSON.stringify({
    marks, waterfall,
    errors, quirks
  }, null, 2));
  console.log('[perf] marks: ' + marks.map(m => `${m.name}@${m.t}ms`).join(', '));
  const assetReqs = waterfall.filter(w => /\.(css|js|svg|png)(\?|$)/.test(w.url));
  console.log(`[perf] ${waterfall.length} requests, ${assetReqs.length} static assets`);
  fs.writeFileSync(path.join(OUT, 'login-landing-waterfall.json'),
                   JSON.stringify(waterfall, null, 2));

  // Budget regressions — the marks are relative to the SECOND navigation
  // (restore), which is the slow path that used to stall past 11s.
  const markAt = n => { const m = marks.find(x => x.name === n); return m ? m.t : -1; };
  const shellAt = markAt('cops_authenticated_shell');
  const rackAt = markAt('cops_first_rack_paint');
  check('authenticated shell within budget', shellAt > 0 && shellAt <= BUDGET.shell_ms,
        `${shellAt}ms vs ${BUDGET.shell_ms}ms`);
  check('first rack paint within budget', rackAt > 0 && rackAt <= BUDGET.rack_ms,
        `${rackAt}ms vs ${BUDGET.rack_ms}ms`);

  check('no console/page errors', errors.length === 0,
        errors.slice(0, 3).join(' | '));

  await browser.close();
  const failed = results.filter(r => !r.ok);
  console.log(`\n${results.length - failed.length}/${results.length} checks passed`);
  process.exit(failed.length || errors.length ? 1 : 0);
})().catch(e => { console.error('driver error:', e); process.exit(2); });
