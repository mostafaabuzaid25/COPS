/* Browser regression for appearance persistence only. No COPS runtime, API,
 * authentication store or infrastructure is started/touched. The localhost
 * fixture uses the actual app.R prepaint bootstrap and actual theme.js. */
const assert = require('assert');
const fs = require('fs');
const http = require('http');
const path = require('path');

let chromium;
try { chromium = require('playwright').chromium; }
catch (_) { chromium = require('playwright-core').chromium; }

const root = path.resolve(__dirname, '..');
const app = fs.readFileSync(path.join(root, 'app.R'), 'utf8');
const head = app.slice(app.indexOf('tags$head('), app.indexOf('# --- Minimal login bundle'));
const inline = head.match(/tags\$script\(HTML\("((?:[^"\\]|\\.)*)"\)\)/);
assert(inline, 'app.R must restore appearance inline before external stylesheets');
const bootstrap = JSON.parse('"' + inline[1].replace(/\r/g, '\\r').replace(/\n/g, '\\n') + '"');
const inlineStyle = head.match(/tags\$style\(HTML\("((?:[^"\\]|\\.)*)"\)\)/);
assert(inlineStyle, 'app.R must paint its canvas before external stylesheets');
const canvasStyle = JSON.parse('"' + inlineStyle[1] + '"');
assert(app.includes('src = paste0("theme.js?v="'), 'actual app must load theme.js');
assert(app.includes('actionButton("cops-theme-toggle"'), 'actual app must retain the existing theme action ID');
const publicSource = fs.readFileSync(path.join(root, 'R/docs_public.R'), 'utf8');
const publicInline = publicSource.match(/'  <script>([^\n]+)<\/script>\\n'/);
const publicStyle = publicSource.match(/'  <style>([^\n]+)<\/style>\\n'/);
assert(publicInline, 'public documentation must restore appearance before CSS');
assert(publicStyle, 'public documentation must paint its canvas before external stylesheets');
assert(publicSource.indexOf(publicInline[0]) < publicSource.indexOf('href="/design-system.css"'), 'public prepaint bootstrap must precede external stylesheets');
assert(publicSource.includes('defer src="/theme.js"'), 'public documentation must load the shared theme.js');
const button = '<button type="button" id="cops-theme-toggle" title="Toggle light/dark theme" aria-label="Toggle light/dark theme"><i class="fas fa-circle-half-stroke" role="presentation" aria-label="circle-half-stroke icon"></i><span class="cops-theme-label"></span></button>';
const publicButton = publicSource.match(/<button id="cops-theme-toggle"[^\n]+?<\/button>/)[0];
function fixtureHTML(isPublic) {
  return '<!doctype html><html' + (isPublic ? ' data-theme="light"' : '') + '><head><meta charset="utf-8"><style>' + (isPublic ? publicStyle[1] : canvasStyle) + '</style><script>' + (isPublic ? publicInline[1] : bootstrap) + '</script>' +
  '<script>window.copsPrepaintTheme = document.documentElement.getAttribute("data-theme");window.copsPrepaintBackground=getComputedStyle(document.documentElement).backgroundColor;window.copsPrepaintColor=getComputedStyle(document.documentElement).color;</script>' +
  '<link rel="stylesheet" href="theme.css"><script ' + (isPublic ? 'defer ' : '') + 'src="theme.js"></script></head><body>' +
  '<header class="cops-appbar">' + (isPublic ? publicButton : button) + '</header><main><button id="next">Next control</button>' +
  '<input id="palette" type="color" value="#ad3291" style="--cops-test-semantic-color:#ad3291"></main></body></html>';
}

const results = [];
function check(name, ok, extra) {
  results.push({ name, ok: !!ok, extra: extra || '' });
  console.log((ok ? 'PASS ' : 'FAIL ') + name + (extra ? ' — ' + extra : ''));
}
async function theme(page) { return page.getAttribute('html', 'data-theme'); }
async function state(page, expected, name) {
  check(name + ' current theme', await theme(page) === expected);
  const opposite = expected === 'light' ? 'dark' : 'light';
  check(name + ' accessible action', await page.getAttribute('#cops-theme-toggle', 'aria-label') === 'Switch to ' + opposite + ' theme');
  check(name + ' pressed state', await page.getAttribute('#cops-theme-toggle', 'aria-pressed') === String(expected === 'dark'));
  check(name + ' action tooltip', await page.getAttribute('#cops-theme-toggle', 'title') === 'Switch to ' + opposite + ' theme');
  check(name + ' one decorative appearance icon', await page.locator('#cops-theme-toggle .cops-theme-icon[aria-hidden="true"]').count() === 1 && await page.locator('#cops-theme-toggle .fa-adjust, #cops-theme-toggle .fa-circle-half-stroke').count() === 0);
}

