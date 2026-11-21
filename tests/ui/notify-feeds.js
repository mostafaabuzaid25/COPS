// cops-ui-verify driver — per-feed repetition interval dropdowns.
//
//   node tests/ui/notify-feeds.js <base_url> <token> [results_dir] [work_dir]
//
// Asserts that every built-in event feed under Config > Notifications >
// "Settings & Routing" exposes dd/hh/mm repeat dropdowns, that setting an
// interval persists through the save path (notifications.yml round-trip),
// and that the page produces zero console/page errors.
const fs = require('fs');
const path = require('path');

let chromium;
try { chromium = require('playwright').chromium; }
catch (e) { chromium = require('playwright-core').chromium; }

const BASE = process.argv[2];
const TOKEN = process.argv[3] || '';
const OUT = process.argv[4] || 'tests/ui/results';
const WORK = process.argv[5] || '';
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';

const results = [];
function check(name, ok, extra) {
  results.push({ name, ok: !!ok, extra: extra || '' });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}
function step(msg) { console.log('[step ' + new Date().toISOString().substr(11, 8) + '] ' + msg); }

const FEEDS = [
  'critical_alerts', 'high_alerts', 'warning_digest', 'recovery_alerts',
  'slurm_alerts', 'slurm_activity', 'maintenance_actions', 'power_actions',
  'hardware_alerts', 'security_alerts', 'collection_alerts', 'audit_alerts',
  'workload_alerts', 'daily_digest', 'weekly_report'
];

async function openSettings(page) {
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 });
  await page.click('a[data-value="Config"]', { timeout: 20000 });
  await page.waitForSelector('a[data-value="Notifications"]', { timeout: 20000 });
  await page.click('a[data-value="Notifications"]', { timeout: 10000 });
  await page.waitForSelector('a[data-value="settings"]', { timeout: 20000 });
  await page.click('a[data-value="settings"]', { timeout: 10000 });
  await page.waitForSelector('#cfg_notify_save', { timeout: 30000 });
  await page.waitForTimeout(500);
}

(async () => {
  const browser = await chromium.launch({
    executablePath: BROWSER,
    args: ['--no-sandbox', '--disable-dev-shm-usage']
  });
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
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

  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  step('open Settings & Routing');
  await openSettings(page);

  step('feed rows expose a repeat-interval preset select');
  for (const feed of FEEDS) {
    const count = await page.evaluate(f => {
      const el = document.getElementById('cfg_notify_rule_' + f + '_preset');
      return (el && el.tagName === 'SELECT') ? el.options.length : 0;
    }, feed);
    check(feed + ' preset select', count === 8, 'options=' + count);
  }

  check('SEL shares Hardware alerts controls',
    await page.locator('[id^="cfg_notify_rule_sel_alerts"]').count() === 0);

  step('set hardware_alerts repeat preset to "Every 5 minutes" and save');
  await page.selectOption('#cfg_notify_rule_hardware_alerts_preset', '5m');
  await page.click('#cfg_notify_save');
  await page.waitForSelector('.shiny-notification', { timeout: 15000 }).catch(() => null);
  await page.waitForTimeout(1000);

  step('reopen panel — interval must persist');
  await page.click('a[data-value="overview"]', { timeout: 10000 });
  await page.waitForTimeout(600);
  await page.click('a[data-value="settings"]', { timeout: 10000 });
  await page.waitForSelector('#cfg_notify_save', { timeout: 30000 });
  await page.waitForTimeout(500);
  const persisted = await page.evaluate(() => {
    const el = document.getElementById('cfg_notify_rule_hardware_alerts_preset');
    return el ? el.value : 'missing';
  });
  check('hardware_alerts preset persisted', persisted === '5m', 'value=' + persisted);

  if (WORK) {
    const cfgPath = path.join(WORK, 'config', 'notifications.yml');
    let yamlHas = false;
    try {
      const body = fs.readFileSync(cfgPath, 'utf8');
      yamlHas = /hardware_alerts:[\s\S]*?repeat_minutes:\s*5/.test(body) &&
        !/^\s*sel_alerts:/m.test(body);
    } catch (e) { /* file may legitimately not exist yet */ }
    check('notifications.yml persisted repeat_minutes: 5', yamlHas, cfgPath);
  }

  check('zero console/page errors', errors.length === 0, errors.slice(0, 3).join(' | '));

  await browser.close();
  const fails = results.filter(r => !r.ok).length;
  console.log('\n' + (results.length - fails) + '/' + results.length + ' PASS');
  try {
    fs.mkdirSync(OUT, { recursive: true });
    fs.writeFileSync(path.join(OUT, 'notify-feeds.json'), JSON.stringify(results, null, 2));
  } catch (e) {}
  process.exit(fails ? 1 : 0);
})().catch(e => { console.error('driver error:', e); process.exit(2); });
