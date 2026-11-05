// Fixture-only Inventory placement workflow. Run through bin/cops-ui-verify.
// All writes use existing visible UI/confirmation; no infrastructure action.
const fs=require('fs'), path=require('path'), {execFileSync}=require('child_process');
const {chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const BASE=process.argv[2],TOKEN=process.argv[3],WORK=process.argv[5];
const APPEARANCE=process.env.COPS_UI_APPEARANCE||'light';
if(!['light','dark'].includes(APPEARANCE))throw new Error('Fixture appearance must be light or dark');
const OTHER=APPEARANCE==='light'?'dark':'light';
const OUT=path.join(process.argv[4],'mission-control-inventory-edit-'+APPEARANCE);
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw new Error('Isolated localhost fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY','COPS_RACKS'])if(!process.env[key]?.startsWith(WORK+'/'))throw new Error('Fixture path required: '+key);
fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],evidence={};
function check(name,ok,detail=''){results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));}
function requireCheck(name,ok,detail=''){check(name,ok,detail);if(!ok)throw new Error(name+': '+detail);}
async function api(context,query){const response=await context.request.get(BASE.replace(/\/$/,'')+'/api/v1/'+query,{headers:{'X-COPS-Session':TOKEN}});if(response.status()!==200)throw new Error(query+' returned HTTP'+response.status());return response.json();}
async function inventory(context,query=''){const body=await api(context,'inventory?limit=100'+query);return Array.isArray(body.data)?body.data:body.data?.rows||[];}
async function nav(page,tab){await page.locator('#main_nav a[data-value='+JSON.stringify(tab)+']').click();await page.waitForFunction(value=>document.querySelector('#main_nav li.active a')?.dataset.value===value,tab);}
async function assets(page){
  await nav(page,'Config');await page.waitForSelector('.cops-admin-root',{timeout:30000});
  // The administration groups use native accordions. Follow the visible
  // desktop nav or mobile drawer, then expand outer disclosures first.
  const desktopNav=page.locator('.cops-admin-nav');
  const navigation=await desktopNav.isVisible()?desktopNav:page.locator('.cops-admin-nav-drawer');
  const link=navigation.locator('[data-admin-section="assets"]');
  for(const disclosure of await link.locator('xpath=ancestor::details').all()){
    if(!await disclosure.evaluate(element=>element.open))await disclosure.locator(':scope > summary').click();
  }
  const alreadyCurrent=await link.getAttribute('aria-current')==='page'&&
    await page.locator('.cops-admin-section[data-admin-section="assets"]').isVisible();
  if(!alreadyCurrent){
    const previous=await page.locator('.cops-admin-section').elementHandle();
    await link.click();
    if(previous)await page.waitForFunction(element=>!element.isConnected,previous,{timeout:30000});
  }
  await page.waitForSelector('.cops-admin-section[data-admin-section="assets"] #cfg_inv_search.shiny-bound-input',{timeout:30000});
  await inventoryReady(page);
}
const section='.cops-admin-section[data-admin-section="assets"]';
async function inventoryReady(page){
  await page.waitForFunction(selector=>{
    const root=document.querySelector(selector+' #cfg_inventory_api_table');
    const mount=root?.querySelector('.cops-admin-table-mount')||root;
    const controller=mount&&window.CopsPagedTable?.lookup(mount);
    return controller&&!controller.loading&&controller.rows?.length>0;
  },section,{timeout:30000});
}
async function findRow(page,placement=''){
  await inventoryReady(page);
  await page.locator(section+' .cops-admin-chip[data-preset="'+(placement==='not_placed'?'not_placed':'all')+'"]').click();
  // A real operator enters a query after the selected preset has loaded.
  // Keep that state explicit so aborted pre-mount requests cannot masquerade
  // as a settled search result in this placement-specific workflow.
  await inventoryReady(page);
  await page.locator(section+' #cfg_inv_search').fill('unr001');
  const row=page.locator(section+' #cfg_inventory_api_table tr[data-host="unr001"]');
  await row.waitFor({state:'visible',timeout:20000});
  // The row may already exist on the unfiltered page. Wait for the actual
  // debounced search response, rather than accepting that earlier row.
  const narrowed=await page.waitForFunction(selector=>document.querySelectorAll(selector+' tr[data-host]').length===1,section+' #cfg_inventory_api_table',{timeout:5000}).then(()=>true,()=>false);
  const state=await page.evaluate(selector=>({value:document.querySelector(selector+' #cfg_inv_search')?.value,hosts:[...document.querySelectorAll(selector+' #cfg_inventory_api_table tr[data-host]')].map(row=>row.dataset.host)}),section);
  check('Find asset query narrows the displayed page to the exact hostname ('+(placement||'all')+')',narrowed&&state.value==='unr001'&&state.hosts[0]==='unr001',JSON.stringify(state));
  // A filter failure remains a reported regression. The uniquely identified,
  // visible source row can still exercise the independent placement roundtrip.
  requireCheck('exact Inventory target remains unique and visible ('+(placement||'all')+')',await row.count()===1&&await row.isVisible());
  return row;
}
async function screenshot(page,name){await page.screenshot({path:path.join(OUT,name+'.png'),animations:'disabled',fullPage:true});}

