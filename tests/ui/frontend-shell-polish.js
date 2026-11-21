// Actual Shiny fixture: compact navigation state, focus and viewport geometry.
const fs=require('fs'),path=require('path');
const {chromium}=require('playwright');
const configure=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||new URL(BASE).hostname!=='127.0.0.1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||''))throw Error('Private fixture required');
const OUT=path.join(RESULTS,'frontend-shell-polish');fs.mkdirSync(OUT,{recursive:true});
const checks=[],errors=[];let browser,context,page;
function check(name,ok,detail){checks.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' '+JSON.stringify(detail):''));}
async function current(value){
 await page.waitForFunction(v=>document.querySelector('#main_nav li.active a')?.dataset.value===v,value);
 await page.waitForTimeout(150);
 const state=await page.locator('.cops-nav-menu').evaluate(menu=>({active:[...menu.querySelectorAll('a.is-active')].map(a=>a.dataset.navValue),aria:[...menu.querySelectorAll('a[aria-current="page"]')].map(a=>a.dataset.navValue),label:menu.querySelector('summary').textContent.trim(),focused:document.activeElement===menu.querySelector('summary')}));
 check(value+' compact navigation has exactly one current marker',JSON.stringify(state.active)===JSON.stringify([value])&&JSON.stringify(state.aria)===JSON.stringify([value]),state);
 return state;
}
(async()=>{try{
 browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER,args:['--no-sandbox','--disable-dev-shm-usage']});
 context=await browser.newContext({viewport:{width:390,height:844}});await configure(context,errors,'shell',{token:TOKEN,appearance:'light'});
 page=await context.newPage();page.setDefaultTimeout(30000);await page.goto(BASE+'/?tab=Documentation',{waitUntil:'domcontentloaded'});await page.waitForSelector('#docs_reader .cops-doc-reader',{timeout:90000});
 for(const theme of ['light','dark']){
  if(await page.getAttribute('html','data-theme')!==theme){await page.locator('#cops-account-menu > summary').click();await page.locator('#cops-theme-toggle').click();}
  await current('Documentation');
  await page.waitForSelector('#docs_reader .cops-doc-reader',{timeout:90000});
  check(theme+' compact summary names the current workspace',(await page.locator('.cops-nav-toggle').textContent()).includes('Documentation'));
  for(const width of [390,690]){
   await page.setViewportSize({width,height:844});await page.evaluate(()=>window.scrollTo(0,500));await page.waitForTimeout(100);
   const geo=await page.evaluate(()=>({nav:document.querySelector('.cops-nav-menu').getBoundingClientRect().top,header:document.querySelector('.cops-appbar').getBoundingClientRect().bottom,overflow:document.documentElement.scrollWidth-innerWidth}));
   check(theme+'/'+width+' compact nav occupies viewport top after header scrolls away',Math.abs(geo.nav)<2&&geo.header<=0&&geo.overflow<=1,geo);
   await page.screenshot({path:path.join(OUT,theme+'-'+width+'-scrolled.png')});
  }
  await page.setViewportSize({width:390,height:480});await page.evaluate(()=>window.scrollTo(0,0));await page.locator('.cops-nav-toggle').click();await page.waitForTimeout(100);
  const menu=page.locator('.cops-nav-menu-list');const geometry=await menu.evaluate(el=>({top:el.getBoundingClientRect().top,bottom:el.getBoundingClientRect().bottom,viewport:innerHeight,overflow:getComputedStyle(el).overflowY,scroll:el.scrollHeight,client:el.clientHeight}));
  check(theme+' short-screen menu scrolls within viewport',geometry.bottom<=geometry.viewport+1&&['auto','scroll'].includes(geometry.overflow),geometry);
  const jobs=page.locator('.cops-nav-menu-list [data-nav-value="Jobs"]');await jobs.focus();await page.keyboard.press('Enter');
  const state=await current('Jobs');check(theme+' keyboard selection returns focus to visible menu trigger',state.focused);
  await page.goBack();await current('Documentation');
  await page.locator('.cops-nav-toggle').click();await page.keyboard.press('ArrowDown');await page.keyboard.press('Escape');
  check(theme+' Escape closes menu and restores focus',await page.locator('.cops-nav-menu').getAttribute('open')===null&&await page.locator('.cops-nav-toggle').evaluate(e=>e===document.activeElement));
  await page.setViewportSize({width:1440,height:900});await page.locator('#main_nav [data-value="Jobs"]').click();await current('Jobs');
  await page.locator('#main_nav [data-value="Documentation"]').click();await current('Documentation');
  check(theme+' desktop tabs retain existing navigation',await page.locator('#main_nav').isVisible()&&!await page.locator('.cops-nav-menu').isVisible());
  await page.locator('#main_nav [data-value="Racks"]').click();
  await page.waitForSelector('#racks_kpis .cops-summary-strip');
  for(const width of [1440,390]){
   await page.setViewportSize({width,height:900});
   const summary=await page.locator('#racks_kpis').evaluate(el=>{const strip=el.querySelector('.cops-summary-strip'),detail=el.querySelector('details');return{width:el.clientWidth,strip:strip.getBoundingClientRect().width,detail:detail.getBoundingClientRect().width,height:detail.getBoundingClientRect().height,cards:strip.querySelectorAll('.cops-ds-kpi').length};});
   check(theme+'/'+width+' rack summary and collapsed telemetry span the workspace',Math.abs(summary.width-summary.strip)<2&&Math.abs(summary.width-summary.detail)<2&&summary.cards===4&&summary.height<90,summary);
   const bounds=await page.locator('.cops-racks-workspace').evaluate(el=>[...el.children].map(n=>({name:n.className,left:n.getBoundingClientRect().left,right:n.getBoundingClientRect().right})));
   check(theme+'/'+width+' rack header, summaries and toolbar are not clipped',bounds.every(b=>b.left>=0&&b.right<=width),bounds);
   await page.locator('.cops-racks-telemetry > summary').click();
   check(theme+'/'+width+' all eight detailed rack metrics remain accessible',await page.locator('.cops-racks-telemetry[open] .cops-ds-kpi:visible').count()===8);
   await page.locator('.cops-racks-telemetry > summary').click();
   await page.evaluate(()=>window.scrollTo(0,0));await page.screenshot({path:path.join(OUT,theme+'-'+width+'-racks.png')});
  }
  await page.locator('#rack_next').click();
  await page.waitForFunction(()=>[...document.querySelectorAll('.cops-rack-name')].some(e=>e.textContent.trim()==='KH05'));
  const aliasPower=await page.locator('.cops-rack-wrap').filter({has:page.locator('.cops-rack-name',{hasText:/^KH05$/})}).locator('.cops-rack-power-summary').innerText();
  check(theme+' next rack page preserves alias-resolved draw and coverage',/0\.31 kW/.test(aliasPower)&&/1\/4/.test(aliasPower),aliasPower);
  await page.locator('#rack_prev').click();
  await page.waitForFunction(()=>[...document.querySelectorAll('.cops-rack-name')].some(e=>e.textContent.trim()==='KH03'));
  check(theme+' previous rack page restores first-page racks',await page.locator('.cops-rack-name').filter({hasText:/^KH03$/}).count()===1);
  await page.setViewportSize({width:1440,height:900});await page.locator('#main_nav [data-value="Documentation"]').click();
  await page.waitForSelector('#docs_reader .cops-doc-reader',{timeout:90000});
  await page.setViewportSize({width:390,height:844});await page.evaluate(()=>window.scrollTo(0,0));
 }
 }catch(e){check('workflow completes',false,e.stack);}finally{check('zero browser errors',!errors.length,errors);if(context)await context.close();if(browser)await browser.close();fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({checks,errors},null,2));console.log('Shell polish: '+checks.filter(c=>c.ok).length+'/'+checks.length);process.exitCode=checks.every(c=>c.ok)?0:1;}})();
