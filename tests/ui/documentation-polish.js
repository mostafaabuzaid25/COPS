// Real reader navigation/print regressions. All requests use the isolated harness.
const fs = require('fs'), path = require('path');
const {chromium} = require('playwright');
const configureContext = require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK] = process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE !== '1' || !/\/cops-ui-verify\.[^/]+$/.test(WORK||'') || new URL(BASE).hostname !== '127.0.0.1') throw Error('Private fixture required');
const OUT=path.join(RESULTS,'documentation-polish');fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[];
function check(name,ok,detail=''){results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+' '+detail);}
async function loaded(page){await page.waitForSelector('#public-doc-article .cops-public-article');await page.waitForFunction(()=>!document.getElementById('public-doc-article').classList.contains('cops-public-docs-loading'));}
(async()=>{let browser,app,pub;
try{
 browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER,args:['--no-sandbox','--disable-dev-shm-usage']});
 pub=await browser.newContext({viewport:{width:1440,height:1000},reducedMotion:'reduce'});
 pub.on('weberror',e=>errors.push(e.error().message));
 pub.on('console',m=>{if(m.type()==='error')errors.push(m.text());});
 const p=await pub.newPage();
 for(const theme of ['light','dark']){
  await p.goto(BASE+'/documentation/?doc=architecture#evidence-providers');await loaded(p);
  if(await p.getAttribute('html','data-theme')!==theme)await p.locator('#cops-theme-toggle').click();
  await p.waitForTimeout(350);
  const anchor=await p.locator('#evidence-providers').evaluate(e=>({top:e.getBoundingClientRect().top,hash:location.hash,header:document.querySelector('.cops-public-header').getBoundingClientRect().bottom}));
  check(theme+' direct section link retains fragment and scrolls below header',anchor.hash==='#evidence-providers'&&anchor.top>=anchor.header&&anchor.top<1000,JSON.stringify(anchor));
  await p.locator('#public-doc-nav [data-doc-id="inventory-canonical"]').click();await loaded(p);await p.waitForTimeout(400);
  const geometry=await p.evaluate(()=>({sidebar:document.querySelector('.cops-docs-sidebar').getBoundingClientRect().top,reader:document.querySelector('#public-doc-content').getBoundingClientRect().top,header:document.querySelector('.cops-public-header').getBoundingClientRect().bottom,focused:document.activeElement.id}));
  check(theme+' sidebar stays below fixed header',geometry.sidebar>=geometry.header,JSON.stringify(geometry));
  check(theme+' selected article starts below header',geometry.reader>=geometry.header,JSON.stringify(geometry));
  check(theme+' navigation moves focus into article',geometry.focused==='public-doc-content',JSON.stringify(geometry));
  await p.emulateMedia({media:'print'});
  const printed=await p.locator('.cops-doc-markdown').evaluate(e=>({visible:getComputedStyle(e).visibility==='visible'&&[...e.querySelectorAll('h1,h2,p,pre,table')].every(n=>getComputedStyle(n).visibility==='visible'),text:getComputedStyle(e.querySelector('h1')).color,bg:getComputedStyle(e).backgroundColor}));
  check(theme+' public print exposes the article',printed.visible,JSON.stringify(printed));
  check(theme+' public print heading uses dark ink',printed.text==='rgb(17, 17, 17)',JSON.stringify(printed));
  await p.screenshot({path:path.join(OUT,'public-print-'+theme+'.png')});await p.emulateMedia({media:'screen'});
  await p.setViewportSize({width:390,height:844});
  await p.locator('#public-doc-nav [data-doc-id="ai-service"]').click();await loaded(p);await p.waitForTimeout(350);
  const narrow=await p.evaluate(()=>({overflow:Math.max(document.body.scrollWidth,document.documentElement.scrollWidth)-innerWidth,reader:document.querySelector('#public-doc-content').getBoundingClientRect().top,header:document.querySelector('.cops-public-header').getBoundingClientRect().bottom}));
  check(theme+' phone article avoids header and overflow',narrow.overflow<=1&&narrow.reader>=narrow.header,JSON.stringify(narrow));
  await p.screenshot({path:path.join(OUT,'public-phone-'+theme+'.png')});await p.setViewportSize({width:1440,height:1000});
 }
 await p.goto(BASE+'/documentation/?doc=architecture#evidence-providers');await loaded(p);
 await p.locator('#public-doc-nav [data-doc-id="inventory-canonical"]').click();await loaded(p);
 await p.goBack();await loaded(p);await p.waitForTimeout(350);
 check('history restores article section',new URL(p.url()).searchParams.get('doc')==='architecture'&&new URL(p.url()).hash==='#evidence-providers',p.url());
 app=await browser.newContext({viewport:{width:1440,height:1000},reducedMotion:'reduce'});
 await configureContext(app,errors,'app',{token:TOKEN,appearance:'dark'});
 const a=await app.newPage();await a.goto(BASE+'/?tab=Documentation');await a.waitForSelector('#docs_reader .cops-doc-reader',{timeout:90000});
 await a.locator('#docs_navigation [data-doc-id="architecture"]').click();
 await a.waitForFunction(()=>document.querySelector('#docs_reader .cops-doc-reader').dataset.docPath==='docs/architecture.md');await a.waitForTimeout(350);
 const appFocus=await a.evaluate(()=>({focused:document.activeElement.className,tabindex:document.querySelector('.cops-doc-reader').getAttribute('tabindex')}));
 check('authenticated guide selection focuses its reader',String(appFocus.focused).includes('cops-doc-reader'),JSON.stringify(appFocus));
 await a.emulateMedia({media:'print'});
 check('dark authenticated print headings use dark ink',await a.locator('#docs_reader h1').evaluate(e=>getComputedStyle(e).color==='rgb(17, 17, 17)'));
 await a.screenshot({path:path.join(OUT,'app-dark-print.png')});
}catch(e){check('workflow completes',false,e.stack);}finally{
 if(app)await app.close();if(pub)await pub.close();if(browser)await browser.close();
 check('zero browser errors',errors.length===0,JSON.stringify(errors));
 fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors},null,2));
 console.log('Documentation polish: '+results.filter(r=>r.ok).length+'/'+results.length+' passed');process.exitCode=results.every(r=>r.ok)?0:1;
}})();
