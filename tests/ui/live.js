// cops-ui-verify --live — read-only smoke driver for a RUNNING COPS instance.
//
//   node tests/ui/live.js <base_url> [results_dir]
//
// Auth (never hard-coded, supplied by the operator driving --live):
//   COPS_UI_LIVE_TOKEN   an existing session token (localStorage seeded)
//   COPS_TEST_USER + COPS_TEST_PASSWORD  login form credentials
//
// STRICTLY NON-DESTRUCTIVE: navigate, observe, screenshot.  This driver never
// clicks FETCH DATA, power/drain/reboot/SEL controls, or anything marked
// data-cops-busy="action".  The only delegated input it fires is the
// read-only node_click that opens the node drawer (skill §2 "open node
// drawer" is an allowed live check).
const path = require('path');
const fs = require('fs');

let chromium;
try { chromium = require('playwright').chromium; }
catch (e) { chromium = require('playwright-core').chromium; }

const BASE = process.argv[2];
const OUT = process.argv[3] || 'tests/ui/results';
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';
const TOKEN = process.env.COPS_UI_LIVE_TOKEN || '';
const USER = process.env.COPS_TEST_USER || '';
const PASS = process.env.COPS_TEST_PASSWORD || '';
const NODE = process.env.COPS_UI_LIVE_NODE || '';
if (!NODE) {
  console.error('COPS_UI_LIVE_NODE is required — name the approved node explicitly');
  process.exit(2);
}

const results = [];
function check(name, ok, extra) {
  results.push({ name, ok: !!ok, extra: extra || '' });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}
function step(msg) { console.log('[step ' + new Date().toISOString().substr(11, 8) + '] ' + msg); }

async function noHorizontalOverflow(page) {
  return page.evaluate(() =>
    document.documentElement.scrollWidth <= document.documentElement.clientWidth + 1
  ).catch(() => false);
}

(async () => {
  if (!TOKEN && !(USER && PASS)) {
    console.log('RESULT: UI NOT VERIFIED — --live needs COPS_UI_LIVE_TOKEN or ' +
                'COPS_TEST_USER/COPS_TEST_PASSWORD');
    process.exit(2);
  }
  const launchArgs = ['--no-sandbox'];
  // Internal-CA/self-signed deployments need this to reach the app at all —
  // TLS identity is still the operator's problem, not the smoke driver's.
  if (process.env.COPS_UI_IGNORE_CERT) launchArgs.push('--ignore-certificate-errors');
  const browser = await chromium.launch({ executablePath: BROWSER, args: launchArgs });
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  page.setDefaultTimeout(45000);
  page.setDefaultNavigationTimeout(60000);
  const errors = [];
  page.on('console', m => {
    if (m.type() === 'error')
      errors.push(m.text() + ' @ ' + (m.location() ? m.location().url : ''));
  });
  page.on('pageerror', e => errors.push(e.message));
  if (TOKEN) {
    await page.addInitScript(t => {
      try { localStorage.setItem('cops_session_token', t); } catch (e) {}
    }, TOKEN);
  }

  fs.mkdirSync(OUT, { recursive: true });
  step('goto ' + BASE);
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(3000);

  // Log in via the form only when no session token was supplied.
  if (!TOKEN && USER && PASS) {
    const login = await page.$('#cops_login_username');
    if (login) {
      step('login form present — submitting supplied credentials');
      await page.fill('#cops_login_username', USER);
      await page.fill('#cops_login_password', PASS);
      await page.click('#cops_login_btn');
    }
  }
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 })
    .catch(() => null);
  const badge = await page.$('.cops-refresh-badge');
  check('live app shell renders (refresh badge)', badge !== null);
  if (!badge) {
    await page.screenshot({ path: path.join(OUT, 'live-login.png'), timeout: 15000 })
      .catch(() => null);
    console.log('RESULT: FAIL (0/1) — no badge; auth or app unreachable');
    fs.writeFileSync(path.join(OUT, 'live-results.json'),
                     JSON.stringify(results, null, 2));
    await browser.close();
    process.exit(1);
  }
  const badgeText = await page.evaluate(() =>
    (document.querySelector('.cops-refresh-badge') || {}).innerText || '');
  check('live badge shows a known state',
        /LIVE|SYNC|STUCK|TIME MACHINE/.test(badgeText), badgeText.trim());
  await page.screenshot({ path: path.join(OUT, 'live-dashboard.png'), timeout: 15000 })
    .catch(() => null);

  // Jobs — observe only.
  step('nav → Jobs (read-only)');
  await page.click('a[data-value="Jobs"]').catch(() => null);
  await page.waitForSelector('.cops-jobs-table, .cops-muted', { timeout: 30000 })
    .catch(() => null);
  await page.waitForTimeout(1000);
  check('live Jobs page renders',
        await page.$('.cops-jobs-table, .cops-muted') !== null);
  check('no horizontal overflow (live Jobs)', await noHorizontalOverflow(page));
  await page.screenshot({ path: path.join(OUT, 'live-jobs.png'), timeout: 15000 })
    .catch(() => null);

  // Racks — observe only, then open the safe node drawer read-only.
  step('nav → Racks (read-only)');
  await page.click('a[data-value="Racks"]').catch(() => null);
  await page.waitForSelector('.cops-slot', { timeout: 30000 }).catch(() => null);
  await page.waitForTimeout(1500);
  check('live Racks page renders', await page.$('.cops-slot') !== null);
  check('no horizontal overflow (live Racks)', await noHorizontalOverflow(page));
  await page.screenshot({ path: path.join(OUT, 'live-racks.png'), timeout: 15000 })
    .catch(() => null);

  step('open node drawer for ' + NODE + ' (read-only)');
  const nodeSlot = await page.$(`.cops-slot[data-cops-value="${NODE}"]`);
  if (nodeSlot) {
    await nodeSlot.click().catch(() => null);
    await page.waitForSelector('.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head',
      { timeout: 20000 }).catch(() => null);
    check('live node drawer opens for ' + NODE,
          await page.$('.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head') !== null);
    await page.screenshot({ path: path.join(OUT, 'live-node-drawer.png'), timeout: 15000 })
      .catch(() => null);
    await page.keyboard.press('Escape').catch(() => null);
    await page.waitForTimeout(500);
  } else {
    check('live node drawer opens for ' + NODE, false, 'slot not found');
  }

  const realErrors = errors.filter(e =>
    !/favicon|net::ERR_ABORTED|WebSocket.*(failed|closed)/i.test(e));
  check('no browser console/page errors', realErrors.length === 0,
        realErrors.slice(0, 3).join(' | '));

  await browser.close();
  const failed = results.filter(r => !r.ok);
  console.log('\n' + (failed.length ? 'RESULT: FAIL' : 'RESULT: PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  fs.writeFileSync(path.join(OUT, 'live-results.json'),
                   JSON.stringify(results, null, 2));
  process.exit(failed.length ? 1 : 0);
})().catch(e => { console.error('DRIVER ERROR:', e.message); process.exit(2); });
