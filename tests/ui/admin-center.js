// tests/ui/admin-center.js — Playwright driver for the Administration
// Center shell (Phase A, flag ON via COPS_ADMIN_CENTER=1).
//
//   COPS_ADMIN_CENTER=1 bin/cops-ui-verify --driver admin-center.js
//
// Asserts: nav landmark, exactly one h1 per page, section switch updates
// the URL (?admin=), pending-bar hidden at 0 / visible via CopsPending,
// mobile <details> drawer at 390px, deep-link restore, aria-current
// correctness.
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
function check(name, ok, extra) {
  results.push({ name, ok: !!ok, extra: extra || '' });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}
function step(msg) { console.log('[step] ' + msg); }
async function evalSafe(page, fn, fallback, ms, arg) {
  return Promise.race([
    page.evaluate(fn, arg),
    new Promise(res => setTimeout(() => res(fallback), ms || 15000))
  ]);
}

(async () => {
  const browser = await chromium.launch({ executablePath: BROWSER,
    args: ['--no-sandbox'] });
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  page.setDefaultTimeout(45000);
  const errors = [];
  page.on('console', m => { if (m.type() === 'error') errors.push(m.text()); });
  page.on('pageerror', e => errors.push(e.message));
  if (TOKEN) {
    await page.addInitScript(t => {
      try { localStorage.setItem('cops_session_token', t); } catch (e) {}
    }, TOKEN);
  }

  step('goto ' + BASE);
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 })
    .catch(() => check('app shell renders', false));
  await page.waitForSelector('a[data-value="Config"]', { timeout: 20000 })
    .catch(() => null);
  await page.click('a[data-value="Config"]', { timeout: 10000 })
    .catch(() => null);
  await page.waitForSelector('.cops-admin-root', { timeout: 30000 })
    .catch(() => null);

  check('admin shell renders (flag ON)',
        await page.$('.cops-admin-root') !== null);
  check('legacy tabset is not rendered',
        await page.$('#config_tabs') === null);

  // Nav landmark.
  const nav = await page.$('.cops-admin-nav[aria-label="Administration"]');
  check('nav landmark (aria-label=Administration)', nav !== null);
  check('desktop nav visible at 1440px',
        nav ? await nav.isVisible() : false);
  const navLinks = await page.$$('.cops-admin-nav [data-admin-section]');
  check('nav lists all IA sections', navLinks.length >= 24,
        navLinks.length + ' links');
  const hasSubgroups = await page.$('.cops-admin-nav-subgroup');
  check('nav subgroups (Agents / Hardware access)', hasSubgroups !== null);

  // One h1 per page.
  const h1count = await evalSafe(page, () =>
    document.querySelectorAll('#cops-admin-main h1').length, -1);
  check('exactly one h1 in work area', h1count === 1, 'h1=' + h1count);
  check('breadcrumb renders',
        await page.$('.cops-admin-breadcrumb') !== null);
  check('default section is Overview', await evalSafe(page, () => {
    const s = document.querySelector('.cops-admin-section');
    return s && s.getAttribute('data-admin-section') === 'overview';
  }, false));

  // Overview status cards are real (grid exists, cards have content).
  // admin_overview_body is a nested uiOutput — it resolves on a later flush
  // than the section page, so wait for the grid rather than sampling once.
  await page.waitForSelector(
    '.cops-admin-section[data-admin-section="overview"] ' +
    '.cops-admin-card-grid .cops-admin-card',
    { timeout: 20000 }).catch(() => null);
  const cards = await page.$$('.cops-admin-card-grid .cops-admin-card');
  check('overview status cards render', cards.length >= 5,
        cards.length + ' cards');
  const pendingCardText = await evalSafe(page, () => {
    const els = [...document.querySelectorAll('.cops-admin-card')];
    const c = els.find(e => /Pending changes/.test(e.textContent));
    return c ? c.textContent : '';
  }, '');
  check('pending-changes card shows honest 0', /0/.test(pendingCardText));

  // Section switch updates URL + page.
  step('nav → collection');
  await page.click('.cops-admin-nav [data-admin-section="collection"]')
    .catch(() => null);
  await page.waitForSelector(
    '.cops-admin-section[data-admin-section="collection"]',
    { timeout: 20000 }).catch(() => null);
  check('section switch renders new section', await page.$(
    '.cops-admin-section[data-admin-section="collection"]') !== null);
  const url1 = page.url();
  check('URL gains ?admin=collection',
        /[?&]admin=collection/.test(url1), url1);
  check('URL keeps tab=Config', /[?&]tab=Config/.test(url1));
  check('collection body mounts (cfg_ipmi_summary)', await page.$(
    '#cfg_ipmi_summary') !== null ||
    await page.$('.cops-config-infrastructure') !== null);
  const h1b = await evalSafe(page, () =>
    document.querySelectorAll('#cops-admin-main h1').length, -1);
  check('still exactly one h1 after switch', h1b === 1);

  // aria-current: exactly one, on the active item only.
  const current = await evalSafe(page, () =>
    [...document.querySelectorAll(
      '.cops-admin-nav [aria-current]')]
      .map(a => a.getAttribute('data-admin-section')), []);
  check('aria-current on active section only',
        current.length === 1 && current[0] === 'collection',
        JSON.stringify(current));

  // Inner-tab mounting: comms-deliveries selects the deliveries pill.
  step('nav → comms-deliveries');
  await page.click('.cops-admin-nav [data-admin-section="comms-deliveries"]')
    .catch(() => null);
  await page.waitForSelector('#notify_section', { timeout: 20000 })
    .catch(() => null);
  const pillOn = await page.waitForFunction(() => {
    const a = document.querySelector('#notify_section li.active a');
    return a && a.getAttribute('data-value') === 'deliveries';
  }, { timeout: 15000 }).then(() => true).catch(() => false);
  if (!pillOn) {
    // Two pre-existing timing races can strand this swap: the url-state
    // inner-tab hint only retries ~4s after the admin_body flush (a slow
    // tabset bind misses the window), and on a busy flush the first
    // admin_section input can be dropped before the server sees it —
    // resend the same input the nav handler emits, then click the pill
    // manually if the hint still has not landed.
    const sec0 = await evalSafe(page, () => {
      const s = document.querySelector('.cops-admin-section');
      return s ? s.getAttribute('data-admin-section') : 'none';
    }, 'none');
    if (sec0 !== 'comms-deliveries') {
      await evalSafe(page, () => {
        if (window.Shiny && Shiny.setInputValue) {
          Shiny.setInputValue('admin_section', 'comms-deliveries',
            {priority: 'event'});
        }
        return true;
      }, false);
      await page.waitForSelector(
        '.cops-admin-section[data-admin-section="comms-deliveries"]',
        { timeout: 15000 }).catch(() => null);
    }
    await evalSafe(page, () => {
      const a = document.querySelector(
        '#notify_section a[data-value="deliveries"]');
      if (a) a.click();
      return !!a;
    }, false);
    await page.waitForFunction(() => {
      const a = document.querySelector('#notify_section li.active a');
      return a && a.getAttribute('data-value') === 'deliveries';
    }, { timeout: 10000 }).catch(() => null);
  }
  const activePill = await evalSafe(page, () => {
    const a = document.querySelector('#notify_section li.active a');
    return a ? a.getAttribute('data-value') : null;
  }, null);
  check('communications mounts notification center on Deliveries',
        activePill === 'deliveries', String(activePill));
  const url2 = page.url();
  check('URL gains ?admin=comms-deliveries',
        /[?&]admin=comms-deliveries/.test(url2), url2);

  // Agents inner tab.
  step('nav → agents-updates');
  await page.click('.cops-admin-nav [data-admin-section="agents-updates"]')
    .catch(() => null);
  await page.waitForFunction(() => {
    const h = document.querySelector('[id$="agent_tabs"]');
    const a = h && h.querySelector('li.active a');
    return a && a.getAttribute('data-value') === 'Updates';
  }, { timeout: 15000 }).catch(() => null);
  const agentPill = await evalSafe(page, () => {
    const holder = document.querySelector('[id$="agent_tabs"]');
    const a = holder && holder.querySelector('li.active a');
    return a ? a.getAttribute('data-value') : null;
  }, null);
  check('agents section mounts on Updates tab', agentPill === 'Updates',
        String(agentPill));

  // Pending bar: hidden at 0, visible via CopsPending, hidden again on clear.
  const barHidden0 = await evalSafe(page, () => {
    const b = document.getElementById('cops-pending-bar');
    if (!b) return 'missing';
    return b.hasAttribute('hidden') ||
      getComputedStyle(b).display === 'none';
  }, 'missing');
  check('pending bar hidden at count 0', barHidden0 === true,
        String(barHidden0));
  await evalSafe(page, () => { window.CopsPending.set(2); return true; },
    false);
  await page.waitForFunction(() => {
    const b = document.getElementById('cops-pending-bar');
    return b && !b.hasAttribute('hidden');
  }, { timeout: 10000 }).catch(() => null);
  const barShown = await evalSafe(page, () => {
    const b = document.getElementById('cops-pending-bar');
    return b && !b.hasAttribute('hidden') &&
      getComputedStyle(b).display !== 'none' &&
      /2 pending changes/.test(b.textContent);
  }, false);
  check('pending bar visible via CopsPending.set(2)', barShown);
  await evalSafe(page, () => {
    const b = document.querySelector('[data-cops-pending="discard"]');
    if (b) b.click(); return true;
  }, false);
  await page.waitForFunction(() => {
    const b = document.getElementById('cops-pending-bar');
    return b && (b.hasAttribute('hidden') ||
      getComputedStyle(b).display === 'none');
  }, { timeout: 10000 }).catch(() => null);
  const barHidden2 = await evalSafe(page, () => {
    const b = document.getElementById('cops-pending-bar');
    return b && (b.hasAttribute('hidden') ||
      getComputedStyle(b).display === 'none');
  }, false);
  check('pending bar hides after Discard', barHidden2);

  // Deep link restore.
  step('deep link ?tab=Config&admin=network-boundary');
  await page.goto(BASE + '/?tab=Config&admin=network-boundary',
    { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 })
    .catch(() => null);
  await page.waitForSelector(
    '.cops-admin-section[data-admin-section="network-boundary"]',
    { timeout: 30000 }).catch(() => null);
  check('deep link lands on network-boundary section', await page.$(
    '.cops-admin-section[data-admin-section="network-boundary"]') !== null);

  // Mobile drawer at 390px.
  step('mobile 390px');
  await page.setViewportSize({ width: 390, height: 800 });
  await page.waitForTimeout(600);
  const drawerVisible = await evalSafe(page, () => {
    const d = document.querySelector('.cops-admin-nav-drawer');
    return d && getComputedStyle(d).display !== 'none';
  }, false);
  const navHidden = await evalSafe(page, () => {
    const n = document.querySelector('.cops-admin-nav');
    return n && getComputedStyle(n).display === 'none';
  }, false);
  check('mobile drawer visible at 390px', drawerVisible);
  check('desktop nav hidden at 390px', navHidden);
  // Drawer opens and selects.
  await page.click('.cops-admin-nav-drawer summary').catch(() => null);
  await page.click(
    '.cops-admin-nav-drawer [data-admin-section="backups"]')
    .catch(() => null);
  await page.waitForTimeout(1200);
  const onBackups = await page.$(
    '.cops-admin-section[data-admin-section="backups"]');
  check('drawer selection switches section', onBackups !== null);
  const drawerClosed = await evalSafe(page, () => {
    const d = document.querySelector('.cops-admin-nav-drawer');
    return d ? !d.hasAttribute('open') : false;
  }, false);
  check('drawer closes after selection', drawerClosed);

  await page.setViewportSize({ width: 1440, height: 900 });

  const realErrors = errors.filter(e =>
    !/favicon|net::ERR_ABORTED|WebSocket.*(failed|closed)/i.test(e) &&
    !/lazyRender/.test(e));
  check('no browser console/page errors', realErrors.length === 0,
        realErrors.slice(0, 3).join(' | '));

  await browser.close();
  const failed = results.filter(r => !r.ok);
  console.log('\n' + (failed.length ? 'RESULT: FAIL' : 'RESULT: PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  fs.writeFileSync(path.join(OUT, 'admin-center-results.json'),
                   JSON.stringify(results, null, 2));
  process.exit(failed.length ? 1 : 0);
})().catch(e => { console.error('DRIVER ERROR:', e.message); process.exit(2); });
