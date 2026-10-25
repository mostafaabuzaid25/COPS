// Reports-retirement driver — focused fixture checks for the retired
// main-nav REPORTS tab (run via `bin/cops-ui-verify --driver
// reports-retirement.js`).  Covers: nav/a11y removal, ?tab=Reports
// redirect, migrated workspace render, Back/Forward, zero errors.
//
//   node tests/ui/reports-retirement.js <base_url> <token> [results_dir]
const path = require('path');
const fs = require('fs');

let chromium;
try { chromium = require('playwright').chromium; }
catch (e) { chromium = require('playwright-core').chromium; }

const BASE = process.argv[2];
const TOKEN = process.argv[3] || '';
const OUT = process.argv[4] || 'tests/ui/results';
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';

const results = [];
const errors = [];
function check(name, ok, extra) {
  results.push({ name, ok: !!ok, extra: extra || '' });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}
async function evalSafe(page, fn, fallback, timeout) {
  try {
    return await Promise.race([
      page.evaluate(fn),
      new Promise(r => setTimeout(() => r(fallback), timeout || 8000))
    ]);
  } catch (e) { return fallback; }
}
async function appReady(page) {
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 })
    .catch(() => null);
  await page.waitForSelector('#main_nav a[data-value]',
    { timeout: 30000 }).catch(() => null);
}

(async () => {
  fs.mkdirSync(OUT, { recursive: true });
  const browser = await chromium.launch({
    executablePath: BROWSER,
    args: ['--no-sandbox', '--disable-dev-shm-usage']
  });
  const page = await browser.newPage();
  page.on('console', m => { if (m.type() === 'error') errors.push('console: ' + m.text()); });
  page.on('pageerror', e => errors.push('page: ' + e.message));
  await page.addInitScript(t => {
    try { localStorage.setItem('cops_session_token', t); } catch (e) {}
  }, TOKEN);

  const baseNoSlash = BASE.replace(/\/+$/, '');

  // 1. App shell + nav surfaces: the retired tab is gone everywhere.
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await appReady(page);
  const navGone = await evalSafe(page, () => ({
    tab: !!document.querySelector('#main_nav a[data-value="Reports"]'),
    menu: !!document.querySelector('.cops-nav-menu-list a[data-nav-value="Reports"]'),
    tabs: document.querySelectorAll('#main_nav a[data-value]').length
  }), { tab: true, menu: true, tabs: 0 }, 10000);
  check('REPORTS removed from main navigation tabset', !navGone.tab,
        'nav tabs=' + navGone.tabs);
  check('Reports removed from nav menu / a11y tree', !navGone.menu);

  // 2. Old ?tab=Reports URLs rewrite in-place to Config → Reports.
  await page.goto(baseNoSlash + '/?tab=Racks', { waitUntil: 'domcontentloaded' });
  await appReady(page);
  await page.goto(baseNoSlash + '/?tab=Reports', { waitUntil: 'domcontentloaded' });
  let redir = '';
  for (let i = 0; i < 30 && !/section=Reports/.test(redir); i++) {
    await page.waitForTimeout(400);
    redir = await evalSafe(page, () => window.location.search, '', 5000);
  }
  check('old ?tab=Reports URL redirects to Config → Reports',
        /tab=Config/.test(redir) && /section=Reports/.test(redir), redir);

  // 3. The migrated workspace mounts (legacy config tab or admin section).
  let rep = { active: false, cards: 0, regen: false };
  for (let i = 0; i < 40 && !rep.active; i++) {
    await page.waitForTimeout(700);
    rep = await evalSafe(page, () => {
      const legacy = document.querySelector(
        '#config_tabs li.active a[data-value="Reports"]');
      const admin = document.querySelector(
        '.cops-admin-section[data-admin-section="reports"]');
      return {
        active: !!(legacy || admin),
        cards: document.querySelectorAll('.cops-report-card').length,
        regen: !!document.getElementById('regenerate_reports')
      };
    }, rep, 8000);
  }
  check('Reports section activated under Config', rep.active);
  // The body is a renderUI — it binds a cycle after the tab activates.
  for (let i = 0; i < 40 && rep.cards !== 2; i++) {
    await page.waitForTimeout(700);
    rep = await evalSafe(page, () => ({
      active: true,
      cards: document.querySelectorAll('.cops-report-card').length,
      regen: !!document.getElementById('regenerate_reports')
    }), rep, 8000);
  }
  check('migrated report cards render', rep.cards === 2, 'cards=' + rep.cards);
  check('regenerate control preserved in migrated workspace', rep.regen);
  await page.screenshot({ path: path.join(OUT, 'reports-retired-redirect.png'),
    timeout: 15000 }).catch(() => null);

  // 4. Back/Forward walk the rewritten history without dead panes.
  await page.goBack({ waitUntil: 'domcontentloaded' });
  let back = { tab: '', url: '' };
  for (let i = 0; i < 30 && back.tab !== 'Racks'; i++) {
    await page.waitForTimeout(700);
    back = await evalSafe(page, () => {
      const a = document.querySelector('#main_nav li.active a');
      return { tab: a ? a.getAttribute('data-value') : '',
               url: window.location.search };
    }, back, 8000);
  }
  check('Back from redirect lands on the previous tab',
        back.tab === 'Racks', JSON.stringify(back));
  await page.goForward({ waitUntil: 'domcontentloaded' });
  let fwd = { tab: '', url: '' };
  for (let i = 0; i < 40 && fwd.tab !== 'Config'; i++) {
    await page.waitForTimeout(700);
    fwd = await evalSafe(page, () => {
      const a = document.querySelector('#main_nav li.active a');
      return { tab: a ? a.getAttribute('data-value') : '',
               url: window.location.search };
    }, fwd, 8000);
  }
  check('Forward returns to Config with Reports section state',
        fwd.tab === 'Config' && /section=Reports/.test(fwd.url),
        JSON.stringify(fwd));

  // 5. Mobile-width nav: menu has no Reports and no horizontal overflow.
  await page.setViewportSize({ width: 420, height: 900 });
  await page.waitForTimeout(800);
  const mob = await evalSafe(page, () => ({
    menuReports: !!document.querySelector(
      '.cops-nav-menu-list a[data-nav-value="Reports"]'),
    overflow: document.documentElement.scrollWidth > window.innerWidth + 1
  }), { menuReports: true, overflow: true }, 8000);
  check('mobile nav menu has no Reports entry', !mob.menuReports);
  check('no horizontal overflow at 420px', !mob.overflow);

  const realErrors = errors.filter(e =>
    !/favicon|net::ERR_ABORTED|WebSocket.*(failed|closed)/i.test(e));
  check('no browser console/page errors', realErrors.length === 0,
        realErrors.slice(0, 3).join(' | '));

  await browser.close();
  const failed = results.filter(r => !r.ok);
  console.log('\n' + (failed.length ? 'RESULT: FAIL' : 'RESULT: PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  fs.writeFileSync(path.join(OUT, 'reports-retirement-results.json'),
                   JSON.stringify(results, null, 2));
  process.exit(failed.length ? 1 : 0);
})().catch(e => { console.error('DRIVER ERROR:', e.message); process.exit(2); });
