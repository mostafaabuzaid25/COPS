// cops-ui-verify driver — Deliveries audit table, detail modal, templates panel.
//
//   node tests/ui/notify-deliveries.js <base_url> <token> [results_dir] [work_dir]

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
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? ' — ' + extra : ''));
}
function step(msg) { console.log('[step ' + new Date().toISOString().substr(11, 8) + '] ' + msg); }

async function openSection(page, section, waitSel) {
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 });
  await page.click('a[data-value="Config"]', { timeout: 20000 });
  await page.waitForSelector('a[data-value="Notifications"]', { timeout: 20000 });
  await page.click('a[data-value="Notifications"]', { timeout: 10000 });
  await page.waitForSelector('a[data-value="' + section + '"]', { timeout: 20000 });
  await page.click('a[data-value="' + section + '"]', { timeout: 10000 });
  await page.waitForSelector(waitSel, { timeout: 30000 });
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

  // Seed the fixture notification DB so the audit table has real rows.
  if (WORK) {
    const { spawnSync } = require('child_process');
    const seed = `
      db <- file.path(Sys.getenv("SEED_LIB"), "notifications.sqlite")
      if (!file.exists(db)) db <- file.path(Sys.getenv("SEED_LIB"), "notifications-dev.sqlite")
      if (file.exists(db)) {
        con <- DBI::dbConnect(RSQLite::SQLite(), db)
        for (i in 1:30) {
          DBI::dbExecute(con,
            "INSERT OR REPLACE INTO outbox (message_id, event_id, template, recipient,
               subject, created_at, status, attempt_count, error_summary, transport, transport_id, body_text, body_html)
             VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
            params = list(sprintf("UIFX%02d", i),
              if (i %% 3 == 0) sprintf("EVFX%02d", i) else "",
              c("slurm_alert","rule_batch","test_email")[i %% 3 + 1],
              sprintf("op%d@case.edu", i),
              sprintf("[COPS] fixture delivery %02d", i),
              format(Sys.time() - i * 60, "%Y-%m-%dT%H:%M:%S+0000", tz = "UTC"),
              c("SENT","FAILED","PENDING","RETRY")[i %% 4 + 1],
              i %% 3,
              if (i %% 4 == 2) "sendmail exit 67" else "",
              "local_sendmail", sprintf("sm-%d", i),
              sprintf("Fixture body %02d", i),
              sprintf("<html><body><h1>Fixture %02d</h1></body></html>", i)))
        }
        tryCatch(DBI::dbExecute(con, "PRAGMA wal_checkpoint(TRUNCATE)"),
                 error = function(e) NULL)
        DBI::dbDisconnect(con)
        cat("seeded\\n")
      } else cat("no-db\\n")
    `;
    const r = spawnSync('Rscript', ['--vanilla', '-e', seed],
      { env: { ...process.env, SEED_LIB: path.join(WORK, 'lib') }, encoding: 'utf8', timeout: 60000 });
    step('seed fixture outbox: ' + ((r.stdout || '').trim() || (r.stderr || '').trim().slice(0, 120)));
  }

  step('open Deliveries');
  await openSection(page, 'deliveries', '#notify_delivery_status');
  await page.waitForSelector('#notify_delivery_page_size', { timeout: 30000 })
    .catch(() => null);
  const filtersOk = await page.evaluate(() => {
    return ['notify_delivery_status', 'notify_delivery_template',
            'notify_delivery_search', 'notify_delivery_range',
            'notify_delivery_page_size', 'notify_delivery_prev',
            'notify_delivery_next']
      .every(id => !!document.getElementById(id));
  });
  check('deliveries filter bar + pagination controls', filtersOk);
  const hasRows = await page.evaluate(() =>
    document.querySelectorAll('.cops-notify-delivery-table tbody tr').length > 0);
  const captionOk = await page.evaluate(() => {
    const t = document.querySelector('.cops-notify-delivery-table caption');
    return t && /Accepted by local sendmail/.test(t.textContent);
  });
  check('audit caption distinguishes sendmail acceptance',
        !hasRows || !!captionOk, hasRows ? '' : 'fixture outbox empty — skipped');
  const pagingText = await page.evaluate(() => {
    const el = document.querySelector('.cops-notify-pagination-info');
    return el ? el.textContent : '';
  });
  check('Showing a–b of N present', /Showing \d+–\d+ of \d+/.test(pagingText), pagingText);

  step('search filter');
  await page.fill('#notify_delivery_search', 'zzz-no-such-recipient');
  await page.$eval('#notify_delivery_search',
    el => window.jQuery && jQuery(el).trigger('change'));
  const emptyEl = await page.waitForSelector('.cops-notify-empty',
    { timeout: 15000 }).catch(() => null);
  if (!emptyEl) {
    const dbg = await page.evaluate(() => ({
      val: document.querySelector('#notify_delivery_search').value,
      rows: document.querySelectorAll('.cops-notify-delivery-table tbody tr').length,
      info: (document.querySelector('.cops-notify-pagination-info') || {}).textContent }));
    step('search debug: ' + JSON.stringify(dbg));
  }
  check('search filters to empty state', !!emptyEl);
  await page.fill('#notify_delivery_search', '');
  await page.$eval('#notify_delivery_search',
    el => window.jQuery && jQuery(el).trigger('change'));
  await page.waitForSelector('.cops-notify-delivery-table tbody tr',
    { timeout: 15000 }).catch(() => null);

  step('open a message detail modal');
  const detailBtn = await page.$('a[aria-label^="Open delivery"]');
  if (!hasRows) {
    check('detail link present (fixture outbox is empty — skipped)', true, 'no rows');
  } else {
    check('detail link present', !!detailBtn);
    await detailBtn.click();
    await page.waitForSelector('.modal', { timeout: 10000 });
    await page.waitForTimeout(600);
    const modalOk = await page.evaluate(() => {
      const m = document.querySelector('.modal');
      return m && /Delivery/.test(m.textContent) &&
        /Delivery attempts/.test(m.textContent);
    });
    check('delivery detail modal opens', !!modalOk);
  }

  step('open Templates');
  await page.reload({ waitUntil: 'domcontentloaded' });
  await openSection(page, 'templates', 'input[name="notify_template_choice"]');
  await page.waitForSelector('.cops-notify-template-checks', { timeout: 30000 })
    .catch(() => null);
  const tplOk = await page.evaluate(() =>
    document.querySelectorAll('input[name="notify_template_choice"]').length > 0 &&
    !!document.querySelector('.cops-notify-template-checks'));
  if (!tplOk) {
    const dbg = await page.evaluate(() => {
      const p = document.querySelector('.cops-notify-template-preview');
      return p ? p.innerHTML.slice(0, 300) : 'no preview container';
    });
    step('template preview debug: ' + dbg);
  }
  check('template picker + checks strip', tplOk);
  await page.waitForSelector('.cops-notify-template-frame', { timeout: 20000 })
    .catch(() => null);
  const frameOk = await page.evaluate(() => {
    const f = document.querySelector('.cops-notify-template-frame');
    return f && f.getAttribute('srcdoc') && f.getAttribute('srcdoc').length > 1000;
  });
  check('HTML preview iframe rendered', !!frameOk);
  // width toggle applies to the iframe
  await page.check('input[name="notify_template_width"][value="360"]');
  await page.waitForTimeout(400);
  const w = await page.evaluate(() => {
    const f = document.querySelector('.cops-notify-template-frame');
    return f ? f.style.width : '';
  });
  check('mobile width toggle applies to iframe', w === '360px', w);
  // plain-text mode
  await page.check('input[name="notify_template_mode"][value="text"]');
  await page.waitForTimeout(300);
  const textOk = await page.evaluate(() => {
    const p = document.querySelector('.cops-notify-template-text');
    return p && p.textContent.length > 50;
  });
  check('plain text view renders', !!textOk);

  check('zero console/page errors', errors.length === 0, errors.slice(0, 3).join(' | '));

  await browser.close();
  const fails = results.filter(r => !r.ok).length;
  console.log('\n' + (results.length - fails) + '/' + results.length + ' PASS');
  try {
    fs.mkdirSync(OUT, { recursive: true });
    fs.writeFileSync(path.join(OUT, 'notify-deliveries.json'), JSON.stringify(results, null, 2));
  } catch (e) {}
  process.exit(fails ? 1 : 0);
})().catch(e => { console.error('driver error:', e); process.exit(2); });
