// tests/ui/workspace-perf.js — workspace navigation perf driver.
//
//   node tests/ui/workspace-perf.js <base_url> <token> [results_dir]
//
// Restores a session (token in localStorage), waits for the racks landing,
// then navigates each workspace tab measuring click→content latency and
// browser long tasks.  Read-only: clicks navigation only.
//
// Environment:
//   COPS_UI_BROWSER            chromium path
//   COPS_UI_BUDGET_WARM_MS     warm-navigation budget (default 4000)

const { chromium } = require('playwright');
const path = require('path');
const fs = require('fs');

const BASE = process.argv[2];
const TOKEN = process.argv[3] || '';
const OUT = process.argv[4] || 'tests/ui/results';
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';
const WARM_BUDGET = parseInt(process.env.COPS_UI_BUDGET_WARM_MS || '4000', 10);

const results = [];
const errors = [];
const timings = [];
function check(name, ok, extra) {
  results.push({ name, ok: !!ok });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}
function step(msg) { console.log('[step] ' + msg); }

// tab value -> selector proving the workspace hydrated, + label for logs
const WORKSPACES = [
  { nav: 'Hardware Issues',  sel: '.cops-hardware-table, .cops-hardware-empty, .cops-empty',
    name: 'hardware_issues' },
  { nav: 'Slurm',            sel: '.cops-cluster-card, .cops-clusters-empty, .cops-clusters-workspace table tbody tr',
    name: 'clusters' },
  { nav: 'Network Topology', sel: '.cops-network-workspace svg, .cops-network-workspace .cops-net, .cops-network-workspace table tbody tr, .cops-empty',
    name: 'network_topology' },
  { nav: 'Reports',          sel: '.cops-reports-workspace, .cops-report, .cops-empty, #reports_page *',
    name: 'reports' },
  { nav: 'Jobs',             sel: '.cops-jobs-workspace, .cops-ds-table, .cops-empty, #jobs_view *',
    name: 'jobs' },
  { nav: 'Config',           sel: '.cops-config-root',
    name: 'config' },
  { nav: 'Racks',            sel: '.cops-rack-wrap, .cops-rack, .cops-empty',
    name: 'racks_revisit' }
];

(async () => {
  fs.mkdirSync(OUT, { recursive: true });
  const browser = await chromium.launch({
    executablePath: BROWSER,
    args: ['--no-sandbox', '--disable-dev-shm-usage']
  });
  const page = await browser.newPage();
  const SHINY_QUIRK = /unexpected state of: (running|idle)|unexpected state of: '(idle|running)'/;
  const quirks = [];
  page.on('console', m => {
    if (m.type() !== 'error') return;
    if (SHINY_QUIRK.test(m.text())) { quirks.push(m.text()); return; }
    errors.push('console: ' + m.text());
  });
  page.on('pageerror', e => errors.push('page: ' + e.message));

  step('open app with restored session');
  await page.addInitScript(t => {
    try { localStorage.setItem('cops_session_token', t); } catch (e) {}
  }, TOKEN);
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cops-appbar, #cops_appbar, header', { timeout: 30000 });
  await page.waitForSelector('.cops-rack-wrap, .cops-rack, .cops-racks-skeleton, .cops-racks-kpi-strip *',
                             { timeout: 60000 });
  step('authenticated; racks landed');

  // Long-task observer: capture everything over 50ms during navigation.
  await page.evaluate(() => {
    window.__copsLongTasks = [];
    try {
      new PerformanceObserver(list => {
        for (const e of list.getEntries())
          window.__copsLongTasks.push(Math.round(e.duration));
      }).observe({ entryTypes: ['longtask'] });
    } catch (e) {}
  });

  for (const ws of WORKSPACES) {
    step(`nav → ${ws.nav}`);
    const link = `a[data-value="${ws.nav}"]`;
    await page.waitForSelector(link, { timeout: 15000 });
    const t0 = Date.now();
    await page.click(link);
    let ms = -1;
    try {
      await page.waitForSelector(ws.sel, { timeout: 90000 });
      ms = Date.now() - t0;
    } catch (e) {
      ms = -1;
    }
    const stats = await page.evaluate(() => ({
      rows: document.querySelectorAll('table tbody tr').length,
      dom: document.querySelectorAll('body *').length,
      focusable: document.querySelectorAll(
        'a[href], button, input, select, textarea, [tabindex]:not([tabindex="-1"])').length
    })).catch(() => ({ rows: -1, dom: -1, focusable: -1 }));
    const rows = stats.rows;
    timings.push({ workspace: ws.name, nav: ws.nav, ms, rows,
                   dom: stats.dom, focusable: stats.focusable });
    console.log(`  [perf] ${ws.name}: ${ms}ms ` +
      `(${rows} rows, ${stats.dom} DOM, ${stats.focusable} focusable)`);
    check(`${ws.name} content renders`, ms >= 0, `${ms}ms`);
    if (ws.nav !== 'Racks') {
      check(`${ws.name} within warm budget`, ms >= 0 && ms <= WARM_BUDGET,
            `${ms}ms vs ${WARM_BUDGET}ms`);
    }
  }

  const longTasks = await page.evaluate(() => window.__copsLongTasks || []);
  const worst = longTasks.length ? Math.max(...longTasks) : 0;
  console.log(`[perf] long tasks during navigation: ${longTasks.join(', ') || 'none'} (worst ${worst}ms)`);

  fs.writeFileSync(path.join(OUT, 'workspace-perf.json'),
                   JSON.stringify({ timings, longTasks, errors, quirks }, null, 2));
  await page.screenshot({ path: path.join(OUT, 'workspace-perf-final.png') });

  check('no console/page errors', errors.length === 0, errors.slice(0, 3).join(' | '));

  await browser.close();
  const failed = results.filter(r => !r.ok);
  console.log(`\n${results.length - failed.length}/${results.length} checks passed`);
  console.log('[perf-summary] ' +
    timings.map(t => `${t.workspace}=${t.ms}ms`).join('  '));
  process.exit(failed.length || errors.length ? 1 : 0);
})().catch(e => { console.error('driver error:', e); process.exit(2); });
