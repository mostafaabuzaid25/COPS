// tests/ui/setup.js — Playwright driver for the first-run setup wizard.
//
//   node tests/ui/setup.js URL SETUP_TOKEN OUT_DIR WORK_DIR
//
// Runs against the cops-ui-verify --setup fixture: the deployment state file
// marks setup incomplete, so the app renders the wizard instead of the login
// page.  The driver enters the one-time setup token, walks all ten sections,
// completes setup, and proves the wizard closes permanently (state file
// complete:true, token hash burned, login page on reload).
// Exits non-zero on any failed assertion, console error, or page error.

const { chromium } = require('playwright');
const path = require('path');
const fs = require('fs');

const URL_ARG = process.argv[2] || 'http://127.0.0.1:43838';
const SETUP_TOKEN = process.argv[3] || '';
const OUT = process.argv[4] || 'tests/ui/results';
const WORK = process.argv[5] || '';
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';

const results = [];
const errors = [];
function check(name, ok, extra) {
  results.push({ name, ok: !!ok });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}
function step(msg) { console.log('[step] ' + msg); }
async function evalSafe(page, fn, fb, timeout, ...args) {
  try {
    const res = await page.evaluate(fn, ...args);
    return res === undefined ? fb : res;
  } catch (e) { return fb; }
}

