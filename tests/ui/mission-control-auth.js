// Actual auth-status presentation in the guarded private browser fixture.
// No stylesheet injection, authentication policy change or real SSO exchange.
const fs=require('fs'),path=require('path'),crypto=require('crypto');
const {spawnSync}=require('child_process');
const {chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Private loopback fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Private '+key+' required');
const controlsOnly=process.env.COPS_MCP_SURFACES==='cluster-jobs';
const OUT=path.join(RESULTS,controlsOnly?'mission-control-cluster-jobs':'mission-control-auth');fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],captures=[],exportEvidence=[],fleetEvidence=[];
function check(name,ok,detail=''){results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));}
async function verifyFleetCards(page){
 for(const mode of ['light','dark']){
  await page.setViewportSize({width:1440,height:900});
  if(await page.getAttribute('html','data-theme')!==mode){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};
  await page.waitForFunction(value=>document.documentElement.dataset.theme===value,mode);
  await page.locator('#main_nav a[data-value="Config"]').click();
  await page.waitForSelector('.cops-admin-nav a[data-admin-section="agents-fleet"]');
  await page.locator('.cops-admin-nav a[data-admin-section="agents-fleet"]').click();
  await page.waitForFunction(()=>{const mount=document.querySelector('[id$="fleet_api_table"] .cops-admin-table-mount'),ctl=mount&&window.CopsPagedTable?.lookup(mount);return ctl&&!ctl.loading&&ctl.rows.length===25&&typeof ctl.cfg.card==='function';},null,{timeout:45000});
  const root=page.locator('[id$="fleet_api_table"]');
  await page.setViewportSize({width:390,height:844});
  await root.locator('[data-admin-view=cards]').click();
  await page.waitForFunction(()=>document.querySelectorAll('[id$="fleet_api_table"] .cops-card').length===25);
  const expected=await root.locator('.cops-admin-table-mount').evaluate(mount=>{
   const ctl=window.CopsPagedTable.lookup(mount);
   return{cards:ctl.rows.map(row=>ctl.cfg.card(row)),target:ctl.tbody.rows[0].getAttribute('data-asset'),detailInput:ctl.cfg.detailInput};
  });
  const actual=await root.locator('.cops-card').evaluateAll(cards=>cards.map(card=>({
   title:card.querySelector('.cops-card-title')?.textContent||'',status:card.querySelector('.cops-card-status')?.textContent||'',freshness:card.querySelector('.cops-card-fresh')?.textContent||'',
   fields:[...card.querySelectorAll('.cops-card-field')].map(field=>({label:field.querySelector('dt').textContent,value:field.querySelector('dd').textContent})),primaryAction:{label:card.querySelector('.cops-card-action')?.textContent||''}
  })));
  check(mode+': Fleet Summary cards retain all25 source titles/status/freshness/four fields/actions',expected.cards.length===25&&JSON.stringify(actual)===JSON.stringify(expected.cards),JSON.stringify({count:actual.length,sourceFirst:expected.cards[0],actualFirst:actual[0]}));
  const dir=path.join(OUT,'fleet-cards',mode);fs.mkdirSync(dir,{recursive:true});
  await page.screenshot({path:path.join(dir,'summary-cards-390.png'),fullPage:false});captures.push({mode,width:390,path:path.relative(OUT,path.join(dir,'summary-cards-390.png'))});
  await root.locator('.cops-card').first().click();const sheet=page.locator('.cops-table-sheet');await sheet.waitFor();
  const fields=await sheet.locator('.cops-card-field').evaluateAll(items=>items.map(item=>({label:item.querySelector('dt').textContent,value:item.querySelector('dd').textContent})));
  const detail=sheet.locator('[data-cops-input]');
  check(mode+': Fleet original summary sheet retains all four source fields',JSON.stringify(fields)===JSON.stringify(expected.cards[0].fields),JSON.stringify(fields));
  check(mode+': Fleet card detail uses exact existing table assetID/input',await detail.getAttribute('data-cops-input')===expected.detailInput&&await detail.getAttribute('data-cops-value')===expected.target,JSON.stringify({input:expected.detailInput,asset:expected.target}));
  await page.screenshot({path:path.join(dir,'summary-sheet-390.png'),fullPage:false});captures.push({mode,width:390,path:path.relative(OUT,path.join(dir,'summary-sheet-390.png'))});
  await detail.click();await page.waitForFunction(target=>document.querySelector('[id$="fleet_detail"]')?.innerText.includes(target),expected.target,{timeout:30000});
  const inline=page.locator('[id$="fleet_detail"]');const cardDetail=await inline.innerText();
  check(mode+': native Fleet card View details reaches actual authorized inline detail',await sheet.count()===0&&cardDetail.includes(expected.target),expected.target);
  await inline.scrollIntoViewIfNeeded();await page.screenshot({path:path.join(dir,'card-inline-detail-390.png'),fullPage:false});captures.push({mode,width:390,path:path.relative(OUT,path.join(dir,'card-inline-detail-390.png'))});
  await root.locator('[data-admin-view=table]').click();
  const row=root.locator('.cops-paged-table tbody tr[data-asset='+JSON.stringify(expected.target)+']');
  await row.locator('.cops-row-menu>summary').scrollIntoViewIfNeeded();await row.locator('.cops-row-menu>summary').click();
  await row.locator('[data-cops-input='+JSON.stringify(expected.detailInput)+']').click();
  await page.waitForFunction(({id,target})=>Shiny.shinyapp.$inputValues[id]===target&&!document.documentElement.classList.contains('shiny-busy'),{id:expected.detailInput,target:expected.target});
  const tableDetail=await inline.innerText();
  check(mode+': Fleet existing full-table View details preserves identical target/details',tableDetail===cardDetail&&tableDetail.includes(expected.target),expected.target);
  fleetEvidence.push({mode,width:390,expected,actual,fields,cardDetail,tableDetail});fs.writeFileSync(path.join(dir,'source-and-rendered-details.json'),JSON.stringify(fleetEvidence[fleetEvidence.length-1],null,2));
 }
}
(async()=>{
 let browser,context;
 try{
  for(const seed of ['mission-control-virtualization-seed.R','mission-control-long-values-seed.R']){
   const run=spawnSync('Rscript',['--vanilla','tests/ui/'+seed,WORK],{encoding:'utf8',env:process.env,timeout:60000});console.log(run.stdout);if(run.status!==0)throw Error(run.stderr||'Guarded network fixture preparation failed');
  }
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  context=await browser.newContext({viewport:{width:1920,height:1080}});await configureContext(context,errors,'auth-status',{token:TOKEN,appearance:'light'});await context.tracing.start({screenshots:true,snapshots:false});
  const page=await context.newPage();page.setDefaultTimeout(25000);
  await page.goto(BASE.replace(/\/$/,'')+(controlsOnly?'/?tab=Racks':'/?tab=Config&admin=auth-status'),{waitUntil:'domcontentloaded'});
  if(controlsOnly)await page.waitForSelector('.cops-refresh-badge',{timeout:90000});
  else{
  await page.waitForSelector('.cops-admin-section[data-admin-section="auth-status"]',{timeout:90000});
  await page.waitForSelector('#admin_auth_audit_fresh',{timeout:45000});
  let referenceFields;
  for(const mode of ['light','dark']){
   if(await page.getAttribute('html','data-theme')!==mode){
    await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});
    await page.locator('#cops-theme-toggle').click();
   }
   await page.waitForFunction(v=>document.documentElement.dataset.theme===v,mode);
   for(const width of [1920,1440,768,390]){
    await page.setViewportSize({width,height:width===1920?1080:width===1440?900:844});
    const state=await page.evaluate(()=>{
     const root=document.querySelector('.cops-admin-auth-status');
     return{theme:document.documentElement.dataset.theme,overflow:Math.max(document.documentElement.scrollWidth,document.body.scrollWidth)-innerWidth,fields:[...root.querySelectorAll('.cops-ds-dt')].map(el=>el.textContent),values:[...root.querySelectorAll('.cops-ds-dd')].map(el=>el.textContent),valueOverflow:[...root.querySelectorAll('.cops-ds-dd')].map(el=>({text:el.textContent,overflow:el.scrollWidth-el.clientWidth})),fresh:document.getElementById('admin_auth_audit_fresh')?.textContent,controls:[...root.querySelectorAll('input,button,select,a')].map(el=>({id:el.id,label:el.textContent.trim(),disabled:el.disabled}))};
    });
    if(!referenceFields)referenceFields=state.fields;
    const label=mode+'/'+width;
    check(label+': auth field labels preserved',state.fields.length>0&&JSON.stringify(state.fields)===JSON.stringify(referenceFields),JSON.stringify(state.fields));
    check(label+': actual complete values fit',state.values.length===referenceFields.length&&state.values.every(value=>value.trim())&&state.valueOverflow.every(value=>value.overflow<=1),JSON.stringify(state.valueOverflow));
    check(label+': actual page fits viewport',state.overflow<=1,JSON.stringify({overflow:state.overflow}));
    const dir=path.join(OUT,mode,String(width));fs.mkdirSync(dir,{recursive:true});await page.screenshot({path:path.join(dir,'auth-status.png'),fullPage:false});fs.writeFileSync(path.join(dir,'auth-status.json'),JSON.stringify(state,null,2));captures.push({mode,width,path:mode+'/'+width+'/auth-status.png'});
   }
  }
  for(const mode of ['light','dark']){
   await page.setViewportSize({width:1440,height:900});if(await page.getAttribute('html','data-theme')!==mode){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};await page.waitForFunction(value=>document.documentElement.dataset.theme===value,mode);
   await page.locator('#main_nav a[data-value="Network Topology"]').click();await page.waitForSelector('#network_download_csv',{timeout:45000});
   await page.waitForFunction(()=>document.querySelectorAll('.cops-net-flow-domain').length>0,null,{timeout:30000});
   const downloaded={};
   for(const extension of ['csv','json']){
    const [download]=await Promise.all([page.waitForEvent('download',{timeout:30000}),page.locator('#network_download_'+extension).click()]);
    const name=download.suggestedFilename();check(mode+' actual Network '+extension.toUpperCase()+' download filename',new RegExp('^cops-network-[0-9]{8}_[0-9]{6}\\.'+extension+'$').test(name),name);
    if(await download.failure())throw Error('Network download failed: '+await download.failure());
    const folder=path.join(OUT,mode,'network-exports');fs.mkdirSync(folder,{recursive:true});const file=path.join(folder,'actual.'+extension);await download.saveAs(file);downloaded[extension]={name,file,bytes:fs.readFileSync(file)};
   }
   const actual=JSON.parse(downloaded.json.bytes.toString('utf8'));
   check(mode+' Network JSON retains a real UTC model timestamp',/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/.test(actual.generated_at)&&Number.isFinite(Date.parse(actual.generated_at)),actual.generated_at);
   const reference=spawnSync('Rscript',['--vanilla','tests/ui/mission-control-network-export-reference.R',WORK,actual.generated_at],{encoding:'utf8',env:process.env,timeout:30000});console.log(reference.stdout);if(reference.status!==0)throw Error(reference.stderr||'Canonical Network export reference failed');
   const metadata=JSON.parse(fs.readFileSync(path.join(WORK,'network-reference-metadata.json'),'utf8'));const evidence={mode,...metadata,files:{}};
   for(const extension of ['csv','json']){
    const expected=fs.readFileSync(path.join(WORK,'network-reference.'+extension));const item=downloaded[extension];
    check(mode+' Network '+extension.toUpperCase()+' bytes equal complete canonical full-cache export',item.bytes.equals(expected),JSON.stringify({actual:item.bytes.length,expected:expected.length,rows:metadata.interface_rows,columns:metadata.columns}));
    evidence.files[extension]={path:path.relative(OUT,item.file),suggestedFilename:item.name,bytes:item.bytes.length,sha256:crypto.createHash('sha256').update(item.bytes).digest('hex')};
    fs.writeFileSync(path.join(path.dirname(item.file),'expected.'+extension),expected);
   }
   fs.writeFileSync(path.join(OUT,mode,'network-exports','reference.json'),JSON.stringify(metadata,null,2));exportEvidence.push(evidence);
   await page.screenshot({path:path.join(OUT,mode,'network-exports','source-workspace.png'),fullPage:false});
  }
  }
  if(controlsOnly)await verifyFleetCards(page);
  await require('./mission-control-cluster-job-controls')({page,context,BASE,TOKEN,WORK,OUT,check,captures});
 }catch(error){check('Auth status workflow completes',false,error.stack||String(error));}
 finally{
  if(context){await context.tracing.stop({path:path.join(OUT,'workflow.zip')});await context.close();}if(browser)await browser.close();
  check('Zero entire-context browser errors',errors.length===0,JSON.stringify(errors));fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,captures,exportEvidence,fleetEvidence,scope:controlsOnly?'Focused Fleet Summary source fields/card-to-inline/table detail parity, Cluster native controls and safe fixture Job Retry; Auth-status/Network export checks deliberately not repeated. No real infrastructure action or worker.':'Actual candidate CSS/auth-status values; native Network CSV/JSON downloads compared byte-for-byte with canonical full-cache model (only generated_at clock admitted), plus separately recorded Cluster/fixture Job controls. No injected styles, real SSO, engine worker or real infrastructure action.'},null,2));console.log((controlsOnly?'Cluster/Jobs controls':'Auth status')+': '+results.filter(result=>result.ok).length+'/'+results.length);process.exitCode=results.every(result=>result.ok)?0:1;
 }
})();
