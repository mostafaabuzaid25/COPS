// tests/ui/admin-draft.js — Playwright driver for the Phase B
// draft/diff/apply model against a REAL section (Network boundary).
//
//   COPS_ADMIN_CENTER=1 bin/cops-ui-verify --driver admin-draft.js
//
// Asserts: editing an opted-in control stages a draft (pending bar shows),
// Apply opens the review modal with a human-readable diff, Keep editing
// keeps the draft, Discard clears + reverts the control.  The security
// Apply backend is NEVER triggered (no confirm click) — presentation only.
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
async function evalSafe(page, fn, arg) {
  try { return await page.evaluate(fn, arg); }
  catch (e) { return '__EVAL_FAIL:' + e.message; }
}
async function pendingCount(page) {
  return evalSafe(page, () =>
    window.CopsPending ? window.CopsPending.count() : -1);
}

(async () => {
  const browser = await chromium.launch({ executablePath: BROWSER,
    args: ['--no-sandbox'] });
  const page = await browser.newPage({ viewport: { width: 1280, height: 900 } });
  page.setDefaultTimeout(45000);
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  if (TOKEN) {
    await page.addInitScript(t => {
      try { localStorage.setItem('cops_session_token', t); } catch (e) {}
    }, TOKEN);
  }

  step('goto ' + BASE + ' -> network-boundary section');
  await page.goto(BASE + '/?tab=Config&admin=network-boundary',
    { waitUntil: 'domcontentloaded' });
  await page.waitForSelector(
    '.cops-admin-section[data-admin-section="network-boundary"]',
    { timeout: 90000 }).catch(() => null);
  await page.waitForSelector('#sec_fnd', { timeout: 20000 }).catch(() => null);
  check('network-boundary section renders', await page.$('#sec_fnd') !== null);
  check('draft scope marker present', await page.$(
    '[data-cops-draft-scope="network-boundary"]') !== null);

  // Stage an edit via the real control.
  step('edit internal proxy port');
  const orig = await evalSafe(page, () =>
    document.getElementById('sec_internal_proxy_port').value);
  await page.fill('#sec_internal_proxy_port',
    String(Number(orig || 3838) + 1));
  await evalSafe(page, () => {
    document.getElementById('sec_internal_proxy_port')
      .dispatchEvent(new Event('change', { bubbles: true }));
    return true;
  });
  await page.waitForFunction(() =>
    window.CopsPending && window.CopsPending.count() > 0,
    { timeout: 10000 }).catch(() => null);
  check('edit stages a pending change', (await pendingCount(page)) >= 1,
        'count=' + (await pendingCount(page)));

  await page.waitForFunction(() => {
    var b = document.getElementById('cops-pending-bar');
    return b && !b.hasAttribute('hidden');
  }, { timeout: 10000 }).catch(() => null);
  const barShown = await evalSafe(page, () => {
    var b = document.getElementById('cops-pending-bar');
    return b && !b.hasAttribute('hidden');
  });
  check('pending bar appears', barShown === true);

  // Apply -> review modal with the human-readable diff.
  step('apply -> review modal');
  await page.click('[data-cops-pending="apply"]');
  await page.waitForSelector('.modal .cops-draft-diff', { timeout: 10000 })
    .catch(() => null);
  const diffText = await evalSafe(page, () => {
    var m = document.querySelector('.modal');
    return m ? m.textContent : '';
  });
  check('review modal shows the diff', /Review staged changes/.test(diffText) &&
        /Internal proxy port/.test(diffText),
        diffText.slice(0, 120));
  check('review modal names the scope', /Network boundary/.test(diffText));

  // Keep editing — modal closes, draft survives.
  await page.click('.modal .modal-footer button[data-dismiss="modal"]')
    .catch(() => page.click('.modal .btn-default').catch(() => null));
  await page.waitForSelector('.modal', { state: 'detached', timeout: 8000 })
    .catch(() => null);
  check('Keep editing retains the draft',
        (await pendingCount(page)) >= 1);

  // Discard — drafts clear, control reverts to the original value.
  step('discard reverts');
  await page.click('[data-cops-pending="discard"]');
  await page.waitForFunction(() =>
    window.CopsPending && window.CopsPending.count() === 0,
    { timeout: 10000 }).catch(() => null);
  check('discard clears the pending count',
        (await pendingCount(page)) === 0);
  const reverted = await evalSafe(page, () =>
    document.getElementById('sec_internal_proxy_port').value);
  check('discard reverts the control', String(reverted) === String(orig),
        'got ' + reverted + ' expected ' + orig);

  const realErrors = errors.filter(e =>
    !/favicon|net::ERR_ABORTED|WebSocket.*(failed|closed)/i.test(e) &&
    !/lazyRender/.test(e));
  check('no page errors', realErrors.length === 0,
        realErrors.slice(0, 3).join(' | '));

  await browser.close();
  const failed = results.filter(r => !r.ok);
  console.log('\n' + (failed.length ? 'RESULT: FAIL' : 'RESULT: PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  fs.writeFileSync(path.join(OUT, 'admin-draft-results.json'),
                   JSON.stringify(results, null, 2));
  process.exit(failed.length ? 1 : 0);
})().catch(e => { console.error('DRIVER ERROR:', e.message); process.exit(2); });
