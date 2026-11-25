// Keyboard/screen-reader contract for horizontally overflowing data tables.
const fs=require('fs'),path=require('path');
const {chromium}=require('playwright');
const configure=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||new URL(BASE).hostname!=='127.0.0.1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||''))throw Error('Private fixture required');
const OUT=path.join(RESULTS,'table-scroll-accessibility');fs.mkdirSync(OUT,{recursive:true});
const checks=[],errors=[];
function check(name,ok,detail){checks.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' '+JSON.stringify(detail):''));}
(async()=>{let browser;try{
 browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER,args:['--no-sandbox','--disable-dev-shm-usage']});
 const context=await browser.newContext({viewport:{width:390,height:844}});
 await configure(context,errors,'table-scroll',{token:TOKEN,appearance:'light'});
 const page=await context.newPage();page.setDefaultTimeout(30000);
 await page.goto(BASE+'/?tab=Config&admin=auth-audit',{waitUntil:'domcontentloaded'});
 await page.waitForSelector('.cops-admin-section[data-admin-section="auth-audit"] .dataTables_scrollBody table',{timeout:90000});
 // Fixture data is intentionally responsive; force one real rendered table
 // beyond its wrapper so the production overflow mechanism is measurable.
 const before=await page.evaluate(()=>{
   const wrap=document.querySelector('.cops-admin-section[data-admin-section="auth-audit"] .dataTables_scrollBody');
   const table=wrap&&wrap.querySelector('table');
   if(table)table.style.minWidth='1200px';
   return {scrollWidth:wrap.scrollWidth,clientWidth:wrap.clientWidth};
 });
 await page.waitForFunction(()=>{
   const wrap=document.querySelector('.cops-admin-section[data-admin-section="auth-audit"] .dataTables_scrollBody');
   return wrap&&wrap.getAttribute('tabindex')==='0'&&wrap.getAttribute('role')==='region'&&!!wrap.getAttribute('aria-label');
 },null,{timeout:5000});
 const attrs=await page.evaluate(()=>{
   const wrap=document.querySelector('.cops-admin-section[data-admin-section="auth-audit"] .dataTables_scrollBody');
   return {tabindex:wrap.getAttribute('tabindex'),role:wrap.getAttribute('role'),label:wrap.getAttribute('aria-label'),overflow:wrap.scrollWidth-wrap.clientWidth,beforeScroll:wrap.scrollLeft};
 });
 check('overflowing data table wrapper is a labelled focusable region',attrs.tabindex==='0'&&attrs.role==='region'&&/scrollable table region/i.test(attrs.label)&&attrs.overflow>100,{before,attrs});
 await page.locator('.cops-admin-section[data-admin-section="auth-audit"] .dataTables_scrollBody').focus();
 await page.keyboard.press('ArrowRight');
 await page.waitForTimeout(100);
 const scrolled=await page.evaluate(()=>document.querySelector('.cops-admin-section[data-admin-section="auth-audit"] .dataTables_scrollBody').scrollLeft);
 check('keyboard focus enables horizontal table scrolling',scrolled>0,{before:attrs.beforeScroll,after:scrolled});
 const outline=await page.evaluate(()=>{const e=document.querySelector('.cops-admin-section[data-admin-section="auth-audit"] .dataTables_scrollBody');const s=getComputedStyle(e);return {outline:s.outlineWidth,style:s.outlineStyle};});
 check('focused table region exposes a visible focus ring',parseFloat(outline.outline)>=2&&outline.style!=='none',outline);
 await page.screenshot({path:path.join(OUT,'table-scroll-focus.png')});
}catch(e){check('workflow completes',false,e.stack);}finally{
 check('zero browser errors',!errors.length,errors);
 fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({checks,errors},null,2));
 if(browser)await browser.close();
 process.exitCode=checks.every(c=>c.ok)?0:1;
}})();
