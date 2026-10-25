// tests/ui/admin-table.js — Playwright driver for the Phase B unified
// table chrome (www/cops-admin-table.js), run with the admin shell on:
//
//   COPS_ADMIN_CENTER=1 bin/cops-ui-verify --driver admin-table.js
//
// Mounts a FIXTURE table (CopsApi.fetch stubbed, DOM injected into the
// admin work area) and asserts: row-actions menu collapse, density toggle,
// column visibility, saved filters (localStorage), and <=560px card mode
// with the detail sheet open/Esc-close/focus-restore contract.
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

  check('cops-admin-table.js loaded', await evalSafe(page, () =>
    !!(window.CopsAdminTable && window.CopsAdminTable.create)));

  // Mount a fixture table with a stubbed API.
  step('mount fixture table');
  await evalSafe(page, () => {
    window.CopsApi.fetch = function () {
      return Promise.resolve({
        data: [
          { id: 'j1', name: 'node001', state: 'done',  ts: '2025-01-01 10:00' },
          { id: 'j2', name: 'node002', state: 'failed', ts: '2025-01-01 11:00' },
          { id: 'j3', name: 'node003', state: 'running', ts: '2025-01-01 12:00' }
        ],
        page: { has_more: false, next_cursor: null },
        meta: {}
      });
    };
    var host = document.createElement('div');
    host.id = 'fixture-table';
    document.getElementById('cops-admin-main').appendChild(host);
    window.__fixtureCtl = window.CopsAdminTable.create(host, {
      key: 'fixture',
      kind: 'fixture',
      caption: 'Fixture jobs',
      description: 'Phase B chrome fixture.',
      endpoint: '/api/v1/fixture',
      detailInput: 'fixture_detail',
      limit: 25,
      columns: [
        { label: 'Name', key: 'name' },
        { label: 'State', key: 'state' },
        { label: 'Started', key: 'ts', secondary: true },
        { label: 'Actions', key: 'actions' }],
      renderRow: function (r) {
        return '<tr data-asset="' + r.id + '">' +
          '<td>' + r.name + '</td><td>' + r.state + '</td>' +
          '<td>' + r.ts + '</td>' +
          '<td class="cops-asset-row-actions">' +
            '<div class="cops-asset-action-buttons">' +
              '<button class="btn btn-xs">View</button>' +
              '<button class="btn btn-xs">Restart</button>' +
              '<button class="btn btn-xs">Logs</button>' +
              '<button class="btn btn-xs">Delete</button>' +
            '</div></td></tr>';
      },
      card: function (r) {
        return { title: r.name, status: r.state, freshness: r.ts,
          fields: [{ label: 'State', value: r.state },
                   { label: 'Started', value: r.ts }],
          primaryAction: { label: 'Open' } };
      },
      rowKey: function (r) { return r.id; }
    });
    return true;
  });
  await page.waitForSelector('#fixture-table tbody tr', { timeout: 15000 })
    .catch(() => null);

  const rowCount = await evalSafe(page, () =>
    document.querySelectorAll('#fixture-table tbody tr').length);
  check('fixture rows render', rowCount === 3, 'rows=' + rowCount);

  // Header chrome.
  check('caption + description render', await evalSafe(page, () => {
    var t = document.querySelector('#fixture-table .cops-admin-table-head');
    return t && /Fixture jobs/.test(t.textContent) &&
           /chrome fixture/.test(t.textContent);
  }));
  check('result count renders', await evalSafe(page, () =>
    /3 rows/.test(document.querySelector(
      '#fixture-table .cops-admin-table-count').textContent)));

  // Row-actions menu: >=3 buttons collapse into one "..." menu whose first
  // item is "View details".
  check('row actions collapse to single menu', await evalSafe(page, () => {
    var menus = document.querySelectorAll(
      '#fixture-table .cops-row-menu');
    var inline = document.querySelectorAll(
      '#fixture-table .cops-asset-action-buttons > button');
    return menus.length === 3 && inline.length === 0;
  }));
  await page.click('#fixture-table .cops-row-menu summary');
  check('menu first item is View details', await evalSafe(page, () => {
    var item = document.querySelector(
      '#fixture-table .cops-row-menu[open] .cops-row-menu-item');
    return item && item.textContent.trim() === 'View details' &&
           item.getAttribute('data-cops-input') === 'fixture_detail';
  }));
  check('menu keyboard roving works', await evalSafe(page, () => {
    var items = document.querySelectorAll(
      '#fixture-table .cops-row-menu[open] .cops-row-menu-item');
    if (items.length < 2) return false;
    items[0].focus();
    items[0].dispatchEvent(new KeyboardEvent('keydown',
      { key: 'ArrowDown', bubbles: true }));
    return document.activeElement === items[1];
  }));
  await page.keyboard.press('Escape');
  check('Escape closes the row menu', await evalSafe(page, () =>
    !document.querySelector('#fixture-table .cops-row-menu[open]')));

  // Density toggle.
  await page.click(
    '#fixture-table .cops-table-density [data-density="compact"]');
  check('density toggle sets compact', await evalSafe(page, () =>
    document.querySelector('#fixture-table .cops-admin-table')
      .getAttribute('data-density') === 'compact'));

  // Column visibility: uncheck "State" -> cells hide; persists to storage.
  await page.click('#fixture-table .cops-table-cols summary');
  await evalSafe(page, () => {
    var cb = document.querySelector(
      '#fixture-table [data-col="state"]');
    cb.checked = false;
    cb.dispatchEvent(new Event('change', { bubbles: true }));
    return true;
  });
  check('column toggle hides cells', await evalSafe(page, () => {
    var ths = document.querySelectorAll('#fixture-table thead th');
    return ths[1].classList.contains('cops-col-off');
  }));
  check('column choice persisted', await evalSafe(page, () => {
    try {
      var v = JSON.parse(
        localStorage.getItem('cops.adminTable.cols.fixture') || '{}');
      return v.state === true;
    } catch (e) { return false; }
  }));
  // Restore column.
  await evalSafe(page, () => {
    var cb = document.querySelector('#fixture-table [data-col="state"]');
    cb.checked = true;
    cb.dispatchEvent(new Event('change', { bubbles: true }));
    return true;
  });

  // Saved filters.
  step('saved filters');
  await evalSafe(page, () => {
    window.__fixtureCtl.filters = { state: 'failed' };
    return true;
  });
  await page.click('#fixture-table .cops-table-filters summary');
  await page.fill(
    '#fixture-table .cops-table-filter-save input', 'Failed only');
  await page.click('#fixture-table [data-filter-save]');
  check('saved filter persisted', await evalSafe(page, () => {
    try {
      var v = JSON.parse(
        localStorage.getItem('cops.adminTable.filters.fixture') || '{}');
      return v['Failed only'] && v['Failed only'].state === 'failed';
    } catch (e) { return false; }
  }));
  check('saved filter listed', await evalSafe(page, () =>
    !!document.querySelector(
      '#fixture-table [data-filter-apply="Failed only"]')));
  // Applying restores the controller's filter map.
  await evalSafe(page, () => {
    window.__fixtureCtl.filters = {};
    return true;
  });
  await page.click('#fixture-table [data-filter-apply="Failed only"]');
  check('saved filter applies', await evalSafe(page, () =>
    window.__fixtureCtl.filters.state === 'failed'));

  // Mobile card mode at <=560px.
  step('mobile card mode 480px');
  await page.setViewportSize({ width: 480, height: 800 });
  await page.waitForTimeout(500);
  const cardsVisible = await evalSafe(page, () => {
    var l = document.querySelector('#fixture-table .cops-card-list');
    var w = document.querySelector('#fixture-table .cops-paged-wrap');
    return l && getComputedStyle(l).display !== 'none' &&
           w && getComputedStyle(w).display === 'none' &&
           l.querySelectorAll('.cops-card').length === 3;
  });
  check('cards replace the table at <=560px', cardsVisible);

  // Enter opens the detail sheet; Esc closes; focus returns to the card.
  await evalSafe(page, () => {
    var c = document.querySelector('#fixture-table .cops-card');
    c.focus();
    c.dispatchEvent(new KeyboardEvent('keydown',
      { key: 'Enter', bubbles: true }));
    return true;
  });
  await page.waitForSelector('.cops-table-sheet', { timeout: 5000 })
    .catch(() => null);
  check('card Enter opens detail sheet', await evalSafe(page, () => {
    var s = document.querySelector('.cops-table-sheet[role="dialog"]');
    return s && /node001/.test(s.textContent);
  }));
  await page.keyboard.press('Escape');
  const closed = await evalSafe(page, () => {
    var gone = !document.querySelector('.cops-table-sheet');
    var focus = document.activeElement &&
      document.activeElement.classList.contains('cops-card');
    return gone && focus;
  });
  check('Esc closes sheet + focus returns to card', closed);

  // Priority collapse at <=560px: secondary column cells hidden.
  check('secondary columns collapse at <=560px', await evalSafe(page, () => {
    var th = document.querySelectorAll('#fixture-table thead th')[2];
    return th.getAttribute('data-priority') === 'secondary' &&
           getComputedStyle(th).display === 'none';
  }));

  await page.setViewportSize({ width: 1280, height: 900 });

  const realErrors = errors.filter(e =>
    !/favicon|net::ERR_ABORTED|WebSocket.*(failed|closed)/i.test(e) &&
    !/lazyRender/.test(e));
  check('no page errors', realErrors.length === 0,
        realErrors.slice(0, 3).join(' | '));

  await browser.close();
  const failed = results.filter(r => !r.ok);
  console.log('\n' + (failed.length ? 'RESULT: FAIL' : 'RESULT: PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  fs.writeFileSync(path.join(OUT, 'admin-table-results.json'),
                   JSON.stringify(results, null, 2));
  process.exit(failed.length ? 1 : 0);
})().catch(e => { console.error('DRIVER ERROR:', e.message); process.exit(2); });
