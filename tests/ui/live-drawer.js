// live-drawer.js — targeted read-only check: open NODE's asset drawer via the
// CLUSTERS page node link (rack-independent path).  Use when the rack layout
// is unavailable on the live instance.
//   COPS_UI_LIVE_TOKEN  session token (localStorage seeded)
//   COPS_UI_LIVE_NODE   node name (required — no blessed default)
const fs = require('fs');
const path = require('path');
const { chromium } = require('playwright');

const BASE = process.env.COPS_UI_LIVE_BASE || 'http://127.0.0.1:3838';
const BROWSER = process.env.COPS_UI_BROWSER || '';
const OUT = process.env.COPS_UI_OUT || path.join(__dirname, 'results');
const TOKEN = process.env.COPS_UI_LIVE_TOKEN || '';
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

(async () => {
  if (!TOKEN) { console.log('RESULT: REFUSED — set COPS_UI_LIVE_TOKEN'); process.exit(2); }
  const browser = await chromium.launch({ executablePath: BROWSER, args: ['--no-sandbox'] });
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  page.setDefaultTimeout(45000);
  page.setDefaultNavigationTimeout(60000);
  const errors = [];
  page.on('console', m => { if (m.type() === 'error') errors.push(m.text()); });
  page.on('pageerror', e => errors.push(e.message));
  await page.addInitScript(t => {
    try { localStorage.setItem('cops_session_token', t); } catch (e) {}
  }, TOKEN);

  fs.mkdirSync(OUT, { recursive: true });
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(3000);

  // Prefer a real clickable node element (cluster node link) when one is on
  // screen; otherwise emit the same Shiny input the delegated handler would.
  await page.click('a[data-value="Slurm"]').catch(() => null);
  await page.waitForTimeout(3000);
  let clicked = await page.evaluate(node => {
    const btns = Array.from(document.querySelectorAll('.cops-cluster-node-link'));
    const b = btns.find(x => x.innerText.trim() === node ||
                             x.innerText.trim().startsWith(node));
    if (b) { b.click(); return 'element'; }
    if (window.Shiny && Shiny.setInputValue) {
      Shiny.setInputValue('node_click', node, { priority: 'event' });
      return 'input';
    }
    return false;
  }, NODE);
  check('node click delivered for ' + NODE, !!clicked, clicked || 'no element/input');

  await page.waitForSelector('.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head',
    { timeout: 20000 }).catch(() => null);
  const drawer = await page.$('.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head');
  check(NODE + ' drawer opens', drawer !== null);
  if (drawer) {
    const heading = await page.evaluate(() => {
      const el = document.querySelector('.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head');
      return el ? el.innerText.trim().slice(0, 120) : '';
    });
    console.log('  drawer heading: ' + JSON.stringify(heading));
    await page.screenshot({ path: path.join(OUT, 'live-drawer-clusters.png'), timeout: 15000 }).catch(() => null);
  }

  check('no browser console/page errors', errors.length === 0,
        errors.length ? errors[0].slice(0, 160) : '');

  await browser.close();
  const pass = results.filter(r => r.ok).length;
  console.log(`RESULT: ${pass === results.length ? 'PASS' : 'FAIL'} (${pass}/${results.length})`);
  fs.writeFileSync(path.join(OUT, 'live-drawer-results.json'), JSON.stringify(results, null, 2));
  process.exit(pass === results.length ? 0 : 1);
})().catch(e => { console.error('DRIVER ERROR:', e.message); process.exit(2); });
