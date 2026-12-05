// Fixture-only before/after UI contract and screenshot sweep. No live actions.
// COPS_MCP_PHASE=baseline|after COPS_MCP_BASELINE=<baseline artifact directory>
// bin/cops-ui-verify --driver mission-control-pro.js
const fs = require('fs');
const path = require('path');
const { chromium } = require('playwright');
const crypto = require('crypto');
const BASE = process.argv[2], TOKEN = process.argv[3];
const phase = process.env.COPS_MCP_PHASE || 'after';
const isBaseline = /baseline$/.test(phase);
const OUT = path.join(process.argv[4], 'mission-control-' + phase);
const baseline = process.env.COPS_MCP_BASELINE || path.join(process.argv[4], 'mission-control-baseline');
const pages = process.env.COPS_MCP_LOGIN_ONLY ? [] : process.env.COPS_MCP_SURFACES ? process.env.COPS_MCP_SURFACES.split('|') : ['Racks', 'VMs', 'Slurm', 'Workloads', 'Hardware Issues', 'Network Topology', 'Jobs', 'Documentation', 'Config'];
const widths = [1920, 1440, 768, 390];
const themes = ['light', 'dark'];
const results = [], captures = [], errors = [];
const failedRequests = [];
const controlCoverage = new Map(), drivenControls = new Map();
async function reveal(link) {
  const groups = link.locator('xpath=ancestor::details');
  for (let i = 0; i < await groups.count(); i++) {
    const group = groups.nth(i);
    if (await group.getAttribute('open') === null) await group.locator(':scope > summary').click();
  }
}
// These are the only dynamic text normalizations. Operational numbers,
// units, profile/status words, column labels and ordinary paths stay exact.
const normalizations = [
  {name:'ISO timestamp', pattern:/\b\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z\b/g, replace:'<timestamp>'},
  {name:'display timestamp', pattern:/\b\d{4}-\d{2}-\d{2} \d{2}:\d{2}(?::\d{2})?(?:Z| UTC| EDT| EST)?\b/g, replace:'<timestamp>'},
  {name:'source time-only clock', pattern:/\b\d{2}:\d{2}:\d{2} [AP]M\b/g, replace:'<source-clock>'},
  {name:'relative age', pattern:/\b\d+(?:\.\d+)?\s*(?:seconds?|secs?|minutes?|mins?|hours?|hrs?|days?|[smhd])(?:\s+\d+\s*[smhd])?\s+ago\b/gi, replace:'<age> ago'},
  {name:'fixture sandbox', pattern:/\/tmp\/cops-ui-verify\.[A-Za-z0-9]+/g, replace:'<fixture>'},
  {name:'render duration', pattern:/rendered in \d+(?:\.\d+)?\s*m?s/g, replace:'rendered in <ms>'},
  {name:'uptime', pattern:/uptime \d+(?:\.\d+)?s/g, replace:'uptime <s>'},
  // Live-value families that legitimately change between two fixture
  // runs (clocks, offset timestamps, byte sizes, ages) — normalizing
  // them keeps the contract pointed at real data loss, not entropy.
  {name:'offset ISO timestamp', pattern:/\b\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{4}\b/g, replace:'<timestamp>'},
  {name:'updated clock', pattern:/updated \d{1,2}:\d{2}:\d{2} [AP]M/g, replace:'updated <clock>'},
  {name:'age seconds', pattern:/\bage \d+(?:\.\d+)?s\b/g, replace:'age <s>'},
  {name:'byte size', pattern:/\b\d+(?:\.\d+)?\s?[KMGT]?B\b/g, replace:'<size>'}
];
function stableText(text) {
  for (const item of normalizations) text = text.replace(item.pattern,item.replace);
  return text.replace(/\s+/g,' ').trim();
}
function driven(key, evidence) { drivenControls.set(key,evidence); }
const slug = value => value.replace(/[^a-zA-Z0-9_-]+/g, '-');
function check(name, ok, detail = '') {
  results.push({name, ok: !!ok, detail});
  console.log((ok ? 'PASS ' : 'FAIL ') + name + (detail ? ' — ' + detail : ''));
}
async function ready(page) {
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 });
  await page.waitForTimeout(500);
}
async function nav(page, value) {
  const link = page.locator('#main_nav a[data-value=' + JSON.stringify(value) + ']').first();
  const menu = page.locator('.cops-nav-menu');
  if (await page.locator('.cops-nav-toggle').isVisible()) {
    if (!(await menu.getAttribute('open'))) await page.locator('.cops-nav-toggle').click();
    await page.locator('.cops-nav-menu-list [data-nav-value=' + JSON.stringify(value) + ']').click();
    driven('nav-menu:' + value,'real compact navigation click');
  } else {
    await link.scrollIntoViewIfNeeded();
    await link.click();
    driven('nav:' + value,'real tab link click');
  }
  await page.waitForFunction(value => document.querySelector('#main_nav li.active a')?.getAttribute('data-value') === value, value);
  const hydrated = await page.waitForFunction(() => {
    const root = document.querySelector('#cops-main .tab-content > .tab-pane.active');
    return root && ![...root.querySelectorAll('.cops-tab-loading')].some(el => el.getClientRects().length > 0);
  }, null, {timeout: 30000}).then(() => true).catch(() => false);
  check(value + ': lazy workspace hydrated', hydrated);
  await page.waitForTimeout(1100);
  await page.evaluate(() => window.scrollTo(0, 0));
}
async function theme(page, value) {
  if (await page.getAttribute('html', 'data-theme') !== value) {
    await page.locator('#cops-account-menu > summary').click().catch(()=>{});await page.locator('#cops-theme-toggle').click();
    driven('cops-theme-toggle','real appearance button click; html theme asserted');
  }
  await page.waitForFunction(value => document.documentElement.getAttribute('data-theme') === value, value);
  if (!isBaseline) {
    const expected = value === 'dark' ? ['#0b1017','#121923','#f4f7fb','#3b82f6'] : ['#f3f7fb','#ffffff','#172638','#2463d8'];
    const actual = await page.evaluate(() => {
      const style = getComputedStyle(document.documentElement);
      return ['--cops-bg','--cops-surface','--cops-text','--cops-accent'].map(key => style.getPropertyValue(key).trim().toLowerCase());
    });
    check(value + ': exact Mission Control computed appearance tokens', JSON.stringify(actual) === JSON.stringify(expected), actual.join(', '));
  }
}
async function capture(page, value, width, name) {
  const filename = path.join(value, String(width), slug(name));
  const dest = path.join(OUT, filename);
  fs.mkdirSync(path.dirname(dest), {recursive: true});
  if (name === 'Racks') await page.evaluate(() => {
    document.querySelectorAll('.cops-rack-view-wrap').forEach(el => { el.scrollLeft = 0; });
  });
  await page.waitForTimeout(150);
  const settled = await page.waitForFunction(() => {
    const root = document.querySelector('.modal.in') || document.querySelector('#cops-main .tab-content > .tab-pane.active') || document.body;
    return !root.innerText.split('\n').some(line => /^Loading(?:\s.*)?(?:…|\.\.\.)$/.test(line.trim()));
  }, null, {timeout:10000}).then(() => true).catch(() => false);
  check(filename + ': data settled before capture', settled);
  const dom = await page.evaluate(() => {
    const root = document.querySelector('.modal.in') || document.querySelector('#cops-main .tab-content > .tab-pane.active') || document.body;
    const unique = array => [...new Set(array)].sort();
    const shown = el => !!(el.getClientRects().length && getComputedStyle(el).visibility !== 'hidden');
    const active = el => !el.closest('.tab-pane:not(.active)');
    const nodes = selector => [...root.querySelectorAll(selector)].filter(active);
    return {
      theme: document.documentElement.dataset.theme,
      activeDrawerTab: document.querySelector('.modal.in .nav li.active > a[data-value]')?.dataset.value || null,
      appearanceTokens: Object.fromEntries(['--cops-bg','--cops-surface','--cops-text','--cops-accent'].map(key => [key,getComputedStyle(document.documentElement).getPropertyValue(key).trim()])),
      text: root.innerText,
      ids: unique([...root.querySelectorAll('[id]')].map(el => el.id).filter(id => !/^(?:DataTables_Table_|datatable_|table[0-9]|tab-|node_lazy_)/.test(id))),
      controls: unique(nodes('input,select,textarea,button,a[data-cops-input],[data-cops-input]').map(el => el.id || el.dataset.copsInput || el.getAttribute('name')).filter(Boolean)),
      headings: unique(nodes('th').map(el => el.textContent.trim()).filter(Boolean)),
      outputIds: unique(nodes('.shiny-bound-output').map(el => el.id).filter(id => !/^node_lazy_/.test(id))),
      cells: nodes('td').map(el => el.innerText.trim()).filter(Boolean),
      rackMetadata: [...root.querySelectorAll('.cops-slot[data-cops-value]')].map(el => ({node:el.dataset.copsValue, title:el.getAttribute('title'), data:Object.fromEntries([...el.attributes].filter(a => a.name.startsWith('data-')).map(a => [a.name,a.value]))})).sort((a,b) => a.node.localeCompare(b.node)),
      discoveredControls: [...root.querySelectorAll('input,select,textarea,button,a[data-value],[data-cops-input],a[download],a.shiny-download-link')].map(el => ({id:el.id, delegated:el.dataset.copsInput || '', tab:el.dataset.value || '', tag:el.tagName, type:el.type || '', label:(el.labels?.[0]?.textContent || el.getAttribute('aria-label') || el.getAttribute('title') || el.textContent || '').trim().replace(/\s+/g,' '), disabled:!!el.disabled, visible:shown(el)})),
      tabs: unique([...root.querySelectorAll('a[data-value]')].map(el => el.dataset.value)),
      visibleLabels: unique([...root.querySelectorAll('label')].filter(shown).map(el => el.textContent.trim())),
      documentOverflow: document.documentElement.scrollWidth - document.documentElement.clientWidth,
      bodyOverflow: document.body.scrollWidth - document.body.clientWidth,
      overflowing: [...root.querySelectorAll('*')].filter(el => {
        const r = el.getBoundingClientRect();
        if (!shown(el) || r.right <= innerWidth + 1) return false;
        for (let p = el.parentElement; p; p = p.parentElement) if (/auto|scroll|hidden/.test(getComputedStyle(p).overflowX)) return false;
        return true;
      }).slice(0, 8).map(el => ({tag: el.tagName, id: el.id, cls: String(el.className).slice(0,100)}))
    };
  });
  dom.stableLines = [...new Set(dom.text.split('\n').map(stableText).filter(Boolean))];
  dom.stableCells = [...new Set(dom.cells.map(stableText))];
  for(const item of dom.discoveredControls) {
    const key = item.id || (item.delegated ? 'delegated:' + item.delegated : 'tab:' + item.tab);
    const existing = controlCoverage.get(key) || {...item, surfaces:[]};
    existing.surfaces.push(filename);
    controlCoverage.set(key,existing);
  }
  fs.writeFileSync(dest + '.json', JSON.stringify(dom, null, 2));
  await page.screenshot({path: dest + '.png', animations: 'disabled', timeout: 30000});
  captures.push({name, theme: value, width, screenshot: filename + '.png', dom: filename + '.json'});
  check(filename + ': populated workspace', dom.text.trim().length > 15, dom.text.length + ' characters');
  check(filename + ': no document overflow', dom.documentOverflow <= 1 && dom.bodyOverflow <= 1, JSON.stringify({document: dom.documentOverflow, body: dom.bodyOverflow, sources: dom.overflowing}));
  if (!isBaseline) {
    const previous = path.join(baseline, filename + '.json');
    for (let attempt=0; attempt<60 && !fs.existsSync(previous); attempt++) await page.waitForTimeout(500);
    if (fs.existsSync(previous)) {
      const before = JSON.parse(fs.readFileSync(previous));
      for (const key of ['controls', 'headings', 'outputIds', 'tabs', 'visibleLabels']) {
        const missing = before[key].filter(item => !dom[key].includes(item));
        check(filename + ': preserves ' + key, !missing.length, missing.join(', '));
      }
      for(const key of ['stableLines','stableCells']) {
        if (!before[key]) { check(filename + ': baseline has ' + key,false); continue; }
        // Normalize BOTH sides at compare time — a baseline captured
        // before a normalization was added stays comparable.
        const afterSet = new Set(dom[key].map(stableText));
        const missing = before[key].map(stableText)
          .filter(item => !afterSet.has(item));
        check(filename + ': preserves ' + key, !missing.length, JSON.stringify(missing));
      }
      const metadata = rows => (rows || []).map(row => ({...row,title:stableText(row.title || '')}));
      check(filename + ': exact rack slot metadata except collected timestamp', JSON.stringify(metadata(before.rackMetadata)) === JSON.stringify(metadata(dom.rackMetadata)));
    } else check(filename + ': baseline available', false, previous);
  }
}
async function nested(page, value, width) {
  for (const surface of ['Workloads', 'Network Topology'].filter(surface => pages.includes(surface))) {
    await nav(page, surface);
    const tabs = await page.locator('#cops-main .tab-content > .tab-pane.active .nav a[data-value]').evaluateAll(els => els.map(el => el.dataset.value));
    for (const tab of [...new Set(tabs)]) {
      await page.locator('#cops-main .tab-content > .tab-pane.active .nav a[data-value=' + JSON.stringify(tab) + ']').first().click();
      await page.waitForFunction(tab => [...document.querySelectorAll('#cops-main .tab-content > .tab-pane.active .nav li.active > a[data-value]')].some(el => el.dataset.value === tab),tab);
      driven('tab:' + tab,'real nested tab click: ' + surface);
      await page.waitForTimeout(500);
      await capture(page, value, width, surface + '-' + tab);
    }
  }
  if (!pages.includes('Config')) return;
  await nav(page, 'Config');
  const sections = await page.locator('.cops-admin-nav [data-admin-section]').evaluateAll(els => els.map(el => el.dataset.adminSection));
  for (const section of sections) {
    // Lazy existing panels can stage defaults as draft edits. Clear only
    // the fixture's unsaved client draft before moving; no config is saved.
    const count = await page.evaluate(() => window.CopsPending ? window.CopsPending.count() : 0);
    if (count) {
      console.log('INFO fixture draft reset before ' + section + ': ' + count);
      await page.evaluate(() => window.CopsPending.clear());
    }
    const link = page.locator('.cops-admin-nav [data-admin-section=' + JSON.stringify(section) + ']');
    await reveal(link);
    await link.click();
    driven('admin:' + section,'real admin section click; mount checked separately');
    const mounted = await page.waitForSelector('.cops-admin-section[data-admin-section=' + JSON.stringify(section) + ']', {timeout: 20000}).then(() => true).catch(() => false);
    check('Config-' + section + ': admin section mounts', mounted);
    if (!mounted) continue;
    await page.waitForTimeout(400);
    await capture(page, value, width, 'Config-' + section);
  }
}
(async () => {
  fs.mkdirSync(OUT, {recursive:true});
  const cache = path.join(__dirname,'results','mission-control-preview-assets');
  const asset = JSON.parse(fs.readFileSync(path.join(cache,'manifest.json'),'utf8'));
  const assetBytes = fs.readFileSync(path.join(cache,asset.file));
  if(crypto.createHash('sha256').update(assetBytes).digest('hex')!==asset.sha256)throw Error('Source public preview asset checksum mismatch');
  const browser = await chromium.launch({executablePath: process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser', args:['--no-sandbox', '--disable-dev-shm-usage', '--disable-site-isolation-trials']});
  async function observedContext(options={}) {
    const context=await browser.newContext(options);
    context.on('weberror',event=>errors.push({type:'pageerror',message:event.error().message,url:event.page()?.url()||''}));
    context.on('console',message=>{if(message.type()==='error')errors.push({type:'console',message:message.text(),url:message.location().url});});
    context.on('requestfailed',request=>failedRequests.push({url:request.url(),error:request.failure()?.errorText}));
    await context.route(asset.url,route=>route.fulfill({status:200,contentType:'image/png',body:assetBytes}));
    return context;
  }
  const mainContext=await observedContext();
  const page = await mainContext.newPage();
  page.setDefaultTimeout(20000);
  await page.addInitScript(token => localStorage.setItem('cops_session_token', token), TOKEN);
  try {
    await page.goto(BASE, {waitUntil:'domcontentloaded'});
    await ready(page);
    for (const width of widths) {
      await page.setViewportSize({width, height: width === 1920 ? 1080 : width === 390 ? 844 : width === 768 ? 1024 : 900});
      let lightDataColors = null;
      for (const value of themes) {
        await theme(page, value);
        for (const surface of pages) {
          await nav(page, surface);
          await capture(page, value, width, surface);
          if (surface === 'Racks') {
            const dataColors = await page.locator('.cops-slot[data-cops-value]').evaluateAll(elements => elements.map(el => ({node:el.dataset.copsValue, style:el.getAttribute('style')})).sort((a,b) => a.node.localeCompare(b.node)));
            if (value === 'light') lightDataColors = dataColors;
            else check(width + ': appearance toggle preserves R-generated rack data colors', dataColors.length > 0 && JSON.stringify(dataColors) === JSON.stringify(lightDataColors), dataColors.length + ' slots');
          }
        }
        if (width === 1440) await nested(page, value, width);
        if (!pages.includes('Racks')) continue;
        await nav(page, 'Racks');
        const slot = page.locator('.cops-slot[data-cops-value="node341"]').first();
        if (await slot.count()) {
          await slot.click();
          driven('delegated:node_click','real rack node341 slot click; drawer mounted');
          await page.waitForSelector('.modal.in .cops-node-hero, .modal.in .cops-drawer-head, .modal.in .cops-ds-drawer-head', {timeout:30000});
          await page.locator('.modal.in .nav a[data-value="Overview"]').first().click();
          await page.waitForSelector('.modal.in .nav li.active > a[data-value="Overview"]');
          driven('tab:Overview','explicit real Overview tab click before each Overview-named capture');
          await capture(page, value, width, 'drawer-Overview');
          if (width === 1440) {
            const tabs = await page.locator('.modal.in .nav a[data-value]').evaluateAll(els => els.map(el => el.dataset.value));
            // Overview was explicitly selected and captured above. Avoid
            // overwriting that evidence path on the all-tab traversal.
            for (const tab of tabs.filter(value => value !== 'Overview')) {
              await page.locator('.modal.in .nav a[data-value=' + JSON.stringify(tab) + ']').first().click();
              driven('tab:' + tab,'real node drawer tab click');
              await page.waitForTimeout(450);
              await capture(page, value, width, 'drawer-' + tab);
            }
          }
          await page.keyboard.press('Escape');
          if (await page.locator('.modal.in').count()) await page.locator('.modal.in [data-dismiss="modal"]').first().click();
          check(value + '/' + width + ': drawer dismisses', !(await page.locator('.modal.in').count()));
        } else check(value + '/' + width + ': node drawer trigger exists', false);
      }
    }
    if (!process.env.COPS_MCP_SURFACES && !process.env.COPS_MCP_LOGIN_ONLY) {
    await page.setViewportSize({width:1440,height:900});
    await theme(page,'dark');
    await page.reload({waitUntil:'domcontentloaded'});
    await ready(page);
    check('dark preference restored after reload', await page.getAttribute('html','data-theme') === 'dark');
    await page.goto(BASE + '/?tab=Jobs', {waitUntil:'domcontentloaded'});
    await ready(page);
    await page.waitForTimeout(700);
    check('Jobs deep link restores selection', await page.locator('#main_nav li.active a').getAttribute('data-value') === 'Jobs');
    await page.keyboard.press('Tab');
    check('keyboard focus reaches interactive control', await page.evaluate(() => document.activeElement !== document.body));
    await page.evaluate(() => document.documentElement.style.zoom = '1.25');
    await capture(page, await page.getAttribute('html','data-theme'), 1440, 'Jobs-zoom125');
    }
    // Unauthenticated login is a separate context; never logout the fixture token.
    for (const value of themes) {
      const loginContext = await observedContext({viewport:{width:1440,height:900}});
      const login = await loginContext.newPage();
      await login.addInitScript(value => localStorage.setItem('cops-theme',value),value);
      await login.goto(BASE, {waitUntil:'domcontentloaded'});
      await login.waitForSelector('#cops_login_username, .cops-login-overlay', {timeout:45000});
      check(value + ': actual unauthenticated login form rendered', await login.locator('#cops_login_username').count() > 0);
      if (!isBaseline) check(value + ': login respects saved appearance', await login.getAttribute('html','data-theme') === value);
      if (!isBaseline) {
        const background = await login.locator('.cops-login-overlay').evaluate(el => getComputedStyle(el).backgroundColor);
        check(value + ': actual login canvas uses Mission Control background', background === (value === 'dark' ? 'rgb(11, 16, 23)' : 'rgb(243, 247, 251)'), background);
      }
      for (const width of widths) {
        await login.setViewportSize({width,height:width===1920?1080:width===390?844:width===768?1024:900});
        await capture(login,value,width,'Login');
      }
      await loginContext.close();
    }
  } catch(error) {
    check('driver completes', false, error.stack);
  } finally {
    check('zero browser console/page errors', errors.length === 0, JSON.stringify(errors));
    fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({phase, results, captures, errors, failedRequests, assetReplay:{url:asset.url,sha256:asset.sha256,siteIsolation:'Disabled only in sealed fixture for exact opaque-frame public PNG replay; production/default browser isolation not verified.'}, unverified:['production/live workflows','exhaustive role combinations','fixture-absent conditional data states','all action semantics: see existing full fixture driver']},null,2));
    fs.writeFileSync(path.join(OUT,'control-coverage.json'),JSON.stringify({normalizations:normalizations.map(item => ({name:item.name,regex:String(item.pattern),replacement:item.replace})), drivenControls:Object.fromEntries(drivenControls), controls:[...controlCoverage].map(([key,item]) => ({key,...item,surfaces:[...new Set(item.surfaces)],driven:drivenControls.has(key),evidence:drivenControls.get(key) || 'NOT VERIFIED: discovered in DOM; semantics not exercised by screenshot sweep'}))},null,2));
    await browser.close();
    const failed = results.filter(result => !result.ok).length;
    console.log('Mission Control ' + phase + ': ' + (results.length-failed) + '/' + results.length + ' passed; ' + captures.length + ' captures; ' + errors.length + ' browser errors');
    process.exitCode = failed ? 1 : 0;
  }
})();
