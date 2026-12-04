// cops-ui-verify driver — reproduce the Commission crash via the REAL
// discovered-switch pick path (the one the user clicked):
//   open commission modal -> search "kh01" -> click .cops-commission-pick
//   [data-switch] -> COMMISSION -> report disconnect/busy/error evidence.
//   node tests/ui/commission-pick-crash.js <base_url> <token> [results_dir]
const path = require('path');
let chromium;
try { chromium = require('playwright').chromium; }
catch (e) { chromium = require('playwright-core').chromium; }

const BASE = process.argv[2];
const TOKEN = process.argv[3] || '';
const OUT = process.argv[4] || 'tests/ui/results';
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';

const results = [];
const browserErrors = [];
function check(name, ok, extra) {
  results.push({ name, ok: !!ok, extra: extra || '' });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}
function step(m) { console.log('[step] ' + m); }

(async () => {
  const browser = await chromium.launch({
    executablePath: BROWSER,
    args: ['--no-sandbox', '--disable-dev-shm-usage']
  });
  const page = await browser.newPage({ viewport: { width: 1600, height: 1000 } });
  page.setDefaultTimeout(45000);
  page.on('console', m => {
    if (m.type() === 'error')
      browserErrors.push(m.text() + ' @ ' + (m.location() ? m.location().url : ''));
  });
  page.on('pageerror', e => browserErrors.push('PAGEERROR: ' + e.message));
  if (TOKEN) {
    await page.addInitScript(t => {
      try { localStorage.setItem('cops_session_token', t); } catch (e) {}
    }, TOKEN);
  }

  step('goto ' + BASE);
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 }).catch(() => null);
  await page.waitForTimeout(2000);
  check('app shell renders', await page.$('.cops-refresh-badge') !== null);

  step('nav → Racks');
  await page.locator('#main_nav a[data-value="Racks"], a[data-value="Racks"]').first()
    .click({ timeout: 30000 }).catch(() => null);
  await page.waitForSelector('.cops-slot-empty', { timeout: 60000 }).catch(() => null);
  check('rack layout rendered with empty slots',
        await page.$('.cops-slot-empty') !== null);

  let slotSel = '.cops-slot-empty[data-cops-value="KH01|42|1"]';
  if (!(await page.$(slotSel))) slotSel = '.cops-slot-empty';
  const payload = await page.$eval(slotSel,
    el => el.getAttribute('data-cops-value')).catch(() => '');
  check('commission slot found', !!payload, payload);
  step('open commission modal via ' + payload);
  await page.click(slotSel).catch(e => { throw new Error('slot click: ' + e.message); });
  await page.waitForSelector('#commission_base', { timeout: 30000 }).catch(() => null);
  check('commission modal opened', await page.$('#commission_base') !== null);
  if (!(await page.$('#commission_base'))) {
    await browser.close();
    process.exit(2);
  }

  // The user's real path: search for the discovered switch, click its pick.
  step('search kh01 for discovered switches');
  await page.fill('#commission_row_search', 'kh01');
  await page.waitForSelector('.cops-commission-pick[data-switch="1"]',
    { timeout: 15000 }).catch(() => null);
  const pickCount = await page.$$eval(
    '.cops-commission-pick[data-switch="1"]', els => els.length).catch(() => 0);
  if (pickCount === 0) {
    const dump = await page.evaluate(() => ({
      searchVal: document.getElementById('commission_row_search')
        ? document.getElementById('commission_row_search').value : 'NO-EL',
      pickHtml: document.getElementById('commission_row_pick')
        ? document.getElementById('commission_row_pick').innerHTML.slice(0, 1500) : 'NO-EL',
      allPicks: document.querySelectorAll('.cops-commission-pick').length
    }));
    console.log('[dom-dump] ' + JSON.stringify(dump, null, 1));
  }
  check('discovered-switch picks rendered', pickCount > 0,
        'picks=' + pickCount);

  const pickSel = '.cops-commission-pick[data-switch="1"][data-host="hpcc-kh01-msn2201"]';
  const hasPick = await page.$(pickSel);
  step('click switch pick for hpcc-kh01-msn2201');
  if (hasPick) {
    await page.click(pickSel);
  } else {
    await page.click('.cops-commission-pick[data-switch="1"]');
  }
  await page.waitForTimeout(1500);

  const after = await page.evaluate(() => ({
    base: document.getElementById('commission_base')
      ? document.getElementById('commission_base').value : '',
    profile: document.getElementById('commission_profile')
      ? document.getElementById('commission_profile').value : '',
    modalOpen: !!(document.querySelector('#commission_base')
      && document.querySelector('#commission_base').offsetParent !== null),
    disc: !!(document.getElementById('shiny-disconnected-overlay')
      && getComputedStyle(document.getElementById('shiny-disconnected-overlay'))
        .display !== 'none')
  }));
  console.log('[after-pick] ' + JSON.stringify(after));
  check('pick filled hostname field', after.base.length > 0,
        'base="' + after.base + '"');
  check('session alive after pick', !after.disc);

  step('click COMMISSION');
  await page.click('#commission_run');
  await page.waitForTimeout(8000);

  const state = await page.evaluate(() => {
    const disc = document.getElementById('shiny-disconnected-overlay');
    const grey = document.querySelector('.ss-grayed-out, .shiny-busy');
    const modal = document.querySelector('#commission_base');
    const notif = Array.from(document.querySelectorAll('.shiny-notification'))
      .map(n => n.textContent.trim()).slice(0, 4);
    const err = document.querySelector('.cops-commission-error');
    return {
      disconnected: !!(disc && getComputedStyle(disc).display !== 'none'),
      greyed: !!grey,
      modalOpen: !!(modal && modal.offsetParent !== null),
      notifications: notif,
      fieldError: err ? err.textContent.trim() : '',
      ws: (window.Shiny && Shiny.shinyapp && Shiny.shinyapp.$socket)
        ? Shiny.shinyapp.$socket.readyState : -1,
      busyIds: (window.CopsActionBusy && CopsActionBusy.pending)
        ? Object.keys(CopsActionBusy.pending) : []
    };
  });
  console.log('[state] ' + JSON.stringify(state, null, 1));

  check('session NOT disconnected', !state.disconnected && state.ws !== 3,
        'disconnected=' + state.disconnected + ' ws=' + state.ws);
  check('commission result: modal closed with notification OR field error',
        !state.modalOpen || state.fieldError.length > 0 ||
        state.notifications.length > 0,
        'modalOpen=' + state.modalOpen + ' err="' + state.fieldError +
        '" notif=' + JSON.stringify(state.notifications));
  check('no stuck busy control', state.busyIds.length === 0,
        JSON.stringify(state.busyIds));
  check('no browser console/page errors', browserErrors.length === 0,
        browserErrors.slice(0, 3).join(' | '));

  await page.screenshot({ path: path.join(OUT, 'commission-pick.png'), fullPage: false }).catch(() => null);
  await browser.close();

  const failed = results.filter(r => !r.ok);
  console.log('RESULT ' + (failed.length ? 'FAIL' : 'PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  process.exit(failed.length ? 1 : 0);
})().catch(e => { console.error('driver error:', e); process.exit(2); });
