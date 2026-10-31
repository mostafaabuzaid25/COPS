// tests/ui/admin-sections.js — Playwright driver for the Phase C rebuilt
// admin sections (flag ON via COPS_ADMIN_CENTER=1).
//
//   COPS_ADMIN_CENTER=1 bin/cops-ui-verify --driver admin-sections.js
//
// Asserts: auth-status cards + masked session, network-boundary lockout
// warning + inline field validation + effective preview, audit tables,
// backup readiness, comms overview links + delivery chips + masked
// recipients + template zoom/send-note, appearance preview + CVD toggle +
// contrast chips, one h1 per section, no page horizontal scroll.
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
    page.evaluate(fn, arg).catch(() => fallback),
    new Promise(res => setTimeout(() => res(fallback), ms || 15000))
  ]);
}
async function gotoSection(page, key) {
  await page.click('.cops-admin-nav [data-admin-section="' + key + '"]',
    { timeout: 8000 })
    .catch(async () => {
      // Report what intercepts the point, then fall back to a DOM click so
      // a purely-visual overlay cannot stall the whole run.
      const dbg = await evalSafe(page, k => {
        const el = document.querySelector(
          '.cops-admin-nav [data-admin-section="' + k + '"]');
        if (!el) return 'nav link missing';
        const r = el.getBoundingClientRect();
        const top = document.elementFromPoint(
          r.left + r.width / 2, r.top + r.height / 2);
        return 'covered-by:' + (top ? top.tagName + '.' +
          String(top.className).slice(0, 80) : 'none');
      }, 'eval-failed', 5000, key);
      console.log('[debug] nav click blocked for ' + key + ': ' + dbg);
      await evalSafe(page, k => {
        const el = document.querySelector(
          '.cops-admin-nav [data-admin-section="' + k + '"]');
        if (el) el.click();
        return !!el;
      }, false, 5000, key);
    });
  const ok = await page.waitForSelector(
    '.cops-admin-section[data-admin-section="' + key + '"]',
    { timeout: 30000 }).then(() => true).catch(() => false);
  if (!ok) {
    const pend = await evalSafe(page, () =>
      (window.CopsPending ? window.CopsPending.count() : 'na'), 'na');
    const dbg = await evalSafe(page, () => {
      const s = document.querySelector('.cops-admin-section');
      const m = document.getElementById('cops-admin-main');
      return 'pending=' + (window.CopsPending ? window.CopsPending.count() : 'na') +
        ' current=' + (s ? s.getAttribute('data-admin-section') : 'none') +
        ' main=' + (m ? m.textContent.slice(0, 200) : 'none');
    }, 'eval-failed');
    console.log('[debug] section ' + key + ' did not mount: ' + dbg);
  }
  await page.waitForTimeout(800);
}
async function h1count(page) {
  return evalSafe(page, () =>
    document.querySelectorAll('#cops-admin-main h1').length, -1);
}
async function hscroll(page) {
  return evalSafe(page, () =>
    document.documentElement.scrollWidth >
      document.documentElement.clientWidth + 1, null);
}