(async()=>{
  let browser,context,page;
  try{
    browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',headless:true,args:['--no-sandbox']});
    context=await browser.newContext({viewport:{width:1440,height:900},acceptDownloads:true});
    await context.tracing.start({screenshots:true,snapshots:true});
    await configureContext(context,errors,'inventory/'+APPEARANCE,{token:TOKEN,appearance:APPEARANCE});
    page=await context.newPage();
    const initial=(await inventory(context,'&q=unr001&placement=not_placed')).find(row=>row.hostname==='unr001');
    requireCheck('canonical fixture exposes unr001 through Not placed inventory filter',!!initial&&(!initial.rack||!initial.ru));
    evidence.before=initial;
    // Read-only canonical placement query chooses an actually free RU.
    const canonical=JSON.parse(execFileSync('python3',['-c',
      'import sqlite3,json,sys; c=sqlite3.connect("file:"+sys.argv[1]+"?mode=ro",uri=True); c.row_factory=sqlite3.Row; print(json.dumps({"rack":dict(c.execute("select * from racks where rack=?",("KH03",)).fetchone()),"placements":[dict(r) for r in c.execute("select asset_id,rack,ru,height from rack_placements where rack=?",("KH03",))]})); c.close()',process.env.COPS_AGENT_REGISTRY],{encoding:'utf8'}));
    const used=new Set();canonical.placements.forEach(row=>{const ru=Number(row.ru),height=Number(row.height);if(Number.isInteger(ru)&&ru>0&&height>0)for(let i=ru;i<ru+height;i++)used.add(i);});
    const targetRU=Array.from({length:Number(canonical.rack.height)},(_,i)=>Number(canonical.rack.height)-i).find(ru=>!used.has(ru));
    requireCheck('chosen KH03 rack unit is free in placement authority',Number.isInteger(targetRU),'U'+targetRU);
    evidence.target={rack:'KH03',ru:targetRU,height:1};
    await page.goto(BASE,{waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-refresh-badge',{timeout:90000});
    await assets(page);let row=await findRow(page,'not_placed');
    requireCheck('Not placed source row is visible with its canonical identity',await row.isVisible()&&/not\s+placed/i.test(await row.innerText()));
    await screenshot(page,'before-unplaced-'+APPEARANCE);
    const menu=row.locator('details.cops-row-menu');
    requireCheck('placement Edit is available through the real row action menu',await menu.count()===1);
    await menu.locator('summary').click();
    const edit=row.locator('[data-cops-input="inv_edit_row"]');
    const pointer=await edit.click({timeout:5000}).then(()=>true,()=>false);
    requireCheck('actual row-menu Edit receives a pointer click without interception',pointer);
    await page.waitForSelector('.modal.in #inv_form_rack',{timeout:15000});await page.waitForSelector('.modal.in #inv_form_ru',{timeout:15000});
    const identity=await page.evaluate(()=>({hostname:!!document.getElementById('inv_form_hostname'),profile:!!document.getElementById('inv_form_profile'),bmc:!!document.getElementById('inv_form_bmc_ip'),text:document.querySelector('.modal.in').innerText}));
    requireCheck('live identity remains read-only while placement is editable',!identity.hostname&&!identity.profile&&!identity.bmc&&identity.text.includes('unr001')&&identity.text.includes('LIVE AGENT'));
    await page.selectOption('#inv_form_rack','KH03');await page.fill('#inv_form_ru',String(targetRU));await page.fill('#inv_form_height','1');
    await screenshot(page,'placement-edit-'+APPEARANCE);await page.click('#inv_save');
    await page.waitForSelector('.cops-confirm-overlay #inv_save_confirm',{timeout:15000});
    const review=await page.locator('.cops-confirm-overlay').innerText();
    requireCheck('existing shared confirmation shows target rack and RU diff',review.includes('unr001')&&review.includes('KH03')&&review.includes(String(targetRU)),review);
    requireCheck('Inventory editor remains present under shared confirmation',await page.locator('.modal.in #inv_form_rack').count()===1);
    await screenshot(page,'placement-confirm-'+APPEARANCE);await page.click('#inv_save_confirm');
    await page.waitForSelector('.cops-confirm-overlay',{state:'detached',timeout:15000});await page.waitForSelector('.modal.in',{state:'detached',timeout:15000});
    let committed;
    for(let i=0;i<30;i++){committed=(await inventory(context,'&q=unr001')).find(value=>value.hostname==='unr001');if(committed?.rack==='KH03'&&Number(committed.ru)===targetRU)break;await page.waitForTimeout(500);}
    requireCheck('confirmed placement reaches canonical inventory API',committed?.rack==='KH03'&&Number(committed.ru)===targetRU&&Number(committed.height)===1);
    requireCheck('placement write preserves identity and profile facts',['asset_id','hostname','profile','bmc_ip','agent_bmc_ip'].every(key=>String(committed[key]??'')===String(initial[key]??'')));
    evidence.after=committed;
    await page.reload({waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-refresh-badge',{timeout:90000});await assets(page);row=await findRow(page,'placed');
    requireCheck('reloaded Inventory row retains exact rack, RU and hostname',new RegExp('KH03\\s*/\\s*U'+targetRU).test(await row.innerText())&&(await row.innerText()).includes('unr001'));
    await screenshot(page,'placed-inventory-'+APPEARANCE);
    await page.locator('#cops-account-menu > summary').click().catch(()=>{});await page.locator('#cops-theme-toggle').click();requireCheck('placed Inventory survives actual '+OTHER+' appearance switch',await page.getAttribute('html','data-theme')===OTHER&&await row.isVisible());await screenshot(page,'placed-inventory-'+OTHER);
    await nav(page,'Racks');
    const slot=page.locator('.cops-rack-wrap:has(.cops-rack-name:text-is("KH03")) .cops-slot[data-cops-value="unr001"]').first();
    await slot.waitFor({state:'visible',timeout:30000});requireCheck('same placed asset reaches actual KH03 rack slot',await slot.isVisible()&&(await slot.innerText()).includes('unr001'));
    await screenshot(page,'placed-rack-'+OTHER);await page.locator('#cops-account-menu > summary').click().catch(()=>{});await page.locator('#cops-theme-toggle').click();await screenshot(page,'placed-rack-'+APPEARANCE);
    await assets(page);
    await page.locator(section+' details.cops-admin-bulk > summary').click();
    const exportLink=page.locator(section+' #cfg_inv_export_csv');
    await exportLink.waitFor({state:'visible',timeout:15000});
    await page.waitForFunction(selector=>{
      const link=document.querySelector(selector);
      return link?.classList.contains('shiny-bound-output')&&!!link.getAttribute('href')&&link.getAttribute('href')!=='#';
    },section+' #cfg_inv_export_csv',{timeout:15000});
    // Register both rejection handlers immediately so a click failure still
    // reaches the screenshot/results catch instead of an unhandled promise.
    const [download]=await Promise.all([
      page.waitForEvent('download',{timeout:20000}),exportLink.click({timeout:15000})
    ]);
    const csvPath=path.join(OUT,'placed-inventory.csv');await download.saveAs(csvPath);const csv=fs.readFileSync(csvPath,'utf8'),canonicalCSV=fs.readFileSync(process.env.COPS_RACKS,'utf8');
    requireCheck('CSV download is byte-identical to the current canonical export',csv===canonicalCSV);
    const lines=csv.trim().split(/\r?\n/),columns=lines[0].split(','),record=lines.slice(1).map(line=>Object.fromEntries(line.split(',').map((value,i)=>[columns[i],value]))).find(value=>value.hostname==='unr001');
    requireCheck('canonical CSV retains exact placed row',columns.join(',')==='hostname,KH,RU,H'&&record?.KH==='KH03'&&Number(record.RU)===targetRU&&Number(record.H)===1,columns.join(','));
    evidence.csv={columns,row:record};
    check('Inventory workflow browser console/page errors',errors.length===0,errors.join('; '));
  }catch(error){check('Inventory placement workflow completes',false,error.stack);if(page)await screenshot(page,'failure').catch(()=>{});}
  finally{
    if(page)evidence.lastDOM=await page.evaluate(()=>({url:location.href,active:document.querySelector('.cops-admin-section')?.dataset.adminSection,text:document.body.innerText,notifications:[...document.querySelectorAll('.shiny-notification')].map(el=>el.textContent),duplicateInventoryIds:document.querySelectorAll('#cfg_inventory_api_table').length})).catch(()=>null);
    if(context)await context.tracing.stop({path:path.join(OUT,'workflow.zip')}).catch(()=>{});
    if(browser)await browser.close();
    fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,evidence,limits:['Fixture placement writes only; no live infrastructure or operational actions.']},null,2));
    const failed=results.filter(value=>!value.ok).length;console.log('Inventory placement browser regression: '+(results.length-failed)+'/'+results.length+' passed');if(failed)process.exitCode=1;
  }
})();
