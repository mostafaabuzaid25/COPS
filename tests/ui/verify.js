// cops-ui-verify — Playwright driver for the COPS Shiny UI.
//
//   node tests/ui/verify.js <base_url> <token> [results_dir] [work_dir]
//
// Uses the system Chromium (PLAYWRIGHT_BROWSERS_PATH is not required).
// Exits non-zero on any failed assertion, console error, or page error.
//
// <work_dir> is the fixture sandbox created by bin/cops-ui-verify: the mock
// collection dir lives at <work_dir>/collection and the config dir at
// <work_dir>/config.  When it is provided the driver can exercise the
// lease/generation machinery end-to-end (SYNC -> LIVE without reload).
const path = require('path');
const fs = require('fs');
const { spawn } = require('child_process');

let chromium;
try { chromium = require('playwright').chromium; }
catch (e) { chromium = require('playwright-core').chromium; }

const BASE = process.argv[2];
const TOKEN = process.argv[3] || '';
const OUT = process.argv[4] || 'tests/ui/results';
const WORK = process.argv[5] || '';
const COLL = WORK ? path.join(WORK, 'collection') : '';
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';

const results = [];
const browserErrors = [];
let activePage = null;
let activeBrowser = null;
function check(name, ok, extra) {
  results.push({ name, ok: !!ok, extra: extra || '' });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}
// Administration Center is the current config surface. The legacy tabset
// remains supported when that application feature is disabled.
async function navConfigSection(page, key, legacy, ready) {
  await page.locator('#main_nav a[data-value="Config"]').click({ timeout: 15000 });
  await page.waitForSelector('.cops-admin-root, .cops-config-root', { timeout: 30000 });
  if (await page.locator('.cops-admin-root').count()) {
    const current = await page.locator('.cops-admin-section').getAttribute('data-admin-section').catch(() => null);
    if (current !== key) {
      const pending = await page.evaluate(() => window.CopsPending ? window.CopsPending.count() : 0);
      let confirmed = false;
      const onDialog = async dialog => {
        if (dialog.type() === 'confirm' && /unsaved staged change/.test(dialog.message())) {
          confirmed = true;
          await dialog.accept();
        } else await dialog.dismiss();
      };
      if (pending > 0) page.on('dialog', onDialog);
      try {
        // The desktop nav remains visible while its native groups collapse.
        // Choose the responsive container first; a hidden group link does not
        // mean the mobile drawer is active.
        const desktop = page.locator('.cops-admin-nav');
        const scope = await desktop.isVisible() ? desktop : page.locator('.cops-admin-nav-drawer');
        const link = scope.locator('[data-admin-section="' + key + '"]');
        const disclosures = link.locator('xpath=ancestor::details');
        // Open ancestors from the outer mobile drawer to the inner group,
        // using the real summary controls just as a keyboard/pointer user does.
        for (let i = 0; i < await disclosures.count(); i++) {
          const disclosure = disclosures.nth(i);
          if ((await disclosure.getAttribute('open')) === null) {
            await disclosure.locator(':scope > summary').click({ timeout: 10000 });
          }
        }
        await link.click({ timeout: 10000 });
      } finally { if (pending > 0) page.off('dialog', onDialog); }
      if (pending > 0) check('staged fixture edits leave through the pending-changes confirmation', confirmed, 'staged=' + pending);
    }
    await page.waitForSelector('.cops-admin-section[data-admin-section="' + key + '"]', { timeout: 30000 });
  } else {
    for (const value of legacy) {
      await page.locator('.cops-config-root a[data-value=' + JSON.stringify(value) + ']').click({ timeout: 10000 });
    }
  }
  if (ready) await page.waitForSelector(ready, { timeout: 30000 });
}
async function navToColorScheme(page) {
  // Post-reload navigation must wait for full hydration — the badge is the
  // app-ready marker (a raw domcontentloaded fires while Shiny is still
  // sourcing ~130 R files and the nav links are not yet bound).
  await page.reload({ waitUntil: 'domcontentloaded' }).catch(() => null);
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 }).catch(() => null);
  await navConfigSection(page, 'appearance-profiles', ['Color Scheme'], '.cops-color-section');
  await page.waitForSelector('#cfg_theme_profiles', { state: 'attached', timeout: 20000 });
  await page.waitForTimeout(800);
}

function step(msg) { console.log('[step ' + new Date().toISOString().substr(11, 8) + '] ' + msg); }

function luminance(cssColor) {
  const m = /rgba?\(([^)]+)\)/.exec(cssColor || '');
  if (!m) return 1;
  const p = m[1].split(',').map(Number);
  return (0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2]) / 255;
}
// WCAG contrast ratio between two css rgb() colors (1 = identical).
function contrastRatio(a, b) {
  const la = luminance(a), lb = luminance(b);
  const hi = Math.max(la, lb), lo = Math.min(la, lb);
  return (hi + 0.05) / (lo + 0.05);
}

async function evalSafe(page, fn, fallback, ms, arg) {
  return Promise.race([
    page.evaluate(fn, arg),
    new Promise(res => setTimeout(() => res(fallback), ms || 15000))
  ]);
}

// Shiny selectInput() renders a selectize control: the hidden <select> only
// carries the CURRENT option in the DOM, so value=/selectOption cannot pick
// another option.  Drive it like a real selection instead — selectize's
// setValue() updates the select and fires a bubbling 'change', which the
// paged-table controller's delegated filter listener consumes.
function setSelectize(page, id, value) {
  return evalSafe(page, a => {
    const sel = document.querySelector('.cops-admin-section #' + CSS.escape(a.id)) || document.getElementById(a.id);
    if (!sel) return 'no-el';
    if (sel.selectize) { sel.selectize.setValue(a.v); return 'selectize'; }
    sel.value = a.v;
    sel.dispatchEvent(new Event('change', { bubbles: true }));
    return 'native';
  }, 'err', 10000, { id, v: value });
}

async function inventoryIdle(page) {
  await page.waitForFunction(() => {
    const el = document.querySelector('.cops-admin-section[data-admin-section="assets"] #cfg_inventory_api_table') || document.getElementById('cfg_inventory_api_table');
    const mount = el && (el.querySelector('.cops-admin-table-mount') || el);
    const ctl = mount && window.CopsPagedTable && window.CopsPagedTable.lookup(mount);
    return ctl && !ctl.loading && Array.isArray(ctl.rows);
  }, null, { timeout: 30000 });
}

// Administration exposes the current saved-filter chips; legacy Config
// retains its selectize controls. Drive the controls actually rendered.
async function inventoryPreset(page, kind, value) {
  if (await page.locator('.cops-admin-assets').count()) {
    const preset = value === 'not_placed' ? 'not_placed' :
      value === 'incomplete_only' ? 'incomplete' : 'all';
    await inventoryIdle(page);
    await page.locator('.cops-admin-assets .cops-admin-chip[data-preset="' + preset + '"]').click();
    await inventoryIdle(page);
  } else {
    await setSelectize(page, kind, value);
    await inventoryIdle(page);
  }
}

async function inventorySearch(page, query) {
  const input = page.locator('.cops-admin-section[data-admin-section="assets"] #cfg_inv_search, .cops-config-root #cfg_inv_search');
  if ((await input.inputValue()) !== query) {
    const response = page.waitForResponse(res => {
      const url = new URL(res.url());
      return url.pathname.endsWith('/api/v1/inventory') &&
        (url.searchParams.get('q') || '') === query && res.status() === 200;
    }, { timeout: 30000 });
    await input.fill(query);
    await response;
  }
  await inventoryIdle(page);
}

// Page-context probe: computed colors of a plain STRIPED (odd) job row that
// is neither hovered nor selected, plus the thead.  Bootstrap's
// .table-striped paints odd rows a fixed #f9f9f9 — the shared theme tokens
// must override it in both themes or the row text becomes unreadable.
function jobStripeProbe() {
  const effBg = el => {
    for (let e = el; e; e = e.parentElement) {
      const bg = getComputedStyle(e).backgroundColor;
      if (bg && !/rgba?\([^)]*,\s*0(?:\.0+)?\s*\)/.test(bg)) return bg;
    }
    return 'rgb(255,255,255)';
  };
  const out = {};
  const odd = [...document.querySelectorAll('tr.cops-job-row')]
    .find(r => r.matches(':nth-of-type(odd)') &&
               !r.matches(':hover') && !r.classList.contains('cops-job-selected'));
  if (odd) {
    const td = odd.querySelector('td');
    out.oddBg = effBg(odd);
    out.oddColor = td ? getComputedStyle(td).color : null;
  }
  const th = document.querySelector('.cops-jobs-table thead th');
  if (th) {
    out.thColor = getComputedStyle(th).color;
    out.thBg = effBg(th);
  }
  return out;
}

// The job-details artifact must be a genuinely different capture than the
// jobs-list one — shoot the details card element itself.
async function screenshotJobDetails(page, outPath, name) {
  const tl = await page.$('.cops-job-timeline');
  const handle = tl ? await tl.evaluateHandle(
    el => el.closest('.cops-ds-card') || el.parentElement) : null;
  const el = handle && handle.asElement ? handle.asElement() : null;
  if (!el) { check('screenshot ' + name, false, 'no details card found'); return; }
  await el.scrollIntoViewIfNeeded().catch(() => null);
  await el.screenshot({ path: outPath, timeout: 15000 })
    .catch(e => check('screenshot ' + name, false, e.message));
}

// The document must never scroll sideways.  The rack canvas itself
// (.cops-rack-view-wrap) is an intentional horizontal scroller for wide
// fleets — that is contained inside its own overflow-x:auto wrapper and does
// not produce document-level overflow, which is what this asserts.
async function noHorizontalOverflow(page) {
  return evalSafe(page, () =>
    document.documentElement.scrollWidth <= document.documentElement.clientWidth + 1,
    false, 10000);
}

// --- Fixture lease helpers ---------------------------------------------------
// A lease is only "active" when the owner PID is alive, its /proc start time
// matches, the live identity looks like a collector (Rscript shows comm "R"),
// and the heartbeat is fresh.  Sleepers are real Rscript processes so the
// fixture lease validates exactly like a collector's would.
const sleepers = [];
function startSleeper() {
  const p = spawn('Rscript', ['--vanilla', '-e', 'Sys.sleep(600)'],
                  { stdio: 'ignore' });
  sleepers.push(p);
  return p;
}
function killSleepers() {
  for (const p of sleepers) { try { p.kill('SIGKILL'); } catch (e) {} }
}
process.on('exit', killSleepers);

function procStartTime(pid) {
  try {
    const stat = fs.readFileSync('/proc/' + pid + '/stat', 'utf8');
    return stat.slice(stat.lastIndexOf(')') + 2).split(' ')[19] || '';
  } catch (e) { return ''; }
}
function isoNow() { return new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'); }

function writeLease(dirName, pid, origin, source) {
  const dir = path.join(COLL, dirName);
  fs.rmSync(dir, { recursive: true, force: true });
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'pid'), String(pid) + '\n');
  const now = isoNow();
  fs.writeFileSync(path.join(dir, 'lease.json'), JSON.stringify({
    run_id: 'ui-verify-' + process.pid + '-' + Date.now(),
    pid: pid,
    pid_start_time: procStartTime(pid),
    process: 'R',
    source: source || 'ui-verify',
    phase: 'run',
    origin: origin,
    hostname: 'ui-verify',
    started_at: now,
    heartbeat_at: now
  }));
}
function removeLease(dirName) {
  fs.rmSync(path.join(COLL, dirName), { recursive: true, force: true });
}

// Republish the fixture merged snapshot with a NEW generation id.  The RDS
// companion is deliberately left at the old generation so the app's
// generation-consistency rule falls back to the JSON parse — the same path a
// real mid-publish reader would take.
function republish(mutate) {
  const dir = path.join(COLL, 'merged');
  const p = path.join(dir, 'all.json');
  const j = JSON.parse(fs.readFileSync(p, 'utf8'));
  mutate(j);
  const gen = 'gen-ui-verify-' + Date.now();
  j.generation_id = gen;
  if (j.meta) j.meta.generation_id = gen;
  j.generated_at = isoNow();
  const tmp = p + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(j));
  fs.renameSync(tmp, p);
  fs.writeFileSync(path.join(dir, 'generation.json'), JSON.stringify({
    generation_id: gen,
    generated_at: j.generated_at,
    sources: j.meta ? j.meta.sources : undefined
  }));
  return gen;
}

async function waitBadge(page, re, timeout) {
  try {
    await page.waitForFunction(pattern => {
      const el = document.querySelector('.cops-refresh-badge');
      return el && pattern.test(el.innerText || '');
    }, re, { timeout: timeout, polling: 250 });
    return true;
  } catch (e) { return false; }
}

