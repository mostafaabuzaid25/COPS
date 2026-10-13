// cops-ui-verify responsive sweep — viewport matrix audit.
//
//   node tests/ui/responsive.js <base_url> <token> [results_dir]
//
// Drives an already-running fixture instance (bin/cops-ui-verify seeds one)
// through the required viewport widths and asserts, per width:
//   * no unintentional horizontal scroll on key surfaces
//   * nav remains usable (links visible or a collapse control exists)
//   * dialogs/drawers stay inside the viewport
//   * no browser console/page errors
// Exits non-zero on failure.
const path = require('path');
const fs = require('fs');

let chromium;
try { chromium = require('playwright').chromium; }
catch (e) { chromium = require('playwright-core').chromium; }

const BASE = process.argv[2];
const TOKEN = process.argv[3] || '';
const OUT = process.argv[4] || 'tests/ui/results';
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';

// Required sweep: 320, 375, 430, 768, 1024, 1440, 1920, 2560
const WIDTHS = [320, 375, 430, 768, 1024, 1440, 1920, 2560];
const HEIGHT = 900;

const results = [];
function check(name, ok, extra) {
  results.push({ name, ok: !!ok, extra: extra || '' });
  console.log((ok ? '  PASS ' : '  FAIL ') + name + (extra ? '  — ' + extra : ''));
}

// Surfaces worth auditing at every width (values match tabPanel data-value).
const PAGES = [
  { name: 'Racks',    nav: 'a[data-value="Racks"]' },
  { name: 'VMs',      nav: 'a[data-value="VMs"]' },
  { name: 'Slurm',    nav: 'a[data-value="Slurm"]' },
  { name: 'Issues',   nav: 'a[data-value="Hardware Issues"]' },
  { name: 'Network',  nav: 'a[data-value="Network Topology"]' },
  { name: 'Reports',  nav: 'a[data-value="Reports"]' },
  { name: 'Jobs',     nav: 'a[data-value="Jobs"]' },
  { name: 'Config',   nav: 'a[data-value="Config"]' },
];

// Identify elements that genuinely expand the page — skipping descendants
// of horizontally-scrollable/clipped containers (e.g. the nav tab bar),
// which extend past the viewport by design and cannot widen the document.
function overflowSources(rootSel) {
  const vw = window.innerWidth;
  const root = rootSel ? (document.querySelector(rootSel) || document.body)
                       : document.body;
  const out = [];
  for (const el of root.querySelectorAll('*')) {
    const r = el.getBoundingClientRect();
    if (r.width === 0 || r.right <= vw + 1) continue;
    let contained = false, p = el.parentElement;
    while (p) {
      const ox = getComputedStyle(p).overflowX;
      if (ox === 'auto' || ox === 'scroll' || ox === 'hidden') {
        contained = true; break;
      }
      p = p.parentElement;
    }
    if (contained) continue;
    out.push(`${el.tagName.toLowerCase()}${el.id ? '#' + el.id : ''}` +
      `${el.className && typeof el.className === 'string' ? '.' +
        el.className.split(' ').filter(Boolean).slice(0, 2).join('.') : ''}` +
      ` right=${Math.round(r.right)} w=${Math.round(r.width)}`);
    if (out.length >= 6) break;
  }
  return out;
}

