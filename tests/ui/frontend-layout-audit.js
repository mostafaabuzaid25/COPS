// Read-only, private-fixture layout audit. No infrastructure actions.
const fs = require('fs'), path = require('path');
const {chromium} = require('playwright');
const configureContext = require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK] = process.argv.slice(2);
if (process.env.COPS_DEV_INSTANCE !== '1' || new URL(BASE).hostname !== '127.0.0.1' || !/\/cops-ui-verify\.[^/]+$/.test(WORK || '')) throw Error('Private fixture required');
const out = path.join(RESULTS,'frontend-layout-audit'); fs.mkdirSync(out,{recursive:true});
const checks=[],errors=[],surfaces=[];
function check(name,ok,detail) { checks.push({name,ok:!!ok,detail}); console.log((ok?'PASS ':'FAIL ')+name+(detail?' '+JSON.stringify(detail):'')); }
async function reveal(link) {
 const groups=link.locator('xpath=ancestor::details');
 for(let i=0;i<await groups.count();i++) {
  const group=groups.nth(i);
  if(await group.getAttribute('open')===null)await group.locator(':scope > summary').click();
 }
}
async function nav(page,value) {
 if (await page.locator('.cops-nav-toggle').isVisible()) {
  if (await page.locator('.cops-nav-menu').getAttribute('open')===null) await page.locator('.cops-nav-toggle').click();
  await page.locator('.cops-nav-menu-list [data-nav-value='+JSON.stringify(value)+']').click();
 } else await page.locator('#main_nav a[data-value='+JSON.stringify(value)+']').first().click();
 await page.waitForFunction(v=>document.querySelector('#main_nav li.active a')?.dataset.value===v,value);
 await page.waitForFunction(()=>{const root=document.querySelector('#cops-main .tab-content > .tab-pane.active');return root&&!Array.from(root.querySelectorAll('.cops-tab-loading')).some(e=>e.getClientRects().length);});
 await page.waitForTimeout(500);
}
(async()=>{
 const browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER,args:['--no-sandbox','--disable-dev-shm-usage']});
 try {
  const context=await browser.newContext({viewport:{width:1440,height:900}});
  await configureContext(context,errors,'frontend',{token:TOKEN,appearance:'light'});
  const page=await context.newPage(); page.setDefaultTimeout(30000);
  await page.goto(BASE+'/?tab=Config&admin=agents-fleet',{waitUntil:'domcontentloaded'});
  await page.waitForSelector('.cops-agent-filters-adv',{timeout:90000});
  for (const theme of ['light','dark']) {
   if(await page.getAttribute('html','data-theme')!==theme) {
    await page.locator('#cops-account-menu > summary').click(); await page.locator('#cops-theme-toggle').click();
    await page.waitForFunction(v=>document.documentElement.dataset.theme===v,theme);
   }
   await nav(page,'Config');
   const fleetLink=page.locator('.cops-admin-nav [data-admin-section="agents-fleet"]');
   await reveal(fleetLink); await fleetLink.click();
   await page.waitForFunction(()=>{
    const mount=document.querySelector('#agent_mgmt-fleet_api_table .cops-admin-table-mount');
    const ctl=mount&&window.CopsPagedTable?.lookup(mount);
    return ctl&&!ctl.loading&&ctl.rows?.length>0;
   },null,{timeout:90000});
   const disclosure=page.locator('.cops-agent-filters-adv');
   if(await disclosure.getAttribute('open')===null) await disclosure.locator('summary').click();
   for(const width of [1920,1440,768,390]) {
    await page.setViewportSize({width,height:900});
    if(await disclosure.getAttribute('open')===null)await disclosure.locator('summary').click();
    await page.waitForTimeout(100);
    const bounds=await page.evaluate(()=>{
     const box=e=>{const r=e.getBoundingClientRect();return {x:r.x,y:r.y,w:r.width,right:r.right};};
     const filters=[...document.querySelectorAll('.cops-agent-filters-fields > div')].map(box);
     const search=document.querySelector('.cops-agent-fleet-search');
     return {filters,search:box(search),input:box(search.querySelector('input')),overflow:document.documentElement.scrollWidth-innerWidth};
    });
    check(theme+'/'+width+': filters fit viewport',bounds.filters.length===3&&bounds.filters.every(r=>r.x>=0&&r.right<=width+1),bounds);
    check(theme+'/'+width+': search fills allocated width',Math.abs(bounds.search.w-bounds.input.w)<2,bounds);
    check(theme+'/'+width+': no page overflow',bounds.overflow<=1,bounds.overflow);
    if(width>=1440)check(theme+'/'+width+': filters share a row',Math.max(...bounds.filters.map(r=>r.y))-Math.min(...bounds.filters.map(r=>r.y))<2);
    await page.screenshot({path:path.join(out,theme+'-fleet-'+width+'.png')});
   }
   await page.setViewportSize({width:1440,height:900});
   await disclosure.locator('summary').focus(); await page.keyboard.press('Enter');
   check(theme+': keyboard collapses filters',await disclosure.getAttribute('open')===null);
   check(theme+': collapsed selects stay mounted',await page.locator('#agent_mgmt-fleet_state').count()===1);
   await page.keyboard.press('Enter');
   const request=page.waitForRequest(r=>r.url().includes('/api/v1/')&&new URL(r.url()).searchParams.get('state')==='Healthy').catch(error=>({error:error.message}));
   await page.locator('#agent_mgmt-fleet_state + .selectize-control .selectize-input').click();
   await page.locator('.selectize-dropdown:visible [data-value="Healthy"]').click();
   const filtered=await request;
   check(theme+': status filter reaches API',!filtered.error,filtered.error);
   await page.locator('#agent_mgmt-fleet_state + .selectize-control .selectize-input').click();
   await page.locator('.selectize-dropdown:visible .option').filter({hasText:/^All$/}).click();
   const sections=await page.locator('.cops-admin-nav [data-admin-section]').evaluateAll(es=>[...new Set(es.map(e=>e.dataset.adminSection))]);
   for(const section of sections) {
    await page.evaluate(()=>window.CopsPending?.clear());
    const link=page.locator('.cops-admin-nav [data-admin-section='+JSON.stringify(section)+']').first();
    // Open native navigation groups through their real summary controls.
    await reveal(link);
    await link.click();
    await page.waitForSelector('.cops-admin-section[data-admin-section='+JSON.stringify(section)+']');
    await page.waitForTimeout(250);
    const state=await page.evaluate(()=>({overflow:document.documentElement.scrollWidth-innerWidth,errors:[...document.querySelectorAll('.cops-admin-section .shiny-output-error')].filter(e=>e.getClientRects().length).map(e=>e.innerText)}));
    surfaces.push({theme,surface:'Config/'+section,...state});
    check(theme+'/Config/'+section+': rendered without output errors',!state.errors.length,state);
    await page.screenshot({path:path.join(out,theme+'-admin-'+section+'.png')});
   }
   for(const value of ['Racks','VMs','Slurm','Workloads','Hardware Issues','Network Topology','Jobs','Documentation','Config']) {
    await page.evaluate(()=>window.CopsPending?.clear()); await nav(page,value);
    for(const width of [1440,390]) {
     await page.setViewportSize({width,height:900});
     const state=await page.evaluate(()=>({overflow:document.documentElement.scrollWidth-innerWidth,errors:[...document.querySelectorAll('#cops-main > .tab-content > .tab-pane.active .shiny-output-error')].filter(e=>e.getClientRects().length).map(e=>e.innerText)}));
     surfaces.push({theme,surface:value,width,...state});
     check(theme+'/'+value+'/'+width+': no page overflow or output errors',state.overflow<=1&&!state.errors.length,state);
     await page.screenshot({path:path.join(out,theme+'-'+value.replace(/\W/g,'-')+'-'+width+'.png')});
    }
    await page.setViewportSize({width:1440,height:900});
   }
  }
 } catch(error) {check('audit completed',false,error.stack);} finally {
  check('zero browser errors',errors.length===0,errors);
  fs.writeFileSync(path.join(out,'results.json'),JSON.stringify({checks,errors,surfaces},null,2));
  await browser.close();
 }
 process.exitCode=checks.some(c=>!c.ok)?1:0;
})();
