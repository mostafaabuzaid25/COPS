// tests/ui/setup.js — Playwright driver for the first-run setup wizard.
//
//   node tests/ui/setup.js URL SETUP_TOKEN OUT_DIR WORK_DIR
//
// Runs against the cops-ui-verify --setup fixture: the deployment state file
// marks setup UNCONFIGURED, so the app renders the wizard instead of the
// login page.  The driver proves:
//   * the token gate replaces login, a bad token is rejected with a bounded
//     attempt counter, the valid token unlocks step 1 of 10
//   * a second browser session still gets the token gate (session binding —
//     unlock is per-session, never global)
//   * the 10-step adaptive flow saves each step and survives a reload:
//     re-entering the token resumes at the first incomplete step with the
//     saved values prefilled
//   * Finish runs the activation helper (sandboxed under COPS_DEV_INSTANCE)
//     and ONLY its exit 0 marks the deployment READY — setup.json lands
//     state:"READY" with the token hash burned, and the login page renders
// Exits non-zero on any failed assertion, console error, or page error.

const { chromium } = require('playwright');
const path = require('path');
const fs = require('fs');

const URL_ARG = process.argv[2] || 'http://127.0.0.1:43838';
const SETUP_TOKEN = process.argv[3] || '';
const OUT = process.argv[4] || 'tests/ui/results';
const WORK = process.argv[5] || '';
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';
const STEPS = 10;

const results = [];
const errors = [];
function check(name, ok, extra) {
  results.push({ name, ok: !!ok });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}
