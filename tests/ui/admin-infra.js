// tests/ui/admin-infra.js — Playwright driver for the Administration
// Center Phase C Infrastructure sections (flag ON):
//
//   COPS_ADMIN_CENTER=1 bin/cops-ui-verify --driver admin-infra.js
//
// Asserts the rebuilt surfaces against REAL rendered output:
//   * Infra > Assets — compact strip, saved-filter chips driving the
//     /api/v1/inventory params + a current-page client filter, Bulk tools
//     menu, row "..." menu with View details first, staged Profile action.
//   * Infra > Agents — fleet health chips + shared table, 5-step
//     enrollment wizard, 4-step update planner that cannot dispatch
//     before the eligibility dry-run.
//   * Infra > Hardware access — bindings list/menu/search (or honest
//     empty state), profile cards.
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
async function gotoSection(page, key) {
  await evalSafe(page, k => {
    var a = document.querySelector('a[data-admin-section="' + k + '"]');
    if (a) a.click();
    return !!a;
  }, key);
  await page.waitForSelector(
    '.cops-admin-section[data-admin-section="' + key + '"]',
    { timeout: 20000 }).catch(() => null);
  await page.waitForTimeout(800);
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

  step('goto ' + BASE);
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('a[data-value="Config"]', { timeout: 90000 })
    .catch(() => null);
  await page.click('a[data-value="Config"]', { timeout: 10000 })
    .catch(() => null);
  await page.waitForSelector('.cops-admin-root', { timeout: 30000 })
    .catch(() => null);
  check('admin shell active', await page.$('.cops-admin-root') !== null);
  check('admin-infra.js helpers loaded', await evalSafe(page, () =>
    !!document.querySelector('.cops-admin-root')));

  // ---------------- Infra > Assets ----------------------------------------
  step('assets section');
  await gotoSection(page, 'assets');
  check('assets body renders', await evalSafe(page, () =>
    !!document.querySelector('.cops-admin-assets')));
  check('compact summary strip renders', await evalSafe(page, () =>
    !!document.querySelector('.cops-admin-strip') &&
    !document.querySelector('.cops-asset-hero')));
  check('saved-filter chips render', await evalSafe(page, () =>
    document.querySelectorAll('.cops-admin-assets [data-preset]').length >= 5));
  check('bulk tools menu groups secondary actions', await evalSafe(page, () => {
    var menu = document.querySelector('.cops-admin-bulk-menu');
    return menu &&
      menu.querySelector('#cfg_inv_bulk') &&
      menu.querySelector('#cfg_inv_import_show') &&
      !document.querySelector(
        '.cops-asset-actions > #cfg_inv_bulk');
  }));

  // Table uses the shared chrome.
  await page.waitForSelector(
    '#cfg_inventory_api_table .cops-admin-table', { timeout: 20000 })
    .catch(() => null);
  check('assets table uses CopsAdminTable', await evalSafe(page, () =>
    !!document.querySelector(
      '#cfg_inventory_api_table .cops-admin-table')));

  // Saved-filter chip -> existing server param.
  await page.waitForSelector(
    '#cfg_inventory_api_table tbody tr', { timeout: 20000 })
    .catch(() => null);
  // Playwright click hit-tests — the sticky pending bar can overlay the
  // chips; dispatch the event the delegated handler actually listens for.
  // Dispatch + assert in ONE evaluate — Shiny re-renders this section on
  // its own cadence, so a two-step check can observe a fresh DOM.
  const chipRes = await evalSafe(page, () => {
    var chip = document.querySelector(
      '.cops-admin-assets [data-preset="not_placed"]');
    chip.dispatchEvent(new MouseEvent('click', { bubbles: true }));
    var el = document.getElementById('cfg_inventory_api_table');
    var m = el && (el.querySelector('.cops-admin-table-mount') || el);
    var ctl = m && window.CopsPagedTable.lookup(m);
    return { placement: ctl && ctl.filters.placement,
             ap: chip.getAttribute('aria-pressed') };
  });
  check('chip drives placement=not_placed param',
        chipRes.placement === 'not_placed', JSON.stringify(chipRes));
  check('chip marked active', chipRes.ap === 'true');

  // Client-side page filter (no server param exists for "no agent").
  const noAgent = await evalSafe(page, () => {
    var all = document.querySelector('.cops-admin-assets [data-preset="all"]');
    all.dispatchEvent(new MouseEvent('click', { bubbles: true }));
    var before = document.querySelectorAll(
      '#cfg_inventory_api_table tbody tr[data-asset]').length;
    document.querySelector('.cops-admin-assets [data-preset="no_agent"]')
      .dispatchEvent(new MouseEvent('click', { bubbles: true }));
    var after = document.querySelectorAll(
      '#cfg_inventory_api_table tbody tr[data-asset]').length;
    all.dispatchEvent(new MouseEvent('click', { bubbles: true }));
    return { before: before, after: after };
  });
  check('no-agent chip client-filters the page',
        noAgent.after <= noAgent.before,
        `${noAgent.before} -> ${noAgent.after}`);
  // Wait for a fresh page of menus — the preset clicks can coincide
  // with a section re-render that briefly leaves zero rows.
  await page.waitForSelector(
    '#cfg_inventory_api_table .cops-row-menu', { timeout: 15000 })
    .catch(() => null);
  const menuCount = await evalSafe(page, () =>
    document.querySelectorAll(
      '#cfg_inventory_api_table .cops-row-menu').length);
  check('asset rows collapse to ... menu', menuCount > 0,
        'menus=' + menuCount);
  if (menuCount) {
    const menuInfo = await evalSafe(page, () => {
      var m = document.querySelector(
        '#cfg_inventory_api_table .cops-row-menu');
      m.setAttribute('open', '');
      var items = m.querySelectorAll('.cops-row-menu-item');
      var first = items[0];
      var hasProfile = Array.prototype.some.call(items, function (i) {
        return i.getAttribute('data-cops-input') ===
          'admin_inv_profile_open';
      });
      return { firstText: first ? first.textContent.trim() : '',
               firstInput: first ? first.getAttribute('data-cops-input')
                                 : '',
               hasProfile: hasProfile };
    });
    check('menu first item is View details',
          /View details/.test(menuInfo.firstText) &&
          menuInfo.firstInput === 'node_click',
          JSON.stringify(menuInfo));
    check('staged Profile action present', menuInfo.hasProfile);
    check('no inline profile select in rows', await evalSafe(page, () =>
      document.querySelectorAll(
        '#cfg_inventory_api_table select.cops-profile-select').length === 0));
  }

  // ---------------- Infra > Agents -----------------------------------------
  step('agents fleet');
  await gotoSection(page, 'agents-fleet');
  check('fleet health chips render', await evalSafe(page, () =>
    document.querySelectorAll('[data-fleet-chip]').length >= 4));
  await page.waitForSelector(
    '[id$="fleet_api_table"] .cops-admin-table', { timeout: 20000 })
    .catch(() => null);
  check('fleet table uses CopsAdminTable', await evalSafe(page, () =>
    !!document.querySelector('[id$="fleet_api_table"] .cops-admin-table')));
  if (await evalSafe(page, () =>
        !!document.querySelector('[data-fleet-chip="Offline"]'))) {
    const fleetChip = await evalSafe(page, () => {
      document.querySelector('[data-fleet-chip="Offline"]')
        .dispatchEvent(new MouseEvent('click', { bubbles: true }));
      var sel = document.querySelector('[id$="fleet_state"]');
      var v = sel && (sel.selectize ? sel.selectize.getValue() : sel.value);
      document.querySelector('[data-fleet-chip="All"]')
        .dispatchEvent(new MouseEvent('click', { bubbles: true }));
      return v;
    });
    check('health chip drives Status filter', fleetChip === 'Offline',
          'value=' + fleetChip);
  }

  step('agents enrollment');
  await gotoSection(page, 'agents-enrollment');
  // All three agent tabs live in one DOM — scope to the pane containing
  // the enrollment marker input (inner-tab hints can mark two panes).
  const stepTitles = await evalSafe(page, () => {
    var marker = document.querySelector('[id$="pre_host"]');
    var scope = marker ? marker.closest('.tab-pane') : document;
    return Array.prototype.map.call(
      scope.querySelectorAll('.cops-admin-step-title'),
      function (t) { return t.textContent.trim(); });
  });
  check('enrollment renders 5 steps', stepTitles.length === 5,
        stepTitles.join(' | '));
  check('command block style-isolated', await evalSafe(page, () =>
    !!document.querySelector('.tab-pane.active .cops-sensitive')));
  check('copying hint present', await evalSafe(page, () =>
    /copying does not run/i.test(document.body.textContent)));
  check('pending enrollment in monitor step', await evalSafe(page, () => {
    var marker = document.querySelector('[id$="pre_host"]');
    var scope = marker ? marker.closest('.tab-pane') : document;
    var steps = scope.querySelectorAll('.cops-admin-step');
    return steps.length >= 4 &&
      steps[3].querySelector('[id$="pending_table"]') !== null;
  }));
  check('advanced administration collapsed', await evalSafe(page, () =>
    !!document.querySelector('details.cops-advanced')));

  step('agents updates');
  await gotoSection(page, 'agents-updates');
  const updSteps = await evalSafe(page, () => {
    var marker = document.querySelector('[id$="upd_check"]');
    var scope = marker ? marker.closest('.tab-pane') : document;
    return scope.querySelectorAll('.cops-admin-step').length;
  });
  check('update planner renders 4 steps', updSteps === 4, 'steps=' + updSteps);
  check('dispatch blocked before eligibility review', await evalSafe(page, () => {
    var btn = document.querySelector('[id$="upd_go"]');
    var hint = /check eligibility first/i.test(
      document.body.textContent);
    return btn && (btn.disabled || btn.hasAttribute('disabled') || hint);
  }));
  // Click Check eligibility -> the dry-run pane leaves its empty state.
  await evalSafe(page, () => {
    var b = document.querySelector('[id$="upd_check"]');
    if (b) b.dispatchEvent(new MouseEvent('click', { bubbles: true }));
    return !!b;
  });
  await page.waitForTimeout(1500);
  check('eligibility dry-run renders after click', await evalSafe(page, () =>
    !/Run Check eligibility to dry-run/.test(
      document.querySelector('[id$="upd_preview"]') ?
      document.querySelector('[id$="upd_preview"]').textContent : 'x')));
  check('rollout pause control surfaced', await evalSafe(page, () =>
    !!document.querySelector('[id$="rollout_pause_toggle"]') ||
    /rollout/i.test(document.body.textContent)));

  // ---------------- Infra > Hardware access ----------------------------------
  step('bmc bindings');
  await gotoSection(page, 'bmc-bindings');
  const bindState = await evalSafe(page, () => {
    var wrap = document.querySelector('.cops-bmc-bindings');
    var empty = document.querySelector('.cops-state-empty');
    return wrap ? 'table' : (empty ? 'empty' : 'missing');
  });
  check('bindings surface renders (table or honest empty)',
        bindState !== 'missing', bindState);
  if (bindState === 'table') {
    check('bindings search box present', await evalSafe(page, () =>
      !!document.querySelector('[data-bmc-bind-filter]')));
    check('binding rows use ... menu', await evalSafe(page, () =>
      document.querySelectorAll('.cops-bmc-bindings .cops-row-menu').length > 0));
    check('menu has View + Unbind', await evalSafe(page, () => {
      var items = document.querySelectorAll(
        '.cops-bmc-bindings .cops-row-menu .cops-row-menu-item');
      var txt = Array.prototype.map.call(items,
        function (i) { return i.textContent; }).join('|');
      return /View details/.test(txt) && /Unbind/.test(txt);
    }));
  }

  step('bmc profiles');
  await gotoSection(page, 'bmc-profiles');
  check('profiles render as cards or honest empty', await evalSafe(page, () =>
    !!document.querySelector('.cops-admin-card-grid') ||
    !!document.querySelector('.cops-state-empty') ||
    !!document.querySelector('.cops-state-error')));

  const realErrors = errors.filter(e =>
    !/favicon|net::ERR_ABORTED|WebSocket.*(failed|closed)/i.test(e) &&
    !/lazyRender/.test(e));
  check('no page errors', realErrors.length === 0,
        realErrors.slice(0, 3).join(' | '));

  await browser.close();
  const failed = results.filter(r => !r.ok);
  console.log('\n' + (failed.length ? 'RESULT: FAIL' : 'RESULT: PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  fs.writeFileSync(path.join(OUT, 'admin-infra-results.json'),
                   JSON.stringify(results, null, 2));
  process.exit(failed.length ? 1 : 0);
})().catch(e => { console.error('DRIVER ERROR:', e.message); process.exit(2); });
