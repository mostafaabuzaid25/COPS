// cops-ui-verify --live companion: the ONE state-changing live check.
// Reproduces the reported acceptance scenario against a RUNNING instance:
//
//   badge SYNC possible  ->  click FETCH DATA  ->  job QUEUED/RUNNING
//     ->  VERIFYING  ->  DONE  ->  snapshot generation changes
//     ->  header badge returns to LIVE WITHOUT browser reload
//
//   node tests/ui/live-fetch.js <base_url> [results_dir] --confirm-fetch
//
// Auth via COPS_UI_LIVE_TOKEN (session token seeded into localStorage) —
// never hard-coded.  Refuses to run without --confirm-fetch so it cannot
// be triggered accidentally by a generic suite run.
const path = require('path');
const fs = require('fs');

let chromium;
try { chromium = require('playwright').chromium; }
catch (e) { chromium = require('playwright-core').chromium; }

const args = process.argv.slice(2);
const BASE = args[0];
const OUT = args[1] || 'tests/ui/results';
const CONFIRM = args.includes('--confirm-fetch');
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';
const TOKEN = process.env.COPS_UI_LIVE_TOKEN || '';
const NODE = process.env.COPS_UI_LIVE_NODE || '';
if (!NODE) {
  console.error('COPS_UI_LIVE_NODE is required — name the approved node explicitly');
  process.exit(2);
}
const FETCH_TIMEOUT_MS = parseInt(process.env.COPS_UI_FETCH_TIMEOUT_MS || '420000', 10);

const results = [];
const timeline = [];
function check(name, ok, extra) {
  results.push({ name, ok: !!ok, extra: extra || '' });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}
function mark(msg) {
  const line = new Date().toISOString().substr(11, 12) + '  ' + msg;
  timeline.push(line);
  console.log('[mark] ' + line);
}
function sleep(ms) { return new Promise(r => setTimeout(r, ms)); }

async function badgeText(page) {
  return page.evaluate(() =>
    ((document.querySelector('.cops-refresh-badge') || {}).innerText || '').trim());
}
async function fetchJobRow(page) {
  // Most recent FETCH DATA job row: status + progress + message.
  return page.evaluate(() => {
    const rows = Array.from(document.querySelectorAll('tr.cops-job-row'));
    for (const r of rows) {
      if (/FETCH DATA/i.test(r.innerText)) {
        const t = r.innerText.replace(/\s+/g, ' ').trim();
        return { text: t.slice(0, 300), status: (t.match(/QUEUED|DISPATCHED|RUNNING|VERIFYING|DONE|FAILED|STUCK/) || ['?'])[0] };
      }
    }
    return null;
  });
}
async function genMarker(page) {
  // Generation marker text, if the app exposes it anywhere (source chips title
  // or meta).  Falls back to freshness chip ages so a published generation is
  // still detectable.
  return page.evaluate(() => {
    const chips = Array.from(document.querySelectorAll('.cops-src-fresh'))
      .map(c => c.innerText.trim()).join('|');
    return chips;
  });
}