function step(msg) { console.log('[step] ' + msg); }
async function evalSafe(page, fn, fb, ...args) {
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
  await page.waitForSelector('#setup_token', { timeout: 30000 })
    .catch(() => null);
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
          /invalid setup token|locked|expired/i.test(document.body.innerText), false));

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

  step('a second browser session still gets the token gate');
  const page2 = await browser.newPage();
  page2.on('pageerror', e => errors.push(String(e)));
  await page2.goto(URL_ARG, { waitUntil: 'networkidle', timeout: 60000 });
  await page2.waitForSelector('#setup_wizard_root', { timeout: 45000 })
    .catch(() => null);
  await page2.waitForTimeout(1500);
  const sess2 = await evalSafe(page2, () => ({
    token_gate: !!document.getElementById('setup_token'),
    wizard_step: /Step \d+ of 10/i.test(
      (document.querySelector('#setup_wizard_root h3') || {}).innerText || ''),
    nonce: (document.getElementById('setup_nonce') || {}).value || ''
  }), {});
  check('second session sees the token gate, not an unlocked wizard',
        sess2.token_gate && !sess2.wizard_step && !sess2.nonce,
        JSON.stringify(sess2));
  await page2.close();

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
  const next = async (n, target) => {
    const want = new RegExp(`Step ${target || n + 1} of ${STEPS}`, 'i');
    await page.click('#setup_next', { timeout: 10000 });
    // Saves can take several seconds (4 integration savers + audit) —
    // wait for the target title, not a fixed delay.
    await page.waitForFunction((re) => {
      const el = document.querySelector('#setup_wizard_root h3');
      return el && re.test(el.innerText);
    }, want, { timeout: 30000 }).catch(() => null);
    const t = await stepTitle();
    check(`step ${n} saves → step ${target || n + 1}`,
          want.test(t), t);
    await page.screenshot({ path: path.join(OUT, `setup-${String(n).padStart(2, '0')}.png`), timeout: 15000 })
      .catch(() => null);
  };

  step('1 — Welcome & preflight');
  await fill('setup_site_name', 'UI Verify Site');
  await fill('setup_site_desc', 'fixture');
  await next(1);

  step('2 — Deployment role (standalone is the only selectable role)');
  const roleInfo = await evalSafe(page, () => ({
    disabled: document.querySelectorAll('input[type=radio][disabled]').length,
    text: document.body.innerText || ''
  }), {});
  check('unavailable roles render disabled with reasons',
        roleInfo.disabled >= 2 && /unavailable|not available|has not shipped|not implemented/i.test(roleInfo.text),
        `disabled radios: ${roleInfo.disabled}`);
  await next(2);

  step('3 — Network & access (mgmt / mgmt_ip / fnd)');
  await fill('setup_mgmt', 'cops-mgmt');
  await fill('setup_mgmt_ip', '10.0.0.5');
  await fill('setup_fnd', 'ops.fixture.local');
  await next(3);

  step('reload mid-wizard — resume at first incomplete step');
  await page.reload({ waitUntil: 'networkidle', timeout: 60000 });
  await page.waitForSelector('#setup_token', { timeout: 30000 }).catch(() => null);
  await page.fill('#setup_token', SETUP_TOKEN);
  await page.click('#setup_token_submit');
  await page.waitForTimeout(2000);
  const resumed = await stepTitle();
  check('reload resumes at step 4 (admin incomplete)',
        /Step 4 of 10/i.test(resumed), resumed);
  await page.click('#setup_back', { timeout: 10000 });
  await page.waitForTimeout(1200);
  await page.click('#setup_back', { timeout: 10000 });
  await page.waitForTimeout(1200);
  await page.click('#setup_back', { timeout: 10000 });
  await page.waitForTimeout(1200);
  const backTitle = await stepTitle();
  check('back navigation reaches step 1', /Step 1 of 10/i.test(backTitle), backTitle);
  const savedName = await evalSafe(page, () =>
    (document.getElementById('setup_site_name') || {}).value || '', '');
  check('saved site name survives reload + back', savedName === 'UI Verify Site',
        savedName);
  await next(1);
  await next(2);
  await next(3);

  step('4 — Admin & auth bootstrap');
  // Guard: Save & Continue must refuse before an administrator exists.
  await page.click('#setup_next', { timeout: 10000 });
  await page.waitForTimeout(1000);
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
    { timeout: 30000 }).catch(() => null);
  const adminText = await evalSafe(page, () => document.body.innerText || '', '');
  check('admin bootstrap issues a temporary password',
        /temporary password/i.test(adminText), adminText.slice(0, 200));
  check('temporary password shown once in-band',
        /Temporary password: \S+/.test(adminText));
  await page.screenshot({ path: path.join(OUT, 'setup-04.png'), timeout: 15000 })
    .catch(() => null);
  await next(4);

  step('5 — Storage & recovery');
  await fill('setup_backup_dir', path.join(WORK || '/tmp', 'backups'));
  await next(5);

  step('6 — AI provider (disabled is a valid, skippable choice)');
  await next(6);

  step('7 — High availability (honestly unavailable)');
  const haText = await evalSafe(page, () => document.body.innerText || '', '');
  check('HA step shows real prerequisite reasons',
        /unavailable|prerequisite|management node|witness/i.test(haText),
        haText.slice(0, 200));
  await next(7);

  step('8 — Integrations (inventory / SNMP / BMC / Slurm / notify)');
  // The step renders five optional integrations collapsed into
  // <details class="cops-setup-opt"> disclosures — open them through the
  // real summary controls before filling (hidden fields reject clicks).
  const optPanels = await page.locator('.cops-setup-opt').count();
  check('integrations step renders disclosure panels', optPanels === 5,
        'count=' + optPanels);
  const optTitles = await evalSafe(page, () =>
    Array.from(document.querySelectorAll(
      '.cops-setup-opt .cops-setup-opt-title'))
      .map(e => (e.textContent || '').trim()).join('|'), '');
  check('disclosures cover all five integrations',
        /Rack inventory import/.test(optTitles) &&
        /SNMP credential/.test(optTitles) && /BMC access/.test(optTitles) &&
        /Slurm cluster/.test(optTitles) && /Alert email/.test(optTitles),
        optTitles);
  for (let i = 0; i < optPanels; i++) {
    const det = page.locator('.cops-setup-opt').nth(i);
    if ((await det.getAttribute('open')) === null)
      await det.locator(':scope > summary').click({ timeout: 10000 })
        .catch(() => null);
  }
  await fill('setup_inv_csv',
    'HOSTNAME,RACK,RU,HEIGHT,PROFILE,BMC_IP\n' +
    'wiz001,KH09,1,1,cpu,192.0.2.90\n' +
    ',,,\n' +
    'wiz002,,,,\n');
  await page.click('#setup_inv_preview', { timeout: 10000 });
  // The preview lands in #setup_inv_preview_ui after a renderUI round-trip.
  // Setting inv_report re-renders the integrations step body (the opt_panel
  // "saved" flag reads it), which closes the open <details> — read the
  // target node's textContent (render-state-agnostic), not innerText.
  await page.waitForFunction(() =>
    /keep\/repair/i.test(
      (document.getElementById('setup_inv_preview_ui') || {}).textContent || ''),
    { timeout: 20000, polling: 300 }).catch(() => null);
  const invPrev = await evalSafe(page, () =>
    (document.getElementById('setup_inv_preview_ui') || {}).textContent || '',
    '');
  check('inventory preview reports keep/repair + quarantine counts',
        /keep\/repair/i.test(invPrev) && /quarantined/i.test(invPrev),
        invPrev.slice(0, 300));
  await fill('setup_snmp_ref', 'fixture_ro');
  await fill('setup_snmp_secret', 'fixture-community');
  check('wizard embeds the shared BMC credential component',
        await evalSafe(page, () => !!document.getElementById('bmc_cred_view'), false));
  await fill('setup_slurm_cluster', 'fixture-cluster');
  await fill('setup_slurm_nodes', 'wiz[001-002]');
  await fill('setup_smtp', 'smtp.fixture.local');
  await fill('setup_alert_to', 'ops@fixture.local');
  await next(8);

  step('9 — Review & apply (reads persisted stores, secrets masked)');
  // The review uiOutput is a second render pass inside the step body —
  // wait for its content rather than a fixed delay.
  await page.waitForFunction(() =>
    /On finish|Management|UI Verify Site/i.test(
      document.body.innerText || ''), { timeout: 20000 }).catch(() => null);
  const summary = await evalSafe(page, () => document.body.innerText || '', '');
  check('review renders persisted site values',
        /UI Verify Site|cops-mgmt|10\.0\.0\.5/i.test(summary), summary.slice(0, 300));
  check('review names the activation step',
        /cops-setup-activate|SETUP_REQUIRED|setup token/i.test(summary),
        summary.slice(0, 300));
  check('review never echoes the SNMP community',
        !/fixture-community/.test(summary));
  await page.screenshot({ path: path.join(OUT, 'setup-09-review.png'), timeout: 15000 })
    .catch(() => null);
  await next(9);

  step('10 — Ready & next steps → activate');
  const ready = await evalSafe(page, () => document.body.innerText || '', '');
  check('ready step renders finish control',
        await evalSafe(page, () => !!document.getElementById('setup_finish'), false));
  await page.click('#setup_finish', { timeout: 10000 });

  // Activation runs detached; the wizard polls, then cops_reload triggers a
  // full page reload — the new session renders the login page.
  await page.waitForTimeout(4000);
  await page.waitForFunction(() =>
    !document.getElementById('setup_wizard_root') &&
    (!!document.getElementById('password') ||
     /sign in|log in/i.test(document.body.innerText || '')),
    { timeout: 45000 }).catch(() => null);
  const after = await evalSafe(page, () => ({
    wizard: !!document.getElementById('setup_wizard_root'),
    login: !!document.getElementById('password') ||
           /sign in|log in/i.test(document.body.innerText || ''),
    text: (document.body.innerText || '').slice(0, 300)
  }), {});
  check('wizard closed after activation', !after.wizard, after.text);
  check('login page renders after activation', after.login, after.text);
  await page.screenshot({ path: path.join(OUT, 'setup-10-login.png'), timeout: 15000 })
    .catch(() => null);

  // Authoritative state: versioned schema, READY, token hash burned.
  const stPath = path.join(WORK, 'setup.json');
  let stOk = false, stDetail = 'no setup.json';
  try {
    const st = JSON.parse(fs.readFileSync(stPath, 'utf8'));
    stOk = st.version === 1 && st.state === 'READY' &&
           st.complete === true && !('setup_token_sha256' in st) &&
           !!st.completed_at;
    stDetail = JSON.stringify(st);
  } catch (e) { stDetail = e.message; }
  check('setup.json state=READY + token burned', stOk, stDetail.slice(0, 240));

  // The derived marker must be gone at READY.
  let flagGone = false;
  try { flagGone = !fs.existsSync(path.join(WORK, 'SETUP_REQUIRED')); }
  catch (e) { flagGone = false; }
  check('SETUP_REQUIRED marker removed at READY', flagGone);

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
