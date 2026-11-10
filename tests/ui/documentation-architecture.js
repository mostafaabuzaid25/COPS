// Real Shiny and public-reader checks. No collector or infrastructure controls.
const fs = require('fs'), path = require('path'), crypto = require('crypto');
const {execFileSync} = require('child_process');
const {chromium} = require('playwright');
const configureContext = require('./mission-control-browser-context');
const [BASE, TOKEN, RESULTS, WORK] = process.argv.slice(2);
if (process.env.COPS_DEV_INSTANCE !== '1' ||
    !/\/cops-ui-verify\.[^/]+$/.test(WORK || '') ||
    new URL(BASE).hostname !== '127.0.0.1') throw Error('Private loopback fixture required');
const OUT = path.join(RESULTS, 'documentation-architecture');
fs.mkdirSync(OUT, {recursive: true});
const catalog = JSON.parse(execFileSync('Rscript', ['--vanilla', '-e',
  'source("R/docs_ui.R"); cat(jsonlite::toJSON(cops_docs_catalog(), auto_unbox=TRUE))'
], {cwd: process.env.COPS_APP_DIR, encoding: 'utf8'}));
const results = [], errors = [], requests = [];
function check(name, ok, detail = '') {
  results.push({name, ok: !!ok, detail});
  console.log((ok ? 'PASS ' : 'FAIL ') + name);
  if (!ok) throw Error(name + ' ' + detail);
}
async function selected(page, doc) {
  await page.waitForFunction(p => document.querySelector('#docs_reader .cops-doc-reader')?.dataset.docPath === p, doc.path);
}
async function select(page, id) {
  await page.locator('#docs_navigation [data-doc-id="' + id + '"]').click();
  await selected(page, catalog.find(d => d.id === id));
}
async function publicSelected(page, id) {
  // The public client's sanitizer deliberately strips data attributes from
  // article HTML. Observe its real URL/loading/title contract instead.
  await page.waitForFunction(({id, title}) =>
    new URL(location.href).searchParams.get('doc') === id &&
    !document.getElementById('public-doc-article').classList.contains('cops-public-docs-loading') &&
    document.getElementById('public-doc-active').textContent === title &&
    !!document.querySelector('#public-doc-article .cops-public-article h1'),
    {id, title: catalog.find(d => d.id === id).title});
}
async function screenshot(page, name) {
  await page.screenshot({path: path.join(OUT, name + '.png'), animations: 'disabled'});
  const overflow = await page.evaluate(() => Math.max(document.body.scrollWidth, document.documentElement.scrollWidth) - innerWidth);
  check(name + ' no page overflow', overflow <= 1, String(overflow));
  const article = await page.locator('.cops-doc-markdown').first().evaluate(el => ({
    client: el.clientWidth, scroll: el.scrollWidth,
    right: el.getBoundingClientRect().right, viewport: innerWidth
  }));
  check(name + ' article remains inside reading area without clipping',
    article.scroll <= article.client + 1 && article.right <= article.viewport + 1,
    JSON.stringify(article));
}
(async () => {
  let browser, app, publicContext;
  try {
    browser = await chromium.launch({executablePath: process.env.COPS_UI_BROWSER,
      args: ['--no-sandbox', '--disable-dev-shm-usage']});
    app = await browser.newContext({viewport: {width: 1440, height: 1000}, acceptDownloads: true});
    await configureContext(app, errors, 'app', {token: TOKEN, appearance: 'light'});
    app.on('request', r => requests.push(r.url()));
    let page = await app.newPage();
    await page.goto(BASE + '/?tab=Documentation', {waitUntil: 'domcontentloaded'});
    await page.waitForSelector('#docs_reader .cops-doc-reader', {timeout: 90000});
    check('authenticated Shiny WebSocket connected', await page.evaluate(() => Shiny.shinyapp.$socket.readyState === 1));
    check('all catalog guides reach authenticated navigation', await page.locator('#docs_navigation [data-doc-id]').count() === catalog.length);
    for (const doc of catalog) {
      await select(page, doc.id);
      const article = page.locator('#docs_reader .cops-doc-markdown');
      check(doc.id + ' internal reader renders source title',
        await article.locator('h1').count() >= 1 && (await article.locator('h1').first().innerText()).length > 0);
      check(doc.id + ' reader contains reviewed source content', (await article.innerText()).length > 100);
    }
    await select(page, 'documentation-center');
    await page.locator('#docs_reader a[href="architecture.md"]').first().click();
    await selected(page, catalog.find(d => d.id === 'architecture'));
    check('internal architecture cross-link reaches Shiny selection', true);
    await page.locator('#docs_reader a[href="deployment-architecture.md"]').click();
    await selected(page, catalog.find(d => d.id === 'deployment-architecture'));
    check('deployment cross-link reaches new article', true);
    const [download] = await Promise.all([page.waitForEvent('download'), page.locator('#docs_download').click()]);
    const dest = path.join(OUT, 'deployment-download.md');
    await download.saveAs(dest);
    check('Markdown download matches reviewed bytes', fs.readFileSync(dest).equals(fs.readFileSync('docs/deployment-architecture.md')));
    await page.locator('#docs_search').fill('proxmox');
    await page.waitForFunction(n => document.querySelectorAll('#docs_navigation [data-doc-id]').length < n, catalog.length);
    check('architecture search finds deployment guide', await page.locator('#docs_navigation [data-doc-id="deployment-architecture"]').count() === 1);
    await page.locator('.cops-doc-search-clear').click();
    await page.waitForFunction(n => document.querySelectorAll('#docs_navigation [data-doc-id]').length === n, catalog.length);
    for (const theme of ['light', 'dark']) {
      // Chromium suppresses repeated native print calls in one browser. Use
      // an independent dark browser, as the existing native-print driver does.
      if (theme === 'dark') {
        await app.close(); await browser.close();
        browser = await chromium.launch({executablePath: process.env.COPS_UI_BROWSER,
          args: ['--no-sandbox', '--disable-dev-shm-usage']});
        app = await browser.newContext({viewport: {width:1440, height:1000}});
        await configureContext(app, errors, 'app-dark', {token:TOKEN, appearance:'dark'});
        app.on('request', r => requests.push(r.url()));
        page = await app.newPage();
        await page.goto(BASE + '/?tab=Documentation', {waitUntil:'domcontentloaded'});
        await page.waitForSelector('#docs_reader .cops-doc-reader', {timeout:90000});
      }
      if (await page.getAttribute('html', 'data-theme') !== theme) {
        await page.locator('#cops-account-menu').evaluate(el => {el.open = true;});
        await page.locator('#cops-theme-toggle').click();
      }
      await select(page, 'architecture');
      await page.waitForFunction(() => [...document.querySelectorAll('#docs_reader img')].every(i => i.complete && i.naturalWidth > 0));
      const image = await page.locator('#docs_reader img').first().getAttribute('src');
      check(theme + ' architecture SVG variant loaded', image.includes('cops-current-architecture' + (theme === 'dark' ? '-dark' : '') + '.svg'));
      for (const width of [1440, 768, 390]) {
        await page.setViewportSize({width, height: 1000});
        await screenshot(page, 'app-' + theme + '-' + width);
      }
      await page.setViewportSize({width:1440, height:1000});
      const toc = page.locator('#docs_reader .cops-doc-toc a').first();
      const target = await toc.getAttribute('href'); await toc.click();
      await page.waitForFunction(h => location.hash === h, target);
      check(theme + ' internal outline click reaches section', await page.locator(target).count() > 0);
      await page.evaluate(() => {window.__docsPrint = 0; addEventListener('beforeprint', () => window.__docsPrint++);});
      await page.locator('#docs_print').click();
      await page.waitForFunction(() => window.__docsPrint > 0);
      check(theme + ' internal print dispatches native beforeprint', true);
    }

    publicContext = await browser.newContext({viewport: {width:1440, height:1000}});
    publicContext.on('weberror', e => errors.push('public: ' + e.error().message));
    publicContext.on('console', m => {if (m.type() === 'error') errors.push('public: ' + m.text());});
    publicContext.on('request', r => requests.push(r.url()));
    const pub = await publicContext.newPage();
    await pub.goto(BASE + '/documentation/?doc=architecture', {waitUntil:'domcontentloaded'});
    await pub.waitForSelector('#public-doc-article .cops-public-article');
    check('public docs require no application token', await pub.evaluate(() => !localStorage.getItem('cops_session_token')));
    const published = JSON.parse(await pub.locator('#cops-public-doc-catalog').textContent());
    check('public catalog IDs equal source catalog', JSON.stringify(published.map(d => d.id)) === JSON.stringify(catalog.map(d => d.id)));
    for (const doc of catalog) {
      await pub.locator('#public-doc-nav [data-doc-id="' + doc.id + '"]').click();
      await publicSelected(pub, doc.id);
      check(doc.id + ' public reader renders source title',
        await pub.locator('#public-doc-article h1').count() >= 1 &&
        (await pub.locator('#public-doc-article h1').first().innerText()).length > 0);
    }
    await pub.locator('#public-doc-search').fill('proxmox');
    check('public search finds deployment architecture', await pub.locator('#public-doc-nav [data-doc-id="deployment-architecture"]').count() === 1);
    await pub.locator('#public-doc-clear').click();
    await pub.locator('#public-doc-nav [data-doc-id="architecture"]').click();
    await publicSelected(pub, 'architecture');
    await pub.locator('#public-doc-article a[href="deployment-architecture.md"]').click();
    await publicSelected(pub, 'deployment-architecture');
    check('public relative cross-link opens deployment article', true);
    await pub.reload({waitUntil:'domcontentloaded'});
    await publicSelected(pub, 'deployment-architecture');
    check('public selected guide survives reload', true);
    for (const theme of ['light','dark']) {
      if (await pub.getAttribute('html','data-theme') !== theme) await pub.locator('#cops-theme-toggle').click();
      await pub.locator('#public-doc-nav [data-doc-id="architecture"]').click();
      await publicSelected(pub, 'architecture');
      await pub.waitForFunction(() => [...document.querySelectorAll('#public-doc-article img')].every(i => i.complete && i.naturalWidth > 0));
      for (const width of [1440,768,390]) {
        await pub.setViewportSize({width,height:1000});
        await screenshot(pub, 'public-' + theme + '-' + width);
      }
    }
    check('browser requests remain on fixture loopback', requests.every(u => !/^https?:/.test(u) || new URL(u).hostname === '127.0.0.1'),
      JSON.stringify(requests.filter(u => /^https?:/.test(u) && new URL(u).hostname !== '127.0.0.1')));
  } catch (e) {
    results.push({name:'workflow completes',ok:false,detail:e.stack});
    console.error(e.stack);
  } finally {
    if (app) await app.close();
    if (publicContext) await publicContext.close();
    if (browser) await browser.close();
    results.push({name:'zero console/page errors',ok:errors.length===0,detail:errors});
    fs.writeFileSync(path.join(OUT,'results.json'), JSON.stringify({results,errors,catalog:catalog.map(d=>({id:d.id,path:d.path})),
      source:crypto.createHash('sha256').update(fs.readFileSync('R/docs_ui.R')).digest('hex')},null,2));
    console.log('Documentation architecture: ' + results.filter(x=>x.ok).length + '/' + results.length + ' passed');
    process.exitCode=results.every(x=>x.ok)?0:1;
  }
})();