(async () => {
  const server = http.createServer((req, res) => {
    if (req.url.endsWith('theme.js')) {
      res.writeHead(200, { 'content-type': 'text/javascript' });
      res.end(fs.readFileSync(path.join(root, 'www/theme.js')));
    } else if (req.url.endsWith('theme.css')) {
      res.writeHead(200, { 'content-type': 'text/css' });
      res.end(fs.readFileSync(path.join(root, 'www/theme.css')));
    } else if (req.url.endsWith('favicon.ico')) {
      res.writeHead(204); res.end();
    } else {
      res.writeHead(200, { 'content-type': 'text/html' }); res.end(fixtureHTML(req.url.endsWith('/public/')));
    }
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const base = 'http://127.0.0.1:' + server.address().port + '/proxy/cops/';
  let browser;
  const errors = [];
  try {
    browser = await chromium.launch({ executablePath: process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser', headless: true, args: ['--no-sandbox'] });
    for (const surface of ['app', 'public']) {
    for (const fixture of [
      { name: 'default', saved: null, expected: 'light' },
      { name: 'saved light', saved: 'light', expected: 'light' },
      { name: 'saved dark', saved: 'dark', expected: 'dark' },
      { name: 'invalid saved value', saved: 'sepia', expected: 'light' },
      { name: 'invalid case', saved: 'DARK', expected: 'light' },
      { name: 'blocked storage', blocked: true, expected: 'light' }
    ]) {
      fixture.name = surface + ': ' + fixture.name;
      const context = await browser.newContext({ viewport: { width: 1440, height: 900 } });
      const page = await context.newPage();
      page.on('pageerror', err => errors.push(String(err)));
      page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()); });
      await context.addInitScript(({ saved, blocked }) => {
        if (blocked) Object.defineProperty(window, 'localStorage', { get() { throw new DOMException('Storage blocked', 'SecurityError'); } });
        else if (saved !== null && !sessionStorage.getItem('cops-fixture-seeded')) {
          localStorage.setItem('cops-theme', saved);
          localStorage.setItem('color_scheme', '{"profiles":{"theme":"custom","colors":{"gpu":"#ad3291"}}}');
          sessionStorage.setItem('cops-fixture-seeded', '1');
        }
      }, { saved: fixture.saved === undefined ? null : fixture.saved, blocked: !!fixture.blocked });
      await page.goto(base + (surface === 'public' ? 'public/' : ''));
      check(fixture.name + ' restored before external scripts', await page.evaluate(() => window.copsPrepaintTheme) === fixture.expected);
      check(fixture.name + ' inline canvas before external CSS', await page.evaluate(() => window.copsPrepaintBackground) === (fixture.expected === 'dark' ? 'rgb(11, 16, 23)' : 'rgb(243, 247, 251)'));
      check(fixture.name + ' inline text before external CSS', await page.evaluate(() => window.copsPrepaintColor) === (fixture.expected === 'dark' ? 'rgb(244, 247, 251)' : 'rgb(23, 38, 56)'));
      await state(page, fixture.expected, fixture.name);
      await page.click('#cops-theme-toggle');
      const toggled = fixture.expected === 'light' ? 'dark' : 'light';
      await state(page, toggled, fixture.name + ' click');
      check(fixture.name + ' semantic palette input preserved', await page.inputValue('#palette') === '#ad3291');
      if (!fixture.blocked) {
        check(fixture.name + ' selection persisted', await page.evaluate(() => localStorage.getItem('cops-theme')) === toggled);
        if (fixture.saved !== null) check(fixture.name + ' saved semantic palette preserved', await page.evaluate(() => localStorage.getItem('color_scheme')) === '{"profiles":{"theme":"custom","colors":{"gpu":"#ad3291"}}}');
        await page.reload();
        check(fixture.name + ' reload prepaint', await page.evaluate(() => window.copsPrepaintTheme) === toggled);
        await state(page, toggled, fixture.name + ' reload');
      }
      await context.close();
    }
    }
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on('pageerror', err => errors.push(String(err)));
    page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()); });
    await page.goto(base);
    await page.focus('#cops-theme-toggle');
    await page.keyboard.press('Enter');
    await state(page, 'dark', 'keyboard Enter');
    await page.keyboard.press('Space');
    await state(page, 'light', 'keyboard Space');
    for (let i = 0; i < 3; i++) {
      await page.evaluate(markup => {
        document.querySelector('.cops-appbar').innerHTML = markup;
        document.dispatchEvent(new CustomEvent('shiny:value', { bubbles: true }));
      }, button);
      await page.waitForTimeout(20);
      await state(page, i % 2 ? 'dark' : 'light', 'dynamic appbar ' + i);
      await page.click('#cops-theme-toggle');
      check('dynamic appbar ' + i + ' binds exactly once', await theme(page) === (i % 2 ? 'light' : 'dark'));
    }
    await context.close();
    check('browser page and console errors', errors.length === 0, errors.join('; '));
  } catch (err) {
    check('browser execution', false, err.stack);
  } finally {
    if (browser) await browser.close();
    await new Promise(resolve => server.close(resolve));
  }
  const failed = results.filter(r => !r.ok).length;
  console.log('Appearance browser regression: ' + (results.length - failed) + '/' + results.length + ' passed');
  if (failed) process.exitCode = 1;
})();
