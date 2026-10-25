// Actual documentation exports/navigation/print and Config report lifecycle.
// Report generation reads only the sealed fixture snapshot; no collection runs.
const fs = require('fs'), path = require('path'), crypto = require('crypto');
const {chromium} = require('playwright');
const configureContext = require('./mission-control-browser-context');
const [BASE, TOKEN, RESULTS, WORK] = process.argv.slice(2);
if (process.env.COPS_DEV_INSTANCE !== '1' || !WORK?.startsWith('/tmp/cops-ui-verify.') || new URL(BASE).hostname !== '127.0.0.1') throw Error('Private loopback fixture required');
for (const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_REPORTS_DIR','COPS_CACHE_DIR']) if (!process.env[key]?.startsWith(WORK + '/')) throw Error('Private ' + key + ' required');
if (process.env.COPS_REPORT_PREWARM_LOCK !== '/tmp/mission-control-report-prewarm.lock') throw Error('Private report lock required');
const OUT = path.join(RESULTS, 'mission-control-documentation-reports');
fs.mkdirSync(OUT, {recursive:true});
const results = [], errors = [], captures = [], downloads = [], requests = [];
const cache = path.join(__dirname,'results','mission-control-preview-assets');
const asset = JSON.parse(fs.readFileSync(path.join(cache,'manifest.json'),'utf8'));
const assetBytes = fs.readFileSync(path.join(cache,asset.file));
let cachedAssetResponses = 0;
const hash = b => crypto.createHash('sha256').update(b).digest('hex');
if (hash(assetBytes) !== asset.sha256) throw Error('Exact public asset checksum mismatch');
const check = (name, ok, detail='') => {results.push({name,ok:!!ok,detail}); console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
async function nav(page, value) {
  if (await page.locator('.cops-nav-toggle').isVisible()) {
    if (await page.locator('.cops-nav-menu').getAttribute('open') === null) await page.locator('.cops-nav-toggle').click();
    await page.locator('.cops-nav-menu-list [data-nav-value='+JSON.stringify(value)+']').click();
  } else await page.locator('#main_nav a[data-value='+JSON.stringify(value)+']').click();
  await page.waitForFunction(v=>document.querySelector('#main_nav li.active a')?.dataset.value===v,value);
}
async function shot(page, theme, width, name) {
  const dir=path.join(OUT,theme,String(width)); fs.mkdirSync(dir,{recursive:true});
  await page.screenshot({path:path.join(dir,name+'.png'),animations:'disabled'});
  const state=await page.evaluate(()=>({theme:document.documentElement.dataset.theme,bodyOverflow:document.body.scrollWidth-innerWidth,documentOverflow:document.documentElement.scrollWidth-innerWidth,text:document.querySelector('.cops-confirm-overlay')?.innerText||document.querySelector('.cops-admin-section')?.innerText||document.querySelector('.cops-doc-reader')?.innerText}));
  captures.push({theme,width,name,...state});
  check(theme+'/'+width+'/'+name+' no document overflow',state.bodyOverflow<=1&&state.documentOverflow<=1,JSON.stringify({body:state.bodyOverflow,document:state.documentOverflow}));
  fs.writeFileSync(path.join(dir,name+'.json'),JSON.stringify(state,null,2));
}
async function downloadExact(page, locator, source, label) {
  const [item]=await Promise.all([page.waitForEvent('download',{timeout:20000}),locator.click()]);
  const dest=path.join(OUT,'downloads',label+'-'+item.suggestedFilename()); fs.mkdirSync(path.dirname(dest),{recursive:true});
  await item.saveAs(dest);
  const bytes=fs.readFileSync(dest),original=fs.readFileSync(source);
  const fact={label,filename:item.suggestedFilename(),bytes:bytes.length,sha256:hash(bytes),source_sha256:hash(original)};
  downloads.push(fact);check(label+' downloads exact source bytes',fact.sha256===fact.source_sha256,JSON.stringify(fact));
}
(async()=>{
 let browser,context;
 try {
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  context=await browser.newContext({viewport:{width:1440,height:900},acceptDownloads:true});
  await configureContext(context,errors,'documentation-reports',{token:TOKEN,appearance:'light'});
  await context.route(asset.url,route=>{cachedAssetResponses++;return route.fulfill({status:200,contentType:'image/png',body:assetBytes});});
  context.on('request',r=>requests.push({method:r.method(),url:r.url()}));
  const page=await context.newPage();
  await page.goto(BASE+'/?tab=Documentation',{waitUntil:'domcontentloaded'});
  await page.waitForSelector('#docs_reader .cops-doc-reader',{timeout:90000});
  for(const theme of ['light','dark']) {
   if(await page.getAttribute('html','data-theme')!==theme)await page.locator('#cops-theme-toggle').click();
   await nav(page,'Documentation');
   await page.locator('#docs_navigation [data-doc-id="user-guide"]').click();
   await page.waitForFunction(()=>document.querySelector('.cops-doc-reader')?.dataset.docPath==='docs/user-guide.md');
   await downloadExact(page,page.locator('#docs_download'),path.join(process.env.COPS_APP_DIR,'docs/user-guide.md'),theme+'-guide');
   const anchor=page.locator('.cops-doc-toc a').first();
   const href=await anchor.getAttribute('href');await anchor.click();await page.waitForTimeout(450);
   check(theme+' existing contents link reaches matching section',await page.evaluate(h=>!!document.querySelector(h)&&location.hash===h,href),href);
   await page.evaluate(()=>{window.__copsPrintEvents=0;addEventListener('beforeprint',()=>window.__copsPrintEvents++);});
   await page.locator('#docs_print').click();
   check(theme+' Print reaches native browser beforeprint event',await page.evaluate(()=>window.__copsPrintEvents>0));
   await page.emulateMedia({media:'print'});
   check(theme+' printed article and heading remain visible and legible',await page.locator('.cops-doc-markdown h1').first().evaluate(el=>getComputedStyle(el).visibility==='visible'&&getComputedStyle(el).color==='rgb(17, 17, 17)'));
   await page.emulateMedia({media:'screen'});
   const internal=page.locator('.cops-doc-markdown a[href$=".md"]').first();
   check(theme+' article contains a real internal guide link',await internal.count()>0);
   if(await internal.count()) {
    const before=await page.locator('.cops-doc-reader').getAttribute('data-doc-path');await internal.click();
    await page.waitForFunction(before=>document.querySelector('.cops-doc-reader')?.dataset.docPath!==before,before);
    check(theme+' internal Markdown link reaches existing Shiny selection handler',true,await page.locator('.cops-doc-reader').getAttribute('data-doc-path'));
   }
   for(const width of [1920,1440,768,390]) {await page.setViewportSize({width,height:width===1920?1080:width===768?1024:width===390?844:900});await shot(page,theme,width,'documentation-controls');}
   await page.setViewportSize({width:1440,height:900});await nav(page,'Config');
   await page.waitForSelector('.cops-admin-nav a[data-admin-section="reports"]');await page.locator('.cops-admin-nav a[data-admin-section="reports"]').click();
   await page.waitForSelector('.cops-reports-page');
   check(theme+' Reports remains only under Config',await page.locator('#main_nav a[data-value="Reports"]').count()===0&&await page.locator('.cops-report-card').count()===2);
   await page.locator('#regenerate_reports').click();await page.waitForSelector('.cops-confirm-modal');
   await shot(page,theme,1440,'report-confirm');await page.locator('#cancel_action').click();await page.waitForSelector('.cops-confirm-modal',{state:'detached'});
   check(theme+' report cancellation dismisses existing confirmation',true);
   if(theme==='light') {
    await page.locator('#regenerate_reports').click();await page.waitForSelector('#confirm_action');await page.locator('#confirm_action').click();
    await page.waitForSelector('#reports_generation_status .is-running',{timeout:20000});
    check('actual Regenerate starts asynchronous existing worker',true);
    await shot(page,theme,1440,'report-running');
    await page.waitForFunction(()=>document.querySelector('#reports_generation_status .is-success,#reports_generation_status .is-error,#reports_generation_status .is-warning'),null,{timeout:320000});
    const status=await page.locator('#reports_generation_status').innerText();
    check('actual cached-snapshot report generation completes successfully',await page.locator('#reports_generation_status .is-success').count()===1,status);
   }
   const links=await page.locator('.cops-report-card-actions a').evaluateAll(a=>a.map(x=>({href:x.getAttribute('href'),download:x.getAttribute('download'),target:x.target,text:x.textContent.trim()})));
   check(theme+' all eight HTML/PDF open/download actions retained',links.length===8&&links.filter(x=>x.download!==null).length===4,JSON.stringify(links));
   for(const link of links.filter(x=>x.download!==null)) {
    const filename=path.basename(link.href),source=path.join(process.env.COPS_CACHE_DIR,'public-reports',filename);
    check(theme+'/'+filename+' source artifact published',fs.existsSync(source));
    if(fs.existsSync(source))await downloadExact(page,page.locator('.cops-report-card-actions a[download='+JSON.stringify(link.download)+']'),source,theme+'-'+filename);
   }
   const htmlLink=page.locator('.cops-report-card.is-datacenter a[target="_blank"][href$=".html"]');
   if(fs.existsSync(path.join(process.env.COPS_CACHE_DIR,'public-reports','COPS_Data_Center_Report_Latest.html'))) {
    const [popup]=await Promise.all([page.waitForEvent('popup'),htmlLink.click()]);await popup.waitForLoadState('domcontentloaded');
    check(theme+' Open HTML reaches generated report',popup.url().endsWith('COPS_Data_Center_Report_Latest.html')&&(await popup.locator('body').innerText()).length>1000);await popup.close();
   }
   for(const width of [1920,1440,768,390]) {await page.setViewportSize({width,height:width===1920?1080:width===768?1024:width===390?844:900});await shot(page,theme,width,'reports-published');}
   await page.setViewportSize({width:1440,height:900});
  }
 } catch(error) {check('actual documentation/report workflow completes',false,error.stack);}
 finally {
  if(context)await context.close();if(browser)await browser.close();
  check('zero whole-context JavaScript errors',errors.length===0,JSON.stringify(errors));
  check('all HTTP requests use loopback or exact cached source asset',requests.every(r=>!/^https?:/.test(r.url)||new URL(r.url).hostname==='127.0.0.1'||r.url===asset.url),JSON.stringify(requests.filter(r=>/^https?:/.test(r.url)&&new URL(r.url).hostname!=='127.0.0.1'&&r.url!==asset.url)));
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,captures,downloads,requests,cachedAssetResponses,asset,limits:['Native beforeprint verifies browser dispatch; an operating-system print dialog is not exercised.','Actual report generation uses only the fixture cached snapshot. No collector or production publisher runs.']},null,2));
  console.log('Documentation/Reports actual workflows: '+results.filter(x=>x.ok).length+'/'+results.length+' passed');process.exitCode=results.every(x=>x.ok)?0:1;
 }
})();