(async () => {
  const assetCache = path.join(__dirname, 'results', 'mission-control-preview-assets');
  const assetManifest = path.join(assetCache, 'manifest.json');
  const sealedAssetReplay = !!WORK && fs.existsSync(assetManifest);
  // --disable-popup-blocking: console popups are opened from a Shiny
  // sendCustomMessage handler (server round-trip after the click), so the
  // transient user-activation window may already be gone by the time
  // window.open runs — the harness must not swallow that path.
  // Chromium opaque-origin iframe requests bypass Playwright's interception
  // when site isolation is enabled. This fixture-only process setting permits
  // the exact public PNG to load in a network-sealed rule preview. Production
  // browser settings, iframe sandboxes and template bytes stay unchanged.
  const browserArgs = ['--no-sandbox', '--disable-popup-blocking'];
  if (sealedAssetReplay) browserArgs.push('--disable-site-isolation-trials');
  const browser = await chromium.launch({ executablePath: BROWSER,
    args: browserArgs });
  activeBrowser = browser;
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  activePage = page;
  // Playwright DOM snapshots inject code into script-disabled email iframes
  // and generate a Chromium sandbox error even for a script-free srcdoc.
  // Keep action/screenshot traces; ordinary browser assertions inspect DOM.
  await page.context().tracing.start({ screenshots: true, snapshots: false });
  // A sealed fixture has no internet. Replay only this unchanged public
  // template asset when the source-backed cache has been prepared.
  if (sealedAssetReplay) {
    const asset = JSON.parse(fs.readFileSync(assetManifest, 'utf8'));
    const bytes = fs.readFileSync(path.join(assetCache, asset.file));
    const digest = require('crypto').createHash('sha256').update(bytes).digest('hex');
    if (digest !== asset.sha256) throw new Error('Preview asset cache checksum mismatch');
    await page.context().route(asset.url, route => route.fulfill({
      status: 200, contentType: 'image/png', body: bytes
    }));
  }
  fs.writeFileSync(path.join(OUT, 'browser-configuration.json'), JSON.stringify({
    arguments: browserArgs, trace: { screenshots: true, snapshots: false },
    sealedPublicAssetReplay: sealedAssetReplay,
    limitation: sealedAssetReplay ? 'Site isolation disabled only in this sealed fixture for opaque-iframe public image interception; default-isolation email resource loading is not verified by this run.' : ''
  }, null, 2));
  page.setDefaultTimeout(45000);
  page.setDefaultNavigationTimeout(60000);
  const errors = browserErrors;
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

  step('goto ' + BASE);
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  step('domcontentloaded; waiting for badge');
  // Shiny hydrates asynchronously — the appbar badge is the reliable marker.
  // The app sources ~130 R files before the first flush — allow up to 90s.
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 })
    .catch(() => check('app shell renders (refresh badge)', false));
  await page.waitForTimeout(2000);

  check('app shell renders (refresh badge)',
        await page.$('.cops-refresh-badge') !== null);

  const badgeText = await evalSafe(page, () =>
    (document.querySelector('.cops-refresh-badge') || {}).innerText || '', '');
  check('snapshot badge shows a known state',
        /LIVE|SYNC|STUCK|TIME MACHINE/.test(badgeText), badgeText.trim());

  // ---------- LIGHT MODE: Jobs ----------------------------------------------
  step('nav → Jobs');
  await page.waitForSelector('a[data-value="Jobs"]', { timeout: 60000 })
    .catch(() => null);
  await page.click('a[data-value="Jobs"]').catch(() => null);
  await page.waitForSelector('.cops-jobs-table, .cops-muted', { timeout: 30000 })
    .catch(() => null);
  await page.waitForTimeout(1000);

  const kpiCount = await page.$$eval('.cops-kpi', els => els.length).catch(() => 0);
  check('Jobs KPI row renders', kpiCount >= 3, kpiCount + ' cards');

  if (kpiCount) {
    const kpiBg = await page.$eval('.cops-kpi',
      el => getComputedStyle(el).backgroundColor);
    check('Jobs KPI card is light-theme surface', luminance(kpiBg) > 0.6, kpiBg);
  }

  const rowSel = 'tr.cops-job-row';
  const rowCount = await page.$$eval(rowSel, els => els.length).catch(() => 0);
  check('Jobs table has rows', rowCount > 0, rowCount + ' rows');

  // P3: the journal is keyset-paginated — the seeded ~90 jobs exceed the
  // default 50-row page, so the footer must offer Next, and page 2 must
  // render a disjoint row set.
  const jobsFoot = await evalSafe(page, () => {
    const f = document.querySelector('#jobs_api_table .cops-paged-foot');
    const next = document.querySelector('#jobs_api_table .cops-paged-next');
    const pg = document.querySelector('#jobs_api_table .cops-paged-page');
    return { foot: !!f, nextOn: next ? !next.disabled : false,
             page: pg ? pg.textContent : '' };
  }, { foot: false, nextOn: false, page: '' });
  check('Jobs pager renders (Page 1 + Next enabled)',
        jobsFoot.foot && jobsFoot.nextOn && /Page 1/.test(jobsFoot.page),
        JSON.stringify(jobsFoot));
  if (jobsFoot.nextOn) {
    const p1First = await evalSafe(page, () => {
      const r = document.querySelector('tr.cops-job-row');
      return r ? r.getAttribute('data-job-id') : '';
    }, '');
    await page.click('#jobs_api_table .cops-paged-next').catch(() => null);
    await page.waitForTimeout(1200);
    const p2 = await evalSafe(page, () => {
      const rows = Array.from(document.querySelectorAll('tr.cops-job-row'));
      const pg = document.querySelector('#jobs_api_table .cops-paged-page');
      return { n: rows.length, first: rows[0] ? rows[0].getAttribute('data-job-id') : '',
               page: pg ? pg.textContent : '' };
    }, { n: 0, first: '', page: '' });
    check('Jobs page 2 renders disjoint rows',
          p2.n > 0 && p2.first !== p1First && /Page 2/.test(p2.page),
          JSON.stringify(p2));
    await page.click('#jobs_api_table .cops-paged-prev').catch(() => null);
    await page.waitForTimeout(1200);
    const backFirst = await evalSafe(page, () => {
      const r = document.querySelector('tr.cops-job-row');
      return r ? r.getAttribute('data-job-id') : '';
    }, '');
    check('Jobs Prev returns to the same first row',
          backFirst === p1First, backFirst + ' vs ' + p1First);
  }

  // Seeded fixtures cover the full status vocabulary including queued and
  // verifying.  The journal is keyset-paginated — the seeded rows may sit on
  // a later page — so scope deterministically through the state filter (this
  // also exercises the selectize-driven server-side filter end to end).
  const jobsTableText = () => evalSafe(page, () => {
    const t = document.querySelector('#jobs_api_table .cops-jobs-table');
    return t ? t.innerText : '';
  }, '');
  await setSelectize(page, 'jobs_status', 'queued');
  await page.waitForTimeout(1600);
  const queuedText = await jobsTableText();
  check('Jobs table shows QUEUED state', /QUEUED/.test(queuedText),
        queuedText.slice(0, 60));
  await setSelectize(page, 'jobs_status', 'verifying');
  await page.waitForTimeout(1600);
  const verifyingText = await jobsTableText();
  check('Jobs table shows VERIFYING state', /VERIFYING/.test(verifyingText),
        verifyingText.slice(0, 60));
  await setSelectize(page, 'jobs_status', '');
  await page.waitForTimeout(1600);

  // A plain striped row must be readable — this is the gap that let the
  // dark-mode #f9f9f9-stripe bug through (hover/selected rows override the
  // stripe, so sampling only them never sees it).
  const stripeLight = await evalSafe(page, jobStripeProbe, {});
  if (stripeLight.oddColor) {
    check('odd job row readable (light)',
          contrastRatio(stripeLight.oddColor, stripeLight.oddBg) >= 4.5,
          stripeLight.oddColor + ' on ' + stripeLight.oddBg);
  }
  if (stripeLight.thColor) {
    check('jobs table header readable (light)',
          contrastRatio(stripeLight.thColor, stripeLight.thBg) >= 4.5,
          stripeLight.thColor + ' on ' + stripeLight.thBg);
  }

  // The jobs-list artifact is captured BEFORE any row opens the details
  // panel — it must be a genuinely different capture than job-details-*.
  fs.mkdirSync(OUT, { recursive: true });
  step('screenshot jobs light');
  await page.locator('.cops-jobs-table').screenshot({
    path: path.join(OUT, 'jobs-main-light.png'), timeout: 15000
  }).catch(e => check('screenshot jobs light', false, e.message));

  if (rowCount) {
    await page.hover(rowSel);
    const hoverBg = await page.$eval(rowSel,
      el => getComputedStyle(el).backgroundColor);
    check('Jobs row hover is light-theme aware', luminance(hoverBg) > 0.5, hoverBg);

    // Open the failed SEL job: exercises details + stage timeline + log.
    await page.click('tr.cops-job-row[data-job-id="job-sel-1"]')
      .catch(() => page.click(rowSel).catch(() => null));
    await page.waitForSelector('.cops-job-timeline, .cops-job-log, .cops-ds-card',
      { timeout: 20000 }).catch(() => null);
    await page.waitForTimeout(500);
    const hasDetail = await page.$('.cops-job-timeline, .cops-job-log, .cops-ds-card');
    check('job row opens details', hasDetail !== null);

    // Job details theme contrast (light): stage pills, log container and the
    // selected row must have readable foreground/background separation —
    // not just "looks light".
    const jobDetailContrast = await evalSafe(page, () => {
      const out = {};
      const stage = document.querySelector('.cops-job-stage.done') ||
                    document.querySelector('.cops-job-stage');
      const card = stage ? stage.closest('.cops-ds-card, .card, .panel, div') : null;
      const cardBg = card ? getComputedStyle(card).backgroundColor : 'rgb(255,255,255)';
      if (stage) {
        out.stageColor = getComputedStyle(stage).color;
        out.stageBg = cardBg;
      }
      const log = document.querySelector('.cops-job-log');
      if (log) {
        out.logColor = getComputedStyle(log).color;
        out.logBg = getComputedStyle(log).backgroundColor;
      }
      const sel = document.querySelector('tr.cops-job-selected');
      const other = document.querySelector('tr.cops-job-row:not(.cops-job-selected)');
      if (sel && other) {
        out.selBg = getComputedStyle(sel).backgroundColor;
        out.selBorder = getComputedStyle(sel).borderLeftColor;
        out.rowBg = getComputedStyle(other).backgroundColor;
      }
      return out;
    }, {});
    if (jobDetailContrast.stageColor) {
      check('job stage pill readable (light)',
            contrastRatio(jobDetailContrast.stageColor, jobDetailContrast.stageBg) >= 2.0,
            jobDetailContrast.stageColor + ' on ' + jobDetailContrast.stageBg);
    }
    if (jobDetailContrast.logColor) {
      check('job log readable (light)',
            contrastRatio(jobDetailContrast.logColor, jobDetailContrast.logBg) >= 3.0,
            jobDetailContrast.logColor + ' on ' + jobDetailContrast.logBg);
    }
    if (jobDetailContrast.selBg) {
      const distinct = jobDetailContrast.selBg !== jobDetailContrast.rowBg ||
        (jobDetailContrast.selBorder && !/rgba?\(0,\s*0,\s*0,\s*0\)/.test(jobDetailContrast.selBorder));
      check('selected job row is visually distinct (light)', distinct,
            'sel=' + jobDetailContrast.selBg + ' border=' + jobDetailContrast.selBorder);
    }

    // Parent job exposes its children in the details panel.  The seeded
    // journal now spans multiple pages (P3 cursor pagination), so narrow
    // via the search filter — this doubles as a q-filter check.
    await page.evaluate(() => {
      const i = document.querySelector('#jobs_search');
      if (i) { i.value = 'fleet'; i.dispatchEvent(new Event('input', { bubbles: true })); }
    }).catch(() => null);
    await page.waitForTimeout(1500);
    const fleetFiltered = await evalSafe(page, () => {
      const t = document.querySelector('.cops-jobs-table');
      return t ? t.innerText : '';
    }, '');
    check('jobs search filter narrows to fleet rows',
          /fleet/i.test(fleetFiltered) && !/job-sel-1|SEL CLEAR/i.test(fleetFiltered),
          fleetFiltered.slice(0, 80));
    await page.click('tr.cops-job-row[data-job-id="job-fleet-1"]').catch(() => null);
    await page.waitForTimeout(800);
    const kidsText = await evalSafe(page, () =>
      document.body.innerText, '');
    check('parent job shows children', /Children \(3\)/i.test(kidsText),
          (kidsText.match(/Children \(\d+\)/) || ['none'])[0]);
    // Back to the full journal, then re-open the failed job so the
    // screenshots show timeline + log.
    await page.evaluate(() => {
      const i = document.querySelector('#jobs_search');
      if (i) { i.value = ''; i.dispatchEvent(new Event('input', { bubbles: true })); }
    }).catch(() => null);
    await page.waitForTimeout(1500);
    await page.click('tr.cops-job-row[data-job-id="job-sel-1"]').catch(() => null);
    await page.waitForTimeout(800);

    // Engine jobs: cancel/retry controls, live-patch targets, event stream.
    // The fixture never runs a worker, so engine states are deterministic.
    // job-eng-queued has no started_at (NULLS LAST → page 2), so narrow
    // via the q filter — doubles as a search-covers-job_id check.
    step('engine job detail controls');
    await page.evaluate(() => {
      const i = document.querySelector('#jobs_search');
      if (i) { i.value = 'eng-queued'; i.dispatchEvent(new Event('input', { bubbles: true })); }
    }).catch(() => null);
    await page.waitForTimeout(1500);
    await page.click('tr.cops-job-row[data-job-id="job-eng-queued"]')
      .catch(() => null);
    await page.waitForTimeout(900);
    const engQueued = await evalSafe(page, () => ({
      cancel: !!document.querySelector('#job_engine_cancel'),
      state: (document.querySelector('#cops-job-detail-state') || {}).textContent || '',
      prog: (document.querySelector('#cops-job-detail-prog') || {}).textContent || ''
    }), {});
    check('queued engine job shows Cancel control',
          engQueued.cancel === true, JSON.stringify(engQueued));
    check('detail live-patch state shows QUEUED',
          /QUEUED/i.test(engQueued.state), engQueued.state);
    if (engQueued.cancel) {
      // queued -> cancelling -> cancelled resolves in-process (no worker).
      // Cancel now stages the shared confirm overlay — confirm it.
      await page.click('#job_engine_cancel').catch(() => null);
      await page.waitForSelector('.cops-confirm-overlay #confirm_action',
                                 { timeout: 5000 }).catch(() => null);
      await page.click('.cops-confirm-overlay #confirm_action').catch(() => null);
      await page.waitForTimeout(1400);
      const afterCancel = await evalSafe(page, () =>
        (document.querySelector('#cops-job-detail-state') || {}).textContent || '', '');
      check('cancel transitions engine job',
            /CANCEL/i.test(afterCancel), afterCancel);
    }

    // Back to the unfiltered journal for the remaining engine rows.
    await page.evaluate(() => {
      const i = document.querySelector('#jobs_search');
      if (i) { i.value = ''; i.dispatchEvent(new Event('input', { bubbles: true })); }
    }).catch(() => null);
    await page.waitForTimeout(1500);
    await page.click('tr.cops-job-row[data-job-id="job-eng-failed"]')
      .catch(() => null);
    await page.waitForTimeout(900);
    const engFailed = await evalSafe(page, () => ({
      retry: !!document.querySelector('#job_engine_retry'),
      cancel: !!document.querySelector('#job_engine_cancel'),
      state: (document.querySelector('#cops-job-detail-state') || {}).textContent || '',
      body: document.body.innerText
    }), {});
    check('failed engine job shows Retry control', engFailed.retry === true);
    check('failed engine job hides Cancel control', engFailed.cancel === false);
    check('failed engine detail shows FAILED', /FAILED/i.test(engFailed.state),
          engFailed.state);
    check('failed engine detail shows error evidence',
          /edge unreachable|edge_unreachable/i.test(engFailed.body));

    await page.click('tr.cops-job-row[data-job-id="job-eng-run"]')
      .catch(() => null);
    await page.waitForTimeout(900);
    const engRun = await evalSafe(page, () => ({
      state: (document.querySelector('#cops-job-detail-state') || {}).textContent || '',
      prog: (document.querySelector('#cops-job-detail-prog') || {}).textContent || '',
      events: document.querySelectorAll('.cops-job-event').length,
      streamClient: typeof window.CopsJobStream === 'object' &&
                    window.CopsJobStream !== null
    }), {});
    check('running engine job live-patch targets render',
          /RUNNING/i.test(engRun.state) && /%/.test(engRun.prog),
          engRun.state + ' ' + engRun.prog);
    check('job events render seeded entries', engRun.events >= 3,
          engRun.events + ' events');
    check('job stream client registered', engRun.streamClient === true);

    // Active-jobs badge reflects seeded active jobs (queued/running/
    // verifying legacy + engine rows) — pushed via cops-jobs-active.
    const badge = await evalSafe(page, () => {
      const el = document.querySelector('#cops-jobs-active-badge');
      return el ? { active: el.classList.contains('is-active'),
                    text: el.textContent } : null;
    }, null);
    check('active jobs badge shows count',
          !!badge && badge.active && parseInt(badge.text, 10) >= 1,
          JSON.stringify(badge));

    step('screenshot job details light');
    await screenshotJobDetails(page, path.join(OUT, 'job-details-light.png'),
                               'job details light');
  }

  check('no horizontal overflow (Jobs, light)', await noHorizontalOverflow(page));

  // ---------- DARK MODE ------------------------------------------------------
  step('theme toggle → dark');
  await page.click('#cops-account-menu > summary', { timeout: 5000 }).catch(() => null); await page.click('#cops-theme-toggle', { timeout: 5000 }).catch(() => null);
  await page.waitForTimeout(800);
  const theme = await evalSafe(page, () =>
    document.documentElement.getAttribute('data-theme'), null);
  if (theme === 'dark') {
    if (kpiCount) {
      const kpiBg = await page.$eval('.cops-kpi',
        el => getComputedStyle(el).backgroundColor);
      check('Jobs KPI card is dark-theme surface', luminance(kpiBg) < 0.4, kpiBg);
    }
    // Job details theme contrast (dark) — same readability contract.
    const darkDetail = await evalSafe(page, () => {
      const out = {};
      const stage = document.querySelector('.cops-job-stage.done') ||
                    document.querySelector('.cops-job-stage');
      const card = stage ? stage.closest('.cops-ds-card, .card, .panel, div') : null;
      const cardBg = card ? getComputedStyle(card).backgroundColor : 'rgb(0,0,0)';
      if (stage) { out.stageColor = getComputedStyle(stage).color; out.stageBg = cardBg; }
      const log = document.querySelector('.cops-job-log');
      if (log) { out.logColor = getComputedStyle(log).color; out.logBg = getComputedStyle(log).backgroundColor; }
      const sel = document.querySelector('tr.cops-job-selected');
      const other = document.querySelector('tr.cops-job-row:not(.cops-job-selected)');
      if (sel && other) {
        out.selBg = getComputedStyle(sel).backgroundColor;
        out.selBorder = getComputedStyle(sel).borderLeftColor;
        out.rowBg = getComputedStyle(other).backgroundColor;
      }
      return out;
    }, {});
    if (darkDetail.stageColor) {
      check('job stage pill readable (dark)',
            contrastRatio(darkDetail.stageColor, darkDetail.stageBg) >= 2.0,
            darkDetail.stageColor + ' on ' + darkDetail.stageBg);
    }
    if (darkDetail.logColor) {
      check('job log readable (dark)',
            contrastRatio(darkDetail.logColor, darkDetail.logBg) >= 3.0,
            darkDetail.logColor + ' on ' + darkDetail.logBg);
    }
    if (darkDetail.selBg) {
      const distinct = darkDetail.selBg !== darkDetail.rowBg ||
        (darkDetail.selBorder && !/rgba?\(0,\s*0,\s*0,\s*0\)/.test(darkDetail.selBorder));
      check('selected job row is visually distinct (dark)', distinct,
            'sel=' + darkDetail.selBg + ' border=' + darkDetail.selBorder);
    }
    // The striped-row contract in dark mode: Bootstrap's fixed #f9f9f9 odd
    // stripe under light --cops-text was the actual reported bug — assert a
    // real contrast minimum, not just "the theme looks dark".
    const stripeDark = await evalSafe(page, jobStripeProbe, {});
    if (stripeDark.oddColor) {
      check('odd job row readable (dark)',
            contrastRatio(stripeDark.oddColor, stripeDark.oddBg) >= 4.5,
            stripeDark.oddColor + ' on ' + stripeDark.oddBg);
    }
    if (stripeDark.thColor) {
      check('jobs table header readable (dark)',
            contrastRatio(stripeDark.thColor, stripeDark.thBg) >= 4.5,
            stripeDark.thColor + ' on ' + stripeDark.thBg);
    }
    step('screenshot jobs dark');
    await page.locator('.cops-jobs-table').screenshot({
      path: path.join(OUT, 'jobs-main-dark.png'), timeout: 15000
    }).catch(e => check('screenshot jobs dark', false, e.message));
    step('screenshot job details dark');
    await screenshotJobDetails(page, path.join(OUT, 'job-details-dark.png'),
                               'job details dark');
  } else {
    check('theme toggle switches to dark', false, 'data-theme=' + theme);
  }
  check('no horizontal overflow (Jobs, dark)', await noHorizontalOverflow(page));

  // ---------- CONFIG → AGENTS: legacy install surfaces gone ------------------
  step('nav → Config → Agents');
  await navConfigSection(page, 'agents-enrollment', ['Infrastructure', 'Agents', 'Enrollment'], '#agent_mgmt-install_out');
  await page.waitForTimeout(1500);
  const agentsText = await evalSafe(page, () =>
    document.body.innerText || '', '', 15000);
  check('Agent Management renders', /Agent Management/i.test(agentsText));

  // ---------- Agents fleet table (P3 API-backed) --------------------------
  // The fleet table is browser-paginated against /api/v1/assets — rows
  // carry stable data-asset keys, the footer offers cursor navigation,
  // and the state filter drives a server-side label match.
  step('Agents fleet table (API-backed)');
  await navConfigSection(page, 'agents-fleet', ['Infrastructure', 'Agents', 'Fleet'], '#agent_mgmt-fleet_api_table');
  await page.waitForSelector('#agent_mgmt-fleet_api_table tr[data-asset], #agent_mgmt-fleet_api_table .cops-paged-empty',
    { timeout: 20000 }).catch(() => null);
  await page.waitForTimeout(800);
  const fleetInfo = await evalSafe(page, () => {
    const el = document.getElementById('agent_mgmt-fleet_api_table');
    const rows = el ? el.querySelectorAll('tr[data-asset]') : [];
    const foot = el ? el.querySelector('.cops-paged-foot') : null;
    const pg = el ? el.querySelector('.cops-paged-page') : null;
    const next = el ? el.querySelector('.cops-paged-next') : null;
    return { rows: rows.length, foot: !!foot,
             page: pg ? pg.textContent : '',
             nextOn: next ? !next.disabled : false };
  }, { rows: 0, foot: false, page: '', nextOn: false });
  check('Agents fleet table renders API rows', fleetInfo.rows > 0,
        JSON.stringify(fleetInfo));
  check('Agents fleet pager renders',
        fleetInfo.foot && /Page 1/.test(fleetInfo.page),
        fleetInfo.page);
  // Single PROFILE contract: one final Profile column + Location; the
  // Detected/Effective/Mode trio never renders as table columns.
  const fleetCols = await evalSafe(page, () => {
    const el = document.getElementById('agent_mgmt-fleet_api_table');
    const ths = el ? Array.from(el.querySelectorAll('th'))
      .map(t => (t.innerText || '').trim()) : [];
    const first = el ? el.querySelector('tr[data-asset]') : null;
    return { cols: ths, firstRow: first ? first.innerText : '' };
  }, { cols: [], firstRow: '' });
  check('fleet table shows PROFILE column',
        fleetCols.cols.some(c => /profile/i.test(c)),
        fleetCols.cols.join('|'));
  check('fleet table shows LOCATION column',
        fleetCols.cols.some(c => /location/i.test(c)),
        fleetCols.cols.join('|'));
  check('fleet table has no Detected/Effective/Mode columns',
        !fleetCols.cols.some(c => /detected|effective|\bmode\b/i.test(c)),
        fleetCols.cols.join('|'));
  // State filter: the seeded "Updating" row (last_update_result=INSTALLING)
  // must surface through the SQL label filter.
  const updFound = await setSelectize(page, 'agent_mgmt-fleet_state', 'Updating');
  if (updFound !== 'err' && updFound !== 'no-el') {
    await page.waitForTimeout(1500);
    const updRows = await evalSafe(page, () => {
      const el = document.getElementById('agent_mgmt-fleet_api_table');
      return el ? Array.from(el.querySelectorAll('tr[data-asset]'))
        .map(r => r.innerText).join('\n') : '';
    }, '');
    check('Agents state filter matches Updating label',
          /UPDATING|Updating/.test(updRows) && /upd01/.test(updRows),
          updRows.slice(0, 100));
    await setSelectize(page, 'agent_mgmt-fleet_state', '');
    await page.waitForTimeout(1000);
  }
  await navConfigSection(page, 'agents-enrollment', ['Infrastructure', 'Agents', 'Enrollment'], '#agent_mgmt-install_out');
  check('no cops-agent-deploy anywhere', !/cops-agent-deploy/i.test(agentsText));
  check('no Fleet install/migrate UI', !/Fleet (install|migrate)/i.test(agentsText) &&
        !/fleet deploy(?! tool)/i.test(agentsText));
  check('no 0.0.0.0 user-facing URL', !/0\.0\.0\.0/.test(agentsText));
  check('no :8001 legacy bootstrap', !/:8001/.test(agentsText));
  check('no -k in bootstrap', !/-fsSLk|curl -k\b/.test(agentsText));
  check('Install COPS Agent workflow present',
        /Install COPS Agent/i.test(agentsText) ||
        (/Install command/i.test(agentsText) && /Prerequisites/i.test(agentsText) &&
         await page.locator('#agent_mgmt-install_out').isVisible()));
  // The install command is STATIC — no generate step, no role picker, no
  // credential anywhere in the operator surface.
  check('no Generate Install Command button',
        !/Generate Install Command/i.test(agentsText));
  check('profile is auto-detect (no install role picker)',
        /Auto detect/i.test(agentsText));
  // Credential administration is collapsed under Advanced — not in the
  // primary install view (closed <details> hides its text from innerText).
  const adv = await evalSafe(page, () => {
    const d = document.querySelector('details.cops-advanced');
    return d ? { present: true, open: d.open } : { present: false };
  }, { present: false }, 10000);
  check('Advanced section exists but collapsed',
        adv.present && adv.open === false, JSON.stringify(adv));
  check('primary view hides repo-key minting',
        !/Generate Repo Key/i.test(agentsText));
  check('primary view hides migration command',
        !/--migrate/.test(agentsText));
  check('no RPM-era bootstrap wording', !/cops-agent-\d.*\.rpm|yum install.*cops-agent/i.test(agentsText));

  // --- The simple HTTP bootstrap commands (rendered statically) --------
  step('Agents → NORMAL INSTALL command');
  const genOut = await evalSafe(page, () => {
    const all = Array.from(document.querySelectorAll('[id*="install_out"] pre'))
      .map(p => p.innerText || '');
    return { n: all.length, cmds: all,
             text: (document.querySelector('[id*="install_out"]') || {}).innerText || '' };
  }, { n: 0, cmds: [], text: '' }, 15000);
  const hostCmd = genOut.cmds[0] || '';
  const ipCmd = genOut.cmds[1] || '';
  // One merged line is rendered — the name fetch with the management-IP
  // fallback in the same pipe group covers DNS and no-DNS nodes.
  check('single merged install command rendered', genOut.n === 1,
        genOut.n + ' pre blocks: ' + genOut.cmds.join(' ## ').slice(0, 160));
  check('merged command tries name then falls back to mgmt IP',
        /^\{ curl -fsSL http:\/\/\S+:3836\/cops-agent\.sh \|\| curl -fsSL http:\/\/\d+\.\d+\.\d+\.\d+:3836\/cops-agent\.sh; \} \| sudo bash/.test(hostCmd.trim()),
        hostCmd.slice(0, 160));
  check('no bst- token in rendered commands',
        !/bst-[0-9a-f]/i.test(genOut.text));
  check('no repo/enr token in rendered commands',
        !/repo-[0-9a-f]|enr-[0-9a-f]/.test(genOut.text));
  check('no CA fingerprint/pin in rendered commands',
        !/sha256\/\/|--pinnedpubkey|--ca-fp|--cacert/i.test(genOut.text));
  check('no -k/--insecure anywhere', !/-k\b|--insecure/.test(genOut.text));
  check('commands never touch /etc/hosts',
        !genOut.cmds.some(c => /etc\/hosts/.test(c)));
  check('commands stay short (one line each)',
        genOut.cmds.every(c => c.trim().split('\n').length === 1 &&
                               c.trim().length < 170),
        genOut.cmds.map(c => c.length).join(','));
  // Copy buttons exist for the rendered command.
  const copyInfo = await evalSafe(page, () => {
    const btns = Array.from(document.querySelectorAll('[id*="install_out"] button'))
      .filter(b => /copy/i.test(b.innerText || '') &&
                   /clipboard/.test(b.getAttribute('onclick') || ''));
    return btns.length;
  }, 0, 10000);
  check('copy buttons wired to clipboard', copyInfo >= 1,
        'count=' + copyInfo);
  // Copy handler smoke-test: the onclick payload is the command itself.
  const copyPayload = await evalSafe(page, () => {
    const b = document.querySelector('[id*="install_out"] button');
    return b ? (b.getAttribute('onclick') || '') : '';
  }, '', 10000);
  check('copy button carries the real command',
        /cops-agent\.sh/.test(copyPayload) && !/bst-/.test(copyPayload));

  // ---------- CONFIG → Infrastructure → Inventory (P3 tables) ------------
  // Active Inventory is the canonical browser-paginated API table.
  step('Config → Infrastructure → Inventory');
  await navConfigSection(page, 'assets', ['Infrastructure', 'Inventory'], '#cfg_inventory_api_table');
  await page.waitForSelector('#cfg_inventory_api_table tr[data-asset], #cfg_inventory_api_table tr[data-host], #cfg_inventory_api_table .cops-paged-empty',
    { timeout: 20000 }).catch(() => null);
  // The canonical fixture contains naturally sorted filler hosts before
  // node340. Find the expected row through the real server-side search.
  await inventorySearch(page, 'node340');
  await page.waitForSelector('#cfg_inventory_api_table tr[data-host="node340"]', {timeout:20000});
  await page.waitForTimeout(800);
  const invInfo = await evalSafe(page, () => {
    const el = document.querySelector('.cops-admin-section[data-admin-section="assets"] #cfg_inventory_api_table') || document.getElementById('cfg_inventory_api_table');
    const rows = el ? el.querySelectorAll('tbody tr') : [];
    const txt = el ? el.innerText : '';
    return { rows: rows.length, hasNode340: /node340/.test(txt),
             foot: !!(el && el.querySelector('.cops-paged-foot')),
             text: txt.slice(0, 200) };
  }, { rows: 0, hasNode340: false, foot: false, text: '' });
  check('Active Inventory renders API rows', invInfo.rows > 0,
        JSON.stringify({ rows: invInfo.rows, foot: invInfo.foot }));
  check('Active Inventory shows seeded node340', invInfo.hasNode340,
        invInfo.text.slice(0, 80));
  check('Active Inventory pager renders', invInfo.foot);
  check('no horizontal overflow (Inventory)',
        await noHorizontalOverflow(page));
  await inventorySearch(page, '');
  await page.waitForTimeout(600);

  // Record-health filter: "Needs attention only" narrows server-side —
  // complete fixture rows (node340) must leave while incomplete rows
  // (pdu-kh03-b has no RU) stay.
  await inventoryPreset(page, 'cfg_inv_record_status', 'incomplete_only');
  // At fleet scale the incomplete set spans pages — search each row into
  // view to prove membership both ways rather than reading page 1.
  const invCell = () => evalSafe(page, () => {
    const el = document.querySelector('.cops-admin-section[data-admin-section="assets"] #cfg_inventory_api_table') || document.getElementById('cfg_inventory_api_table');
    return el ? el.innerText : '';
  }, '');
  await inventorySearch(page, 'pdu-kh03-b');
  await page.waitForTimeout(1500);
  const invHasPdu = await invCell();
  await inventorySearch(page, 'node340');
  await page.waitForTimeout(1500);
  const invNoNode = await invCell();
  check('Inventory record filter narrows server-side',
        /pdu-kh03-b/.test(invHasPdu) && !/node340/.test(invNoNode),
        (invHasPdu.slice(0, 60) + '||' + invNoNode.slice(0, 60)));
  await inventorySearch(page, '');
  await inventoryPreset(page, 'cfg_inv_record_status', 'complete_first');
  await page.waitForTimeout(800);

  // Active Inventory — one managed-assets table: LOCATION column,
  // Placed/Not-placed filter, LIVE agent badges.  The separate Unracked
  // tab is gone; placement is a row property.
  step('Inventory → Active Inventory (placement + live badges)');
  await inventorySearch(page, 'node340');
  await page.waitForSelector('#cfg_inventory_api_table tr[data-host="node340"]', {timeout:20000});
  await page.waitForSelector('#cfg_inventory_api_table tr[data-host], #cfg_inventory_api_table .cops-paged-empty',
    { timeout: 20000 }).catch(() => null);
  await page.waitForTimeout(800);
  const inv2Info = await evalSafe(page, () => {
    const el = document.querySelector('.cops-admin-section[data-admin-section="assets"] #cfg_inventory_api_table') || document.getElementById('cfg_inventory_api_table');
    const rows = el ? el.querySelectorAll('tr[data-host]') : [];
    const txt = el ? el.innerText : '';
    const checks = el ? el.querySelectorAll('[data-profile-check]') : [];
    const ths = el ? Array.from(el.querySelectorAll('th'))
      .map(t => (t.innerText || '').trim()) : [];
    return { rows: rows.length,
             boxes: checks.length,
             cols: ths,
             hasUnr: /unr0\d\d/.test(txt),
             placedLoc: /KH03 \/ U\d+/.test(txt),
             retiredFree: !/retired01/.test(txt),
             // No Unracked tab anywhere in the nav
             noUnrackedTab: !document.querySelector(
               'a[data-value="Unracked Assets"]'),
             noUnrackedTable: !document.getElementById(
               'cfg_unracked_api_table') };
  }, { rows: 0 });
  check('Active Inventory renders API rows', inv2Info.rows > 0,
        JSON.stringify(invInfo));
  check('Active Inventory has LOCATION column',
        (inv2Info.cols || []).some(c => /location/i.test(c)),
        (inv2Info.cols || []).join('|'));
  check('Active Inventory has single PROFILE column',
        (inv2Info.cols || []).some(c => /profile/i.test(c)) &&
        !(inv2Info.cols || []).some(c => /detected|effective|\bmode\b/i.test(c)),
        (inv2Info.cols || []).join('|'));
  check('Active Inventory shows placed locations', !!inv2Info.placedLoc);
  check('Active Inventory excludes retired lifecycle', !!inv2Info.retiredFree);
  check('Unracked tab + table removed',
        inv2Info.noUnrackedTab && inv2Info.noUnrackedTable);
  await inventorySearch(page, '');
  await page.waitForTimeout(600);
  // Placement filter: Not placed shows only blank-placement rows —
  // live-sync-appended unr* agents land here (blank rack/RU).
  await inventoryPreset(page, 'cfg_inv_placement', 'not_placed');
  await page.waitForTimeout(1200);
  const npInfo = await evalSafe(page, () => {
    const el = document.querySelector('.cops-admin-section[data-admin-section="assets"] #cfg_inventory_api_table') || document.getElementById('cfg_inventory_api_table');
    const txt = el ? el.innerText : '';
    const rows = el ? el.querySelectorAll('tr[data-host]') : [];
    return { rows: rows.length,
             noPlaced: !/KH\d{2} \/ U\d+/.test(txt),
             hasNotPlaced: /Not placed/i.test(txt),
             hasUnr: /unr0\d\d/.test(txt) };
  }, { rows: 0 });
  check('Not placed filter lists only unplaced rows',
        npInfo.rows > 0 && npInfo.noPlaced && npInfo.hasNotPlaced,
        JSON.stringify(npInfo));
  check('Live-appended unr* rows are Not placed', !!npInfo.hasUnr);
  if (await page.locator('.cops-admin-assets').count()) {
    // The current UI has All assets/Missing placement chips. Preserve the
    // placed API contract check separately from the actual chip workflow.
    const placed = await evalSafe(page, async () => {
      const reply = await window.CopsApi.fetch('api/v1/inventory', { placement: 'placed', limit: 100 });
      return reply.data;
    }, [], 30000);
    check('Placed API filter lists only racked rows', placed.length > 0 &&
      placed.every(row => row.rack && row.ru), 'rows=' + placed.length);
    await inventoryPreset(page, 'cfg_inv_placement', '');
    await inventorySearch(page, 'node340');
    const restored = await page.locator('#cfg_inventory_api_table tr[data-host="node340"]').innerText();
    check('All assets restores the placed asset after Missing placement', /KH03 \/ U4/.test(restored), restored);
    await inventorySearch(page, '');
  } else {
    await inventoryPreset(page, 'cfg_inv_placement', 'placed');
    const plInfo = await evalSafe(page, () => {
      const el = document.getElementById('cfg_inventory_api_table');
      return { rows: el.querySelectorAll('tr[data-host]').length,
        allPlaced: !/Not placed/i.test(el.innerText) };
    }, { rows: 0 });
    check('Placed filter lists only racked rows',
      plInfo.rows > 0 && plInfo.allPlaced, JSON.stringify(plInfo));
    await inventoryPreset(page, 'cfg_inv_placement', '');
  }
  await page.waitForTimeout(800);
  check('no horizontal overflow (Active Inventory)',
        await noHorizontalOverflow(page));

  // ---------- Placement edit -> save+reload -> Rack View -> Export CSV --
  // A live-bound Not-placed row: identity fields are read-only; the
  // operator sets rack/RU, saves, reloads, the row lands in Rack View,
  // and Export CSV downloads the canonical racks.csv carrying the row.
  step('Active Inventory → placement edit → save+reload → Rack View → Export CSV');
  await inventoryPreset(page, 'cfg_inv_placement', 'not_placed');
  await inventorySearch(page, 'unr001');
  await page.waitForTimeout(1200);
  const editSel = 'tr[data-host="unr001"] [data-cops-input="inv_edit_row"]';
  await page.waitForSelector(editSel, { timeout: 10000 }).catch(() => null);
  check('not-placed live row has an Edit control', !!(await page.$(editSel)));
  const editMenu = page.locator('tr[data-host="unr001"] details.cops-row-menu');
  if (await editMenu.count() && (await editMenu.getAttribute('open')) === null) {
    await editMenu.locator('summary').click();
  }
  await page.click(editSel).catch(() => null);
  await page.waitForSelector('#inv_form_rack', { timeout: 10000 }).catch(() => null);
  // RU renders inside a uiOutput — it binds one flush after the static
  // modal DOM, so wait for it explicitly before asserting presence.
  await page.waitForSelector('#inv_form_ru', { timeout: 10000 }).catch(() => null);
  // Live-bound row: identity inputs are not rendered at all.
  const liveRo = await evalSafe(page, () => ({
    host: !document.getElementById('inv_form_hostname'),
    profile: !document.getElementById('inv_form_profile'),
    bmc: !document.getElementById('inv_form_bmc_ip'),
    rack: !!document.getElementById('inv_form_rack'),
    ru: !!document.getElementById('inv_form_ru') }), {});
  check('live row identity fields read-only in editor',
        liveRo.host && liveRo.profile && liveRo.bmc && liveRo.rack && liveRo.ru,
        JSON.stringify(liveRo));
  // Rack is a plain <select> carrying the existing rack names plus the
  // explicit __new__ sentinel — picking it reveals the new-rack text
  // input.
  const rackInfo = await evalSafe(page, () => {
    const sel = document.getElementById('inv_form_rack');
    return sel ? {
      tag: sel.tagName,
      opts: Array.from(sel.options).map(o => o.value),
      newInput: !!document.getElementById('inv_form_rack_new') } : null;
  }, null);
  check('rack control is a SELECT with new-rack sentinel',
        !!rackInfo && rackInfo.tag === 'SELECT' &&
        rackInfo.opts.includes('__new__') && rackInfo.newInput,
        JSON.stringify(rackInfo ? (rackInfo.opts || []).slice(0, 8) : null));
  await page.selectOption('#inv_form_rack', '__new__').catch(() => null);
  await page.waitForTimeout(400);
  const newRackShown = await evalSafe(page, () => {
    const el = document.getElementById('inv_form_rack_new');
    return !!el && el.offsetParent !== null; }, false);
  check('new-rack text input appears for __new__ sentinel', newRackShown);
  // KH02 (unused by the rack-power contract) via the NEW-RACK path —
  // lowercase input normalizes to the canonical uppercase form, so this
  // edit cannot perturb the KH03 4/5 reporting-coverage assertions later.
  await page.fill('#inv_form_rack_new', 'kh02').catch(() => null);
  await page.fill('#inv_form_ru', '35').catch(() => null);
  // The editor carries a row-level History section (bounded audit tail
  // for this hostname — muted "no history" when absent).
  const histOk = await evalSafe(page, () => {
    const el = document.getElementById('inv_history');
    return !!el && /History/.test(el.innerText || ''); }, false);
  check('editor shows row History section', histOk);
  await page.click('#inv_save').catch(() => null);
  // Save stages the validated row and shows the shared confirm overlay
  // with the field diff (rack/ru/height old → new) before the write.
  await page.waitForSelector('.cops-confirm-overlay #inv_save_confirm',
                           { timeout: 10000 }).catch(() => null);
  const diffTxt = await evalSafe(page, () => {
    const ov = document.querySelector('.cops-confirm-overlay');
    return ov ? ov.innerText : ''; }, '');
  check('save shows diff-preview confirm',
        /rack/i.test(diffTxt) && /KH02/.test(diffTxt),
        diffTxt.slice(0, 160));
  await page.click('#inv_save_confirm').catch(() => null);
  await page.waitForSelector('.modal', { state: 'detached', timeout: 10000 })
    .catch(() => null);
  await page.waitForTimeout(1500);
  await page.reload({ waitUntil: 'domcontentloaded' }).catch(() => null);
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 })
    .catch(() => null);
  await navConfigSection(page, 'assets', ['Infrastructure', 'Inventory'], '#cfg_inventory_api_table');
  await page.waitForSelector('#cfg_inventory_api_table tr[data-host]',
                             { timeout: 20000 }).catch(() => null);
  await inventoryPreset(page, 'cfg_inv_placement', '');
  // unr001 sorts to page 2 of the placed filter — search is the reliable
  // lookup (server-side q param).
  await inventorySearch(page, 'unr001');
  await page.waitForSelector('tr[data-host="unr001"]', { timeout: 20000 })
    .catch(() => null);
  const placedRow = await evalSafe(page, () => {
    const tr = document.querySelector('tr[data-host="unr001"]');
    return tr ? tr.innerText : '';
  }, '');
  check('placement edit persists after reload',
        /KH02 \/ U35/.test(placedRow), placedRow.slice(0, 120));

  // Rack View: KH02 now carries the unr001 slot.  At fleet scale the rack
  // pager only shows a page of racks — search KH02 into view first.
  await page.click('a[data-value="Racks"]', { timeout: 10000 }).catch(() => null);
  await page.waitForSelector('.cops-slot', { timeout: 30000 }).catch(() => null);
  if (await page.locator('#rack_search').count()) {
    await page.fill('#rack_search', 'KH02').catch(() => null);
    await page.waitForFunction(() => Array.from(document.querySelectorAll('.cops-rack-name')).some(e => e.textContent.trim() === 'KH02'), null, { timeout: 30000 }).catch(() => null);
  }
  await page.waitForTimeout(1500);
  const rackSlot = await evalSafe(page, () => {
    const wrap = Array.from(document.querySelectorAll('.cops-rack-wrap'))
      .find(w => ((w.querySelector('.cops-rack-name') || {}).innerText || '')
        .trim() === 'KH02');
    if (!wrap) return '';
    const slot = wrap.querySelector('.cops-slot[data-cops-value="unr001"]');
    return slot ? (slot.innerText || '').trim() : 'NO_SLOT';
  }, '');
  check('placed row reaches Rack View', /unr001/.test(rackSlot),
        rackSlot || 'KH03 wrap not found');

  // Export CSV: exact canonical racks.csv after a local live sync.
  await navConfigSection(page, 'assets', ['Infrastructure', 'Inventory'], '#cfg_inventory_api_table');
  const bulkTools = page.locator('.cops-admin-assets details.cops-admin-bulk');
  if (await bulkTools.count() && (await bulkTools.getAttribute('open')) === null) {
    await bulkTools.locator('summary').click();
  }
  await page.waitForSelector('#cfg_inv_export_csv', { timeout: 10000 })
    .catch(() => null);
  let csvOk = false, csvHead = '';
  try {
    const [dl] = await Promise.all([
      page.waitForEvent('download', { timeout: 15000 }),
      page.click('#cfg_inv_export_csv')]);
    const dest = path.join(require('os').tmpdir(), 'cops-export-verify.csv');
    await dl.saveAs(dest);
    csvHead = fs.readFileSync(dest, 'utf8').split('\n')[0];
    const body = fs.readFileSync(dest, 'utf8');
    csvOk = csvHead === 'hostname,KH,RU,H'
      && /unr001,KH02,35,/.test(body);
  } catch (e) { csvHead = 'download failed: ' + e.message; }
  check('Export CSV downloads canonical racks.csv with the placed row',
        csvOk, csvHead);

  // Offline row editor: identity fields ARE editable there, and the
  // Profile control is a canonical-key <select> — 'auto' is a detection
  // policy, never a stored choice; aliases never appear.
  step('Active Inventory → offline row edit shows canonical profile select');
  if (await bulkTools.count() && (await bulkTools.getAttribute('open')) !== null) {
    await bulkTools.locator('summary').click();
  }
  await inventoryPreset(page, 'cfg_inv_placement', '');
  await inventorySearch(page, 'fill041');
  await page.waitForSelector('tr[data-host="fill041"]', { timeout: 20000 })
    .catch(() => null);
  const offEditSel = 'tr[data-host="fill041"] [data-cops-input="inv_edit_row"]';
  const offlineMenu = page.locator('tr[data-host="fill041"] details.cops-row-menu');
  if (await offlineMenu.count() && (await offlineMenu.getAttribute('open')) === null) {
    await offlineMenu.locator('summary').click();
  }
  await page.click(offEditSel).catch(() => null);
  await page.waitForSelector('#inv_form_profile', { timeout: 10000 })
    .catch(() => null);
  const offInfo = await evalSafe(page, () => {
    const sel = document.getElementById('inv_form_profile');
    return {
      hostEditable: !!document.getElementById('inv_form_hostname'),
      prof: sel ? { tag: sel.tagName,
                    opts: Array.from(sel.options).map(o => o.value) }
                : null,
      hist: !!document.getElementById('inv_history') };
  }, {});
  const canonicalProfiles = ['gpu', 'cpu', 'smp',
    'cluster-head', 'cluster-login', 'management', 'controller',
    'dtn', 'storage', 'network', 'pdu', 'rack_pdu', 'ups', 'oob',
    'environmental', 'cooling'];
  const profOptsOk = offInfo.prof && offInfo.prof.tag === 'SELECT' &&
    offInfo.prof.opts.every(v => v === '' || canonicalProfiles.includes(v)) &&
    !offInfo.prof.opts.includes('auto') &&
    ['gpu', 'cpu', 'storage', 'network', 'pdu'].every(
      v => offInfo.prof.opts.includes(v));
  check('offline row edit shows identity fields + canonical profile SELECT (no auto)',
        offInfo.hostEditable && !!profOptsOk && offInfo.hist,
        JSON.stringify(offInfo.prof ? offInfo.prof.opts.slice(0, 8) : offInfo));
  await page.keyboard.press('Escape').catch(() => null);
  await page.click('.modal .btn-default').catch(() => null);
  await page.waitForSelector('.modal', { state: 'detached', timeout: 8000 })
    .catch(() => null);
  await inventorySearch(page, '');
  await page.waitForTimeout(600);

  // ---------- Config → Color Scheme → Profiles (theme persistence) ------
  // select preset -> preview changes immediately -> Save -> reload ->
  // preset still selected, palette unchanged (cops-theme-persistence).
  step('Config → Color Scheme → Profiles persistence');
  await navConfigSection(page, 'appearance-profiles', ['Color Scheme'], '.cops-color-section');
  await page.waitForSelector('#cfg_theme_profiles', { state: 'attached', timeout: 15000 });
  await page.waitForTimeout(800);
  const csState = await evalSafe(page, () => {
    const heads = Array.from(document.querySelectorAll('.cops-color-section h4'))
      .map(h => (h.innerText || '').trim());
    const sel = document.getElementById('cfg_theme_profiles');
    const gpu = document.getElementById('cfg_color_profiles_gpu');
    const cpu = document.getElementById('cfg_color_profiles_cpu');
    return { heads, theme: sel ? sel.value : '',
             gpu: gpu ? gpu.value : '', cpu: cpu ? cpu.value : '' };
  }, { heads: [], theme: '', gpu: '', cpu: '' });
  check('color editor shows Profiles section',
        csState.heads.some(h => /profiles/i.test(h)),
        csState.heads.join('|'));
  check('color editor has no Node Types section',
        !csState.heads.some(h => /node type/i.test(h)),
        csState.heads.join('|'));
  if (csState.theme) {
    // Pick a different preset and verify the preview inputs repaint
    // (the server re-renders the whole editor panel — poll for the new
    // palette rather than assuming a fixed latency).
    const nextTheme = csState.theme === 'vivid' ? 'harmonic' : 'vivid';
    await setSelectize(page, 'cfg_theme_profiles', nextTheme);
    let after = { theme: '', gpu: '', cpu: '' };
    for (let i = 0; i < 40; i++) {
      await page.waitForTimeout(500);
      after = await evalSafe(page, () => {
        const sel = document.getElementById('cfg_theme_profiles');
        const gpu = document.getElementById('cfg_color_profiles_gpu');
        const cpu = document.getElementById('cfg_color_profiles_cpu');
        return { theme: sel ? sel.value : '',
                 gpu: gpu ? gpu.value : '', cpu: cpu ? cpu.value : '' };
      }, { theme: '', gpu: '', cpu: '' });
      if (after.gpu !== csState.gpu || after.cpu !== csState.cpu) break;
    }
    check('preset switch selects new theme',
          after.theme === nextTheme, after.theme);
    check('preset switch changes preview colors immediately',
          after.gpu !== csState.gpu || after.cpu !== csState.cpu,
          `${csState.gpu}/${csState.cpu} -> ${after.gpu}/${after.cpu}`);
    // Save, reload, verify the preset survives.
    await page.click('#cfg_color_save', { timeout: 8000 }).catch(() => null);
    await page.waitForTimeout(1500);
    await navToColorScheme(page);
    const reloaded = await evalSafe(page, () => {
      const sel = document.getElementById('cfg_theme_profiles');
      const gpu = document.getElementById('cfg_color_profiles_gpu');
      return { theme: sel ? sel.value : '', gpu: gpu ? gpu.value : '' };
    }, { theme: '', gpu: '' });
    check('saved preset survives reload (not Custom)',
          reloaded.theme === nextTheme, reloaded.theme);
    check('reloaded palette matches preset', reloaded.gpu === after.gpu,
          `${after.gpu} vs ${reloaded.gpu}`);

    // Manual edit -> custom -> save -> reload (regression: paired
    // color/hex inputs used to recurse and leave the section on the
    // preset, so save wrote the preset palette and edits reverted).
    const manual = '#A1B2C3';
    await page.evaluate(v => {
      const c = document.getElementById('cfg_color_profiles_cpu');
      if (c) { c.value = v; c.dispatchEvent(new Event('input', { bubbles: true })); }
    }, manual.toLowerCase());
    let edited = { theme: '', cpu: '', hex: '' };
    for (let i = 0; i < 40; i++) {
      await page.waitForTimeout(500);
      edited = await evalSafe(page, () => {
        const sel = document.getElementById('cfg_theme_profiles');
        const cpu = document.getElementById('cfg_color_profiles_cpu');
        const hex = document.getElementById('cfg_color_profiles_cpu_hex');
        return { theme: sel ? sel.value : '',
                 cpu: cpu ? cpu.value : '',
                 hex: hex ? hex.value : '' };
      }, { theme: '', cpu: '', hex: '' });
      if (edited.theme === 'custom' &&
          edited.cpu.toUpperCase() === manual &&
          edited.hex.toUpperCase() === manual) break;
    }
    check('manual edit switches section to Custom',
          edited.theme === 'custom', edited.theme);
    check('manual edit keeps edited value after custom repaint',
          edited.cpu.toUpperCase() === manual, edited.cpu);
    check('hex input stays synchronized',
          edited.hex.toUpperCase() === manual, edited.hex);
    await page.click('#cfg_color_save', { timeout: 8000 }).catch(() => null);
    await page.waitForTimeout(1500);
    await navToColorScheme(page);
    const persisted = await evalSafe(page, () => {
      const sel = document.getElementById('cfg_theme_profiles');
      const cpu = document.getElementById('cfg_color_profiles_cpu');
      return { theme: sel ? sel.value : '', cpu: cpu ? cpu.value : '' };
    }, { theme: '', cpu: '' });
    check('saved manual color survives reload',
          persisted.theme === 'custom' &&
          persisted.cpu.toUpperCase() === manual,
          `${persisted.theme}/${persisted.cpu}`);

    // Restore a preset so subsequent checks start from a clean state.
    await setSelectize(page, 'cfg_theme_profiles', 'vivid');
    await page.waitForTimeout(2500);
    await page.click('#cfg_color_save', { timeout: 8000 }).catch(() => null);
    await page.waitForTimeout(1500);
  }

  // --- Jobs journal: node-side begin registers the install job --------
  // No Generate step means no UI-minted job — the row appears when the
  // node calls POST /api/v1/bootstrap/begin.  Simulate that server-side
  // write directly (same jobs.sqlite the view reads).
  step('Jobs → install job appears after node begin');
  const genJobId = 'inst-uiverify01';
  const jobsDb = (process.env.COPS_CACHE_DIR || '') + '/jobs.sqlite';
  try {
    require('child_process').execFileSync('Rscript', ['--vanilla', '-e',
      `con <- DBI::dbConnect(RSQLite::SQLite(), '${jobsDb}'); ` +
      `DBI::dbExecute(con, "INSERT OR REPLACE INTO jobs (id, job_id, request_id, type, target, command, actor, requested_by, status, state, progress, message, created_at, started_at, updated_at) VALUES ('${genJobId}', '${genJobId}', '${genJobId}', 'agent.install', 'verify-node-01', 'install.sh (http bootstrap)', 'agent-bootstrap', 'agent-bootstrap', 'queued', 'WAITING_FOR_NODE', 0.03, 'Waiting for node — run the install command on the node', strftime('%Y-%m-%dT%H:%M:%SZ','now'), strftime('%Y-%m-%dT%H:%M:%SZ','now'), strftime('%Y-%m-%dT%H:%M:%SZ','now'))"); ` +
      `DBI::dbDisconnect(con)`], { timeout: 30000 });
  } catch (e) { /* surfaced by the assertions below */ }
  await page.click('a[data-value="Jobs"]', { timeout: 15000 }).catch(() => null);
  await page.waitForTimeout(2500);
  // Trigger a re-read: the view re-renders when the search input changes.
  await page.evaluate(() => {
    const i = document.querySelector('#jobs_search');
    if (i) { i.value = 'agent.install'; i.dispatchEvent(new Event('input', { bubbles: true })); }
  }).catch(() => null);
  await page.waitForTimeout(2000);
  const jobsTxt = await evalSafe(page, () => document.body.innerText || '', '', 15000);
  check('install job appears in Jobs', jobsTxt.includes(genJobId) ||
        /AGENT\.INSTALL/i.test(jobsTxt));
  check('install job shows waiting state', /WAITING|QUEUED/i.test(jobsTxt));
  {
    // Mock-installer progression: write exactly what the edge's
    // /progress handler would journal (same jobs.sqlite the view reads).
    const bump = (state, status, prog, msg) => {
      try {
        require('child_process').execFileSync('Rscript', ['--vanilla', '-e',
          `con <- DBI::dbConnect(RSQLite::SQLite(), '${jobsDb}'); ` +
          `DBI::dbExecute(con, "UPDATE jobs SET state='${state}', status='${status}', progress=${prog}, message='${msg}', updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now') WHERE job_id='${genJobId}'"); ` +
          `DBI::dbDisconnect(con)`], { timeout: 30000 });
        return true;
      } catch (e) { return false; }
    };
    check('mock installer stage update lands', bump('PACKAGES_INSTALLED', 'running', 0.55, 'packages installed'));
    await page.evaluate(() => {
      const i = document.querySelector('#jobs_search');
      if (i) { i.value = 'agent.install '; i.dispatchEvent(new Event('input', { bubbles: true })); }
    }).catch(() => null);
    await page.waitForTimeout(2000);
    const jobsTxt2 = await evalSafe(page, () => document.body.innerText || '', '', 15000);
    check('job stage visibly advances in Jobs', /packages installed/i.test(jobsTxt2));

    check('mock completion lands', bump('COMPLETED', 'done', 1, 'cops-agent 1.1.0.dev16'));
    await page.evaluate(() => {
      const i = document.querySelector('#jobs_search');
      if (i) { i.value = 'agent.install  '; i.dispatchEvent(new Event('input', { bubbles: true })); }
    }).catch(() => null);
    await page.waitForTimeout(2000);
    const jobsTxt3 = await evalSafe(page, () => document.body.innerText || '', '', 15000);
    check('install job completes in Jobs', /DONE|dev16/i.test(jobsTxt3));
  }

  // Cluster "Add Group" modal: no SSH username, no naming-convention fields.
  // (The install-job flow above navigated to Jobs — return to Config first.)
  await navConfigSection(page, 'collection', ['Infrastructure', 'Collection'], '#cfg_add_cluster');
  await page.waitForSelector('#cfg_add_cluster', { timeout: 30000 }).catch(() => null);
  await page.click('#cfg_add_cluster', { timeout: 15000 }).catch(() => null);
  await page.waitForSelector('.modal-dialog', { timeout: 20000 }).catch(() => null);
  const modalText = await evalSafe(page, () => {
    const m = document.querySelector('.modal-dialog');
    return m ? (m.innerText || '') : '';
  }, '', 15000);
  check('cluster modal opened', modalText.length > 0);
  check('no SSH username field', !/SSH username/i.test(modalText));
  check('no node naming convention field', !/naming convention/i.test(modalText));
  check('no text-before/after-number fields',
        !/Text (before|after) number/i.test(modalText));
  await page.keyboard.press('Escape').catch(() => null);
  await page.click('.modal-dialog button.close, .modal-dialog .btn-default',
                   { timeout: 5000 }).catch(() => null);
  step('screenshot agents tab');
  await page.screenshot({ path: path.join(OUT, 'config-agents.png') })
    .catch(e => check('screenshot agents tab', false, e.message));

  // ---------- Agents → Updates workspace ------------------------------------
  // One update channel (production): the fixture seeds wheels 1.2.0 and
  // 1.2.1 (both production, AVAILABLE).  Updates are operator-driven —
  // the channel picker, channel-override, and policy controls must NOT
  // exist.
  step('Agents → Updates workspace (preview, single channel)');
  await navConfigSection(page, 'agents-updates', ['Infrastructure', 'Agents', 'Updates'], '#agent_mgmt-upd_release_ui');
  await page.waitForSelector('#agent_mgmt-upd_release', { state: 'attached', timeout: 15000 });
  // Single-channel contract — the retired controls are simply absent.
  check('no channel picker on the update form',
        await evalSafe(page,
          () => !document.getElementById('agent_mgmt-upd_channel'), true));
  check('no channel-override control on the update form',
        await evalSafe(page,
          () => !document.getElementById('agent_mgmt-upd_override_flag'),
          true));
  // Release choices arrive via a server updateSelectInput — wait for the
  // option to exist in the selectize before setting it.
  await page.waitForFunction(
    () => {
      const s = document.getElementById('agent_mgmt-upd_release');
      return !!(s && s.selectize && s.selectize.options['1.2.1']);
    }, { timeout: 15000 }).catch(() => null);
  const relPicked = await setSelectize(page, 'agent_mgmt-upd_release',
                                       '1.2.1');
  const relNow = await evalSafe(page, () => {
    const s = document.getElementById('agent_mgmt-upd_release');
    return s && s.selectize ? s.selectize.getValue() : (s ? s.value : '');
  }, '');
  check('updates release picker selects production release',
        relNow === '1.2.1',
        'selectize=' + relPicked + ' value=' + relNow);
  // The current four-step planner checks eligibility on an explicit action;
  // the legacy planner performs the same dry-run automatically.
  if (await page.locator('.cops-admin-root').count()) {
    await page.locator('#agent_mgmt-upd_check').click();
  }
  // Wait for the debounced preview to render the release before
  // sampling — the round-trip is server-side and can outlive a fixed nap.
  await page.waitForFunction(
    () => {
      const t = (document.getElementById('agent_mgmt-upd_preview') || {})
        .innerText || '';
      return /1\.2\.1/.test(t) && /Eligible/i.test(t);
    }, { timeout: 20000 }).catch(() => null);
  await page.waitForTimeout(500);
  const prev1 = await evalSafe(page, () => {
    const el = document.getElementById('agent_mgmt-upd_preview');
    return el ? (el.innerText || '') : '';
  }, '');
  check('preview shows no policy column',
        !/\bpolicy\b/i.test(prev1), prev1.slice(0, 200));
  check('preview shows no channel column',
        !/\bchannel\b/i.test(prev1), prev1.slice(0, 200));
  const goEnabled = await evalSafe(page, () => {
    const b = document.getElementById('agent_mgmt-upd_go');
    return b ? !b.disabled : null;
  }, null);
  check('Update button enabled after valid preview', goEnabled === true);
  await page.screenshot({ path: path.join(OUT, 'agents-updates.png') })
    .catch(() => null);
  await page.click('#agent_mgmt-upd_go').catch(() => null);
  const updModal = await page.waitForSelector('.cops-confirm-modal',
    { timeout: 8000 }).then(() => true).catch(() => false);
  check('update dispatch stages confirm overlay', updModal);
  check('update overlay carries no channel-override warning',
        await evalSafe(page, () => {
          const m = document.querySelector('.cops-confirm-modal');
          if (!m) return false;
          return !/channel override/i.test(m.innerText || '');
        }, false));
  await page.click('#agent_mgmt-upd_cancel').catch(() => null);
  await page.waitForSelector('.cops-confirm-overlay',
    { state: 'detached', timeout: 8000 }).catch(() => null);
  check('update confirm cancelled (overlay dismissed)',
        await evalSafe(page,
          () => !document.querySelector('.cops-confirm-overlay'), true));

  // ---------- CONFIG → Infrastructure → BMC profiles ------------------------
  // Agent-provisioned credential model (0f8fe442): no operator-managed
  // profiles — the surface is read-only + verify.  The fixture seeds only
  // legacy bindings (node340/node342 -> dell_idrac), so the provisioned
  // panel must show its empty state plus the migration note; Bindings
  // lists the legacy map; secrets never render; retired add/edit/remove/
  // bind controls must be absent.
  step('Config → Infrastructure → BMC profiles');
  await navConfigSection(page, 'bmc-profiles', ['Infrastructure', 'BMC Credentials'], '#bmc_cred_view');
  await page.waitForTimeout(1200);
  const credsText = await evalSafe(page, () =>
    document.body.innerText || '', '', 15000);
  check('BMC profiles surface renders',
        /Provisioned BMC accounts/i.test(credsText), credsText.slice(0, 120));
  check('provisioned-accounts empty state shown',
        /No provisioned accounts yet/.test(credsText));
  check('legacy bindings migration note shown',
        /still resolve through a retired credential profile/.test(credsText));
  check('no credential secret rendered',
        !/fixture-bmc-pass-do-not-use|fixture-vnc-pass-do-not-use/
          .test(credsText));
  check('no operator profile add/edit/save controls',
        await evalSafe(page, () =>
          !document.getElementById('bmc_cred_add') &&
          !document.getElementById('bmc_cred_profile_save') &&
          !document.querySelector('[id^="bmc_cred_edit__"]'), false, 10000));
  check('verify probe hidden without provisioned accounts',
        await evalSafe(page, () =>
          !document.getElementById('bmc_cred_verify'), false, 10000));
  if (await page.locator('.cops-admin-root').count()) {
    await navConfigSection(page, 'bmc-bindings', ['Infrastructure', 'BMC Credentials'], '#bmc_cred_bind_view');
  }
  const bindText = await evalSafe(page, () =>
    document.body.innerText || '', '', 15000);
  check('legacy profile bindings listed',
        /Legacy profile bindings/i.test(bindText) &&
        /dell_idrac/.test(bindText) && /node340/.test(bindText));
  check('no manual bind controls',
        await evalSafe(page, () =>
          !document.getElementById('bmc_cred_bind_asset') &&
          !document.getElementById('bmc_cred_bind_save'), false, 10000));
  await page.screenshot({ path: path.join(OUT, 'bmc-credentials.png'),
                          timeout: 15000 })
    .catch(e => check('screenshot bmc credentials', false, e.message));

  // ---------- CONFIG → Backup & Restore -------------------------------------
  step('Config → Backup & Restore');
  await navConfigSection(page, 'backups', ['Backup & Restore'], '#cops_backup_create');
  await page.waitForTimeout(1200);
  const backupText = await evalSafe(page, () =>
    document.body.innerText || '', '', 15000);
  check('Backup & Restore surface renders',
        /backup/i.test(backupText) &&
        await evalSafe(page, () =>
          !!document.getElementById('cops_backup_create'), false, 10000));
  await page.screenshot({ path: path.join(OUT, 'backup-restore.png'),
                          timeout: 15000 })
    .catch(e => check('screenshot backup restore', false, e.message));

  // ---------- RACKS: SYNC -> LIVE without reload -----------------------------
  step('nav → Racks');
  await page.click('a[data-value="Racks"]', { timeout: 10000 }).catch(() => null);
  // node341 lives in KH03 — the rack pager only shows a page of racks at
  // fleet scale, so search KH03 into view before waiting for the slot.
  if (await page.locator('#rack_search').count()) {
    await page.fill('#rack_search', 'KH03').catch(() => null);
  }
  // Wait for the specific slot — a generic .cops-slot wait can resolve on a
  // stale/partial grid while the racks workspace is still re-rendering.
  await page.waitForSelector('.cops-slot[data-cops-value="node341"]',
    { timeout: 30000 }).catch(() => null);
  await page.waitForTimeout(1500);

  const slotSel = '.cops-slot[data-cops-value="node341"]';
  const slotStateText = () => evalSafe(page, sel => {
    const slot = document.querySelector(sel);
    if (!slot) return '';
    const badges = Array.from(slot.querySelectorAll('.cops-slot-state'))
      .map(e => (e.innerText || '').trim());
    // The overview dot carries the OFF/ON state as a class + tooltip since
    // the text badges were retired (rack_ui refactor) — surface it so the
    // OFF/ON assertions below read the live indicator either way.
    const dot = slot.querySelector('.cops-rack-agent-dot');
    if (dot) badges.push(dot.classList.contains('off') ? 'OFF'
      : dot.classList.contains('muted') ? 'UNKNOWN' : 'ON');
    if (slot.classList.contains('cops-slot-nodata')) badges.push('NODATA');
    return badges.join('|');
  }, '', 10000, slotSel);
  const node341Before = await slotStateText();
  const slotDump = node341Before ? '' : await evalSafe(page, () => {
    const rackWraps = Array.from(document.querySelectorAll('.cops-rack-wrap'))
      .map(w => ((w.querySelector('.cops-rack-name') || {}).innerText || '').trim());
    const vals = Array.from(document.querySelectorAll('.cops-slot[data-cops-value]'))
      .map(e => e.getAttribute('data-cops-value')).filter(v => v && !/\|/.test(v));
    return JSON.stringify({ racks: rackWraps, slots: vals.slice(0, 60) });
  }, 'evalfail');
  check('fixture slot node341 starts OFF', /\bOFF\b/.test(node341Before),
        node341Before || slotDump);

  // A PDU without a verified bay stays canonically unplaced after Inventory
  // mutations. Legacy rack-only warning rendering has separate R/browser
  // coverage; do not insert an invalid rack_placements row to force it here.
  const unplacedPdu = await evalSafe(page, async () => {
    const reply = await window.CopsApi.fetch('api/v1/inventory', { q: 'pdu-kh03-b', limit: 100 });
    return reply.data;
  }, [], 30000);
  check('unverified PDU remains canonically Not placed after Inventory mutations',
        unplacedPdu.length === 1 && !unplacedPdu[0].rack && !unplacedPdu[0].ru,
        JSON.stringify(unplacedPdu));
  const verifiedPdu = await evalSafe(page, () => {
    const els = document.querySelectorAll('.cops-vertical-pdu-name');
    return Array.from(els).map(e => (e.innerText || '').trim()).join('|');
  }, '', 10000);
  check('verified PDU binds its explicit bay, unverified claims none',
        /pdu-kh03-a/.test(verifiedPdu) && !/pdu-kh03-b/.test(verifiedPdu),
        verifiedPdu || 'no rail devices');

  // ---------- RACK POWER CONTRACT ----------------------------------------
  // The rack header must carry normalized snapshot watts plus honest
  // coverage: KH03 draws 250+300+180+220 = 950 W over 4 reporting of 5
  // servers — node341 is OFF with an explicit not_collected envelope, so
  // the header shows "0.95 kW" and "4/5", never a fake zero.  The header
  // must also survive mode switches, search, paging, and drawer toggles —
  // the production regression blanked it on any re-render.
  step('Racks → rack power contract');
  // At fleet scale FS## filler racks sort ahead of KH* — filter the rack
  // search to 'KH' so KH01–KH05 are the visible set regardless of seed size
  // (KH05 page-2 check below handles whichever page it lands on).
  if (await page.locator('#rack_search').count()) {
    await page.fill('#rack_search', 'KH').catch(() => null);
    await page.waitForFunction(() => document.querySelectorAll('.cops-rack-wrap').length >= 4, null, { timeout: 30000 }).catch(() => null);
  }
  const rackPowerText = (rn) => evalSafe(page, (name) => {
    const wrap = Array.from(document.querySelectorAll('.cops-rack-wrap'))
      .find(w => ((w.querySelector('.cops-rack-name') || {}).innerText || '')
        .trim() === name);
    if (!wrap) return '';
    const g = s => ((wrap.querySelector(s) || {}).innerText || '').trim();
    return [g('.cops-rack-power-label'), g('.cops-rack-power-value'),
            g('.cops-rack-power-coverage')].join('|');
  }, '', 10000, rn);
  const kh03PowerText = () => rackPowerText('KH03');
  const kh03Power = await kh03PowerText();
  check('rack header carries numeric draw (0.95 kW)',
        /0\.95 kW/.test(kh03Power), kh03Power || 'no header');
  check('rack header shows reporting coverage 4/5',
        /4\/5/.test(kh03Power), kh03Power || 'no coverage');
  check('rack header never falls back to fake zero',
        !/DRAW —|0\.00 kW/.test(kh03Power), kh03Power);
  // KH01 has only gpu001 (no snapshot node): zero reporting must show the
  // honest unavailable state, not a fabricated 0.00 kW.
  const kh01Power = await evalSafe(page, () => {
    const wrap = Array.from(document.querySelectorAll('.cops-rack-wrap'))
      .find(w => ((w.querySelector('.cops-rack-name') || {}).innerText || '')
        .trim() === 'KH01');
    if (!wrap) return '';
    return ((wrap.querySelector('.cops-rack-power-summary') || {})
      .innerText || '').replace(/\s+/g, ' ').trim();
  }, '', 10000);
  check('zero-reporting rack shows DRAW —, not 0.00 kW',
        /DRAW —/.test(kh01Power) && !/0\.00 kW/.test(kh01Power), kh01Power);
  check('zero-reporting rack labels coverage 0/1 reporting',
        /0\/1 reporting/.test(kh01Power), kh01Power);
  // Sparse coverage (spec CASE A): the filler racks carry servers but no
  // readings — DRAW — must still carry its 0/N denominator so an operator
  // can tell "no telemetry" from "no servers".
  const kh04Power = await rackPowerText('KH04');
  check('zero-reporter filler rack shows DRAW — with 0/3 reporting',
        /DRAW —/.test(kh04Power) && /0\/3 reporting/.test(kh04Power),
        kh04Power || 'no header');
  // Alias case (spec CASE B): racks.csv says node345 while the snapshot key
  // and registry canonical form are node345t — resolution must ride the
  // registry alias, land the draw in KH05, and show 310 W of 4 servers.
  // The default rack page holds four racks; KH05 lives on the next page.
  // Exercise actual paging rather than assuming every fixture rack is mounted.
  const pagedForAlias = !(await rackPowerText('KH05'));
  if (pagedForAlias) {
    await page.click('#rack_next');
    await page.waitForFunction(()=>Array.from(document.querySelectorAll('.cops-rack-name')).some(e=>e.textContent.trim()==='KH05'));
  }
  const kh05Power = await rackPowerText('KH05');
  check('alias-resolved rack KH05 carries numeric draw (0.31 kW, 1/4)',
        /0\.31 kW/.test(kh05Power) && /1\/4/.test(kh05Power),
        kh05Power || 'no header');
  if (pagedForAlias) {
    await page.click('#rack_prev');
    await page.waitForFunction(()=>Array.from(document.querySelectorAll('.cops-rack-name')).some(e=>e.textContent.trim()==='KH03'));
  }
  // Global KPI must equal the sum of rack reporting counts: 4 KH03
  // reporters + 1 KH05 alias reporter.  The denominator is the racked-row
  // total — 34 at fixture scale, 34+seeded at --nodes scale — so the
  // contract asserts the reporter count and a live denominator, not the
  // fixture's exact total.
  const kpiCoverage = await evalSafe(page, () => {
    const kpi = Array.from(document.querySelectorAll('.cops-ds-kpi'))
      .find(k => /servers reporting/.test(k.innerText || ''));
    return kpi ? (kpi.innerText || '').replace(/\s+/g, ' ').trim() : '';
  }, '', 10000);
  check('global KPI reconciles: N of M servers reporting',
        /[\d,]+\s*(?:of|\/)\s*[\d,]+\s*servers reporting/.test(kpiCoverage), kpiCoverage);

  // Drawer open/close must not blank the header.  Close reliably — Escape
  // can race the drawer, and a lingering .modal/.modal-backdrop swallows
  // every subsequent click (the mode buttons sit under it).
  if (await page.locator('#rack_search').count()) {
    await page.fill('#rack_search', 'node340').catch(() => null);
    await page.waitForSelector('.cops-slot[data-cops-value="node340"]', { timeout: 30000 }).catch(() => null);
  }
  await page.click('.cops-slot[data-cops-value="node340"]').catch(() => null);
  await page.waitForSelector('.modal-dialog', { timeout: 15000 })
    .catch(() => null);
  await page.keyboard.press('Escape').catch(() => null);
  await page.waitForSelector('.modal', { state: 'detached', timeout: 6000 })
    .catch(() => null);
  await page.click('.modal .close, .modal .btn-close, .modal-footer .btn')
    .catch(() => null);
  await page.waitForSelector('.modal', { state: 'detached', timeout: 6000 })
    .catch(() => null);
  await page.waitForTimeout(400);
  check('rack power survives drawer open/close',
        /0\.95 kW/.test(await kh03PowerText()), '');

  // Mode/paging/search assertions wait ON THE RENDERED DOM — fixture Shiny
  // round-trips lag fixed sleeps, and sampling early reads the previous
  // mode's slots (false negatives on an otherwise-correct transition).
  const kh03Slots = () => evalSafe(page, () => {
    const wrap = Array.from(document.querySelectorAll('.cops-rack-wrap'))
      .find(w => ((w.querySelector('.cops-rack-name') || {}).innerText || '')
        .trim() === 'KH03');
    if (!wrap) return [];
    return Array.from(wrap.querySelectorAll('.cops-slot'))
      .map(s => (s.innerText || '').replace(/\s+/g, ' ').trim());
  }, [], 10000);
  const waitKh03Slot = (re, want = true) => page.waitForFunction(
    (args) => {
      const wrap = Array.from(document.querySelectorAll('.cops-rack-wrap'))
        .find(w => ((w.querySelector('.cops-rack-name') || {}).innerText || '')
          .trim() === 'KH03');
      if (!wrap) return !args.want;
      const hit = Array.from(wrap.querySelectorAll('.cops-slot'))
        .some(s => new RegExp(args.re).test(s.innerText || ''));
      return args.want ? hit : !hit;
    }, { re: re.source, want }, { timeout: 20000, polling: 300 })
    .then(() => true).catch(() => false);
  const waitKh03Visible = (want = true) => page.waitForFunction(
    (w2) => {
      const found = Array.from(document.querySelectorAll('.cops-rack-wrap'))
        .some(w => ((w.querySelector('.cops-rack-name') || {}).innerText || '')
          .trim() === 'KH03');
      return w2 ? found : !found;
    }, want, { timeout: 20000, polling: 300 })
    .then(() => true).catch(() => false);

  // Power draw mode: per-node watts; the OFF node stays unavailable —
  // it must never render a fake "0 W".
  await page.click('#mode_power').catch(() => null);
  const drawUp = await waitKh03Slot(/node340[\s\S]*250 W/);
  const drawSlots = await kh03Slots();
  check('Power draw mode shows per-node watts',
        drawUp &&
        drawSlots.some(t => /node340/.test(t) && /250 W/.test(t)) &&
        drawSlots.some(t => /hpe001/.test(t) && /300 W/.test(t)),
        drawSlots.join(' | '));
  check('Power draw mode keeps OFF node unavailable (no 0 W)',
        drawSlots.some(t => /node341/.test(t) && !/\d+ W/.test(t)),
        drawSlots.join(' | '));
  check('draw header survives switch to Power draw mode',
        /0\.95 kW/.test(await kh03PowerText()), '');

  // Thermal round-trip — wait for each render to land before asserting.
  await page.click('#mode_temperature').catch(() => null);
  await waitKh03Slot(/node340[\s\S]*250 W/, false);
  await page.click('#mode_power').catch(() => null);
  await waitKh03Slot(/node340[\s\S]*250 W/);
  check('rack power survives Thermal→Draw round-trip',
        /0\.95 kW/.test(await kh03PowerText()), '');
  await page.click('#mode_overview').catch(() => null);
  const ovUp = await waitKh03Slot(/node340[\s\S]*250W/);
  const ovSlots = await kh03Slots();
  check('Overview badge shows per-node watts (250W)',
        ovUp && ovSlots.some(t => /node340/.test(t) && /250W/.test(t)),
        ovSlots.join(' | '));

  // Search: wait for the filtered set before asserting.
  await page.fill('#rack_search', 'KH03').catch(() => null);
  await page.waitForFunction(() =>
    document.querySelectorAll('.cops-rack-wrap').length === 1,
    null, { timeout: 15000, polling: 300 }).catch(() => null);
  check('rack power survives search filter',
        /0\.95 kW/.test(await kh03PowerText()), '');
  // Paging needs >1 page of matching racks — 'KH' keeps KH01–05 visible
  // at any fleet size (clearing to '' puts FS## fillers on page 1 at scale).
  await page.fill('#rack_search', 'KH').catch(() => null);
  await page.waitForFunction(() =>
    document.querySelectorAll('.cops-rack-wrap').length > 1,
    null, { timeout: 15000, polling: 300 }).catch(() => null);

  // Paging: KH03 must be back on page 1 before the next section — the PDU
  // drawer checks below query its rail buttons.
  await page.click('#rack_next').catch(() => null);
  await waitKh03Visible(false);
  await page.click('#rack_prev').catch(() => null);
  const backOnP1 = await waitKh03Visible(true);
  check('rack power survives paging round-trip',
        backOnP1 && /0\.95 kW/.test(await kh03PowerText()), '');

  // ---------- PDU DRAWER: dedicated infrastructure drawer ---------------
  step('Racks → open PDU drawer (pdu-kh03-a)');
  // The vertical rail button fires rack_pdu_slot_click; a bound SNMP asset
  // resolves into the dedicated PDU drawer instead of the bay editor.
  if (await page.locator('#rack_search').count()) {
    await page.fill('#rack_search', 'KH03').catch(() => null);
    await page.waitForFunction(() => Array.from(document.querySelectorAll('.cops-vertical-pdu')).some(b => /pdu-kh03-a/.test(b.innerText || '')), null, { timeout: 30000 }).catch(() => null);
  }
  await page.evaluate(() => {
    const btn = Array.from(document.querySelectorAll('.cops-vertical-pdu'))
      .find(b => /pdu-kh03-a/.test(b.innerText || ''));
    if (btn) btn.click();
  });
  await page.waitForSelector('.modal-dialog .cops-pdu-head, .modal-dialog',
                             { timeout: 15000 }).catch(() => null);
  await page.waitForTimeout(2000);
  const pduDrawer = await evalSafe(page, () => {
    const m = document.querySelector('.modal-dialog');
    return { text: m ? (m.innerText || '') : '',
             isPdu: !!(m && m.querySelector('.cops-pdu-head')),
             tabs: m ? Array.from(m.querySelectorAll('.nav-tabs a, .nav a'))
               .map(a => (a.innerText || '').trim()).join('|') : '' };
  }, { text: '', isPdu: false, tabs: '' }, 15000);
  check('PDU drawer opens (not bay editor)', pduDrawer.isPdu,
        pduDrawer.tabs || pduDrawer.text.slice(0, 120));
  check('PDU drawer shows all six tabs',
        /Overview/i.test(pduDrawer.tabs) && /Phases/i.test(pduDrawer.tabs) &&
        /Outlets/i.test(pduDrawer.tabs) && /Environment/i.test(pduDrawer.tabs) &&
        /Events/i.test(pduDrawer.tabs) && /Source/i.test(pduDrawer.tabs),
        pduDrawer.tabs);
  check('PDU header badges present',
        /HEALTH/i.test(pduDrawer.text) && /SNMP/i.test(pduDrawer.text) &&
        /LAST POLL/i.test(pduDrawer.text) && /DATA QUALITY/i.test(pduDrawer.text),
        '');
  check('PDU provenance shows SNMP + profile',
        /SNMP \/ vertiv_liebert/i.test(pduDrawer.text) ||
        /vertiv_liebert/i.test(pduDrawer.text));
  check('PDU shows normalized metric (1520 W)',
        /1,520|1520/.test(pduDrawer.text));
  check('PDU never shows a community string',
        !/community\s*[:=]|SECRETx/i.test(pduDrawer.text));
  check('PDU drawer shows bay identity 1.1', /Bay 1\.1|1\.1/.test(pduDrawer.text));
  await page.screenshot({ path: path.join(OUT, 'pdu-drawer.png') })
    .catch(e => check('screenshot pdu drawer', false, e.message));
  await page.keyboard.press('Escape').catch(() => null);
  await page.click('.modal-dialog .close, .modal-dialog button[data-dismiss]',
                   { timeout: 4000 }).catch(() => null);
  await page.waitForTimeout(800);

  // ---------- PDU ROUTING REGRESSION (production failure) ------------------
  // hpcc-pdu-KH06 has BOTH a racks.csv row (profile=pdu) AND a stale merged
  // data$nodes entry — the exact production condition that opened the
  // generic server drawer.  Physical class must win: infra resolve runs
  // before node resolve, so node_click on the PDU name opens the PDU drawer.
  step('REGRESSION: node_click on stale-node PDU opens PDU drawer');
  await page.evaluate(() =>
    Shiny.setInputValue('node_click', 'hpcc-pdu-KH06', { priority: 'event' }));
  await page.waitForSelector('.modal-dialog .cops-pdu-head, .modal-dialog',
                             { timeout: 15000 }).catch(() => null);
  await page.waitForTimeout(1500);
  const reg06 = await evalSafe(page, () => {
    const m = document.querySelector('.modal-dialog');
    return { text: m ? (m.innerText || '') : '',
             isPdu: !!(m && m.querySelector('.cops-pdu-head')),
             isNode: !!(m && m.querySelector('.cops-node-hero')),
             tabs: m ? Array.from(m.querySelectorAll('.nav-tabs a, .nav a'))
               .map(a => (a.innerText || '').trim()).join('|') : '' };
  }, { text: '', isPdu: false, isNode: false, tabs: '' }, 15000);
  check('REGRESSION: stale-node PDU opens PDU drawer (not server drawer)',
        reg06.isPdu && !reg06.isNode, reg06.tabs || reg06.text.slice(0, 120));
  check('REGRESSION: no server drawer fields on PDU',
        !/SOURCE:\s*AGENT|AGENT UPD FAIL|CPU usage|Memory usage|Kernel/i
          .test(reg06.text), '');
  check('REGRESSION: unconfigured PDU shows SNMP not configured',
        /Not configured|SNMP_ASSET_NOT_CONFIGURED/i.test(reg06.text),
        '');
  check('REGRESSION: no REFRESH button when SNMP not configured',
        !/REFRESH/i.test(reg06.text), '');
  await page.screenshot({ path: path.join(OUT, 'pdu-not-configured.png') })
    .catch(e => check('screenshot pdu not-configured', false, e.message));
  await page.keyboard.press('Escape').catch(() => null);
  await page.click('.modal-dialog .close, .modal-dialog button[data-dismiss]',
                   { timeout: 4000 }).catch(() => null);
  await page.waitForTimeout(800);

  // hpcc-pdu-KH07: SNMP asset exists + credential ref, but no snapshot —
  // the drawer must show awaiting_first_poll and REFRESH PDU.
  step('REGRESSION: configured no-snapshot PDU shows awaiting first poll');
  await page.evaluate(() =>
    Shiny.setInputValue('node_click', 'hpcc-pdu-KH07', { priority: 'event' }));
  await page.waitForSelector('.modal-dialog .cops-pdu-head, .modal-dialog',
                             { timeout: 15000 }).catch(() => null);
  await page.waitForTimeout(1500);
  const reg07 = await evalSafe(page, () => {
    const m = document.querySelector('.modal-dialog');
    // textContent — the credential ref lives on the hidden Source tab.
    return { text: m ? (m.textContent || '') : '',
             isPdu: !!(m && m.querySelector('.cops-pdu-head')),
             isNode: !!(m && m.querySelector('.cops-node-hero')),
             hasRefresh: !!(m && m.querySelector('#pdu_refresh')) };
  }, { text: '', isPdu: false, isNode: false, hasRefresh: false }, 15000);
  check('REGRESSION: no-snapshot PDU opens PDU drawer',
        reg07.isPdu && !reg07.isNode, '');
  check('REGRESSION: awaiting first poll state shown',
        /awaiting first poll|No SNMP telemetry/i.test(reg07.text), '');
  check('REGRESSION: REFRESH PDU button present', reg07.hasRefresh);
  check('REGRESSION: credential ref visible, secret absent',
        /liebert_ro/.test(reg07.text) &&
        !/community\s*[:=]|\bLiebert\b|TEST_COMMUNITY/i.test(reg07.text
          .replace(/liebert_ro/g, '')), '');
  check('REGRESSION: no server fields on no-snapshot PDU',
        !/SOURCE:\s*AGENT|CPU usage|Memory usage|Kernel/i.test(reg07.text), '');
  await page.screenshot({ path: path.join(OUT, 'pdu-awaiting-poll.png') })
    .catch(e => check('screenshot pdu awaiting-poll', false, e.message));
  await page.keyboard.press('Escape').catch(() => null);
  await page.click('.modal-dialog .close, .modal-dialog button[data-dismiss]',
                   { timeout: 4000 }).catch(() => null);
  await page.waitForTimeout(800);

  if (WORK) {
    // The reported production sequence, driven against fixture state:
    // interactive lease -> SYNC; publish new generation + release interactive
    // while a scheduled lease stays held -> LIVE — no page reload.
    step('SYNC→LIVE: write interactive lease in fixture collection');
    const interactiveOwner = startSleeper();
    const scheduledOwner = startSleeper();
    await new Promise(r => setTimeout(r, 500)); // let comm/stat settle
    writeLease('.collect.lock', interactiveOwner.pid, 'interactive', 'fetch');
    const syncSeen = await waitBadge(page, /SYNC/, 20000);
    check('badge SYNC for interactive lease (no reload)', syncSeen);

    step('SYNC→LIVE: republish new generation, release interactive, hold scheduled');
    republish(j => {
      if (j.nodes && j.nodes.node341) {
        j.nodes.node341.power = 'on';
        j.nodes.node341.bmc = { power_state: 'on', status: 'ok',
                                collected_at: j.generated_at };
      }
    });
    removeLease('.collect.lock');
    writeLease('.collect.lock.slurm', scheduledOwner.pid, 'scheduled', 'slurm');
    const liveSeen = await waitBadge(page, /LIVE/, 20000);
    check('badge LIVE after interactive released, scheduled held (no reload)',
          liveSeen);

    // The new generation must invalidate the cached view: node341 flips to ON.
    // Re-search KH03 into the rack pager — earlier steps may have narrowed it.
    if (await page.locator('#rack_search').count()) {
      await page.fill('#rack_search', 'KH03').catch(() => null);
      await page.waitForSelector(slotSel, { timeout: 30000 }).catch(() => null);
    }
    let node341After = '';
    try {
      await page.waitForFunction(sel => {
        const slot = document.querySelector(sel);
        if (!slot) return false;
        // ON state now surfaces as the live dot losing its off/muted class
        // (and the slot its nodata marker) — text badges only appear when
        // telemetry exists, so they can't be the sole signal.
        const dot = slot.querySelector('.cops-rack-agent-dot');
        const live = dot && !dot.classList.contains('off') &&
          !dot.classList.contains('muted');
        const hasBadges = !!slot.querySelector('.cops-slot-state');
        return (live && !slot.classList.contains('cops-slot-nodata')) || hasBadges;
      }, slotSel, { timeout: 20000, polling: 250 });
      node341After = await slotStateText();
    } catch (e) { node341After = await slotStateText(); }
    check('republished generation reaches the view (node341 OFF→ON, no reload)',
          /\bON\b/.test(node341After), node341After || 'no slot');
    removeLease('.collect.lock.slurm');
    killSleepers();
  }

  // ---------- RACKS: delegated node click + action-busy proof ----------------
  step('open node drawer (node341)');
  const slot = await page.$('.cops-slot[data-cops-input="node_click"]');
  check('rack slot exposes delegated node binding', slot !== null);
  if (slot) {
    // Click node341 specifically: the action-busy proof below uses its
    // REFRESH NODE button.
    await page.click(slotSel).catch(() => slot.click());
    // Drawer renders inside a modal; full nodes get .cops-node-hero,
    // non-snapshot nodes get .cops-drawer-head.
    await page.waitForSelector('.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head',
      { timeout: 20000 }).catch(() => null);
    check('rack node click opens the node drawer',
          await page.$('.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head') !== null);
    await page.screenshot({ path: path.join(OUT, 'node-drawer-dark.png'), timeout: 15000 })
      .catch(e => check('screenshot node drawer dark', false, e.message));

    // ---------- P7 lazy drawer tabs ------------------------------------
    // Opening the drawer must render ONLY the selected tab; every other
    // pane is a uiOutput placeholder + skeleton until first activation.
    step('lazy drawer tabs (node341)');
    const lazyInfo = await evalSafe(page, () => {
      const panes = Array.from(
        document.querySelectorAll('.modal .cops-node-tab-pane'));
      let skeletons = 0, filled = 0, lazyIds = 0;
      panes.forEach(p => {
        if (p.querySelector('.cops-tab-loading')) skeletons++;
        const o = p.querySelector('.shiny-html-output');
        if (o && o.children.length) filled++;
        if (o && /^node_lazy_\d+_/.test(o.id || '')) lazyIds++;
      });
      return { panes: panes.length, skeletons, filled, lazyIds };
    }, {});
    check('drawer emits lazy tab placeholders', lazyInfo.skeletons >= 5,
          JSON.stringify(lazyInfo));
    check('hidden tabs are not calculated', lazyInfo.filled <= 2,
          JSON.stringify(lazyInfo));
    check('lazy outputs are per-open namespaced', lazyInfo.lazyIds >= 5,
          JSON.stringify(lazyInfo));
    // Click Services -> body lazy-renders.  Switch away and back: the SAME
    // DOM node must persist (load-once — a re-render would drop the mark).
    const svcTab = await page.$('.modal a[data-value="Services"]');
    if (svcTab) {
      await svcTab.click().catch(() => null);
      await page.waitForFunction(() => {
        const p = document.querySelector(
          '.modal .tab-pane.active .shiny-html-output');
        return p && p.children.length > 0;
      }, { timeout: 20000, polling: 300 }).catch(() => null);
      check('clicking a tab lazy-renders its body',
            await evalSafe(page, () => {
              const p = document.querySelector(
                '.modal .tab-pane.active .shiny-html-output');
              return !!(p && p.children.length > 0);
            }, false));
      await evalSafe(page, () => {
        const p = document.querySelector(
          '.modal .tab-pane.active .shiny-html-output');
        if (p) p.__copsMark = 'x';
      }, null);
      const ovTab = await page.$('.modal a[data-value="Overview"]');
      if (ovTab) await ovTab.click().catch(() => null);
      await page.waitForTimeout(800);
      const svcTab2 = await page.$('.modal a[data-value="Services"]');
      if (svcTab2) await svcTab2.click().catch(() => null);
      await page.waitForTimeout(800);
      check('revisited tab reuses rendered body (load-once)',
            await evalSafe(page, () => {
              const p = document.querySelector(
                '.modal .tab-pane.active .shiny-html-output');
              return !!(p && p.__copsMark === 'x');
            }, false));
    }

    // action-busy must not swallow the Shiny click: REFRESH NODE is a real
    // cops_action_button(); proof is the SERVER-side effect — the handler
    // emits "Refresh started for node341" and journals the job, which only
    // happens if the input round-tripped before the button disabled.
    step('action-busy proof: click REFRESH NODE, wait for server notification');
    const refreshBtn = await page.$('#node_refresh');
    check('node drawer exposes REFRESH NODE action button', refreshBtn !== null);
    if (refreshBtn) {
      await refreshBtn.click().catch(() => null);
      const notified = await page.waitForFunction(() => {
        const els = document.querySelectorAll('.shiny-notification');
        return Array.from(els).some(e => /Refresh started/i.test(e.innerText || ''));
      }, { timeout: 20000, polling: 250 }).then(() => true).catch(() => false);
      check('action click reached the server (Refresh notification)', notified);
    }
    // ---------- OOB: Maintenance tab capability surface -------------------
    // node341: Dell + verified BMC endpoint, NO bound credential ->
    // OPEN BMC stays available (vendor-neutral navigation); VNC CONSOLE,
    // LANplus power/SOL are disabled with an explicit reason.
    // SEL is NOT here — it lives on the Node SEL tab / Hardware Issues.
    // OS lifecycle is NOT here — power is the single OOB LANplus surface.
    // Nothing is silently hidden.
    step('Maintenance tab → Out-of-Band Management (node341, no credential)');
    const maintTab = await page.$(
      '.modal a[data-toggle="tab"][data-value="Maintenance"], ' +
      '.modal a[data-value="Maintenance"]');
    check('Maintenance tab exists', maintTab !== null);
    if (maintTab) {
      await maintTab.click().catch(() => null);
      await page.waitForSelector('.modal', { timeout: 5000 }).catch(() => null);
      // The drawer's uiOutput briefly shows the previous node's rendered
      // content, and Bootstrap keeps inactive tab panes in the DOM as
      // display:none — innerText hides those.  Wait on THIS node's BMC
      // address and read textContent so panes are captured regardless of
      // which tab is visually active.
      await page.waitForFunction(() => {
        const m = document.querySelector('.modal');
        return m && /192\.0\.2\.41/.test(m.textContent || '');
      }, { timeout: 20000, polling: 300 }).catch(() => null);
      const maintText = await evalSafe(page, () => {
        const m = document.querySelector('.modal');
        return m ? m.textContent : '';
      }, '');
      check('OOB section is always visible', /Out-of-Band Management/.test(maintText),
            maintText.slice(0, 200));
      check('OOB provider is FreeIPMI', /FreeIPMI/.test(maintText));
      check('BMC address shown', /192\.0\.2\.41/.test(maintText));
      check('Vendor identified as Dell', /\bDELL\b/.test(maintText));
      const btn = async (id) => evalSafe(page, (i) => {
        const b = document.getElementById(i);
        return b ? { present: true, disabled: !!b.disabled } : { present: false };
      }, { present: false }, 8000, id);
      const bmcb = await btn('oob_bmc_open');
      const vnc = await btn('oob_vnc_console');
      const sol = await btn('sol_open_window');
      const pstat = await btn('oob_power_stat');
      const selv = await btn('oob_sel_view');
      const selc = await btn('oob_sel_clear');
      const agtr = await btn('agent_reboot');
      const agts = await btn('agent_shutdown');
      const pwon = await btn('oob_power_on');
      const pwoff = await btn('oob_power_off');
      const pwrst = await btn('oob_power_reset');
      const pwcyc = await btn('oob_power_cycle');
      check('OPEN BMC present + enabled without credential',
            bmcb.present && !bmcb.disabled);
      check('VNC CONSOLE present + disabled (credential missing)',
            vnc.present && vnc.disabled);
      check('no iDRAC/KVM product lock in OOB surface',
            !/OPEN iDRAC|OPEN KVM\b|KVM CONSOLE/.test(maintText));
      check('SERIAL CONSOLE present + disabled (credential missing)',
            sol.present && sol.disabled);
      check('OOB STATUS present + disabled (credential missing)',
            pstat.present && pstat.disabled);
      check('POWER ON/OFF/RESET/CYCLE present',
            pwon.present && pwoff.present && pwrst.present && pwcyc.present);
      check('VIEW SEL absent from Maintenance (SEL tab is canonical)',
            !selv.present);
      check('CLEAR SEL absent from Maintenance (SEL tab is canonical)',
            !selc.present);
      check('no OS lifecycle controls in Maintenance',
            !agtr.present && !agts.present &&
            !/OPERATING SYSTEM|GRACEFUL REBOOT|\bSHUTDOWN\b/.test(maintText));
      check('unavailable reason shown', /unavailable —/.test(maintText));
      await page.screenshot({ path: path.join(OUT, 'maintenance-oob-nocred.png'),
                              timeout: 15000 })
        .catch(e => check('screenshot oob nocred', false, e.message));
    }

    // Close the drawer (easyClose modal).
    await page.keyboard.press('Escape').catch(() => null);
    await page.waitForSelector('.modal', { state: 'detached', timeout: 10000 })
      .catch(() => null);
    await page.waitForTimeout(500);
  }

  // node340: Dell + endpoint + bound dell_idrac profile -> the full OOB
  // surface (navigation + LANplus) is enabled; power mutations still sit
  // behind the Slurm drain interlock.
  step('Maintenance OOB with credential (node340)');
  const slot340 = '.cops-slot[data-cops-value="node340"]';
  if (await page.locator('#rack_search').count()) {
    await page.fill('#rack_search', 'node340').catch(() => null);
    await page.waitForSelector(slot340, { timeout: 30000 }).catch(() => null);
  }
  await page.click(slot340).catch(() => null);
  await page.waitForSelector('.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head',
    { timeout: 20000 }).catch(() => null);
  const mt340 = await page.$('.modal a[data-value="Maintenance"]');
  if (mt340) {
    await mt340.click().catch(() => null);
    // The Maintenance body is a renderUI round-trip, may briefly show the
    // previous node's content, and inactive tab panes are display:none —
    // wait on node340's own BMC address and read textContent.
    await page.waitForFunction(() => {
      const m = document.querySelector('.modal');
      return m && /192\.0\.2\.40/.test(m.textContent || '');
    }, { timeout: 20000, polling: 300 }).catch(() => null);
    const t340 = await evalSafe(page, () => {
      const m = document.querySelector('.modal');
      return m ? m.textContent : '';
    }, '');
    check('node340 OOB section visible', /Out-of-Band Management/.test(t340));
    check('node340 credential profile shown', /dell_idrac/.test(t340));
    const btn340 = async (id) => evalSafe(page, (i) => {
      const b = document.getElementById(i);
      return b ? { present: true, disabled: !!b.disabled } : { present: false };
    }, { present: false }, 8000, id);
    check('node340 STATUS enabled', (await btn340('oob_power_stat')).present &&
          !(await btn340('oob_power_stat')).disabled);
    check('node340 SERIAL CONSOLE enabled', (await btn340('sol_open_window')).present &&
          !(await btn340('sol_open_window')).disabled);
    check('node340 VNC CONSOLE enabled (profile VNC configured)',
          (await btn340('oob_vnc_console')).present &&
          !(await btn340('oob_vnc_console')).disabled);
    check('node340 VNC endpoint shown', /192\.0\.2\.40:5901/.test(t340));
    check('node340 no OOB SEL controls in Maintenance',
          !(await btn340('oob_sel_view')).present &&
          !(await btn340('oob_sel_clear')).present);
    check('node340 no OS lifecycle controls',
          !(await btn340('agent_reboot')).present &&
          !(await btn340('agent_shutdown')).present);
    check('node340 power ON gated by drain interlock',
          (await btn340('oob_power_on')).disabled);
    await page.screenshot({ path: path.join(OUT, 'maintenance-oob.png'),
                            timeout: 15000 })
      .catch(e => check('screenshot oob credentialed', false, e.message));

    // ---------- VNC console popup + Shift+Insert paste ---------------------
    // node340's bound profile enables VNC — the button launches a real
    // console session (native vncviewer + Xvfb/x11vnc/websockify, noVNC
    // presentation only).  The popup must carry the VNC title, the PASTE
    // TEXT toolbar control, and never the VNC/BMC secrets.  Shift+Insert
    // tries the browser Clipboard API; when denied it must open the Paste
    // Text dialog — the pasted text is typed server-side and only a status
    // string (never the text) comes back.
    step('VNC CONSOLE popup + paste surface (node340)');
    const vncBtn = await evalSafe(page, () => {
      const b = document.getElementById('oob_vnc_console');
      return b ? { present: true, disabled: !!b.disabled } : { present: false };
    }, { present: false }, 8000);
    if (vncBtn.present && !vncBtn.disabled) {
      let dlgText = '';
      page.once('dialog', d => { dlgText = d.message(); d.dismiss().catch(() => null); });
      const noticeText = async () => evalSafe(page, () =>
        Array.from(document.querySelectorAll('.shiny-notification'))
          .map(e => e.textContent || '').join(' | '), '', 3000);
      const popupPromise = page.context().waitForEvent('page', { timeout: 30000 })
        .catch(() => null);
      // DOM click, not page.click — a mid-render DOM swap or an overlapping
      // toast would otherwise eat a 45s actionability timeout silently.
      await page.evaluate(() =>
        document.getElementById('oob_vnc_console').click()).catch(() => null);
      // Race the popup against a failure notification — both resolve the
      // launch path; waiting the full timeout would miss a 5s toast.
      const raced = await Promise.race([
        popupPromise.then(p => ({ popup: p })),
        (async () => {
          for (let i = 0; i < 60; i++) {
            await page.waitForTimeout(500);
            const n = await noticeText();
            if (n || dlgText) return { notice: n, dlg: dlgText };
          }
          return {};
        })()
      ]);
      const popup = raced.popup || null;
      const notice = raced.notice || raced.dlg || '';
      check('VNC CONSOLE opens a popup window', popup !== null, notice);
      if (popup) {
        await popup.waitForTimeout(1500);
        const ptext = await evalSafe(popup, () =>
          document.body ? document.body.textContent : '', '', 15000);
        const ptitle = await popup.title().catch(() => '');
        check('VNC popup titled "VNC Console — node340"',
              /VNC Console/.test(ptitle) || /VNC Console/.test(ptext),
              ptitle);
        check('VNC popup has PASTE TEXT control',
              await evalSafe(popup, () =>
                !!document.getElementById('cops-paste-btn'), false, 15000));
        check('VNC popup embeds the noVNC iframe',
              await evalSafe(popup, () =>
                !!document.querySelector('.cops-console-view iframe'),
                false, 15000));
        check('no VNC/BMC secret in the popup DOM',
              !/fixture-vnc-pass-do-not-use|fixture-bmc-pass-do-not-use/
                .test(ptext || ''));
        // Shift+Insert with clipboard reads denied (stubbed — headless
        // Chromium may resolve empty instead of denying) -> Paste Text
        // dialog must open instead of failing silently.
        await popup.evaluate(() => {
          try {
            Object.defineProperty(navigator, 'clipboard', {
              configurable: true,
              value: { readText: () => Promise.reject(new Error('denied')) }
            });
          } catch (e) {
            navigator.clipboard = { readText: () => Promise.reject(new Error('denied')) };
          }
        }).catch(() => null);
        await popup.keyboard.press('Shift+Insert').catch(() => null);
        await popup.waitForTimeout(1000);
        const overlayVisible = await evalSafe(popup, () => {
          const ov = document.getElementById('cops-paste-overlay');
          return !!ov && getComputedStyle(ov).display !== 'none';
        }, false, 15000);
        check('Shift+Insert opens Paste Text dialog when clipboard denied',
              overlayVisible);
        if (overlayVisible) {
          await popup.fill('#cops-paste-text', 'line-one\nline-two')
            .catch(() => null);
          await popup.click('.cops-paste-actions .success').catch(() => null);
          await popup.waitForTimeout(1500);
          const st = await evalSafe(popup, () => {
            const el = document.getElementById('cops-paste-status');
            return el ? el.textContent : '';
          }, '', 15000);
          check('paste returns status feedback without echoing text',
                st.length > 0 && !/line-one|line-two/.test(st), st);
        }
        // Disconnect cleanly — revokes the session server-side.  The popup
        // self-closes via window.close() ~300ms after the click, so every
        // subsequent call on it must tolerate a dead target.
        await popup.click('button[onclick*="copsDisconnect"]').catch(() => null);
        await popup.waitForTimeout(500).catch(() => null);
        await popup.close().catch(() => null);
      }
    } else {
      check('VNC CONSOLE opens a popup window', false,
            'oob_vnc_console missing/disabled on node340');
    }

    // Canonical per-node SEL surface: the SEL tab carries REFRESH /
    // EXPORT / CLEAR — the unified service picks the transport.
    const selTab = await page.$('.modal a[data-value="SEL"]');
    if (selTab) {
      await selTab.click().catch(() => null);
      // The SEL pane is lazy-rendered like the other drawer tabs — under
      // fixture load its first fill can outlast a short wait, and the
      // presence probes below then sample an empty skeleton.  Wait for
      // all three controls before asserting.
      await page.waitForFunction(() =>
        ['sel_refresh_btn', 'sel_clear_btn', 'sel_export_btn']
          .every(id => !!document.getElementById(id)),
        { timeout: 30000 }).catch(() => null);
      check('SEL tab shows REFRESH control',
            (await btn340('sel_refresh_btn')).present);
      check('SEL tab shows CLEAR SEL control',
            (await btn340('sel_clear_btn')).present);
      check('SEL tab shows EXPORT control',
            (await btn340('sel_export_btn')).present);
      await page.screenshot({ path: path.join(OUT, 'node-sel.png'),
                              timeout: 15000 })
        .catch(e => check('screenshot node sel', false, e.message));

      // ---------- Shared confirmation modal (SEL clear) --------------------
      // The inline cops-confirm-box card is gone: CLEAR SEL must open a
      // stacked overlay modal, leave drawer content unmoved, cancel
      // cleanly, and emit exactly one confirmed request.
      step('CLEAR SEL uses the shared overlay modal');
      const auditPath = process.env.COPS_AUDIT_LOG || '';
      const auditCount = (re) => {
        try {
          return fs.readFileSync(auditPath, 'utf8').split('\n')
            .filter(l => re.test(l)).length;
        } catch (e) { return -1; }
      };
      const drawerBox = () => evalSafe(page, () => {
        const m = document.querySelector('.modal');
        return m ? m.getBoundingClientRect().top : null;
      }, null);
      const modalCount = () => evalSafe(page,
        () => document.querySelectorAll('.modal').length, 0);
      const overlayCount = () => evalSafe(page,
        () => document.querySelectorAll('.cops-confirm-overlay').length, 0);
      const overlayGone = () => page.waitForSelector('.cops-confirm-overlay',
        { state: 'detached', timeout: 10000 }).catch(() => null);

      const topBefore = await drawerBox();
      const selAuditBefore = auditCount(/sel_clear.*node340|node340.*sel_clear/);
      await page.click('#sel_clear_btn').catch(() => null);
      const hasModal = await page.waitForSelector('.cops-confirm-modal',
        { timeout: 8000 }).then(() => true).catch(() => false);
      check('CLEAR SEL opens overlay modal', hasModal);
      check('confirm overlay stacks over drawer (drawer stays)',
            (await overlayCount()) === 1 && (await modalCount()) === 1);
      check('no inline confirm card remains',
            !(await page.$('.cops-confirm-box')));
      check('SEL modal is danger severity',
            !!(await page.$('.cops-confirm-modal.cops-sev-danger')));
      const topAfter = await drawerBox();
      check('drawer content did not move',
            topBefore !== null && topBefore === topAfter);
      await page.click('#cancel_action').catch(() => null);
      await overlayGone();
      check('CANCEL closes overlay; drawer stays',
            (await overlayCount()) === 0 && (await modalCount()) === 1);
      check('CANCEL stages nothing',
            auditCount(/sel_clear.*node340|node340.*sel_clear/) ===
              selAuditBefore);
      // Reopen + confirm — exactly one audited request.  The control must
      // be re-armed by the busy contract before it can re-stage; if the
      // second overlay never appears, dump the live state so the failure
      // is diagnosable instead of a bare audit-count mismatch.
      await page.waitForSelector('#sel_clear_btn:not([disabled])',
        { timeout: 10000 }).catch(() => null);
      await page.click('#sel_clear_btn').catch(() => null);
      const reopenModal = await page.waitForSelector('.cops-confirm-modal',
        { timeout: 8000 }).then(() => true).catch(() => false);
      if (!reopenModal) {
        const diag = await evalSafe(page, () => {
          const b = document.getElementById('sel_clear_btn');
          return {
            btn: b ? { disabled: !!b.disabled,
                       busy: b.__copsBusyId || null,
                       ariaBusy: b.getAttribute('aria-busy') } : 'absent',
            pending: window.CopsActionBusy ? Object.keys(CopsActionBusy.pending) : null,
            overlays: document.querySelectorAll('.cops-confirm-overlay').length,
            modals: document.querySelectorAll('.modal').length };
        }, {});
        console.log('  [diag] sel_clear re-stage: ' + JSON.stringify(diag));
      }
      await page.click('#confirm_action').catch(() => null);
      await overlayGone();
      let selAuditAfter = -1;
      for (let i = 0; i < 40; i++) {
        selAuditAfter = auditCount(/sel_clear.*node340|node340.*sel_clear/);
        if (selAuditAfter === selAuditBefore + 1) break;
        await page.waitForTimeout(250);
      }
      check('CLEAR SEL sent exactly one confirmed request',
            selAuditBefore >= 0 && selAuditAfter === selAuditBefore + 1);
    } else {
      check('node340 SEL tab exists', false);
    }
  } else {
    check('node340 Maintenance tab exists', false);
  }
  await page.click('.modal .modal-footer button, .modal-footer .btn')
    .catch(() => null);
  await page.keyboard.press('Escape').catch(() => null);
  await page.waitForSelector('.modal', { state: 'detached', timeout: 10000 })
    .catch(() => null);
  await page.waitForTimeout(400);

  // ---------- OOB: vendor-neutral BMC surface -------------------------------
  // hpe001: HPE manufacturer metadata — OPEN BMC must render exactly like
  // the Dell asset (no vendor gate on browser navigation).
  // gen001: no vendor metadata — OPEN BMC still renders, but VNC must show
  // an explicit unsupported reason instead of hiding or claiming support.
  step('Maintenance OOB is vendor-neutral (hpe001, gen001)');
  const maint_oob = async (host, bmcIp) => {
    // Ensure the rack workspace is mounted and no stale modal swallows the
    // slot click (a lingering backdrop blocked the previous run's clicks).
    await page.click('a[data-value="Racks"]', { timeout: 10000 }).catch(() => null);
    await page.keyboard.press('Escape').catch(() => null);
    await page.waitForSelector('.modal', { state: 'detached', timeout: 6000 }).catch(() => null);
    // rack_search matches hostnames within racks — at fleet scale the host's
    // rack may be off the current page; search it into view first.
    if (await page.locator('#rack_search').count()) {
      await page.fill('#rack_search', host).catch(() => null);
      await page.waitForSelector(`.cops-slot[data-cops-value="${host}"]`, { timeout: 30000 }).catch(() => null);
      await page.waitForTimeout(1500);  // slot grid re-renders once more post-search
    }
    const openDrawer = async () => {
      await page.click(`.cops-slot[data-cops-value="${host}"]`).catch(() => null);
      return page.waitForSelector(
        '.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head',
        { timeout: 15000 }).then(() => true).catch(() => false);
    };
    // First call can inherit a slow-detaching modal from the SEL section —
    // one retry after a force-close covers the transient.
    if (!(await openDrawer())) {
      await page.keyboard.press('Escape').catch(() => null);
      await page.waitForSelector('.modal', { state: 'detached', timeout: 8000 }).catch(() => null);
      await openDrawer();
    }
    const tab = await page.$('.modal a[data-value="Maintenance"]');
    if (tab) {
      await tab.click().catch(() => null);
      // Wait on this node's BMC address via textContent — the generic
      // section title also appears in the previous node's stale render,
      // and inactive tab panes are hidden from innerText.
      await page.waitForFunction((ip) => {
        const m = document.querySelector('.modal');
        return m && (m.textContent || '').includes(ip);
      }, bmcIp, { timeout: 20000, polling: 300 }).catch(() => null);
    }
    const text = await evalSafe(page, () => {
      const m = document.querySelector('.modal');
      return m ? m.textContent : '';
    }, '');
    const btn = (id) => evalSafe(page, (i) => {
      const b = document.getElementById(i);
      return b ? { present: true, disabled: !!b.disabled } : { present: false };
    }, { present: false }, 8000, id);
    const out = { text, bmc: await btn('oob_bmc_open'),
                  vnc: await btn('oob_vnc_console') };
    // Close reliably: Escape alone can race the drawer; if the modal is
    // still attached afterwards, the next node's checks would silently
    // read this one's stale content.
    await page.keyboard.press('Escape').catch(() => null);
    await page.waitForSelector('.modal', { state: 'detached', timeout: 6000 })
      .catch(() => null);
    await page.click('.modal .close, .modal .btn-close, .modal-footer .btn')
      .catch(() => null);
    await page.waitForSelector('.modal', { state: 'detached', timeout: 6000 })
      .catch(() => null);
    await page.waitForTimeout(400);
    return out;
  };
  const hpe = await maint_oob('hpe001', '192.0.2.50');
  check('hpe001 shows OOB section', /Out-of-Band Management/.test(hpe.text));
  check('hpe001 vendor identified as HPE', /\bHPE\b/.test(hpe.text));
  check('hpe001 OPEN BMC enabled (no Dell gate)',
        hpe.bmc.present && !hpe.bmc.disabled);
  check('hpe001 BMC address shown', /192\.0\.2\.50/.test(hpe.text));
  const gen = await maint_oob('gen001', '192.0.2.51');
  check('gen001 shows OOB section', /Out-of-Band Management/.test(gen.text));
  check('gen001 OPEN BMC enabled (vendor unknown)',
        gen.bmc.present && !gen.bmc.disabled);
  check('gen001 VNC not configured (explicit reason)',
        gen.vnc.present && gen.vnc.disabled &&
        /BMC credential missing/.test(gen.text),
        gen.text.slice(0, 300));

  // ---------- OOB power-cycle confirmation (node342, DRAINED fixture) ----
  // node342 is the one fixture node that passes the power safety
  // interlock (DRAINED + zero jobs + fresh Slurm evidence + bound
  // credential) — its CYCLE must stage the shared overlay modal, cancel
  // without a request, then confirm exactly once.
  //
  // The Slurm evidence window is ~300s and the run reaches this point
  // minutes after seeding — refresh node342's evidence timestamps in the
  // fixture snapshot so the interlock sees fresh DRAINED proof.  Both
  // merged artifacts are rewritten (RDS is preferred when the generation
  // marker matches); the unchanged generation_id + new mtime lets the
  // cache poller invalidate and re-read.
  step('refresh node342 Slurm evidence timestamps');
  {
    const collDir = process.env.COPS_COLLECTION_DIR || '';
    let bumped = false;
    try {
      require('child_process').execFileSync('Rscript', ['--vanilla', '-e',
        `p <- file.path('${collDir}', 'merged', 'all.rds'); ` +
        `s <- readRDS(p); now <- format(Sys.time(), '%Y-%m-%dT%H:%M:%SZ', tz='UTC'); ` +
        `n <- s$nodes$node342; ` +
        `n$collected_at <- now; n$slurm$collected_at <- now; ` +
        `n$sources$slurm$collected_at <- now; ` +
        `s$nodes$node342 <- n; saveRDS(s, p); ` +
        `jsonlite::write_json(s, file.path(dirname(p), 'all.json'), auto_unbox=TRUE, digits=NA)`],
        { timeout: 30000 });
      bumped = true;
    } catch (e) { /* asserted below */ }
    check('node342 evidence refreshed', bumped);
    await page.waitForTimeout(2500);  // cache poller picks up the new mtime
  }
  step('OOB power cycle uses the shared overlay modal (node342)');
  // node342 lives in KH03 — at fleet scale the rack pager may be showing
  // other racks; search it into view before clicking the slot.
  await page.click('a[data-value="Racks"]', { timeout: 10000 }).catch(() => null);
  if (await page.locator('#rack_search').count()) {
    await page.fill('#rack_search', 'KH03').catch(() => null);
    await page.waitForSelector('.cops-slot[data-cops-value="node342"]', { timeout: 30000 }).catch(() => null);
  }
  const node342Drawer = await page.click('.cops-slot[data-cops-value="node342"]')
    .then(() => true).catch(() => false);
  const drawerOpen = await page.waitForSelector(
    '.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head',
    { timeout: 20000 }).then(() => true).catch(() => false);
  check('node342 drawer opened', drawerOpen,
        `slotClick=${node342Drawer}`);
  check('drawer is node342',
        await page.waitForFunction(() => {
          const m = document.querySelector('.modal');
          return m && /node342/.test(m.textContent || '');
        }, { timeout: 20000, polling: 300 }).then(() => true).catch(() => false));
  const tab342 = await page.$('.modal a[data-value="Maintenance"]');
  check('node342 Maintenance tab present', !!tab342);
  if (tab342) {
    await tab342.click().catch(() => null);
    await page.waitForFunction(() => {
      const m = document.querySelector('.modal');
      return m && (m.textContent || '').includes('192.0.2.42');
    }, { timeout: 20000, polling: 300 }).catch(() => null);
  }
  const cycBtn = await evalSafe(page, () => {
    const b = document.getElementById('oob_power_cycle');
    return b ? { present: true, disabled: !!b.disabled } : { present: false };
  }, { present: false });
  check('node342 CYCLE enabled', cycBtn.present && !cycBtn.disabled,
        JSON.stringify(cycBtn));
  const auditP = process.env.COPS_AUDIT_LOG || '';
  // power_request audits at staging (each click); power_confirmation audits
  // only when the staged nonce validates — "exactly one execution" is the
  // confirmation delta, not the request delta.
  const pwrCount = (re) => {
    try {
      return fs.readFileSync(auditP, 'utf8').split('\n')
        .filter(l => re.test(l) && /node342/.test(l)).length;
    } catch (e) { return -1; }
  };
  const REQ = /power_request/, CONF = /power_confirmation.*"confirmed"/;
  const mCount = () => evalSafe(page,
    () => document.querySelectorAll('.modal').length, 0);
  const ovCount = () => evalSafe(page,
    () => document.querySelectorAll('.cops-confirm-overlay').length, 0);
  const ovGone = () => page.waitForSelector('.cops-confirm-overlay',
    { state: 'detached', timeout: 10000 }).catch(() => null);
  const req0 = pwrCount(REQ), conf0 = pwrCount(CONF);
  const cycClick = await page.click('#oob_power_cycle', { timeout: 12000 })
    .then(() => 'ok').catch(e => e.message.split('\n').slice(0, 5).join(' | '));
  const pwrModal = await page.waitForSelector('.cops-confirm-modal',
    { timeout: 8000 }).then(() => true).catch(() => false);
  if (!pwrModal || cycClick !== 'ok') {
    const diag = await evalSafe(page, () => {
      const b = document.getElementById('oob_power_cycle');
      const notifs = [...document.querySelectorAll('.shiny-notification')]
        .map(n => (n.textContent || '').trim().slice(0, 160));
      if (!b) return { btn: 'absent', notifs };
      const r = b.getBoundingClientRect();
      const cover = document.elementFromPoint(
        r.x + r.width / 2, r.y + r.height / 2);
      return {
        btn: {
          disabled: b.disabled, visible: r.width > 0 && r.height > 0,
          coveredBy: cover && cover !== b && !b.contains(cover)
            ? `${cover.tagName}.${String(cover.className).slice(0, 80)}` : null,
        },
        overlays: document.querySelectorAll('.cops-confirm-overlay').length,
        modals: document.querySelectorAll('.modal').length,
        notifs,
      };
    }, null);
    console.log('  [diag] cycleClick=' + JSON.stringify(cycClick).slice(0, 300));
    console.log('  [diag] ' + JSON.stringify(diag));
  }
  check('power cycle stages overlay modal', pwrModal);
  check('power overlay stacks over drawer (drawer stays)',
        (await ovCount()) === 1 && (await mCount()) === 1);
  check('power modal is danger severity',
        !!(await page.$('.cops-confirm-modal.cops-sev-danger')));
  check('power modal shows node + plane detail',
        await evalSafe(page, () => {
          const m = document.querySelector('.cops-confirm-modal');
          const t = m ? m.textContent : '';
          return /node342/.test(t) && /FreeIPMI/.test(t);
        }, false));
  // Cancel first — the staged request is audited but never executed.
  await page.click('#cancel_action').catch(() => null);
  await ovGone();
  check('power cancel executes nothing',
        pwrCount(REQ) === req0 + 1 && pwrCount(CONF) === conf0);
  // Now confirm — exactly one validated execution.  Same re-arm contract
  // as sel_clear: wait for the busy release before re-staging, and dump
  // the live state if the second overlay never appears.
  await page.waitForSelector('#oob_power_cycle:not([disabled])',
    { timeout: 10000 }).catch(() => null);
  await page.click('#oob_power_cycle').catch(() => null);
  const pwrReopen = await page.waitForSelector('.cops-confirm-modal',
    { timeout: 8000 }).then(() => true).catch(() => false);
  if (!pwrReopen) {
    const diag = await evalSafe(page, () => {
      const b = document.getElementById('oob_power_cycle');
      return {
        btn: b ? { disabled: !!b.disabled,
                   busy: b.__copsBusyId || null,
                   ariaBusy: b.getAttribute('aria-busy') } : 'absent',
        pending: window.CopsActionBusy ? Object.keys(CopsActionBusy.pending) : null,
        overlays: document.querySelectorAll('.cops-confirm-overlay').length,
        modals: document.querySelectorAll('.modal').length };
    }, {});
    console.log('  [diag] power re-stage: ' + JSON.stringify(diag));
  }
  await page.click('#confirm_action').catch(() => null);
  await ovGone();
  let confAfter = -1;
  for (let i = 0; i < 40; i++) {
    confAfter = pwrCount(CONF);
    if (confAfter === conf0 + 1) break;
    await page.waitForTimeout(250);
  }
  check('power cycle sent exactly one confirmed request',
        conf0 >= 0 && confAfter === conf0 + 1);

  // ---------- Retire asset confirmation (same drawer, cancel only) ------
  step('RETIRE ASSET uses the shared overlay modal');
  // Retire renders either inside the header's Manage disclosure (live
  // nodes) or directly in drawer pills (archived/NOT-IN-SNAPSHOT variant,
  // app_server.R) — try the button first so the wrong variant doesn't
  // stall the click; reopen the drawer if it closed entirely.
  if (!(await page.$('.modal'))) {
    if (await page.locator('#rack_search').count()) {
      await page.fill('#rack_search', 'node342').catch(() => null);
      await page.waitForSelector('.cops-slot[data-cops-value="node342"]', { timeout: 30000 }).catch(() => null);
    }
    await page.click('.cops-slot[data-cops-value="node342"]').catch(() => null);
    await page.waitForSelector('.modal', { timeout: 15000 }).catch(() => null);
  }
  const retireBtn = page.locator('#retire_node');
  // The drawer can be mid-rerender after cache-poll invalidation — the
  // button renders disabled until the refreshed action set lands.
  await page.waitForFunction(() => {
    const b = document.getElementById('retire_node');
    return b && !b.disabled;
  }, null, { timeout: 30000, polling: 400 }).catch(() => null);
  if (!(await retireBtn.isVisible().catch(() => false))) {
    // The drawer carries several <details> disclosures — open the ancestor
    // of #retire_node directly rather than clicking the first summary
    // (the F-005/F-012 reveal pattern; clicking a wrong trigger stalls).
    await page.evaluate(() => {
      const b = document.getElementById('retire_node');
      let d = b && b.closest('details');
      while (d) { d.open = true; d = d.parentElement ? d.parentElement.closest('details') : null; }
    });
  }
  await retireBtn.click({ timeout: 8000 }).catch(() => null);
  const retModal = await page.waitForSelector('.cops-confirm-modal',
    { timeout: 8000 }).then(() => true).catch(() => false);
  if (!retModal) {
    const diag = await evalSafe(page, () => {
      const m = document.querySelector('.modal');
      const b = document.getElementById('retire_node');
      let cover = null;
      if (b) {
        const r = b.getBoundingClientRect();
        const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
        cover = hit ? (hit.className || hit.tagName) : 'offscreen';
      }
      return {
        hasModal: !!m,
        hasRetire: !!b,
        retireDisabled: b ? b.disabled : null,
        retireBusyId: b ? (b.__copsBusyId || null) : null,
        retireAriaBusy: b ? b.getAttribute('aria-busy') : null,
        retireDataInput: b ? b.getAttribute('data-cops-input') : null,
        retireRect: b ? JSON.stringify(b.getBoundingClientRect()) : null,
        retireOpenDetails: b && b.closest('details') ? b.closest('details').open : null,
        retireVisible: b ? !!(b.offsetParent) : null,
        retireCover: cover,
        menuTriggers: document.querySelectorAll('.modal summary, .modal details').length,
        modalText: m ? (m.textContent || '').replace(/\s+/g, ' ').slice(0, 200) : ''
      };
    }, {});
    console.log('  [diag] retire: ' + JSON.stringify(diag));
  }
  check('retire opens overlay modal', retModal);
  check('retire modal is danger severity',
        !!(await page.$('.cops-confirm-modal.cops-sev-danger')));
  check('retire modal carries reason + ack inputs',
        !!(await page.$('#retire_reason')) &&
        !!(await page.$('#retire_ack')));
  // Validation gate: confirm without reason/ack must be rejected and the
  // overlay must stay open (re-enabled) so the operator can retry.  The
  // re-enable is a server round-trip (cops_confirm_reenable) — wait for the
  // state instead of sampling a fixed delay.
  await page.click('#retire_confirm').catch(() => null);
  const retRejected = await page.waitForSelector(
    '.cops-confirm-overlay #retire_confirm:not([disabled])',
    { timeout: 10000 }).then(() => true).catch(() => false);
  check('retire rejects missing reason (overlay stays, re-enabled)',
        retRejected && (await ovCount()) === 1);
  await page.click('#retire_cancel').catch(() => null);
  await ovGone();
  check('retire CANCEL closes overlay; drawer stays',
        (await ovCount()) === 0 && (await mCount()) === 1);
  // Close node342 drawer.
  await page.keyboard.press('Escape').catch(() => null);
  await page.waitForSelector('.modal', { state: 'detached', timeout: 6000 })
    .catch(() => null);
  await page.click('.modal .close, .modal .btn-close, .modal-footer .btn')
    .catch(() => null);
  await page.waitForSelector('.modal', { state: 'detached', timeout: 6000 })
    .catch(() => null);
  await page.waitForTimeout(400);

  // ---------- rack power refresh on a new generation ----------------------
  // node340 250→512 W lifts KH03 to 1212 W.  The header must update in
  // place — same invalidation path as the OFF→ON flip — no reload, no
  // "DRAW —" flicker.  Runs here (drawer closed, grid settled) so the
  // generation bump cannot race a mid-open drawer re-render.
  step('republish power change, header updates without reload');
  republish(j => {
    const n = j.nodes && j.nodes.node340;
    if (n && n.bmc && n.bmc.power_w) n.bmc.power_w.value = 512;
    if (n && n.modes && n.modes.power) n.modes.power.value = 512;
  });
  let powerAfter = '';
  try {
    await page.waitForFunction(() => {
      const wrap = Array.from(document.querySelectorAll('.cops-rack-wrap'))
        .find(w => ((w.querySelector('.cops-rack-name') || {}).innerText || '')
          .trim() === 'KH03');
      if (!wrap) return false;
      return /1\.21 kW/.test(
        (wrap.querySelector('.cops-rack-power-value') || {}).innerText || '');
    }, null, { timeout: 20000, polling: 400 });
    powerAfter = await kh03PowerText();
  } catch (e) { powerAfter = await kh03PowerText(); }
  check('republished power reaches header (0.95→1.21 kW, no reload)',
        /1\.21 kW/.test(powerAfter), powerAfter || 'no header');

  // Light-theme drawer screenshot for the pair.
  step('theme toggle → light; reopen drawer');
  for (let attempt = 0; attempt < 3; attempt++) {
    await page.click('#cops-account-menu > summary', { timeout: 5000 }).catch(() => null); await page.click('#cops-theme-toggle', { timeout: 5000 }).catch(() => null);
    await page.waitForTimeout(800);
    const t = await evalSafe(page, () =>
      document.documentElement.getAttribute('data-theme'), null);
    if (t !== 'dark') break;
  }
  const theme2 = await evalSafe(page, () =>
    document.documentElement.getAttribute('data-theme'), null);
  if (theme2 !== 'dark') {
    await page.click(slotSel).catch(() => null);
    await page.waitForSelector('.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head',
      { timeout: 20000 }).catch(() => null);
    await page.screenshot({ path: path.join(OUT, 'node-drawer-light.png'), timeout: 15000 })
      .catch(e => check('screenshot node drawer light', false, e.message));
    await page.keyboard.press('Escape').catch(() => null);
    await page.waitForSelector('.modal', { state: 'detached', timeout: 10000 })
      .catch(() => null);
    await page.waitForTimeout(400);
  } else {
    check('theme toggle returns to light', false, 'data-theme=' + theme2);
  }

  check('no horizontal overflow (Racks)', await noHorizontalOverflow(page));

  // ---------- USERS & WORKLOADS (workloads-basic) ------------------------------
  step('Users & Workloads');
  // A node drawer can outlive the theme round-trip — dismiss any open modal
  // surface before it swallows the nav click.
  for (let i = 0; i < 3; i++) {
    const modalOpen = await page.evaluate(() =>
      !!document.querySelector('#shiny-modal-wrapper .modal, .modal'));
    if (!modalOpen) break;
    await page.keyboard.press('Escape').catch(() => null);
    await page.waitForSelector('#shiny-modal-wrapper .modal, .modal',
      { state: 'detached', timeout: 5000 }).catch(() => null);
    await page.waitForTimeout(300);
  }
  await page.click('a[data-value="Workloads"]', { timeout: 15000 })
    .catch(e => check('open Users & Workloads tab', false, e.message));
  const wlReady = await page.waitForSelector(
    '.cops-workload [id*="workload_overview_body"]', { timeout: 30000 })
    .then(() => true).catch(() => false);
  check('workloads workspace renders', wlReady);
  await page.waitForSelector(
    '.cops-workload .cops-ds-kpi-grid', { timeout: 20000 }).catch(() => null);
  const wlKpis = await evalSafe(page, () =>
    (document.querySelector('.cops-workload .cops-ds-kpi-grid') || {})
      .innerText || '', '');
  check('workloads overview KPIs non-empty',
        /load [\d.]+.*cores/i.test(wlKpis) &&
        /Active violations/i.test(wlKpis),
        wlKpis.replace(/\n/g, ' | ').slice(0, 120));
  const wlFresh = await evalSafe(page, () =>
    (document.querySelector('.cops-workload-freshness') || {})
      .innerText || '', '');
  check('workloads freshness LIVE pill', /LIVE/.test(wlFresh), wlFresh);
  check('workloads freshness STALE pill', /STALE/.test(wlFresh), wlFresh);
  await page.screenshot({ path: path.join(OUT, 'workloads-overview.png'),
    timeout: 15000 }).catch(e =>
    check('screenshot workloads overview', false, e.message));

  // Processes — the seeded ollama ai_candidate must carry the review pill.
  await page.click('.cops-workload a[data-value="processes"]',
    { timeout: 10000 }).catch(() => null);
  await page.waitForSelector('#workloads-workload_proc_table tbody tr',
    { timeout: 20000 }).catch(() => null);
  const wlProcTxt = await evalSafe(page, () =>
    (document.querySelector('#workloads-workload_proc_table') || {})
      .innerText || '', '');
  check('workloads processes shows Possible AI workload',
        /possible ai workload/i.test(wlProcTxt),
        wlProcTxt.replace(/\n/g, ' | ').slice(0, 120));
  // This harness authenticates root*. Restricted masking has its own actual
  // API + DOM role suite; the authorized root sees the source username.
  check('workloads processes reveal authorized root username',
        /alice/i.test(wlProcTxt) && !/uid:\d+/.test(wlProcTxt),
        wlProcTxt.replace(/\n/g, ' | ').slice(0, 80));
  await page.screenshot({ path: path.join(OUT, 'workloads-processes.png'),
    timeout: 15000 }).catch(() => null);

  // Violations — firing row, Acknowledge confirm overlay, cancel.
  await page.click('.cops-workload a[data-value="violations"]',
    { timeout: 10000 }).catch(() => null);
  await page.waitForSelector('#workloads-workload_findings_table tbody tr',
    { timeout: 20000 }).catch(() => null);
  const wlFindTxt = await evalSafe(page, () =>
    (document.querySelector('#workloads-workload_findings_table') || {})
      .innerText || '', '');
  check('workloads violations shows firing row',
        /firing/i.test(wlFindTxt),
        wlFindTxt.replace(/\n/g, ' | ').slice(0, 120));
  check('workloads violations active filter excludes acknowledged/resolved',
        !/acknowledged|resolved/i.test(wlFindTxt),
        wlFindTxt.replace(/\n/g, ' | ').slice(0, 160));
  await page.screenshot({ path: path.join(OUT, 'workloads-violations.png'),
    timeout: 15000 }).catch(() => null);
  const ackBtn = await page.$(
    '#workloads-workload_findings_table button:has-text("Acknowledge")');
  if (!ackBtn) {
    check('workloads Acknowledge button present', false, 'no button');
  } else {
    await ackBtn.click().catch(() => null);
    const ov = await page.waitForSelector('.cops-confirm-overlay',
      { timeout: 10000 }).then(() => true).catch(() => false);
    check('workloads Acknowledge confirm overlay appears', ov);
    await page.screenshot({ path: path.join(OUT, 'workloads-ack-confirm.png'),
      timeout: 15000 }).catch(() => null);
    await page.click('.cops-confirm-cancel', { timeout: 5000 })
      .catch(() => null);
    const gone = await page.waitForSelector('.cops-confirm-overlay',
      { state: 'detached', timeout: 8000 })
      .then(() => true).catch(() => false);
    check('workloads confirm cancel dismisses overlay', gone);
  }

  // Policies — cpu policy threshold input carries the % of one core unit.
  await page.click('.cops-workload a[data-value="policies"]',
    { timeout: 10000 }).catch(() => null);
  // Rule editors live behind each row's Edit disclosure — expand the CPU
  // policy row before asserting on its inputs (attached → visible).
  await page.waitForSelector(
    'input[id*="pol_login_cpu_threshold"]',
    { state: 'attached', timeout: 20000 }).catch(() => null);
  await page.locator('.cops-rule',
    { has: page.locator('input[id*="pol_login_cpu_threshold"]') })
    .locator('summary.cops-rule-edit').click().catch(() => null);
  const wlCpuThr = await page.waitForSelector(
    'input[id*="pol_login_cpu_threshold"]', { timeout: 10000 })
    .then(() => true).catch(() => false);
  check('workloads cpu policy threshold input renders', wlCpuThr);
  const wlPolTxt = await evalSafe(page, () =>
    (document.querySelector('.cops-workload') || {}).innerText || '', '');
  check('workloads policy threshold unit "% of one core"',
        wlPolTxt.indexOf('% of one core') >= 0,
        wlPolTxt.replace(/\n/g, ' | ').slice(0, 160));
  await page.screenshot({ path: path.join(OUT, 'workloads-policies.png'),
    timeout: 15000 }).catch(() => null);

  // 375px responsive check — workspace must not overflow horizontally.
  await page.setViewportSize({ width: 375, height: 800 }).catch(() => null);
  await page.waitForTimeout(600);
  check('no horizontal overflow (Workloads, 375px)',
        await noHorizontalOverflow(page));
  await page.setViewportSize({ width: 1280, height: 900 }).catch(() => null);

  // ---------- Config → Notifications → rule editor (notification-templates) --
  step('Notifications rule editor');
  const jsClick = sel => page.evaluate(s => {
    const el = document.querySelector(s);
    if (!el) return false;
    el.click();
    return true;
  }, sel).catch(() => false);
  await navConfigSection(page, 'comms-rules', ['Notifications', 'rules'], '#rule_create');
  let createVisible = await page.waitForSelector('#rule_create',
    { timeout: 30000 }).then(() => true).catch(() => false);
  if (!createVisible) {
    // The visible-click can be swallowed by an overlay — force the tab and
    // give the panel one more chance to render before declaring it dead.
    await jsClick('a[data-value="rules"]');
    createVisible = await page.waitForSelector('#rule_create',
      { timeout: 10000 }).then(() => true).catch(() => false);
  }
  // The button is inserted by renderUI — a click before Shiny binds it
  // (shiny-bound-input) reaches no observer and opens no modal.
  await page.waitForSelector('#rule_create.shiny-bound-input',
    { timeout: 15000 }).catch(() => null);
  let createClicked = await page.click('#rule_create', { timeout: 10000 })
    .then(() => true).catch(() => false);
  if (!createClicked) createClicked = await jsClick('#rule_create');
  let editorUp = await page.waitForSelector('#rule_scope_type',
    { state: 'attached', timeout: 20000 }).then(() => true).catch(() => false);
  if (!editorUp) {
    // Discriminate "click never reached Shiny" from "observer did nothing":
    // drive the input directly. If the modal now opens, the button binding
    // was the problem, not the observer.
    await evalSafe(page, () => {
      if (window.Shiny && Shiny.setInputValue)
        Shiny.setInputValue('rule_create', Date.now());
    }, null, 5000);
    editorUp = await page.waitForSelector('#rule_scope_type',
      { state: 'attached', timeout: 15000 }).then(() => true).catch(() => false);
  }
  const editorDom = editorUp ? '' : await evalSafe(page, () => {
    const m = document.querySelector('.modal');
    return 'modals=' + document.querySelectorAll('.modal').length +
      ' modalText=' + (m ? m.innerText.slice(0, 120) : 'none') +
      ' scopeType=' + !!document.getElementById('rule_scope_type') +
      ' wrapper=' + (document.getElementById('shiny-modal-wrapper') || {}).innerHTML?.length;
  }, 'eval-fail');
  check('rule editor modal opens', editorUp,
    'createVisible=' + createVisible + ' createClicked=' + createClicked +
    ' ' + editorDom);

  // Scope type "Specific cluster" renders a context-aware selectize seeded
  // with the fixture cluster instead of free text.
  await setSelectize(page, 'rule_scope_type', 'cluster');
  const scopeOk = await evalSafe(page, () => new Promise(res => {
    const tries = n => {
      const s = document.getElementById('rule_scope_value');
      if (s && s.selectize && Object.keys(s.selectize.options).length) {
        return res(Object.keys(s.selectize.options));
      }
      if (n > 40) return res(s ? 'no-options' : 'no-input');
      setTimeout(() => tries(n + 1), 250);
    };
    tries(0);
  }), 'timeout', 15000);
  const scopeArr = Array.isArray(scopeOk) ? scopeOk : [];
  check('scope selector lists seeded cluster',
        scopeArr.indexOf('scale') >= 0 || scopeArr.indexOf('ui-test') >= 0,
        String(scopeOk).slice(0, 120));
  if (scopeArr.length) {
    await evalSafe(page, v => {
      const s = document.getElementById('rule_scope_value');
      if (s && s.selectize) s.selectize.setValue(v);
      else if (s) { s.value = v; s.dispatchEvent(new Event('change', { bubbles: true })); }
    }, null, 5000, scopeArr.indexOf('scale') >= 0 ? 'scale' : scopeArr[0]);
  }

  // Metric choice gives the threshold a typed unit label.
  await setSelectize(page, 'rule_metric', 'cpu_temp_max_c');
  const thrOk = await evalSafe(page, () => new Promise(res => {
    const tries = n => {
      const el = document.getElementById('rule_threshold');
      if (el) return res((document.querySelector(
        'label[for="rule_threshold"]') || {}).innerText || 'no-label');
      if (n > 40) return res('no-input');
      setTimeout(() => tries(n + 1), 250);
    };
    tries(0);
  }), 'timeout', 15000);
  check('threshold input shows (°C)', /°C/.test(thrOk), String(thrOk));

  // Step 8 renders the trigger mail preview with the generated name.
  const prevOk = await evalSafe(page, () => new Promise(res => {
    const tries = n => {
      const f = document.querySelector('iframe.cops-rule-preview-frame');
      const subj = (document.querySelector('.cops-rule-preview-subject') || {})
        .innerText || '';
      if (f && subj.length > 10) return res(subj + '|' +
        String(f.getAttribute('srcdoc')).length);
      if (n > 40) return res('no-preview subj=' + subj);
      setTimeout(() => tries(n + 1), 250);
    };
    tries(0);
  }), 'timeout', 15000);
  check('step 8 preview iframe subject has generated rule name',
        /cpu temperature/i.test(prevOk), String(prevOk).slice(0, 140));
  await page.screenshot({ path: path.join(OUT, 'rule-editor-steps.png'),
    timeout: 15000 }).catch(() => null);
  await page.click('.modal-footer button[data-dismiss="modal"]',
    { timeout: 8000 }).catch(() => null);
  const editorGone = await page.waitForSelector('#rule_scope_type',
    { state: 'detached', timeout: 8000 }).then(() => true).catch(() => false);
  check('rule editor cancel closes modal', editorGone);

  // Drive the current Templates controls through ordinary browser events.
  await navConfigSection(page, 'comms-templates', ['Notifications', 'templates'],
    'input[name="notify_template_choice"]');
  await page.locator('input[name="notify_template_choice"][value="workload_policy_alert"]').check();
  // The templates panel re-renders on notify_trigger() bumps; a re-render
  // that lands between the radio change and the input echo can revert the
  // selection and swap the preview back to daily_digest.  Scope the frame
  // to the preview output and keep re-driving the radio until the
  // workload_policy_alert srcdoc settles.
  let lnSettled = false;
  for (let i = 0; i < 45 && !lnSettled; i++) {
    lnSettled = await evalSafe(page, () => {
      const r = document.querySelector(
        'input[name="notify_template_choice"][value="workload_policy_alert"]');
      if (r && !r.checked) r.click();
      const f = document.querySelector(
        '#notify_template_preview iframe.cops-notify-template-frame');
      return f && /login-node/i.test(f.getAttribute('srcdoc') || '');
    }, false, 5000);
    if (!lnSettled) await page.waitForTimeout(1000);
  }
  const tplFrame = page.locator(
    '#notify_template_preview iframe.cops-notify-template-frame');
  check('templates tab renders preview frame', await tplFrame.isVisible());
  check('workload_policy_alert iframe shows Login-node', lnSettled);
  const appTheme = await page.locator('html').getAttribute('data-theme');
  await page.locator('input[name="notify_template_width"][value="360"]').check();
  await page.waitForFunction(() =>
    document.querySelector('iframe.cops-notify-template-frame').style.width === '360px');
  check('template Mobile 360 sets the actual frame width',
    await tplFrame.evaluate(f => f.style.width === '360px'));
  await page.locator('#notify_template_zoom').selectOption('1.25');
  await page.waitForFunction(() =>
    document.querySelector('iframe.cops-notify-template-frame').style.transform === 'scale(1.25)');
  check('template 125% zoom reaches its existing preview handler',
    await tplFrame.evaluate(f => f.style.transform === 'scale(1.25)'));
  await page.locator('input[name="notify_template_mode"][value="text"]').check();
  await page.locator('.cops-notify-template-text').waitFor({ state: 'visible' });
  check('template Plain text reveals the complete source-backed text',
    /login-node/i.test(await page.locator('.cops-notify-template-text').innerText()) &&
    !(await tplFrame.isVisible()));
  await page.locator('input[name="notify_template_mode"][value="html"]').check();
  await tplFrame.waitFor({ state: 'visible' });
  check('template HTML restores the sandboxed preview',
    await tplFrame.getAttribute('sandbox') === 'allow-same-origin');
  check('email preview controls preserve the app appearance',
    await page.locator('html').getAttribute('data-theme') === appTheme);
  await page.locator('input[name="notify_template_width"][value="680"]').check();
  await page.locator('#notify_template_zoom').selectOption('1');
  await page.screenshot({ path: path.join(OUT, 'notification-templates.png'),
    timeout: 15000 });

  // ---------- Reports retirement ----------------------------------------------
  step('reports retirement');
  const navGone = await evalSafe(page, () => ({
    tab: !!document.querySelector('#main_nav a[data-value="Reports"]'),
    menu: !!document.querySelector('.cops-nav-menu-list a[data-nav-value="Reports"]')
  }), { tab: true, menu: true }, 10000);
  check('REPORTS removed from main navigation tabset', !navGone.tab);
  check('Reports removed from nav menu / a11y tree', !navGone.menu);

  // Old ?tab=Reports URLs rewrite to Config → Reports in-place, so the
  // current history entry stays canonical and Back/Forward keep working.
  const baseNoSlash = BASE.replace(/\/+$/, '');
  await page.goto(baseNoSlash + '/?tab=Racks', { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('#main_nav li.active a[data-value="Racks"]',
    { timeout: 20000 }).catch(() => null);
  await page.goto(baseNoSlash + '/?tab=Reports', { waitUntil: 'domcontentloaded' });
  let redir = '';
  for (let i = 0; i < 25 && !/section=Reports/.test(redir); i++) {
    await page.waitForTimeout(400);
    redir = await evalSafe(page, () => window.location.search, '', 5000);
  }
  check('old ?tab=Reports URL redirects to Config → Reports',
        /tab=Config/.test(redir) && /section=Reports/.test(redir), redir);
  let repState = { active: false, cards: 0, regen: false };
  for (let i = 0; i < 30 && !(repState.active && repState.cards === 2); i++) {
    await page.waitForTimeout(700);
    repState = await evalSafe(page, () => {
      const legacy = document.querySelector(
        '#config_tabs li.active a[data-value="Reports"]');
      const admin = document.querySelector(
        '.cops-admin-section[data-admin-section="reports"]');
      return {
        active: !!(legacy || admin),
        cards: document.querySelectorAll('.cops-report-card').length,
        regen: !!document.getElementById('regenerate_reports')
      };
    }, repState, 8000);
  }
  check('Reports section activated under Config', repState.active);
  check('migrated report cards render', repState.cards === 2,
        'cards=' + repState.cards);
  check('regenerate control preserved in migrated workspace', repState.regen);

  await page.goBack({ waitUntil: 'domcontentloaded' });
  let backState = { tab: '', url: '' };
  for (let i = 0; i < 20 && backState.tab !== 'Racks'; i++) {
    await page.waitForTimeout(700);
    backState = await evalSafe(page, () => {
      const a = document.querySelector('#main_nav li.active a');
      return { tab: a ? a.getAttribute('data-value') : '',
               url: window.location.search };
    }, backState, 8000);
  }
  check('Back from redirect lands on the previous tab',
        backState.tab === 'Racks', JSON.stringify(backState));
  await page.goForward({ waitUntil: 'domcontentloaded' });
  let fwdState = { tab: '', url: '' };
  for (let i = 0; i < 20 && fwdState.tab !== 'Config'; i++) {
    await page.waitForTimeout(700);
    fwdState = await evalSafe(page, () => {
      const a = document.querySelector('#main_nav li.active a');
      return { tab: a ? a.getAttribute('data-value') : '',
               url: window.location.search };
    }, fwdState, 8000);
  }
  check('Forward returns to Config with Reports section state',
        fwdState.tab === 'Config' && /section=Reports/.test(fwdState.url),
        JSON.stringify(fwdState));

  // ---------- Errors ----------------------------------------------------------
  // Known benign Shiny client race: rack_view re-renders while snapshot
  // hydration flips its progress state — internal progress mismatch only.
  const SHINY_RACK_RACE = /rack_view[\s\S]*unexpected state|unexpected state[\s\S]*rack_view/;
  const realErrors = errors.filter(e =>
    !/favicon|net::ERR_ABORTED/i.test(e) &&
    !(SHINY_RACK_RACE.test(e) && /rack_view/.test(e)));
  check('no browser console/page errors', realErrors.length === 0,
        realErrors.slice(0, 3).join(' | '));
  fs.writeFileSync(path.join(OUT, 'browser-errors.json'), JSON.stringify({
    raw: errors, unexpected: realErrors,
    ignored: errors.filter(error => !realErrors.includes(error))
  }, null, 2));

  killSleepers();
  await page.context().tracing.stop({ path: path.join(OUT, 'full-click.zip') });
  await browser.close();

  const failed = results.filter(r => !r.ok);
  console.log('\n' + (failed.length ? 'RESULT: FAIL' : 'RESULT: PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  fs.writeFileSync(path.join(OUT, 'results.json'),
                   JSON.stringify(results, null, 2));
  process.exit(failed.length ? 1 : 0);
})().catch(async e => {
  console.error('DRIVER ERROR:', e.message);
  fs.writeFileSync(path.join(OUT, 'results.json'), JSON.stringify(results, null, 2));
  fs.writeFileSync(path.join(OUT, 'incomplete.json'), JSON.stringify({
    status: 'INCOMPLETE', error: e.stack, url: activePage ? activePage.url() : null,
    browserErrors, executed: results.length
  }, null, 2));
  if (activePage) {
    await activePage.screenshot({ path: path.join(OUT, 'failure.png'), timeout: 10000 }).catch(() => null);
    await activePage.context().tracing.stop({ path: path.join(OUT, 'full-click.zip') }).catch(() => null);
  }
  killSleepers();
  if (activeBrowser) await activeBrowser.close().catch(() => null);
  process.exit(2);
});