(async () => {
  fs.mkdirSync(OUT, { recursive: true });
  const browser = await chromium.launch({
    executablePath: BROWSER,
    args: ['--no-sandbox', '--disable-dev-shm-usage']
  });
  const page = await browser.newPage();
  page.on('console', m => {
    if (m.type() === 'error') errors.push(m.text());
  });
  page.on('pageerror', e => errors.push(String(e)));

  step('load app — wizard must replace the login page');
  await page.goto(URL_ARG, { waitUntil: 'networkidle', timeout: 60000 });
  await page.waitForSelector('#setup_wizard_root', { timeout: 30000 })
    .catch(() => null);
  check('setup wizard renders instead of login',
        await evalSafe(page, () => !!document.getElementById('setup_wizard_root'), false));
  check('login password field not rendered',
        await evalSafe(page, () => !document.getElementById('password'), false));
  check('token gate is the first screen',
        await evalSafe(page, () => !!document.getElementById('setup_token'), false));
  await page.screenshot({ path: path.join(OUT, 'setup-00-token.png'), timeout: 15000 })
    .catch(() => null);

  step('reject a bad token');
  await page.fill('#setup_token', 'cst-wrong-token');
  await page.click('#setup_token_submit');
  await page.waitForTimeout(800);
  check('bad setup token rejected',
        await evalSafe(page, () =>
          /Invalid setup token/i.test(document.body.innerText), false));

  step('enter the one-time setup token');
  await page.fill('#setup_token', SETUP_TOKEN);
  await page.click('#setup_token_submit');
  await page.waitForTimeout(1200);
  const stepTitle = () => evalSafe(page, () => {
    const el = document.querySelector('#setup_wizard_root h3');
    return el ? el.innerText : '';
  }, '');
  check('token unlocks step 1', /Step 1 of 10/i.test(await stepTitle()),
        await stepTitle());

  const fill = async (id, val) => {
    await page.evaluate(({ id, val }) => {
      const el = document.getElementById(id);
      if (el) {
        el.value = val;
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      }
    }, { id, val });
    await page.waitForTimeout(200);
  };
  const next = async (n) => {
    await page.click('#setup_next', { timeout: 10000 });
    await page.waitForTimeout(2000);
    const t = await stepTitle();
    check(`step ${n} saves → step ${n + 1}`,
          new RegExp(`Step ${n + 1} of 10`, 'i').test(t), t);
    await page.screenshot({ path: path.join(OUT, `setup-0${n}.png`), timeout: 15000 })
      .catch(() => null);
  };

  step('1 — Site identity');
  await fill('setup_site_name', 'UI Verify Site');
  await fill('setup_site_desc', 'fixture');
  await next(1);

  step('2 — Management hostname/IP');
  await fill('setup_mgmt', 'cops-mgmt');
  await fill('setup_mgmt_ip', '10.0.0.5');
  await next(2);

  step('3 — Management CIDRs');
  await fill('setup_mgmt_cidrs', '10.0.0.0/24');
  await next(3);

  step('4 — Administrator bootstrap');
  // Guard: Save & Continue must refuse before an administrator exists.
  // NOTE: status changes re-render the step body, wiping input values —
  // fill the username AFTER this click.
  await page.click('#setup_next', { timeout: 10000 });
  await page.waitForTimeout(800);
  check('step 4 refuses to advance without an administrator',
        /Step 4 of 10/i.test(await stepTitle()) &&
        /administrator/i.test(await evalSafe(page, () =>
          document.body.innerText || '', '')));
  await fill('setup_admin_user', 'root');
  await page.click('#setup_admin_create', { timeout: 10000 });
  // The bootstrap runs a full API -> collector subprocess round-trip
  // (several seconds); wait on the issued-credential banner, not a delay.
  await page.waitForFunction(() =>
    /Temporary password: \S+/.test(document.body.innerText || ''),
    { timeout: 20000 }).catch(() => null);
  const adminText = await evalSafe(page, () => document.body.innerText || '', '');
  check('admin bootstrap issues a temporary password',
        /temporary password/i.test(adminText), adminText.slice(0, 200));
  check('temporary password shown once in-band',
        /Temporary password: \S+/.test(adminText));
  check('forced password change at first sign-in is stated',
        /must be changed at first sign-in|forced/i.test(adminText));
  await page.screenshot({ path: path.join(OUT, 'setup-04.png'), timeout: 15000 })
    .catch(() => null);
  await next(4);

  step('5 — Rack inventory import');
  await fill('setup_inv_csv',
    'HOSTNAME,RACK,RU,HEIGHT,PROFILE,BMC_IP\n' +
    'wiz001,KH09,1,1,cpu,192.0.2.90\n' +
    ',,,\n' +
    'wiz002,,,,\n');
  await page.click('#setup_inv_preview', { timeout: 10000 });
  await page.waitForTimeout(1200);
  const invPrev = await evalSafe(page, () => document.body.innerText || '', '');
  check('inventory preview reports keep/repair + quarantine counts',
        /keep\/repair/i.test(invPrev) && /quarantined/i.test(invPrev),
        invPrev.slice(0, 300));
  await next(5);

  step('6 — SNMP credentials');
  await fill('setup_snmp_ref', 'fixture_ro');
  await fill('setup_snmp_secret', 'fixture-community');
  await next(6);

  step('7 — BMC credential profiles (shared component)');
  const bmcUi = await evalSafe(page, () =>
    !!document.getElementById('bmc_cred_add'), false);
  check('wizard embeds the shared BMC credential component', bmcUi);
  await next(7);

  step('8 — Cluster/Slurm definitions');
  await fill('setup_slurm_cluster', 'fixture-cluster');
  await fill('setup_slurm_nodes', 'wiz[001-002]');
  await next(8);

  step('9 — Email/notifications');
  await fill('setup_smtp', 'smtp.fixture.local');
  await fill('setup_alert_to', 'ops@fixture.local');
  await next(9);

  step('10 — Final validation');
  const summary = await evalSafe(page, () => document.body.innerText || '', '');
  check('final validation summary renders',
        /UI Verify Site|cops-mgmt|assets/i.test(summary), summary.slice(0, 200));
  await page.screenshot({ path: path.join(OUT, 'setup-10-final.png'), timeout: 15000 })
    .catch(() => null);

  step('complete setup → wizard closes');
  await page.click('#setup_finish', { timeout: 10000 });
  // cops_reload triggers a full page reload; the new session needs time to
  // negotiate the websocket and render the login page.
  await page.waitForTimeout(6000);
  await page.waitForFunction(() =>
    !document.getElementById('setup_wizard_root') &&
    (!!document.getElementById('password') ||
     /sign in|log in/i.test(document.body.innerText || '')),
    { timeout: 30000 }).catch(() => null);
  const after = await evalSafe(page, () => ({
    wizard: !!document.getElementById('setup_wizard_root'),
    login: !!document.getElementById('password') ||
           /sign in|log in/i.test(document.body.innerText || ''),
    text: (document.body.innerText || '').slice(0, 300)
  }), {});
  check('wizard closed after completion', !after.wizard);
  check('login page renders after completion', after.login, after.text);
  await page.screenshot({ path: path.join(OUT, 'setup-11-login.png'), timeout: 15000 })
    .catch(() => null);

  // State file: complete:true and the token hash must be burned.
  const stPath = path.join(WORK, 'setup.json');
  let stOk = false, stDetail = 'no setup.json';
  try {
    const st = JSON.parse(fs.readFileSync(stPath, 'utf8'));
    stOk = st.complete === true && !('setup_token_sha256' in st);
    stDetail = JSON.stringify(st);
  } catch (e) { stDetail = e.message; }
  check('setup state complete + token burned', stOk, stDetail.slice(0, 200));

  const realErrors = errors.filter(e =>
    !/favicon|net::ERR_ABORTED|WebSocket.*(failed|closed)/i.test(e));
  check('no browser console/page errors', realErrors.length === 0,
        realErrors.slice(0, 3).join(' | '));

  await browser.close();
  const failed = results.filter(r => !r.ok);
  console.log('\n' + (failed.length ? 'RESULT: FAIL' : 'RESULT: PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  fs.writeFileSync(path.join(OUT, 'setup-results.json'),
                   JSON.stringify(results, null, 2));
  process.exit(failed.length ? 1 : 0);
})().catch(e => { console.error('DRIVER ERROR:', e.message); process.exit(2); });