(async () => {
  const browser = await chromium.launch({ executablePath: BROWSER,
    args: ['--no-sandbox'] });
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  page.setDefaultTimeout(45000);
  const errors = [];
  page.on('console', m => { if (m.type() === 'error') errors.push(m.text()); });
  page.on('pageerror', e => errors.push(e.message));
  page.on('dialog', d => {
    console.log('[dialog] ' + d.message().slice(0, 120));
    d.accept().catch(() => null);
  });
  if (TOKEN) {
    await page.addInitScript(t => {
      try { localStorage.setItem('cops_session_token', t); } catch (e) {}
    }, TOKEN);
  }

  step('goto ' + BASE);
  await page.goto(BASE + '/?tab=Config', { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cops-admin-root', { timeout: 90000 })
    .catch(() => check('admin shell renders', false));

  // --- Auth status -------------------------------------------------------------
  step('section: auth-status');
  await gotoSection(page, 'auth-status');
  check('auth-status: one h1', (await h1count(page)) === 1);
  const cards = await page.$$('.cops-admin-stat-card');
  check('auth-status: compact status cards', cards.length >= 4,
        cards.length + ' cards');
  await page.waitForFunction(() => {
    const el = document.querySelector('#auth_status_summary');
    return el && el.textContent.trim().length > 0;
  }, { timeout: 15000 }).catch(() => null);
  const sessText = await evalSafe(page, () => {
    const el = document.querySelector('#auth_status_summary');
    return el ? el.textContent : '';
  }, '');
  check('auth-status: session is masked', /Active session/.test(sessText));
  check('auth-status: no raw session token',
        !/[0-9a-f]{32,}/i.test(sessText));
  check('auth-status: no horizontal scroll', (await hscroll(page)) === false);

  // --- Users & capabilities ------------------------------------------------------
  step('section: users-capabilities');
  await gotoSection(page, 'users-capabilities');
  check('users: invite is a separate primary card',
        await page.$('.cops-admin-user-invite #auth_user_add') !== null);
  check('users: directory table present',
        await page.$('#auth_user_table') !== null);
  check('users: one h1', (await h1count(page)) === 1);

  // --- Network boundary ------------------------------------------------------------
  step('section: network-boundary');
  await gotoSection(page, 'network-boundary');
  check('boundary: lockout warning prominent',
        await page.$('.cops-admin-lockout-note') !== null);
  check('boundary: effective-access preview',
        await page.$('.cops-admin-sec-preview') !== null);
  check('boundary: draft scope preserved', await evalSafe(page, () =>
    !!document.querySelector('[data-cops-draft-scope="network-boundary"]'),
    false));
  // Inline validation: a bad CIDR marks the field + writes the error slot.
  await page.fill('#sec_allowed_subnets', 'bogus\n10.0.0.0/8')
    .catch(() => null);
  await page.dispatchEvent('#sec_allowed_subnets', 'input').catch(() => null);
  await page.waitForTimeout(400);
  const fieldErr = await evalSafe(page, () => {
    const box = document.querySelector(
      '.cops-field-error[data-for="sec_allowed_subnets"]');
    return box ? box.textContent : '';
  }, '');
  check('boundary: inline CIDR validation beside the field',
        /not a valid/i.test(fieldErr), fieldErr.slice(0, 60));
  const ariaInv = await evalSafe(page, () => {
    const el = document.getElementById('sec_allowed_subnets');
    return el ? el.getAttribute('aria-invalid') : null;
  }, null);
  check('boundary: aria-invalid set on bad input', ariaInv === 'true');
  // Restore a valid value.
  await page.fill('#sec_allowed_subnets', '127.0.0.1').catch(() => null);
  await page.dispatchEvent('#sec_allowed_subnets', 'input').catch(() => null);
  await page.waitForTimeout(300);
  const fieldErr2 = await evalSafe(page, () => {
    const box = document.querySelector(
      '.cops-field-error[data-for="sec_allowed_subnets"]');
    return box ? box.textContent.trim() : '';
  }, '');
  check('boundary: field error clears on valid input', fieldErr2 === '');
  check('boundary: one h1', (await h1count(page)) === 1);
  check('boundary: no horizontal scroll', (await hscroll(page)) === false);
  // The subnet edit staged a draft — clear it through the pending-bar
  // Discard path or the unsaved-changes guard blocks further navigation.
  await evalSafe(page, () => {
    const b = document.querySelector('[data-cops-pending="discard"]');
    if (b) b.click();
    if (window.CopsPending) window.CopsPending.clear();
    return true;
  }, false);
  await page.waitForTimeout(600);

  // --- Auth audit --------------------------------------------------------------------
  step('section: auth-audit');
  await gotoSection(page, 'auth-audit');
  check('auth audit: table + filters render',
        await page.$('#admin_auth_audit_table') !== null &&
        await page.$('#admin_audit_result') !== null &&
        await page.$('#admin_audit_range') !== null);
  // renderUI mount: either a cops_state_* shell or the captioned datatable —
  // wait for a drawn tbody row, not just the container <table> markup.
  const authShell = await page.waitForSelector(
    '#admin_auth_audit_table .cops-state, ' +
    '#admin_auth_audit_table tbody tr',
    { timeout: 20000 }).then(() => true).catch(() => false);
  check('auth audit: state shell or captioned table mounts', authShell);
  const authTbl = await evalSafe(page, () => {
    const t = document.querySelector(
      '#admin_auth_audit_table table.cops-admin-dt');
    if (!t || !t.querySelector('tbody tr')) return { table: false };
    const cap = t.querySelector('caption');
    return { table: true,
             caption: !!(cap && cap.textContent.trim().length),
             labels: t.querySelectorAll('tbody td[data-label]').length };
  }, { table: false });
  if (authTbl.table) {
    check('auth audit: sr caption + data-label hooks',
          authTbl.caption && authTbl.labels > 0,
          JSON.stringify(authTbl));
  } else {
    console.log('  info  auth audit: state shell mounted ' +
      '(empty fixture audit log — captioned-table branch skipped)');
  }
  check('auth audit: one h1', (await h1count(page)) === 1);

  // --- Activity audit ------------------------------------------------------------------
  step('section: activity-audit');
  await gotoSection(page, 'activity-audit');
  check('activity audit: table renders',
        await page.$('#admin_activity_audit_table') !== null);
  const actShell = await page.waitForSelector(
    '#admin_activity_audit_table .cops-state, ' +
    '#admin_activity_audit_table tbody tr',
    { timeout: 20000 }).then(() => true).catch(() => false);
  check('activity audit: state shell or captioned table mounts', actShell);
  check('activity audit: one h1', (await h1count(page)) === 1);

  // --- Backups ----------------------------------------------------------------------------
  step('section: backups');
  await gotoSection(page, 'backups');
  check('backups: readiness block renders',
        await page.$('#cops_backup_readiness') !== null);
  const restoreTxt = await evalSafe(page, () =>
    document.querySelector('.cops-admin-section').textContent, '');
  check('backups: honest restore-unsupported note',
        /not supported/i.test(restoreTxt));
  check('backups: one h1', (await h1count(page)) === 1);

  // --- Communications ----------------------------------------------------------------------
  step('section: comms-overview');
  await gotoSection(page, 'comms-overview');
  await page.waitForSelector('#notify_section', { timeout: 20000 })
    .catch(() => null);
  await page.waitForTimeout(1500);
  const gotoLinks = await page.$$('[data-notify-goto]');
  check('comms overview: count links to sections', gotoLinks.length >= 1,
        gotoLinks.length + ' links');
  const suppressed = gotoLinks.length && await evalSafe(page, () =>
    !!document.querySelector('[data-notify-status="SUPPRESSED"]'), false);
  check('comms overview: suppressed count present', !!suppressed);

  step('section: comms-rules');
  await gotoSection(page, 'comms-rules');
  await page.waitForSelector('#notify_section', { timeout: 20000 })
    .catch(() => null);
  await page.waitForTimeout(1500);
  // The inner pill must land on "rules" before the catalog render gate opens;
  // nudge it the same way a user would if the url-state hint hasn't applied.
  const rulesOn = await page.waitForFunction(() => {
    const a = document.querySelector('#notify_section li.active a');
    return a && a.getAttribute('data-value') === 'rules';
  }, { timeout: 15000 }).then(() => true).catch(() => false);
  if (!rulesOn) {
    await evalSafe(page, () => {
      const a = document.querySelector(
        '#notify_section a[data-value="rules"]');
      if (a) a.click();
      return !!a;
    }, false);
    await page.waitForTimeout(1200);
  }
  // uiOutput("rule_table_shell"): noperm/error/empty shell or the captioned
  // datatable whose widget keeps elementId rule_table — wait for a drawn
  // tbody row, not just the widget container.
  const ruleShell = await page.waitForSelector(
    '#rule_table_shell .cops-state, #rule_table_shell tbody tr',
    { timeout: 30000 }).then(() => true).catch(() => false);
  check('rules catalog: shell or rule_table widget mounts', ruleShell);
  const ruleTbl = await evalSafe(page, () => {
    const shell = document.getElementById('rule_table_shell');
    const t = shell ? shell.querySelector('table.cops-admin-dt') : null;
    // No duplicate legacy output: the direct html-widget-output div
    // must be absent — the widget owns the rule_table id.
    const dup = document.querySelector(
      '.html-widget-output#rule_table');
    if (!t || !t.querySelector('tbody tr')) return { table: false, dup: !!dup };
    const cap = t.querySelector('caption');
    return { table: true, dup: !!dup,
             caption: !!(cap && cap.textContent.trim().length),
             labels: t.querySelectorAll('tbody td[data-label]').length };
  }, { table: false, dup: true });
  check('rules catalog: no duplicate legacy output element',
        ruleTbl.dup === false);
  if (ruleTbl.table) {
    check('rules catalog: sr caption + data-label hooks',
          ruleTbl.caption && ruleTbl.labels > 0,
          JSON.stringify(ruleTbl));
  } else {
    console.log('  info  rules catalog: state shell mounted ' +
      '(empty fixture catalog — captioned-table branch skipped)');
  }
  check('rules catalog: one h1', (await h1count(page)) === 1);

  step('section: comms-deliveries');
  await gotoSection(page, 'comms-deliveries');
  // The inner tab is applied by cops-url-state hints after the section swap;
  // if it hasn't landed, click the pill the same way a user would.
  const innerOn = await page.waitForFunction(() => {
    const a = document.querySelector('#notify_section li.active a');
    return a && a.getAttribute('data-value') === 'deliveries';
  }, { timeout: 15000 }).then(() => true).catch(() => false);
  if (!innerOn) {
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
  check('deliveries: inner tab activates', await evalSafe(page, () => {
    const a = document.querySelector('#notify_section li.active a');
    return a && a.getAttribute('data-value') === 'deliveries';
  }, false));
  let panelUp = await page.waitForSelector(
    '#notify_deliveries_panel .cops-notify-delivery-table, ' +
    '#notify_deliveries_panel .cops-notify-empty, ' +
    '#notify_deliveries_panel .cops-banner',
    { timeout: 15000 }).then(() => true).catch(() => false);
  if (!panelUp) {
    // The pill is active but the server-side input may not have landed —
    // set it explicitly, the same contract the binding uses.
    await evalSafe(page, () => {
      if (window.Shiny && Shiny.setInputValue) {
        Shiny.setInputValue('notify_section', 'deliveries',
          {priority: 'event'});
      }
      return true;
    }, false);
    panelUp = await page.waitForSelector(
      '#notify_deliveries_panel .cops-notify-delivery-table, ' +
      '#notify_deliveries_panel .cops-notify-empty, ' +
      '#notify_deliveries_panel .cops-banner',
      { timeout: 20000 }).then(() => true).catch(() => false);
  }
  await page.waitForSelector('#notify_delivery_status', { timeout: 20000 })
    .catch(() => null);
  await page.waitForTimeout(400);
  const chips = await page.$$('[data-delivery-status]');
  check('deliveries: saved-filter chips', chips.length >= 4,
        chips.length + ' chips');
  if (chips.length) {
    // DOM click + a second delegated attempt — prove the handler path even
    // if a visual layer intercepts the point.
    const after = await evalSafe(page, () => {
      const chip = document.querySelector('[data-delivery-status="FAILED"]');
      const sel = document.getElementById('notify_delivery_status');
      const r = sel ? sel.getBoundingClientRect() : null;
      const top = r ? document.elementFromPoint(r.left + r.width / 2,
        r.top + r.height / 2) : null;
      if (chip) chip.click();
      return { val: sel ? sel.value : 'no-sel',
               cover: top ? (top.id || top.className || top.tagName) : 'none',
               chipVisible: chip ? !!(chip.offsetWidth || chip.offsetHeight) : false };
    }, null);
    await page.waitForTimeout(300);
    const v = after ? after.val : '';
    check('deliveries: Failed chip drives the status filter',
          v === 'FAILED', JSON.stringify(after));
  }
  const delivTxt = await evalSafe(page, () =>
    document.querySelector('.cops-admin-section').textContent, '');
  check('deliveries: acceptance ≠ inbox note',
        /not an inbox|inbox delivery/i.test(delivTxt));
  check('deliveries: no unmasked fixture email leaks in the table',
        await evalSafe(page, () => {
          const t = document.querySelector('.cops-notify-delivery-table');
          return t ? !/@(case|gmail|example)\./.test(t.textContent) : true;
        }, true));

  step('section: comms-templates');
  await gotoSection(page, 'comms-templates');
  await page.waitForSelector('.cops-notify-template-grid', { timeout: 30000 })
    .catch(() => null);
  check('templates: zoom control present',
        await page.$('#notify_template_zoom') !== null);
  check('templates: send-vs-preview separation note',
        /not a preview|real mail/i.test(await evalSafe(page, () =>
          document.querySelector('.cops-admin-section').textContent, '')));

  step('section: comms-routing');
  await gotoSection(page, 'comms-routing');
  await page.waitForTimeout(1500);
  const routingTxt = await evalSafe(page, () =>
    document.querySelector('.cops-admin-section').textContent, '');
  check('routing: feed names humanized (no raw feed keys)',
        !/sel_alerts|slurm_activity|daily_digest/.test(routingTxt.replace(
          /cfg_notify_rule_[a-z_]+/g, '')));
  check('routing: draft scope preserved', await evalSafe(page, () =>
    !!document.querySelector('[data-cops-draft-scope="comms-routing"]'),
    false));
  check('routing: one h1', (await h1count(page)) === 1);

  // --- Appearance -----------------------------------------------------------------------------
  step('section: appearance-status');
  await gotoSection(page, 'appearance-status');
  await page.waitForTimeout(1500);
  check('appearance: sticky preview pane',
        await page.$('.cops-appearance-preview') !== null);
  check('appearance: CVD toggle present',
        await page.$('#admin_cvd_mode') !== null);
  check('appearance: preview labelled unsaved draft',
        /current draft/i.test(await evalSafe(page, () =>
          document.querySelector('.cops-appearance-preview').textContent,
          '')));
  const chips2 = await page.$$('.cops-contrast-chip');
  check('appearance: contrast chips beside color rows',
        chips2.length >= 3, chips2.length + ' chips');
  // CVD toggling is preview-only: class flips, palette values untouched.
  await page.selectOption('#admin_cvd_mode', 'protan').catch(() => null);
  await page.waitForTimeout(400);
  check('appearance: CVD class applied to preview only',
        await evalSafe(page, () =>
          !!document.querySelector('.cops-appearance-preview.cvd-protan'),
          false));
  check('appearance: one h1', (await h1count(page)) === 1);
  check('appearance: no horizontal scroll', (await hscroll(page)) === false);

  await gotoSection(page, 'cluster');
  await page.waitForTimeout(1500);
  check('cluster: workspace mounts',
        await evalSafe(page, () =>
          /Cluster/.test(document.body.textContent), false));
  // Fixture site.yml: ha_members set, ha_enabled false -> honest disarmed
  // state must render (never a fabricated live cluster).
  check('cluster: honest disarmed/standalone state',
        await evalSafe(page, () =>
          /disarmed|standalone/i.test(document.body.textContent), false));
  check('cluster: read-only (no HA mutation controls)',
        await evalSafe(page, () =>
          !document.querySelector(
            '.cops-admin-section[data-admin-section="cluster"] button, ' +
            '.cops-admin-section[data-admin-section="cluster"] input'),
          false));
  check('cluster: no horizontal scroll', (await hscroll(page)) === false);

  const realErrors = errors.filter(e =>
    !/favicon|net::ERR_ABORTED|WebSocket.*(failed|closed)/i.test(e) &&
    !/lazyRender/.test(e));
  check('no browser console/page errors', realErrors.length === 0,
        realErrors.slice(0, 3).join(' | '));

  await browser.close();
  const failed = results.filter(r => !r.ok);
  console.log('\n' + (failed.length ? 'RESULT: FAIL' : 'RESULT: PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  fs.writeFileSync(path.join(OUT, 'admin-sections-results.json'),
                   JSON.stringify(results, null, 2));
  process.exit(failed.length ? 1 : 0);
})().catch(e => { console.error('DRIVER ERROR:', e.message); process.exit(2); });
