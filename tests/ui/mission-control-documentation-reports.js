// Actual documentation exports/navigation/print and Config report lifecycle.
// Report generation reads only the sealed fixture snapshot; no collection runs.
const fs = require('fs'), path = require('path'), crypto = require('crypto'), zlib = require('zlib');
const {chromium} = require('playwright');
const {spawnSync} = require('child_process');
const configureContext = require('./mission-control-browser-context');
const [BASE, TOKEN, RESULTS, WORK] = process.argv.slice(2);
if (process.env.COPS_DEV_INSTANCE !== '1' || !/\/cops-ui-verify\.[^/]+$/.test(WORK||'') || new URL(BASE).hostname !== '127.0.0.1') throw Error('Private loopback fixture required');
for (const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_REPORTS_DIR','COPS_CACHE_DIR']) if (!process.env[key]?.startsWith(WORK + '/')) throw Error('Private ' + key + ' required');
if (!process.env.COPS_REPORT_PREWARM_LOCK?.startsWith(WORK + '/')) throw Error('Private report lock required');
const OUT = path.join(RESULTS, 'mission-control-documentation-reports');
fs.mkdirSync(OUT, {recursive:true});
const results = [], errors = [], captures = [], downloads = [], requests = [];
const cache = path.join(__dirname,'results','mission-control-preview-assets');
const asset = JSON.parse(fs.readFileSync(path.join(cache,'manifest.json'),'utf8'));
const assetBytes = fs.readFileSync(path.join(cache,asset.file));
let cachedAssetResponses = 0;
const mathCache=path.join(__dirname,'results','mission-control-mathjax-assets');
const mathManifest=JSON.parse(fs.readFileSync(path.join(mathCache,'manifest.json'),'utf8'));
const mathResponses=[],missingMathDependencies=[];
const darkPrintOnly=process.env.COPS_MCP_SURFACES==='dark-print';
for(const entry of mathManifest.files)if(crypto.createHash('sha256').update(fs.readFileSync(path.join(mathCache,entry.file))).digest('hex')!==entry.sha256)throw Error('Exact report script cache checksum mismatch');
const hash = b => crypto.createHash('sha256').update(b).digest('hex');
if (hash(assetBytes) !== asset.sha256) throw Error('Exact public asset checksum mismatch');
const check = (name, ok, detail='') => {results.push({name,ok:!!ok,detail}); console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
async function nav(page, value) {
  const previousConfig=value==='Config'?await page.$('#config_view > .cops-admin-root'):null;
  if (await page.locator('.cops-nav-toggle').isVisible()) {
    if (await page.locator('.cops-nav-menu').getAttribute('open') === null) await page.locator('.cops-nav-toggle').click();
    await page.locator('.cops-nav-menu-list [data-nav-value='+JSON.stringify(value)+']').click();
  } else await page.locator('#main_nav a[data-value='+JSON.stringify(value)+']').click();
  await page.waitForFunction(v=>document.querySelector('#main_nav li.active a')?.dataset.value===v,value);
  if(value==='Config')await page.waitForFunction(previous=>{const root=document.querySelector('#config_view > .cops-admin-root');return root&&root!==previous&&!document.querySelector('#config_view.recalculating');},previousConfig);
  if(previousConfig)await previousConfig.dispose();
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
  if(darkPrintOnly){
   browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
   context=await browser.newContext({viewport:{width:1440,height:900}});
   await configureContext(context,errors,'documentation-dark-native-print',{token:TOKEN,appearance:'dark'});
   context.on('request',r=>requests.push({method:r.method(),url:r.url()}));
   const page=await context.newPage();
   await page.goto(BASE+'/?tab=Documentation',{waitUntil:'domcontentloaded'});
   await page.waitForSelector('#docs_reader .cops-doc-reader',{timeout:90000});
   check('fresh browser starts in actual dark appearance',await page.getAttribute('html','data-theme')==='dark');
   await page.evaluate(()=>{
    window.__copsNativePrintProof={calls:0,before:0,after:0};
    const nativePrint=window.print;
    window.print=function(){window.__copsNativePrintProof.calls++;return Reflect.apply(nativePrint,window,[]);};
    addEventListener('beforeprint',()=>window.__copsNativePrintProof.before++);
    addEventListener('afterprint',()=>window.__copsNativePrintProof.after++);
   });
   await page.locator('#docs_print').click();
   await page.waitForFunction(()=>window.__copsNativePrintProof.before>0,null,{timeout:5000}).catch(()=>{});
   const dispatch=await page.evaluate(()=>window.__copsNativePrintProof);
   check('dark native button reaches existing docs.js and actual window.print',dispatch.calls===1,JSON.stringify(dispatch));
   check('fresh dark native print emits real beforeprint',dispatch.before>0,JSON.stringify(dispatch));
   await page.emulateMedia({media:'print'});
   const style=await page.locator('.cops-doc-markdown h1').first().evaluate(el=>({visibility:getComputedStyle(el).visibility,color:getComputedStyle(el).color}));
   check('dark native article print remains visible and legible',style.visibility==='visible'&&['rgb(0, 0, 0)','rgb(17, 17, 17)'].includes(style.color),JSON.stringify(style));
   await shot(page,'dark',1440,'documentation-native-print');
   return;
  }
  const generation=spawnSync(path.join(process.env.COPS_APP_DIR,'bin','cops-report-prewarm'),[],{cwd:process.env.COPS_APP_DIR,encoding:'utf8',timeout:240000,maxBuffer:8*1024*1024});
  fs.writeFileSync(path.join(OUT,'prewarm.stdout.log'),generation.stdout||'');fs.writeFileSync(path.join(OUT,'prewarm.stderr.log'),generation.stderr||'');
  fs.writeFileSync(path.join(OUT,'prewarm.json'),JSON.stringify({status:generation.status,signal:generation.signal,error:generation.error?.message||null,lock:process.env.COPS_REPORT_PREWARM_LOCK},null,2));
  check('existing report publisher generates actual private cached-snapshot artifacts',generation.status===0,JSON.stringify({status:generation.status,signal:generation.signal,error:generation.error?.message||null}));
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  context=await browser.newContext({viewport:{width:1440,height:900},acceptDownloads:true});
  await configureContext(context,errors,'documentation-reports',{token:TOKEN,appearance:'light'});
  await context.route(asset.url,route=>{cachedAssetResponses++;return route.fulfill({status:200,contentType:'image/png',body:assetBytes});});
  await context.route('https://mathjax.rstudio.com/**',route=>{
   const requested=new URL(route.request().url());
   const entry=mathManifest.files.find(x=>[x.url,x.resolved_url].some(u=>new URL(u).pathname===requested.pathname));
   if(!entry){missingMathDependencies.push(requested.href);return route.abort();}
   mathResponses.push({url:requested.href,sha256:entry.sha256});
   return route.fulfill({status:200,contentType:entry.content_type,body:fs.readFileSync(path.join(mathCache,entry.file))});
  });
  context.on('request',r=>requests.push({method:r.method(),url:r.url()}));
  const page=await context.newPage();
  await page.goto(BASE+'/?tab=Documentation',{waitUntil:'domcontentloaded'});
  await page.waitForSelector('#docs_reader .cops-doc-reader',{timeout:90000});
  for(const theme of ['light','dark']) {
   if(await page.getAttribute('html','data-theme')!==theme){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};
   if(theme==='dark'){
    await page.reload({waitUntil:'domcontentloaded'});
    // The preceding iteration ends on Config/Reports. Wait for that restored
    // server-rendered view, not just the static navbar before Shiny binds it.
    await page.waitForSelector('#config_view .cops-reports-page',{timeout:90000});
    await page.waitForFunction(()=>window.Shiny?.shinyapp?.$socket?.readyState===1&&document.querySelector('#main_nav li.active a')?.dataset.value==='Config');
    check('dark appearance survives a fresh document before independent print dispatch',await page.getAttribute('html','data-theme')==='dark');
   }
   await nav(page,'Racks');await page.waitForSelector('#rack_view .cops-rack-key-current');
   const csv=fs.readFileSync(process.env.COPS_RACKS,'utf8').trim().split(/\r?\n/).map(line=>line.split(',').map(v=>v.replace(/^"|"$/g,'')));
   const rackIndex=csv[0].indexOf('KH'),rackNames=[...new Set(csv.slice(1).map(row=>row[rackIndex]).filter(Boolean))];
   check(theme+' rack PDF expectations come from canonical fixture CSV',rackIndex>=0&&rackNames.length>0,JSON.stringify(rackNames));
   for(const id of ['rack_pdf_btn','rack_bw_pdf_btn']) {
    // The downloads live in the Export <details> menu — open it like a user
    // would before clicking the item (closed menus keep items hidden).
    await page.locator('details.cops-menu:has(#'+id+') > summary').click();
    const [item]=await Promise.all([page.waitForEvent('download',{timeout:45000}),page.locator('#'+id).click()]);
    const dest=path.join(OUT,'downloads',theme+'-'+item.suggestedFilename());fs.mkdirSync(path.dirname(dest),{recursive:true});await item.saveAs(dest);
    const bytes=fs.readFileSync(dest),raw=bytes.toString('latin1'),streams=[];
    for(const match of raw.matchAll(/stream\r?\n([\s\S]*?)endstream/g)) {try{streams.push(zlib.inflateSync(Buffer.from(match[1],'latin1')).toString('latin1'));}catch{streams.push(match[1]);}}
    const content=streams.join('\n');
    const fact={label:theme+'-'+id,filename:item.suggestedFilename(),bytes:bytes.length,sha256:hash(bytes),rackNames,presentRackNames:rackNames.filter(name=>content.includes(name))};downloads.push(fact);
    check(theme+'/'+id+' native export downloads a complete PDF',raw.startsWith('%PDF-')&&raw.trimEnd().endsWith('%%EOF')&&bytes.length>1000,JSON.stringify(fact));
    check(theme+'/'+id+' exported pages retain every canonical rack label',rackNames.every(name=>content.includes(name)),JSON.stringify(fact));
   }
   await nav(page,'Documentation');
   await page.locator('#docs_navigation [data-doc-id="user-guide"]').click();
   await page.waitForFunction(()=>document.querySelector('.cops-doc-reader')?.dataset.docPath==='docs/user-guide.md');
   await downloadExact(page,page.locator('#docs_download'),path.join(process.env.COPS_APP_DIR,'docs/user-guide.md'),theme+'-guide');
   const anchor=page.locator('.cops-doc-toc a').first();
   const href=await anchor.getAttribute('href');await anchor.click();await page.waitForTimeout(450);
   check(theme+' existing contents link reaches matching section',await page.evaluate(h=>!!document.querySelector(h)&&location.hash===h,href),href);
   await page.evaluate(()=>{window.__copsPrintEvents=0;addEventListener('beforeprint',()=>window.__copsPrintEvents++);});
   await page.locator('#docs_print').click();
   await page.waitForFunction(()=>window.__copsPrintEvents>0,null,{timeout:3000}).catch(()=>{});
   check(theme+' Print reaches native browser beforeprint event',await page.evaluate(()=>window.__copsPrintEvents>0));
   await page.emulateMedia({media:'print'});
   const printStyle=await page.locator('.cops-doc-markdown h1').first().evaluate(el=>({visibility:getComputedStyle(el).visibility,color:getComputedStyle(el).color}));
   check(theme+' printed article and heading remain visible and legible',printStyle.visibility==='visible'&&['rgb(0, 0, 0)','rgb(17, 17, 17)'].includes(printStyle.color),JSON.stringify(printStyle));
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
   // The prior real confirmation run proved a locked processx-object backend error.
   // Its failure remains in the ledger; this run verifies the existing publisher and downloads independently.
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
    await popup.waitForLoadState('networkidle');
    // The report contains no math: it must be fully self-contained.  No
    // remote script/style/image may load other than the checksummed CWRU
    // logo (served from the exact cache), no MathJax object may appear and
    // the math-domain route must never fire.
    check(theme+' generated HTML is self-contained beyond the exact cached logo',await popup.evaluate(allowed=>[...document.querySelectorAll('script[src],link[href],img[src]')].every(el=>{const u=el.src||el.href||'';return!/^https?:/.test(u)||u===allowed;})&&!window.MathJax,asset.url)&&!missingMathDependencies.length);
    check(theme+' Open HTML reaches generated report',popup.url().endsWith('COPS_Data_Center_Report_Latest.html')&&(await popup.locator('body').innerText()).length>1000);await popup.close();
   }
   for(const width of [1920,1440,768,390]) {await page.setViewportSize({width,height:width===1920?1080:width===768?1024:width===390?844:900});await shot(page,theme,width,'reports-published');}
   await page.setViewportSize({width:1440,height:900});
  }
 } catch(error) {check('actual documentation/report workflow completes',false,error.stack);}
 finally {
  if(context)await context.close();if(browser)await browser.close();
  check('zero whole-context JavaScript errors',errors.length===0,JSON.stringify(errors));
  check('all HTTP requests use loopback or exact cached source dependencies',requests.every(r=>!/^https?:/.test(r.url)||new URL(r.url).hostname==='127.0.0.1'||r.url===asset.url||mathResponses.some(x=>x.url===r.url)),JSON.stringify(requests.filter(r=>/^https?:/.test(r.url)&&new URL(r.url).hostname!=='127.0.0.1'&&r.url!==asset.url&&!mathResponses.some(x=>x.url===r.url))));
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({mode:darkPrintOnly?'fresh-dark-print':'documentation-reports',results,errors,captures,downloads,requests,cachedAssetResponses,asset,mathManifest,mathResponses,missingMathDependencies,limits:['Native beforeprint verifies browser dispatch; an operating-system print dialog is not exercised.',darkPrintOnly?'This focused run does not invoke the report publisher or downloads.':'Actual report generation uses only the fixture cached snapshot. No collector or production publisher runs.','Interactive Regenerate Reports remains FAIL: prior documentation-reports-final-01 confirmation raised cannot add bindings to a locked environment in unchanged do_report_regen. Publisher/download checks do not verify that broken observer.']},null,2));
  console.log('Documentation/Reports actual workflows: '+results.filter(x=>x.ok).length+'/'+results.length+' passed');process.exitCode=results.every(x=>x.ok)?0:1;
 }
})();
