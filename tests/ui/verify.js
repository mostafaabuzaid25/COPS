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
function check(name, ok, extra) {
  results.push({ name, ok: !!ok, extra: extra || '' });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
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
  const browser = await chromium.launch({ executablePath: BROWSER, args: ['--no-sandbox'] });
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  page.setDefaultTimeout(45000);
  page.setDefaultNavigationTimeout(60000);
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

  // Seeded fixtures cover the full status vocabulary including queued and
  // verifying — assert the pills actually render.
  const jobsText = await evalSafe(page, () => {
    const t = document.querySelector('.cops-jobs-table');
    return t ? t.innerText : '';
  }, '');
  check('Jobs table shows QUEUED state', /QUEUED/.test(jobsText));
  check('Jobs table shows VERIFYING state', /VERIFYING/.test(jobsText));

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

    // Parent job exposes its children in the details panel.
    await page.click('tr.cops-job-row[data-job-id="job-fleet-1"]').catch(() => null);
    await page.waitForTimeout(800);
    const kidsText = await evalSafe(page, () =>
      document.body.innerText, '');
    check('parent job shows children', /Children \(3\)/.test(kidsText),
          (kidsText.match(/Children \(\d+\)/) || ['none'])[0]);
    // Re-open the failed job so the screenshots show timeline + log.
    await page.click('tr.cops-job-row[data-job-id="job-sel-1"]').catch(() => null);
    await page.waitForTimeout(800);

    step('screenshot job details light');
    await screenshotJobDetails(page, path.join(OUT, 'job-details-light.png'),
                               'job details light');
  }

  check('no horizontal overflow (Jobs, light)', await noHorizontalOverflow(page));

  // ---------- DARK MODE ------------------------------------------------------
  step('theme toggle → dark');
  await page.click('#cops-theme-toggle', { timeout: 5000 }).catch(() => null);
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
  await page.click('a[data-value="Config"]', { timeout: 10000 }).catch(() => null);
  await page.waitForSelector('.cops-config-root, .cops-config-infrastructure',
                             { timeout: 30000 }).catch(() => null);
  await page.waitForTimeout(1500);
  // Open the Agents pill inside the Infrastructure workspace.
  await page.click('.cops-config-root a[data-value="Agents"]', { timeout: 10000 })
    .catch(() => page.click('a[data-value="Agents"]').catch(() => null));
  await page.waitForTimeout(2500);
  // The manual bootstrap lives under the Enrollment sub-tab.
  await page.click('a[data-value="Enrollment"]', { timeout: 10000 })
    .catch(() => null);
  await page.waitForTimeout(1500);
  const agentsText = await evalSafe(page, () =>
    document.body.innerText || '', '', 15000);
  check('Agent Management renders', /Agent Management/i.test(agentsText));
  check('no cops-agent-deploy anywhere', !/cops-agent-deploy/i.test(agentsText));
  check('no Fleet install/migrate UI', !/Fleet (install|migrate)/i.test(agentsText) &&
        !/fleet deploy(?! tool)/i.test(agentsText));
  check('no 0.0.0.0 user-facing URL', !/0\.0\.0\.0/.test(agentsText));
  check('no :8001 legacy bootstrap', !/:8001/.test(agentsText));
  check('no -k in bootstrap', !/-fsSLk|curl -k\b/.test(agentsText));
  check('Install COPS Agent card present', /Install COPS Agent/i.test(agentsText));
  check('Generate Install Command button present',
        /Generate Install Command/i.test(agentsText));
  check('role dropdown present', /Role/i.test(agentsText));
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

  // --- Generate the one-command install --------------------------------
  step('Agents → Generate Install Command');
  const genBtn = await page.evaluate(() => {
    const b = Array.from(document.querySelectorAll('button')).find(x =>
      /Generate Install Command/i.test(x.innerText || ''));
    if (b) { b.click(); return true; } return false;
  });
  check('generate button clickable', genBtn === true);
  await page.waitForTimeout(2500);
  const genOut = await evalSafe(page, () => {
    const pre = document.querySelector('#agent_mgmt-install_out pre, [id*="install_out"] pre');
    const all = document.querySelectorAll('[id*="install_out"] pre');
    return { n: all.length,
             cmd: pre ? (pre.innerText || '') : '',
             text: (document.querySelector('[id*="install_out"]') || {}).innerText || '' };
  }, { n: 0, cmd: '', text: '' }, 15000);
  check('exactly ONE install command rendered', genOut.n === 1,
        genOut.n + ' pre blocks');
  check('command carries bst- bootstrap token in URL path',
        /cops-agent\.sh\/bst-[0-9a-f]{20,}/.test(genOut.cmd), genOut.cmd.slice(0, 140));
  check('command fetches cops-agent.sh over :3836', /:3836\/cops-agent\.sh\//.test(genOut.cmd));
  check('command pins edge SPKI (--pinnedpubkey)', /--pinnedpubkey/.test(genOut.cmd));
  check('command carries agent CA (--cacert embedded)',
        /--cacert <\(echo '[A-Za-z0-9+/=]+' \| base64 -d\)/.test(genOut.cmd));
  const insCnt = (genOut.cmd.match(/--insecure|-fsSLk| -k /g) || []).length;
  check('no -k/--insecure anywhere in generated command',
        insCnt === 0, 'count=' + insCnt);
  check('command never touches /etc/hosts', !/etc\/hosts/.test(genOut.cmd));
  check('no durable repo/enr token in command', !/repo-[0-9a-f]|enr-[0-9a-f]/.test(genOut.cmd));
  check('command stays short (one line)', genOut.cmd.split('\n').length <= 2);
  check('job metadata shown', /Job inst-[0-9a-f]+/.test(genOut.text),
        genOut.text.slice(0, 120));
  const jobIdM = genOut.text.match(/Job (inst-[0-9a-f]+)/);
  const genJobId = jobIdM ? jobIdM[1] : '';

  // --- Install modes: No DNS (--resolve) and Direct IP -----------------
  step('Agents → install mode: No DNS (--resolve)');
  const modeInfo = await evalSafe(page, () => {
    const radios = Array.from(document.querySelectorAll(
      '[id*="install_mode"] input[type="radio"]'));
    const labels = radios.map(r => (r.closest('label') ||
      document.querySelector('label[for="' + r.id + '"]') || {}).innerText || '');
    return { n: radios.length, labels };
  }, { n: 0, labels: [] }, 10000);
  check('three management-connection modes offered', modeInfo.n === 3,
        modeInfo.labels.join(' | '));

  // switch to resolve mode and regenerate
  await page.evaluate(() => {
    const r = Array.from(document.querySelectorAll(
      '[id*="install_mode"] input[type="radio"]'))
      .find(x => x.value === 'resolve');
    if (r) { r.click(); r.dispatchEvent(new Event('change', { bubbles: true })); }
  });
  await page.waitForTimeout(600);
  await page.evaluate(() => {
    const b = Array.from(document.querySelectorAll('button')).find(x =>
      /Generate Install Command/i.test(x.innerText || ''));
    if (b) b.click();
  });
  await page.waitForTimeout(2000);
  const resOut = await evalSafe(page, () => {
    const pre = document.querySelector('[id*="install_out"] pre');
    return { cmd: pre ? pre.innerText : '' };
  }, { cmd: '' }, 15000);
  check('no-DNS command uses curl --resolve',
        /--resolve [^\s:]+:3836:\d+\.\d+\.\d+\.\d+/.test(resOut.cmd) ||
        /--resolve /.test(resOut.cmd),
        resOut.cmd.slice(0, 160));
  check('no-DNS command keeps hostname URL for SNI',
        !resOut.cmd || /https:\/\/[A-Za-z]/.test(resOut.cmd));
  check('no-DNS command still has no -k/--insecure',
        !/-k\b|--insecure/.test(resOut.cmd));

  // direct-IP: fixture has no edge cert -> SAN list empty -> unavailable
  step('Agents → install mode: Direct IP');
  await page.evaluate(() => {
    const r = Array.from(document.querySelectorAll(
      '[id*="install_mode"] input[type="radio"]'))
      .find(x => x.value === 'direct-ip');
    if (r) { r.click(); r.dispatchEvent(new Event('change', { bubbles: true })); }
  });
  await page.waitForTimeout(600);
  await page.evaluate(() => {
    const b = Array.from(document.querySelectorAll('button')).find(x =>
      /Generate Install Command/i.test(x.innerText || ''));
    if (b) b.click();
  });
  await page.waitForTimeout(2000);
  const dipOut = await evalSafe(page, () => {
    const el = document.querySelector('[id*="install_out"]');
    const pre = document.querySelector('[id*="install_out"] pre');
    return { text: el ? el.innerText : '', cmd: pre ? pre.innerText : '' };
  }, { text: '', cmd: '' }, 15000);
  check('direct-IP either SAN-gated or shows unavailable message',
        /Direct-IP TLS unavailable/i.test(dipOut.text) ||
        /https:\/\/\d+\.\d+\.\d+\.\d+/.test(dipOut.cmd),
        dipOut.text.slice(0, 140));
  if (/Direct-IP TLS unavailable/i.test(dipOut.text)) {
    check('direct-IP refusal points at --resolve',
          /resolve/i.test(dipOut.text));
  }

  // --- Jobs journal: the install job must appear -----------------------
  if (genJobId) {
    step('Jobs → install job appears (WAITING_FOR_NODE)');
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

    // Mock-installer progression: write exactly what the edge's
    // /progress handler would journal (same jobs.sqlite the view reads).
    const jobsDb = (process.env.COPS_CACHE_DIR || '') + '/jobs.sqlite';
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
  await page.click('a[data-value="Config"]', { timeout: 10000 }).catch(() => null);
  await page.waitForSelector('.cops-config-root, .cops-config-infrastructure',
                             { timeout: 30000 }).catch(() => null);
  await page.waitForTimeout(1500);
  await page.click('.cops-config-root a[data-value="Collection"]', { timeout: 10000 })
    .catch(() => page.click('a[data-value="Collection"]').catch(() => null));
  await page.waitForTimeout(1500);
  await page.click('#cfg_add_cluster', { timeout: 10000 }).catch(() => null);
  await page.waitForSelector('.modal-dialog', { timeout: 15000 }).catch(() => null);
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

  // ---------- RACKS: SYNC -> LIVE without reload -----------------------------
  step('nav → Racks');
  await page.click('a[data-value="Racks"]', { timeout: 10000 }).catch(() => null);
  await page.waitForSelector('.cops-slot', { timeout: 30000 }).catch(() => null);
  await page.waitForTimeout(1500);

  const slotSel = '.cops-slot[data-cops-value="comp341"]';
  const slotStateText = () => evalSafe(page, sel => {
    const slot = document.querySelector(sel);
    if (!slot) return '';
    return Array.from(slot.querySelectorAll('.cops-slot-state'))
      .map(e => (e.innerText || '').trim()).join('|');
  }, '', 10000, slotSel);
  const comp341Before = await slotStateText();
  check('fixture slot comp341 starts OFF', /\bOFF\b/.test(comp341Before),
        comp341Before || 'no slot');

  // Unverified vertical PDU (blank ru in the fixture racks.csv) must render
  // the PDU_BAY_REQUIRED notice and never claim a rail slot.
  const pduNotice = await evalSafe(page, () => {
    const el = document.querySelector('.cops-pdu-bay-required');
    if (!el) return '';
    return (el.innerText || '').trim();
  }, '', 10000);
  check('unverified vertical PDU shows PDU BAY REQUIRED',
        /PDU BAY REQUIRED/.test(pduNotice) && /pdu-kh03-b/.test(pduNotice),
        pduNotice || 'no notice');
  const verifiedPdu = await evalSafe(page, () => {
    const els = document.querySelectorAll('.cops-vertical-pdu-name');
    return Array.from(els).map(e => (e.innerText || '').trim()).join('|');
  }, '', 10000);
  check('verified PDU binds its explicit bay, unverified claims none',
        /pdu-kh03-a/.test(verifiedPdu) && !/pdu-kh03-b/.test(verifiedPdu),
        verifiedPdu || 'no rail devices');

  // ---------- PDU DRAWER: dedicated infrastructure drawer ---------------
  step('Racks → open PDU drawer (pdu-kh03-a)');
  // The vertical rail button fires rack_pdu_slot_click; a bound SNMP asset
  // resolves into the dedicated PDU drawer instead of the bay editor.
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
      if (j.nodes && j.nodes.comp341) {
        j.nodes.comp341.power = 'on';
        j.nodes.comp341.bmc = { power_state: 'on', status: 'ok',
                                collected_at: j.generated_at };
      }
    });
    removeLease('.collect.lock');
    writeLease('.collect.lock.slurm', scheduledOwner.pid, 'scheduled', 'slurm');
    const liveSeen = await waitBadge(page, /LIVE/, 20000);
    check('badge LIVE after interactive released, scheduled held (no reload)',
          liveSeen);

    // The new generation must invalidate the cached view: comp341 flips to ON.
    let comp341After = '';
    try {
      await page.waitForFunction(sel => {
        const slot = document.querySelector(sel);
        if (!slot) return false;
        return Array.from(slot.querySelectorAll('.cops-slot-state'))
          .some(e => (e.innerText || '').trim() === 'ON');
      }, slotSel, { timeout: 20000, polling: 250 });
      comp341After = await slotStateText();
    } catch (e) { comp341After = await slotStateText(); }
    check('republished generation reaches the view (comp341 OFF→ON, no reload)',
          /\bON\b/.test(comp341After), comp341After || 'no slot');
    removeLease('.collect.lock.slurm');
    killSleepers();
  }

  // ---------- RACKS: delegated node click + action-busy proof ----------------
  step('open node drawer (comp341)');
  const slot = await page.$('.cops-slot[data-cops-input="node_click"]');
  check('rack slot exposes delegated node binding', slot !== null);
  if (slot) {
    // Click comp341 specifically: the action-busy proof below uses its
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

    // action-busy must not swallow the Shiny click: REFRESH NODE is a real
    // cops_action_button(); proof is the SERVER-side effect — the handler
    // emits "Refresh started for comp341" and journals the job, which only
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
    // Close the drawer (easyClose modal).
    await page.keyboard.press('Escape').catch(() => null);
    await page.waitForSelector('.modal', { state: 'detached', timeout: 10000 })
      .catch(() => null);
    await page.waitForTimeout(500);
  }

  // Light-theme drawer screenshot for the pair.
  step('theme toggle → light; reopen drawer');
  await page.click('#cops-theme-toggle', { timeout: 5000 }).catch(() => null);
  await page.waitForTimeout(800);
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

  // ---------- Errors ----------------------------------------------------------
  const realErrors = errors.filter(e =>
    !/favicon|net::ERR_ABORTED|WebSocket.*(failed|closed)/i.test(e));
  check('no browser console/page errors', realErrors.length === 0,
        realErrors.slice(0, 3).join(' | '));

  killSleepers();
  await browser.close();

  const failed = results.filter(r => !r.ok);
  console.log('\n' + (failed.length ? 'RESULT: FAIL' : 'RESULT: PASS') +
              ' (' + (results.length - failed.length) + '/' + results.length + ')');
  fs.writeFileSync(path.join(OUT, 'results.json'),
                   JSON.stringify(results, null, 2));
  process.exit(failed.length ? 1 : 0);
})().catch(e => { console.error('DRIVER ERROR:', e.message); killSleepers(); process.exit(2); });
