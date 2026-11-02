// Guarded actual-app proof of mobile full-table access and native VM keys.
const fs=require('fs'),path=require('path'),http=require('http');
const {spawnSync}=require('child_process');
const {chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const BASE=process.argv[2],TOKEN=process.argv[3],WORK=process.argv[5];
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Private loopback fixture required');
for(const k of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY','COPS_CONFIG_DIR'])if(!process.env[k]?.startsWith(WORK+'/'))throw Error('Private '+k+' required');
const OUT=path.join(process.argv[4],'mission-control-responsive-controls');fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],facts=[];
function check(name,ok,detail=''){results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));}
async function mainNav(page,value){
 if(await page.locator('.cops-nav-toggle').isVisible()){
  if(await page.locator('.cops-nav-menu').getAttribute('open')===null)await page.locator('.cops-nav-toggle').click();
  await page.locator('.cops-nav-menu-list [data-nav-value='+JSON.stringify(value)+']').click();
 }else await page.locator('#main_nav a[data-value='+JSON.stringify(value)+']').click();
 await page.waitForFunction(v=>document.querySelector('#main_nav li.active a')?.dataset.value===v,value);
}
async function adminNav(page,key){
 const direct=page.locator('.cops-admin-nav a[data-admin-section='+JSON.stringify(key)+']');
 if(await direct.isVisible())await direct.click();else{
  if(await page.locator('.cops-admin-nav-drawer').getAttribute('open')===null)await page.locator('.cops-admin-nav-toggle').click();
  await page.locator('.cops-admin-nav-drawer a[data-admin-section='+JSON.stringify(key)+']').click();
 }
}
async function closeModal(page){await page.keyboard.press('Escape');if(await page.locator('.modal.in').count())await page.locator('.modal.in [data-dismiss=modal]').first().click();await page.waitForSelector('.modal.in',{state:'detached'});}
async function screenshot(page,name){await page.screenshot({path:path.join(OUT,name+'.png'),fullPage:false});}
async function tableProof(page,mode,key,selector,expected,hideKey){
 await page.setViewportSize({width:1440,height:900});
 await mainNav(page,'Config');await page.waitForSelector('.cops-admin-root');await adminNav(page,key);
 await page.waitForFunction(sel=>{const el=document.querySelector(sel),mount=el?.querySelector('.cops-admin-table-mount');const ctl=mount&&window.CopsPagedTable?.lookup(mount);return ctl&&!ctl.loading&&ctl.rows?.length>0&&el.querySelector('[data-admin-view]');},selector,{timeout:45000});
 const wide=await page.evaluate(sel=>{
  const root=document.querySelector(sel),mount=root.querySelector('.cops-admin-table-mount'),ctl=window.CopsPagedTable.lookup(mount);window.__responsiveCtl=ctl;
  return{headers:[...root.querySelectorAll('.cops-paged-table thead th')].map(x=>x.textContent.trim().replace(/[↑↓↕]/g,'').trim()),keys:ctl.rows.map(r=>r.asset_id||r.hostname),actions:[...root.querySelectorAll('tbody tr:first-child button,tbody tr:first-child select,tbody tr:first-child input,tbody tr:first-child a.btn')].map(x=>({tag:x.tagName,input:x.dataset.copsInput||'',label:x.textContent.trim(),type:x.type||''}))};
 },selector);facts.push({mode,key,wide});
 check(mode+'/'+key+': every configured column retained',JSON.stringify(wide.headers)===JSON.stringify(expected),JSON.stringify(wide.headers));
 await page.setViewportSize({width:390,height:844});
 const state=await page.evaluate(sel=>{
  const root=document.querySelector(sel),ctl=window.CopsPagedTable.lookup(root.querySelector('.cops-admin-table-mount'));
  return{same:ctl===window.__responsiveCtl,view:root.querySelector('.cops-admin-table').dataset.view,wrap:getComputedStyle(root.querySelector('.cops-paged-wrap')).display,visibleHeaders:[...root.querySelectorAll('.cops-paged-table thead th')].filter(x=>getComputedStyle(x).display!=='none').length,bodyOverflow:document.body.scrollWidth-innerWidth};
 },selector);
 check(mode+'/'+key+': phone defaults to full table/all columns',state.same&&state.view==='table'&&state.wrap!=='none'&&state.visibleHeaders===expected.length,JSON.stringify(state));
 check(mode+'/'+key+': no document overflow',state.bodyOverflow<=1,JSON.stringify(state));
 const toolbar=await page.locator(selector+' .cops-table-view').evaluate(el=>({buttons:[...el.querySelectorAll('button')].map(button=>{const r=button.getBoundingClientRect();return{label:button.textContent.trim(),left:r.left,right:r.right,overflow:button.scrollWidth-button.clientWidth,pressed:button.getAttribute('aria-pressed'),shadow:getComputedStyle(button).boxShadow};})}));
 facts.push({mode,key,toolbar});
 check(mode+'/'+key+': complete view labels fit phone toolbar',toolbar.buttons.every(button=>button.left>=0&&button.right<=391&&button.overflow<=1),JSON.stringify(toolbar));
 check(mode+'/'+key+': pressed table view has a visible marker',toolbar.buttons.find(button=>button.pressed==='true').shadow!==toolbar.buttons.find(button=>button.pressed==='false').shadow,JSON.stringify(toolbar));
 const root=page.locator(selector),menu=root.locator('.cops-table-cols');await menu.locator('summary').click();
 const cb=menu.locator('input[data-col='+JSON.stringify(hideKey)+']');
 const correctedBounds=await menu.locator('.cops-table-tool-menu').boundingBox();
 facts.push({mode,key,columnsPopup:correctedBounds});
 check(mode+'/'+key+': Columns popup stays inside phone',correctedBounds.x>=0&&correctedBounds.x+correctedBounds.width<=391,JSON.stringify(correctedBounds));
 await screenshot(page,mode+'-'+key+'-columns-popup-390');
 await cb.uncheck();
 const hidden=await root.locator('.cops-paged-table thead th.cops-col-off').count();check(mode+'/'+key+': user column preference can hide a column',hidden===1);
 await menu.locator('summary').click();
 await root.locator('[data-admin-view=cards]').click();
 check(mode+'/'+key+': Summary cards remain available',await root.locator('.cops-card-list').isVisible()&&await root.locator('.cops-table-view-hint').isVisible()&&await root.locator('[data-admin-view=cards]').getAttribute('aria-pressed')==='true');
 await screenshot(page,mode+'-'+key+'-summary-390');
 const card=root.locator('.cops-card').first();await card.click();await page.waitForSelector('.cops-table-sheet');await page.keyboard.press('Escape');
 check(mode+'/'+key+': existing summary sheet closes and returns focus',await page.locator('.cops-table-sheet').count()===0&&await card.evaluate(el=>el===document.activeElement));
 await root.locator('[data-admin-view=table]').click();
 const resumed=await page.evaluate(sel=>{const root=document.querySelector(sel);const ctl=window.CopsPagedTable.lookup(root.querySelector('.cops-admin-table-mount'));return{same:ctl===window.__responsiveCtl,keys:ctl.rows.map(r=>r.asset_id||r.hostname),hidden:root.querySelectorAll('thead th.cops-col-off').length,actions:[...root.querySelectorAll('tbody tr:first-child button,tbody tr:first-child select,tbody tr:first-child input,tbody tr:first-child a.btn')].map(x=>({tag:x.tagName,input:x.dataset.copsInput||'',label:x.textContent.trim(),type:x.type||''}))};},selector);
 check(mode+'/'+key+': toggles preserve controller, page rows, controls and column preference',resumed.same&&resumed.hidden===1&&JSON.stringify(resumed.keys)===JSON.stringify(wide.keys)&&JSON.stringify(resumed.actions)===JSON.stringify(wide.actions),JSON.stringify(resumed));
 await menu.locator('summary').click();await cb.check();await menu.locator('summary').click();
 check(mode+'/'+key+': user can restore all columns',await root.locator('thead th.cops-col-off').count()===0);
 const rowMenu=root.locator('tbody tr').filter({has:page.locator('.cops-row-menu')}).first().locator('.cops-row-menu > summary');
 if(await rowMenu.count()){
  await rowMenu.scrollIntoViewIfNeeded();await rowMenu.click();
  const list=root.locator('.cops-row-menu[open] [role=menuitem]');const labels=await list.allTextContents();
  check(mode+'/'+key+': original row menu controls are reachable on phone',labels.length>0&&await list.first().isVisible(),JSON.stringify(labels));
  await page.keyboard.press('Escape');
 }else check(mode+'/'+key+': row controls rendered',wide.actions.length>0,JSON.stringify(wide.actions));
 await screenshot(page,mode+'-'+key+'-full-table-390');
}
(async()=>{
 let browser,context,server,page;
 try{
  const port=Number(process.env.COPS_AGENT_PORT);if(!port||port===3835)throw Error('Private agent port required');
  server=http.createServer((req,res)=>{res.setHeader('Content-Type','application/json');if(req.method!=='GET'){res.writeHead(405);res.end('{}');return;}res.end(JSON.stringify({ok:true,node:'hv-mcp01',collected_at:new Date().toISOString(),cpu:{utilization_pct:12},memory:{used_pct:25}}));});
  await new Promise(resolve=>server.listen(port,'127.0.0.1',resolve));
  const seed=spawnSync('Rscript',['--vanilla','tests/ui/mission-control-virtualization-seed.R',WORK],{encoding:'utf8',env:process.env});if(seed.status!==0)throw Error('Guarded VM enrichment failed');console.log(seed.stdout);
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  context=await browser.newContext({viewport:{width:390,height:844}});await configureContext(context,errors,'responsive-controls',{token:TOKEN,appearance:'light'});await context.tracing.start({screenshots:true,snapshots:false});
  page=await context.newPage();page.setDefaultTimeout(25000);await page.goto(BASE,{waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-refresh-badge',{timeout:90000});
  for(const mode of ['light','dark']){
   if(await page.getAttribute('html','data-theme')!==mode){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};await page.waitForFunction(m=>document.documentElement.dataset.theme===m,mode);
   await tableProof(page,mode,'agents-fleet','[id$="fleet_api_table"]',['Node','Profile','Location','State','Agent','Installed','Release','Last Seen','Cluster','Slurm Name','SSH Host','Certificate','Update',''],'location');
   await tableProof(page,mode,'assets','#cfg_inventory_api_table',['','HOSTNAME','LOCATION','PROFILE','BMC IP','BMC USER','BMC Check','CLUSTER','Actions'],'bmc_user');
   await mainNav(page,'VMs');await page.waitForSelector('button.cops-vm-card');
   await page.evaluate(()=>{window.__responsiveSubmits=0;document.addEventListener('submit',()=>{window.__responsiveSubmits++;},true);});
   for(const [key,name] of [['Enter','vm-mcp01'],['Space','vm-mcp02']]){
    const button=page.locator('button.cops-vm-card').filter({hasText:name}).first();await button.focus();await page.keyboard.press(key);
    await page.waitForSelector('.modal.in .cops-node-hero, .modal.in .cops-drawer-head, .modal.in .cops-ds-drawer-head');
    const modalText=await page.locator('.modal.in').innerText();check(mode+': native VM '+key+' opens matching node',modalText.includes(name),name);await screenshot(page,mode+'-VM-'+key+'-390');await closeModal(page);
   }
   check(mode+': VM keys do not submit a form',await page.evaluate(()=>window.__responsiveSubmits)===0);
   if(mode==='dark'){await page.reload({waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-refresh-badge');check('Actual saved dark preference survives reload',await page.getAttribute('html','data-theme')==='dark');}
  }
 }catch(error){if(page)await page.screenshot({path:path.join(OUT,'failure-original-viewport.png'),fullPage:false}).catch(()=>{});check('Focused responsive workflow completes',false,error.stack||String(error));}
 finally{
  if(context){await context.tracing.stop({path:path.join(OUT,'workflow.zip')});await context.close();}if(browser)await browser.close();if(server)await new Promise(resolve=>server.close(resolve));
  check('Zero entire-context browser errors',errors.length===0,JSON.stringify(errors));
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,facts,scope:'Synthetic fixture; GET-only loopback mock; no operational mutation. Native view/column preferences only.'},null,2));
  console.log('Responsive controls: '+results.filter(r=>r.ok).length+'/'+results.length);process.exitCode=results.every(r=>r.ok)?0:1;
 }
})();
