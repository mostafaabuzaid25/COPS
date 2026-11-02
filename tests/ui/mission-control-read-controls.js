// Actual safe read/navigation controls against guarded private source data.
// No writes, rule Save/Test/Send, external authentication or real node calls.
const fs=require('fs'),path=require('path'),crypto=require('crypto'),{spawnSync}=require('child_process');
const {chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Private loopback fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Private '+key+' required');
const OUT=path.join(RESULTS,'mission-control-read-controls');fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],captures=[],proof=[],focusMessages=[],requests=[];
const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
const stable=rows=>rows.map(row=>JSON.stringify(row)).sort();
const same=(a,b)=>JSON.stringify(stable(a))===JSON.stringify(stable(b));
async function nav(page,value){await page.setViewportSize({width:1440,height:900});await page.locator('#main_nav a[data-value='+JSON.stringify(value)+']').click();await page.waitForFunction(v=>document.querySelector('#main_nav li.active a')?.dataset.value===v,value);}
async function capture(page,theme,width,name){
 const dir=path.join(OUT,theme,String(width));fs.mkdirSync(dir,{recursive:true});const file=path.join(dir,name+'.png');
 await page.screenshot({path:file,animations:'disabled'});const dom=await page.evaluate(()=>({theme:document.documentElement.dataset.theme,text:(document.querySelector('.modal.in')||document.querySelector('#cops-main .tab-content>.tab-pane.active')||document.body).innerText,documentOverflow:Math.max(document.body.scrollWidth,document.documentElement.scrollWidth)-innerWidth}));
 fs.writeFileSync(file.replace(/\.png$/,'.json'),JSON.stringify(dom,null,2));captures.push({theme,width,path:path.relative(OUT,file)});
 check(theme+'/'+width+'/'+name+' no document overflow',dom.documentOverflow<=1,String(dom.documentOverflow));
}
async function table(page){
 await page.waitForFunction(()=>{const el=document.querySelector('#network_interfaces_table table:has(tbody)');return el&&window.jQuery?.fn.dataTable.isDataTable(el)&&!document.getElementById('network_interfaces_table').classList.contains('recalculating');},null,{timeout:30000});
 return page.locator('#network_interfaces_table table:has(tbody)').evaluate(el=>{const d=jQuery(el).DataTable(),clean=value=>{const span=document.createElement('span');span.innerHTML=String(value??'');return span.textContent.trim();};return{columns:d.settings()[0].aoColumns.map(c=>c.sTitle),rows:d.rows({search:'applied'}).data().toArray().map(row=>row.map(clean)),info:d.page.info()};});
}
async function waitRows(page,expected){
 await page.waitForFunction(want=>{const el=document.querySelector('#network_interfaces_table table:has(tbody)');if(!el||!window.jQuery?.fn.dataTable.isDataTable(el)||document.getElementById('network_interfaces_table').classList.contains('recalculating'))return false;const d=jQuery(el).DataTable();return d.page.info().recordsDisplay===want;},expected.length,{timeout:30000});
 const actual=await table(page);return actual;
}
async function choose(page,id,value){
 await page.evaluate(()=>window.__mcpReadOldTable=document.querySelector('#network_interfaces_table table:has(tbody)'));
 const control=page.locator('#'+id+' + .selectize-control');await control.locator('.selectize-input').click();
 // Network deliberately supplies a custom dropdownClass; select the real
 // native Selectize option role instead of assuming its default CSS class.
 const option=control.locator('[data-selectable][data-value='+JSON.stringify(value)+']');await option.waitFor({state:'visible'});await option.scrollIntoViewIfNeeded();await option.click();
 await page.waitForFunction(({id,value})=>Shiny.shinyapp.$inputValues[id]===value,{id,value});
 await page.waitForFunction(()=>{const e=document.querySelector('#network_interfaces_table table:has(tbody)');return e&&e!==window.__mcpReadOldTable;},null,{timeout:30000});
}
async function modalReview(page,theme){
 await nav(page,'Config');await page.waitForSelector('.cops-admin-nav a[data-admin-section="comms-rules"]');await page.locator('.cops-admin-nav a[data-admin-section="comms-rules"]').click();
 await page.waitForSelector('#rule_create.shiny-bound-input',{timeout:45000});
 const required=['rule_condition_type','rule_metric','rule_scope_type','rule_operator','rule_threshold','rule_duration','rule_recovery_duration','rule_recovery_enabled','rule_severity','rule_group_by','rule_batch_window','rule_cooldown','rule_missing_policy','rule_notification_mode','rule_recipient_group','rule_enabled','rule_preview_current','rule_trigger','rule_save'];
 let reference;
 for(const width of [1920,1440,768,390]){
  await page.setViewportSize({width:1440,height:900});await page.locator('#rule_create').click();await page.waitForSelector('.modal.in #rule_scope_type');
  await page.waitForFunction(()=>!!document.querySelector('.modal.in #rule_threshold')&&!document.documentElement.classList.contains('shiny-busy'));
  const modal=page.locator('.modal.in');
  const blocks=modal.locator('details.cops-rule-editor-block');
  for(let i=0;i<await blocks.count();i++){const block=blocks.nth(i);if(!await block.evaluate(el=>el.open))await block.locator(':scope>summary').click();}
  await page.setViewportSize({width,height:width===1920?1080:900});
  const state=await modal.evaluate(el=>({steps:[...el.querySelectorAll('[data-rule-step]')].map(x=>({number:x.dataset.ruleStep,title:x.querySelector('.cops-rule-step-head strong').textContent})),inputs:[...el.querySelectorAll('input[id],select[id],textarea[id],button[id]')].map(x=>({id:x.id,type:x.type,label:el.querySelector('label[for="'+x.id+'"]')?.textContent.trim()||x.textContent.trim(),value:x.value,disabled:x.disabled})),overflow:el.scrollWidth-el.clientWidth,save:Shiny.shinyapp.$inputValues.rule_save||0,send:Shiny.shinyapp.$inputValues.rule_trigger||0}));
  if(!reference)reference=state.inputs.map(x=>({id:x.id,type:x.type,label:x.label}));
  check(theme+'/'+width+' actual rule editor retains all ten source steps and required controls',state.steps.length===10&&required.every(id=>state.inputs.some(input=>input.id===id)),JSON.stringify(state));
  check(theme+'/'+width+' rule editor exact input IDs/types/labels survive responsive layout',JSON.stringify(state.inputs.map(x=>({id:x.id,type:x.type,label:x.label})))===JSON.stringify(reference));
  check(theme+'/'+width+' rule editor Save/Send remain unexecuted',state.save===0&&state.send===0);
  await modal.locator('.modal-header').scrollIntoViewIfNeeded();await capture(page,theme,width,'modal-rule-editor');
  await modal.locator('[data-rule-step="10"]').scrollIntoViewIfNeeded();await capture(page,theme,width,'modal-rule-editor-final-steps');
  await modal.locator('.modal-footer button[data-dismiss="modal"]').click();await page.waitForSelector('.modal.in',{state:'detached'});
  check(theme+'/'+width+' rule editor native Cancel dismisses without Save',await page.locator('#rule_scope_type').count()===0);
  proof.push({theme,width,ruleEditor:state});
 }
}
(async()=>{
 let browser,context;
 try{
  for(const seed of ['mission-control-virtualization-seed.R','mission-control-long-values-seed.R']){const run=spawnSync('Rscript',['--vanilla','tests/ui/'+seed,WORK],{encoding:'utf8',env:process.env,timeout:60000});console.log(run.stdout);if(run.status!==0)throw Error(run.stderr||'Guarded source fixture preparation failed');}
  const ref=spawnSync('Rscript',['--vanilla','tests/ui/mission-control-network-export-reference.R',WORK,new Date().toISOString().replace(/\.\d{3}Z$/,'Z')],{encoding:'utf8',env:process.env,timeout:30000});console.log(ref.stdout);if(ref.status!==0)throw Error(ref.stderr||'Canonical source reference failed');
  const source=JSON.parse(fs.readFileSync(path.join(WORK,'network-reference-table.json'),'utf8'));fs.writeFileSync(path.join(OUT,'network-source-reference.json'),JSON.stringify(source,null,2));
  const sourceRows=source.rows.map(row=>source.columns.map(column=>String(row[column]??'')));
  const cache=path.join(__dirname,'results','mission-control-preview-assets'),asset=JSON.parse(fs.readFileSync(path.join(cache,'manifest.json'),'utf8')),bytes=fs.readFileSync(path.join(cache,asset.file));
  if(crypto.createHash('sha256').update(bytes).digest('hex')!==asset.sha256)throw Error('Exact preview PNG cache checksum mismatch');
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-site-isolation-trials']});
  context=await browser.newContext({viewport:{width:1440,height:900}});await configureContext(context,errors,'read-controls',{token:TOKEN,appearance:'light'});
  await context.route('**/*',route=>{const url=route.request().url();if(url===asset.url)return route.fulfill({status:200,contentType:'image/png',body:bytes});if(!/^https?:/.test(url)||new URL(url).hostname==='127.0.0.1')return route.continue();requests.push({url,blocked:true});return route.abort('blockedbyclient');});
  await context.tracing.start({screenshots:true,snapshots:false});const page=await context.newPage();page.setDefaultTimeout(25000);
  page.on('websocket',socket=>socket.on('framereceived',frame=>{try{const message=JSON.parse(frame.payload);if(message.custom?.['cops:flow-focus'])focusMessages.push(message.custom['cops:flow-focus']);}catch{}}));
  await page.goto(BASE+'/?tab=Racks',{waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-refresh-badge',{timeout:90000});
  for(const theme of ['light','dark']){
   if(await page.getAttribute('html','data-theme')!==theme){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};await page.waitForFunction(value=>document.documentElement.dataset.theme===value,theme);
   await nav(page,'VMs');await page.waitForSelector('.cops-vm-card');const before=await page.locator('#vms_board').innerText();
   const vmState=mode=>{const state=spawnSync('Rscript',['--vanilla','tests/ui/mission-control-vm-refresh-state.R',WORK,mode],{encoding:'utf8',env:process.env,timeout:30000});console.log(state.stdout);if(state.status!==0)throw Error(state.stderr||'Guarded canonical VM metadata change failed');return JSON.parse(fs.readFileSync(path.join(WORK,'vm-refresh-state.json'),'utf8'));};
   const state=vmState('change');
   try{
    await page.locator('#vms_refresh').click();await page.waitForFunction(value=>document.querySelector('#vms_board')?.innerText.includes(value),state.changed);
    check(theme+' native VM Refresh reads actual changed canonical FQDN and preserves all other displayed facts',await page.locator('#vms_board').innerText()===before.replace(state.original,state.changed));await capture(page,theme,1440,'VMs-refreshed');
   }finally{vmState('restore');await page.locator('#vms_refresh').click();await page.waitForFunction(value=>document.querySelector('#vms_board')?.innerText.includes(value)&&!document.querySelector('#vms_board')?.innerText.includes('refreshed.'+value),state.original);}
   check(theme+' native VM Refresh restores complete original source card text',await page.locator('#vms_board').innerText()===before);
   await nav(page,'Network Topology');await page.waitForSelector('.cops-net-flow-domain',{timeout:30000});
   const scale=()=>page.locator('#cops-net-flow-stage').evaluate(el=>el.style.transform);
   const beforeScale=await scale();await page.locator('#cops-net-flow-frame button[title="Zoom out"]').click();const afterScale=await scale();check(theme+' native Network Zoom out changes scale',afterScale!==beforeScale,JSON.stringify({beforeScale,afterScale}));
   const viewport=page.locator('#cops-net-flow-viewport');await viewport.hover();await page.keyboard.down('Control');try{await page.mouse.wheel(0,-120);}finally{await page.keyboard.up('Control');}await page.waitForTimeout(150);check(theme+' native Ctrl-wheel invokes existing topology zoom',await scale()!==afterScale,JSON.stringify({before:afterScale,after:await scale()}));
   await page.locator('#cops-net-flow-frame button[title="Fit topology"]').click();
   await page.locator('#network_tabs a[data-value="Interfaces"]').click();const initial=await waitRows(page,sourceRows);
   check(theme+' complete initial interface rows/cells equal independent canonical source',JSON.stringify(initial.columns)===JSON.stringify(source.columns)&&same(initial.rows,sourceRows),JSON.stringify({columns:initial.columns,rows:initial.rows.length,sourceRows:sourceRows.length}));
   const choices=await page.evaluate(()=>Object.fromEntries(['network_filter_subnet','network_filter_node','network_filter_class'].map(id=>{const el=document.getElementById(id),w=el.selectize;return[id,Object.values(w.options).map(option=>({value:String(option[w.settings.valueField]),label:String(option[w.settings.labelField])}))];})));
   const records={theme,initial,choices,filters:[]};
   for(const [id,column] of [['network_filter_subnet','IPv4'],['network_filter_node','Hostname'],['network_filter_class','Type']]){
    const index=source.columns.indexOf(column);const option=choices[id].find(option=>option.value&&sourceRows.some(row=>id==='network_filter_subnet'?row[index].includes(option.value):row[index]===option.value))||choices[id].find(option=>option.value);
    if(!option)throw Error('Populated source filter choice missing: '+id);
    const expected=sourceRows.filter(row=>id==='network_filter_subnet'?row[index].includes(option.value):row[index]===option.value);await choose(page,id,option.value);const filtered=await waitRows(page,expected);
    check(theme+' native '+id+' retains exact rows/cells from unchanged source predicate',same(filtered.rows,expected),JSON.stringify({choice:option,expected:expected.length,actual:filtered.rows.length,predicate:id==='network_filter_subnet'?'fixed substring of IPv4 host-address text (existing service semantics)':'exact source field equality'}));
    await choose(page,id,'');const restored=await waitRows(page,sourceRows);check(theme+' native '+id+' clear restores all original rows/cells',same(restored.rows,sourceRows));records.filters.push({id,choice:option,expected,filtered,restored});
   }
   for(const query of ['hv-mcp01','mcp-no-matching-interface.invalid']){
    const expected=sourceRows.filter(row=>row.some(value=>value.toLowerCase().includes(query.toLowerCase())));await page.locator('#network_search').fill(query);await page.locator('#network_search').press('Tab');const actual=await waitRows(page,expected);
    check(theme+' native Network search '+query+' includes exact matching rows and excludes others',same(actual.rows,expected),JSON.stringify({expected:expected.length,actual:actual.rows.length}));records.filters.push({query,expected,actual});
   }
   await page.locator('#network_search').fill('');await page.locator('#network_search').press('Tab');const restored=await waitRows(page,sourceRows);check(theme+' native Network search clear restores complete source inventory',same(restored.rows,sourceRows));
   await capture(page,theme,1440,'Network-filters-restored');proof.push(records);
   await nav(page,'Documentation');await page.waitForSelector('.cops-doc-reader');const link=page.locator('.cops-docs-reader-actions a[target="_blank"]');
   const [popup]=await Promise.all([page.waitForEvent('popup'),link.click()]);await popup.waitForSelector('#public-doc-nav [data-doc-id]',{timeout:45000});
   check(theme+' native authenticated Documentation public link opens actual full public library',new URL(popup.url()).hostname==='127.0.0.1'&&new URL(popup.url()).pathname.includes('/documentation')&&await popup.locator('#public-doc-nav [data-doc-id]').count()===32,popup.url());
   await popup.screenshot({path:path.join(OUT,theme,'public-link-popup.png'),animations:'disabled'});captures.push({theme,width:1440,path:theme+'/public-link-popup.png'});await popup.close();
   await modalReview(page,theme);
  }
 }catch(error){check('Safe read-control workflow completes',false,error.stack||String(error));}
 finally{
  if(context){await context.tracing.stop({path:path.join(OUT,'workflow.zip')});await context.close();}if(browser)await browser.close();
  check('Zero whole-context console/page errors',errors.length===0,JSON.stringify(errors));check('No unexpected external HTTP resource attempted',requests.length===0,JSON.stringify(requests));
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,captures,proof,focusMessages,requests,scope:'Private source-backed native VM Refresh; Network three selectors/clear, exact search exclusion/restore, Zoom out/Ctrl-wheel; Docs actual public-link popup; real rule editor ten steps/all field IDs at four widths/both themes, native expand and Cancel only. No Save/Test/Send, live infrastructure or external auth. --disable-site-isolation-trials is fixture-only for exact cached source PNG interception; default-isolation preview resource loading is not verified.'},null,2));console.log('Read controls: '+results.filter(result=>result.ok).length+'/'+results.length);process.exitCode=results.every(result=>result.ok)?0:1;
 }
})();
