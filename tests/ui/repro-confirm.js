// Targeted repro: confirm → cancel → re-stage → confirm for the shared
// overlay, plus the node341 slot render check.  Same arg contract as
// verify.js: <base_url> <token> [results_dir] [work_dir].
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
const evalSafe = async (page, fn, dflt, timeout, arg) => {
  try {
    const r = await Promise.race([
      page.evaluate(fn, arg),
      new Promise((_, rej) => setTimeout(() => rej(new Error('eval-timeout')), timeout || 10000))]);
    return r === undefined ? dflt : r;
  } catch (e) { return dflt; }
};

(async () => {
  const browser = await chromium.launch({ executablePath: BROWSER,
    args: ['--no-sandbox', '--disable-popup-blocking'] });
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  page.on('console', m => { if (m.type() === 'error') console.log('  [console.error]', m.text().slice(0, 160)); });
  page.on('pageerror', e => console.log('  [pageerror]', String(e).slice(0, 160)));

  if (TOKEN) {
    await page.addInitScript(t => {
      try { localStorage.setItem('cops_session_token', t); } catch (e) {}
    }, TOKEN);
  }
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 }).catch(() => null);
  await page.waitForTimeout(2000);

  // Racks + node341 slot
  const navClick = await page.click('a[data-value="Racks"]').then(() => 'ok').catch(e => e.message.slice(0, 120));
  console.log('  [diag] nav click:', navClick);
  const slotWait = await page.waitForSelector('.cops-slot', { timeout: 30000 }).then(() => 'found').catch(() => 'timeout');
  console.log('  [diag] slot wait:', slotWait);
  await page.waitForTimeout(1500);
  const dom = await evalSafe(page, () => {
    const main = document.getElementById('cops-main');
    const active = document.querySelector('#main_nav li.active a');
    return {
      activeTab: active ? active.getAttribute('data-value') : 'none',
      slots: document.querySelectorAll('.cops-slot').length,
      racks: document.querySelectorAll('.cops-rack-name').length,
      skeleton: !!document.querySelector('.cops-racks-skeleton'),
      empty: (document.querySelector('.cops-empty') || {}).textContent || '',
      mainText: main ? (main.textContent || '').replace(/\s+/g, ' ').slice(0, 240) : 'no main'
    };
  }, {});
  console.log('  [diag]', JSON.stringify(dom));
  const slotSel = '.cops-slot[data-cops-value="node341"]';
  const slotInfo = await evalSafe(page, sel => {
    const s = document.querySelector(sel);
    if (!s) return { present: false };
    const dot = s.querySelector('.cops-rack-agent-dot');
    return { present: true,
      state: dot ? (dot.classList.contains('off') ? 'OFF'
        : dot.classList.contains('muted') ? 'UNKNOWN' : 'ON') : 'nodot',
      badges: Array.from(s.querySelectorAll('.cops-slot-state'))
        .map(e => (e.innerText || '').trim()).join('|') };
  }, { present: false }, 10000, slotSel);
  check('node341 slot renders OFF', slotInfo.present && slotInfo.state === 'OFF',
    JSON.stringify(slotInfo));
  const rackNames = await evalSafe(page, () =>
    Array.from(document.querySelectorAll('.cops-rack-name')).map(e => e.innerText.trim()).join(','), '', 10000);
  check('KH03 on current rack page', /KH03/.test(rackNames), rackNames);

  // node340 drawer → SEL tab → sel_clear cancel/reconfirm
  const slotClick = await page.click('.cops-slot[data-cops-value="node340"]')
    .then(() => 'ok').catch(e => e.message.slice(0, 100));
  console.log('  [diag] node340 slot click:', slotClick);
  const drawerUp = await page.waitForSelector('.modal', { timeout: 30000 })
    .then(() => true).catch(() => false);
  check('node340 drawer opened', drawerUp);
  const selTab = await page.waitForSelector('.modal a[data-value="SEL"]',
    { timeout: 20000 }).catch(() => null);
  check('SEL tab present', !!selTab);
  if (selTab) {
    await selTab.click().catch(() => null);
    await page.waitForFunction(() => !!document.getElementById('sel_clear_btn'),
      { timeout: 30000 }).catch(() => null);
    const auditPath = process.env.COPS_AUDIT_LOG || '';
    const auditCount = (re) => {
      try { return fs.readFileSync(auditPath, 'utf8').split('\n').filter(l => re.test(l)).length; }
      catch (e) { return -1; }
    };
    const ov = () => evalSafe(page, () => document.querySelectorAll('.cops-confirm-overlay').length, -1);
    const btnState = () => evalSafe(page, () => {
      const b = document.getElementById('sel_clear_btn');
      return b ? { present: true, disabled: !!b.disabled, busy: b.__copsBusyId || null } : { present: false };
    }, {});
    const dumpDiag = async (tag) => {
      const st = await btnState();
      const pend = await evalSafe(page, () =>
        window.CopsActionBusy ? Object.keys(CopsActionBusy.pending).join(',') : 'none', 'none');
      console.log('  [diag]', tag, JSON.stringify({ btn: st, pending: pend, overlays: await ov() }));
    };

    const before = auditCount(/sel_clear/);
    await page.click('#sel_clear_btn').catch(() => null);
    const m1 = await page.waitForSelector('.cops-confirm-modal', { timeout: 10000 }).then(() => true).catch(() => false);
    check('first overlay opens', m1);
    await page.click('#cancel_action').catch(() => null);
    await page.waitForSelector('.cops-confirm-overlay', { state: 'detached', timeout: 10000 }).catch(() => null);
    await dumpDiag('post-cancel');
    check('button re-enabled after cancel', !(await btnState()).disabled, JSON.stringify(await btnState()));

    await page.click('#sel_clear_btn').catch(() => null);
    const m2 = await page.waitForSelector('.cops-confirm-modal', { timeout: 12000 }).then(() => true).catch(() => false);
    if (!m2) await dumpDiag('re-stage failed');
    check('second overlay opens (re-stage)', m2);
    await page.click('#confirm_action').catch(() => null);
    await page.waitForSelector('.cops-confirm-overlay', { state: 'detached', timeout: 10000 }).catch(() => null);
    await page.waitForTimeout(1200);
    const after = auditCount(/sel_clear/);
    check('re-staged confirm dispatches (audit +1)', before >= 0 && after === before + 1,
      `before=${before} after=${after}`);
  }
  await browser.close();
  fs.writeFileSync(path.join(OUT, 'repro-confirm-results.json'), JSON.stringify(results, null, 2));
  const fails = results.filter(r => !r.ok).length;
  console.log('RESULT: ' + (fails ? 'FAIL' : 'PASS') + ` (${results.length - fails}/${results.length})`);
  process.exit(fails ? 1 : 0);
})();