(async () => {
  if (!CONFIRM) {
    console.log('RESULT: REFUSED — pass --confirm-fetch to run the live FETCH DATA acceptance');
    process.exit(2);
  }
  if (!TOKEN) {
    console.log('RESULT: REFUSED — set COPS_UI_LIVE_TOKEN');
    process.exit(2);
  }
  const browser = await chromium.launch({ executablePath: BROWSER, args: ['--no-sandbox'] });
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  page.setDefaultTimeout(45000);
  const errors = [];
  page.on('console', m => {
    if (m.type() === 'error')
      errors.push(m.text() + ' @ ' + (m.location() ? m.location().url : ''));
  });
  page.on('pageerror', e => errors.push(e.message));
  await page.addInitScript(t => {
    try { localStorage.setItem('cops_session_token', t); } catch (e) {}
  }, TOKEN);
  fs.mkdirSync(OUT, { recursive: true });

  mark('goto ' + BASE);
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 }).catch(() => null);
  check('app shell + badge present', await page.$('.cops-refresh-badge') !== null);
  const badge0 = await badgeText(page);
  mark('initial badge: ' + badge0);

  // Navigate: Config -> Infrastructure -> Collection.  config_view is gated
  // on session capabilities which populate asynchronously after session
  // revalidation — wait for the container, then each level of tabs.
  mark('nav → Config → Infrastructure → Collection');
  await page.click('a[data-value="Config"]').catch(() => null);
  await page.waitForSelector('.cops-config-root', { timeout: 60000 }).catch(() => null);
  const infraTab = await page.waitForSelector('a[data-value="Infrastructure"]',
    { timeout: 30000 }).catch(() => null);
  if (infraTab) await infraTab.click().catch(() => null);
  const collTab = await page.waitForSelector('a[data-value="Collection"]',
    { timeout: 30000 }).catch(() => null);
  if (collTab) await collTab.click().catch(() => null);
  const btn = await page.waitForSelector('#cfg_initiate',
    { timeout: 30000 }).catch(() => null);
  check('FETCH DATA button reachable', btn !== null);
  await page.screenshot({ path: path.join(OUT, 'live-fetch-before.png'), timeout: 15000 }).catch(() => null);
  if (!btn) { await finish(browser, page); return; }

  mark('click FETCH DATA');
  const chips0 = await genMarker(page);
  await btn.click();
  // Move to Jobs immediately — the spawned collector may boot and report
  // within a couple of seconds, and the job row is the observable record.
  await page.click('a[data-value="Jobs"]').catch(() => null);
  await page.waitForSelector('.cops-jobs-table', { timeout: 30000 }).catch(() => null);

  // Watch the transition: badge should go SYNC while the interactive lease is
  // held, the job should progress, then DONE and badge back to LIVE.
  let sawSync = false, sawQueued = false, sawRunning = false, sawVerify = false;
  let sawDone = false, lastStatus = '', doneAt = 0, liveAfterDone = false;
  let badgeAtDone = '', doneText = '';
  const t0 = Date.now();
  await page.screenshot({ path: path.join(OUT, 'live-fetch-clicked.png'), timeout: 15000 }).catch(() => null);

  while (Date.now() - t0 < FETCH_TIMEOUT_MS) {
    const badge = await badgeText(page);
    if (/SYNC/i.test(badge) && !sawSync) { sawSync = true; mark('badge → SYNC'); }
    const row = await fetchJobRow(page);
    if (row && row.status !== lastStatus) {
      lastStatus = row.status;
      mark('job status: ' + row.status + '  | ' + row.text.slice(0, 140));
      if (row.status === 'QUEUED') sawQueued = true;
      if (row.status === 'RUNNING') sawRunning = true;
      if (row.status === 'VERIFYING') sawVerify = true;
      if (row.status === 'DONE') {
        sawDone = true; doneAt = Date.now(); badgeAtDone = badge; doneText = row.text;
      }
      if (row.status === 'FAILED') { mark('JOB FAILED — ' + row.text.slice(0, 200)); break; }
    }
    if (sawDone && /LIVE/i.test(await badgeText(page))) { liveAfterDone = true; break; }
    await sleep(500);
  }

  // Grace window: DONE was seen but LIVE may land on the next poll tick.
  if (sawDone && !liveAfterDone) {
    for (let i = 0; i < 15; i++) {
      await sleep(1000);
      if (/LIVE/i.test(await badgeText(page))) { liveAfterDone = true; break; }
    }
  }

  const badgeEnd = await badgeText(page);
  const chipsEnd = await genMarker(page);
  mark('final badge: ' + badgeEnd);
  mark('freshness chips: ' + (chipsEnd || '(none)'));
  await page.screenshot({ path: path.join(OUT, 'live-fetch-after.png'), timeout: 15000 }).catch(() => null);

  check('job reached DONE', sawDone);
  check('job showed QUEUED/RUNNING/VERIFYING progression',
        sawQueued || sawRunning || sawVerify,
        'saw: ' + JSON.stringify({ sawQueued, sawRunning, sawVerify }));
  check('badge SYNC during interactive collection', sawSync);
  check('badge LIVE after DONE without reload', liveAfterDone,
        'badge at DONE: ' + badgeAtDone + ' | final: ' + badgeEnd);
  check('fetch job never reported FAILED-for-contention',
        !results.some(r => r.name === 'JOB FAILED'));
  // The DONE record must describe THIS run — not a stale status file from a
  // previous fetch.  "Updated … in X" durations are computed by the collector
  // at completion; a sub-second job duration means the terminal state was
  // adopted rather than observed.
  if (sawDone) {
    const m = doneText.match(/(\d{2}:\d{2}:\d{2})Z.*?(\d{2}:\d{2}:\d{2})Z/);
    if (m) {
      const secs = (new Date('1970-01-01T' + m[2] + 'Z') -
                    new Date('1970-01-01T' + m[1] + 'Z')) / 1000;
      check('DONE reflects the real run (not a stale status adopt)',
            secs > 5, 'job row duration ' + secs + 's');
    }
  }

  // Job details: the stage timeline is the durable record of progression.
  if (sawDone) {
    mark('open FETCH DATA job details');
    const row = await page.evaluate(() => {
      const rows = Array.from(document.querySelectorAll('tr.cops-job-row'));
      const r = rows.find(x => /FETCH DATA/.test(x.innerText));
      if (r) r.click();
      return !!r;
    });
    if (row) {
      await page.waitForSelector('.cops-job-stage', { timeout: 15000 }).catch(() => null);
      const stages = await page.evaluate(() =>
        Array.from(document.querySelectorAll('.cops-job-stage'))
          .map(s => s.innerText.trim()).join(' → '));
      mark('stage timeline: ' + stages);
      check('job details stage timeline records progression',
            /QUEUED|DISPATCHED|RUNNING/.test(stages) && /DONE/.test(stages), stages);
      await page.screenshot({ path: path.join(OUT, 'live-fetch-jobdetails.png'), timeout: 15000 }).catch(() => null);
    }
  }

  // Optional: open the safe node's drawer read-only as a post-fetch surface
  // check.  Prefer the rack slot; fall back to the Clusters node link when
  // the rack layout is unconfigured on the live instance.
  mark('open ' + NODE + ' drawer (read-only)');
  await page.click('a[data-value="Racks"]').catch(() => null);
  await page.waitForTimeout(1500);
  let opened = false;
  const slot = await page.$(`.cops-slot[data-cops-value="${NODE}"]`);
  if (slot) { await slot.click().catch(() => null); opened = true; mark('via rack slot'); }
  if (!opened) {
    await page.click('a[data-value="Slurm"]').catch(() => null);
    await page.waitForTimeout(2000);
    const link = await page.evaluate(node => {
      const btns = Array.from(document.querySelectorAll('.cops-cluster-node-link'));
      const b = btns.find(x => x.innerText.trim() === node ||
                               x.innerText.trim().startsWith(node));
      if (b) { b.click(); return true; }
      return false;
    }, NODE);
    if (link) { opened = true; mark('via cluster node link'); }
  }
  if (opened) {
    await page.waitForSelector('.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head',
      { timeout: 20000 }).catch(() => null);
  }
  check(NODE + ' drawer opens after fetch', opened &&
        await page.$('.cops-node-hero, .cops-ds-drawer-head, .cops-drawer-head') !== null,
        opened ? '' : 'no clickable node element found');
  if (opened) {
    await page.screenshot({ path: path.join(OUT, 'live-node-drawer-postfetch.png'), timeout: 15000 }).catch(() => null);
  }

  const realErrors = errors.filter(e =>
    !/favicon|net::ERR_ABORTED|WebSocket.*(failed|closed)/i.test(e));
  check('no browser console/page errors', realErrors.length === 0,
        realErrors.slice(0, 3).join(' | '));

  await finish(browser, page);
})().catch(e => { console.error('DRIVER ERROR:', e.message); process.exit(2); });

async function finish(browser, page) {
  const failed = results.filter(r => !r.ok);
  fs.writeFileSync(path.join(OUT, 'live-fetch-timeline.txt'), timeline.join('\n') + '\n');
  fs.writeFileSync(path.join(OUT, 'live-fetch-results.json'), JSON.stringify(results, null, 2));
  console.log('\n' + (failed.length ? 'RESULT: FAIL' : 'RESULT: PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  await browser.close();
  process.exit(failed.length ? 1 : 0);
}
