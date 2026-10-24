// workloads-overview — focused driver for the merged Overview tab.
//
//   node tests/ui/workloads-overview.js <base_url> <token> [results_dir]
//
// Verifies the Resource Usage tab removal, descriptive per-node stat
// cards (no line graphs), the usage + violator leaderboards, the window
// selector, and 375px overflow.  Run via bin/cops-ui-verify --driver
// workloads-overview.js (fixture mode only).
const path = require('path');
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
function step(msg) { console.log('[step ' + new Date().toISOString().substr(11, 8) + '] ' + msg); }
async function evalSafe(page, fn, fallback, ms, arg) {
  return Promise.race([
    page.evaluate(fn, arg),
    new Promise(res => setTimeout(() => res(fallback), ms || 15000))
  ]);
}
function setSelectize(page, id, value) {
  return evalSafe(page, a => {
    const sel = document.getElementById(a.id);
    if (!sel) return 'no-el';
    if (sel.selectize) { sel.selectize.setValue(a.v); return 'selectize'; }
    sel.value = a.v;
    sel.dispatchEvent(new Event('change', { bubbles: true }));
    return 'native';
  }, 'err', 10000, { id, v: value });
}
async function noHorizontalOverflow(page) {
  const over = await evalSafe(page, () => {
    const de = document.documentElement;
    return de.scrollWidth > de.clientWidth + 1;
  }, null);
  return over === false;
}

(async () => {
  const browser = await chromium.launch({
    executablePath: BROWSER,
    args: ['--no-sandbox', '--disable-dev-shm-usage']
  });
  const page = await browser.newPage({ viewport: { width: 1280, height: 900 } });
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

  step('goto ' + BASE);
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 })
    .catch(() => check('app shell renders', false));
  await page.waitForTimeout(2000);

  step('nav → Workloads');
  await page.click('a[data-value="Workloads"]', { timeout: 15000 })
    .catch(e => check('open Workloads tab', false, e.message));
  const wlReady = await page.waitForSelector(
    '.cops-workload [id*="workload_overview_body"]', { timeout: 30000 })
    .then(() => true).catch(() => false);
  check('workloads workspace renders', wlReady);

  // --- Resource Usage tab removed ------------------------------------------
  const tabVals = await evalSafe(page, () =>
    [...document.querySelectorAll('.cops-workload a[data-value]')]
      .map(a => a.getAttribute('data-value')), []);
  check('Resource Usage tab removed',
        !tabVals.includes('trends'), JSON.stringify(tabVals));
  check('expected tabs present',
        ['overview', 'users', 'processes', 'violations', 'policies']
          .every(v => tabVals.includes(v)), JSON.stringify(tabVals));

  // --- Overview: KPIs + window selector --------------------------------------
  await page.waitForSelector(
    '.cops-workload .cops-ds-kpi-grid', { timeout: 20000 }).catch(() => null);
  const winSel = await evalSafe(page, () => {
    const s = document.querySelector(
      'select[id*="workload_overview_hours"]');
    return s ? s.id : '';
  }, '');
  check('window selector present', /workload_overview_hours$/.test(winSel),
        winSel);

  // --- Node cards: descriptive stats, no line graphs -------------------------
  await page.waitForSelector('.cops-workload-node-card',
    { timeout: 20000 }).catch(() => null);
  const cardProbe = await evalSafe(page, () => {
    const cards = [...document.querySelectorAll('.cops-workload-node-card')];
    return {
      n: cards.length,
      charts: cards.reduce((a, c) =>
        a + c.querySelectorAll('.cops-node-history-chart, svg').length, 0),
      stats: cards.reduce((a, c) =>
        a + c.querySelectorAll('.cops-workload-node-stats').length, 0),
      text: cards.map(c => c.innerText.replace(/\n/g, '|')).join(' ~ ')
    };
  }, null);
  check('node cards render', !!cardProbe && cardProbe.n > 0,
        cardProbe ? String(cardProbe.n) : 'none');
  check('node cards carry descriptive stats',
        !!cardProbe && cardProbe.stats === cardProbe.n,
        cardProbe ? `stats=${cardProbe.stats}/${cardProbe.n}` : '');
  check('node cards contain no line graphs',
        !!cardProbe && cardProbe.charts === 0,
        cardProbe ? `charts=${cardProbe.charts}` : '');
  check('node cards show Load now + window avg/peak',
        !!cardProbe && /Load now/.test(cardProbe.text) &&
        /Avg load/.test(cardProbe.text) && /Peak load/.test(cardProbe.text),
        cardProbe ? cardProbe.text.slice(0, 200) : '');

  // --- Leaderboards: usage + violators ---------------------------------------
  const wlText = await evalSafe(page, () =>
    (document.querySelector('.cops-workload') || {}).innerText || '', '');
  check('Top users by CPU card', /Top users by CPU/i.test(wlText));
  check('Top users by RSS card', /Top users by RSS/i.test(wlText));
  check('Top violators frequency card',
        /Top violators.*frequency/i.test(wlText));
  check('Top violators wall time card',
        /Top violators.*wall time/i.test(wlText));
  // Seeded findings: alice=2 findings, carol=1 — alice must top frequency.
  const freqTxt = await evalSafe(page, () => {
    const cards = [...document.querySelectorAll('.cops-workload .cops-ds-card, .cops-workload .card')];
    const f = cards.find(c => /Top violators.*frequency/i.test(c.innerText));
    return f ? f.innerText : '';
  }, '');
  check('frequency leaderboard ranks alice first',
        /alice|uid:1005/.test(freqTxt) && /2\s*violations?/.test(freqTxt),
        freqTxt.replace(/\n/g, ' | ').slice(0, 160));
  const wallTxt = await evalSafe(page, () => {
    const cards = [...document.querySelectorAll('.cops-workload .cops-ds-card, .cops-workload .card')];
    const f = cards.find(c => /Top violators.*wall time/i.test(c.innerText));
    return f ? f.innerText : '';
  }, '');
  check('wall-time leaderboard shows durations',
        /\d+[smh]/.test(wallTxt) && /alice|uid:1005|carol|uid:1007/.test(wallTxt),
        wallTxt.replace(/\n/g, ' | ').slice(0, 160));
  await page.screenshot({ path: path.join(OUT, 'workloads-overview-merged.png'),
    timeout: 15000 }).catch(() => null);

  // --- Window selector drives the stat window --------------------------------
  await setSelectize(page, winSel, '6');
  await page.waitForTimeout(2500);
  const cardTxt6h = await evalSafe(page, () => {
    const c = document.querySelector('.cops-workload-node-card');
    return c ? c.innerText : '';
  }, '');
  check('window switch relabels stat window (6h)',
        /\(6h\)/.test(cardTxt6h), cardTxt6h.replace(/\n/g, ' | ').slice(0, 160));
  await setSelectize(page, winSel, '24');

  // --- Responsive -------------------------------------------------------------
  await page.setViewportSize({ width: 375, height: 800 }).catch(() => null);
  await page.waitForTimeout(600);
  check('no horizontal overflow (Workloads, 375px)',
        await noHorizontalOverflow(page));
  await page.setViewportSize({ width: 1280, height: 900 }).catch(() => null);

  check('no page errors', errors.length === 0, errors.slice(0, 3).join(' | '));
  await browser.close();
  const failed = results.filter(r => !r.ok);
  console.log(`\n${results.length - failed.length}/${results.length} checks passed`);
  process.exit(failed.length ? 1 : 0);
})().catch(e => { console.log('DRIVER ERROR: ' + (e && e.stack || e)); process.exit(2); });