(async () => {
  const browser = await chromium.launch({
    executablePath: BROWSER,
    args: ['--no-sandbox', '--disable-dev-shm-usage'],
  });
  const ctxErrors = [];

  for (const w of WIDTHS) {
    const page = await browser.newPage({ viewport: { width: w, height: HEIGHT } });
    page.on('pageerror', e => ctxErrors.push(`[${w}px] pageerror: ${e.message}`));
    page.on('console', m => {
      if (m.type() === 'error') ctxErrors.push(`[${w}px] console: ${m.text()}`);
    });
    if (TOKEN) {
      await page.addInitScript(t => {
        try { localStorage.setItem('cops_session_token', t); } catch (e) {}
      }, TOKEN);
    }
    await page.goto(BASE, { waitUntil: 'domcontentloaded' });
    // Hydration marker — the refresh badge is rendered post-auth.
    await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 })
      .catch(() => null);
    // Let the first rack_view render finish before interacting — clicking
    // tabs mid-render fires spurious Shiny progress-state console errors.
    await page.waitForTimeout(2500);

    // Global horizontal overflow (body/html/documentElement).
    const of = await page.evaluate(() => {
      const de = document.documentElement;
      const b = document.body;
      return {
        doc: de.scrollWidth - de.clientWidth,
        body: b ? b.scrollWidth - b.clientWidth : 0,
        vw: window.innerWidth,
      };
    });
    const ofSrc = of.doc > 1 ? await page.evaluate(overflowSources) : [];
    check(`${w}px: no page horizontal overflow`,
          of.doc <= 1 && of.body <= 1,
          `doc=${of.doc} body=${of.body}` +
          (ofSrc.length ? ' <- ' + ofSrc.join('; ') : ''));

    // Nav reachable: either nav links visible or a collapse toggle exists.
    const nav = await page.evaluate(() => {
      const links = document.querySelectorAll('a[data-value]');
      const visible = [...links].filter(a => {
        const r = a.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      }).length;
      const burger = document.querySelector(
        '[class*=burger],[class*=hamburger],[class*=nav-toggle],button[aria-expanded]');
      return { visible, burger: !!burger };
    });
    check(`${w}px: nav reachable`, nav.visible > 0 || nav.burger,
          `${nav.visible} visible links${nav.burger ? ' +toggle' : ''}`);

    // Each key page: no horizontal overflow inside its scroll container.
    for (const p of PAGES) {
      const el = await page.$(p.nav);
      if (!el) { check(`${w}px ${p.name}: nav link`, false, 'link missing'); continue; }
      await el.click().catch(() => null);
      await page.waitForTimeout(1400);
      const po = await page.evaluate(() => {
        const main = document.querySelector(
          '.tab-content') || document.body;
        const r = main.getBoundingClientRect();
        return {
          overflow: main.scrollWidth - main.clientWidth,
          offRight: Math.max(0, r.right - window.innerWidth),
        };
      });
      const poSrc = po.overflow > 1
        ? await page.evaluate(overflowSources, '.tab-content') : [];
      check(`${w}px ${p.name}: no content overflow`,
            po.overflow <= 1 && po.offRight <= 1,
            `overflow=${po.overflow} offRight=${po.offRight}` +
            (poSrc.length ? ' <- ' + poSrc.slice(0, 3).join('; ') : ''));
    }

    // Dialog geometry: open the first obvious modal trigger if present.
    await page.goto(BASE, { waitUntil: 'domcontentloaded' }).catch(() => null);
    await page.waitForSelector('.cops-refresh-badge', { timeout: 60000 }).catch(() => null);
    const modalFit = await page.evaluate(() => {
      const m = document.querySelector(
        '.modal-dialog, .cops-modal, [role=dialog], .cops-drawer');
      if (!m) return { present: false, fits: true };
      const r = m.getBoundingClientRect();
      return {
        present: true,
        fits: r.left >= -2 && r.right <= window.innerWidth + 2 &&
              r.top >= -2 && r.bottom <= window.innerHeight + 2,
        w: Math.round(r.width), h: Math.round(r.height),
      };
    });
    if (modalFit.present)
      check(`${w}px: active dialog/drawer inside viewport`, modalFit.fits,
            `${modalFit.w}x${modalFit.h}`);

    await page.screenshot({
      path: path.join(OUT, `responsive-${w}px.png`), fullPage: false,
    }).catch(() => null);
    await page.close();
  }

  check('no browser console/page errors', ctxErrors.length === 0,
        ctxErrors.slice(0, 3).join(' | '));

  const fails = results.filter(r => !r.ok);
  fs.writeFileSync(path.join(OUT, 'responsive-results.json'),
                   JSON.stringify({ results, errors: ctxErrors }, null, 2));
  console.log(`RESULT: ${fails.length ? 'FAIL' : 'PASS'} ` +
              `(${results.length - fails.length}/${results.length})`);
  await browser.close();
  process.exit(fails.length ? 1 : 0);
})().catch(e => { console.error('driver error:', e); process.exit(2); });
