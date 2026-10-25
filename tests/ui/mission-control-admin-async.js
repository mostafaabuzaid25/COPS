// Real Shiny first visits while an unchanged Collection metadata read runs.
// Security edits are staged/reviewed/discarded; its actual save is never run.
const fs=require('fs'),path=require('path'),{spawn}=require('child_process');
const {chromium}=require('playwright');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2),OUT=path.join(RESULTS,'mission-control-admin-async');
if(process.env.COPS_DEV_INSTANCE!=='1'||!WORK.startsWith('/tmp/cops-ui-verify.')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Guarded fixture required');
fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],captures=[],timings=[],children=[];
const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
const sleep=ms=>new Promise(resolve=>setTimeout(resolve,ms));
const alive=pid=>{try{process.kill(pid,0);return true;}catch(_){return false;}};
async function run(command,args){return new Promise((resolve,reject)=>{const proc=spawn(command,args,{env:process.env});let out='';proc.stdout.on('data',s=>{out+=s;});proc.stderr.on('data',s=>{out+=s;});proc.on('error',reject);proc.on('close',code=>{console.log(out);resolve({code,out});});});}
async function until(fn,timeout=15000){const at=Date.now();while(Date.now()-at<timeout){if(await fn())return true;await sleep(100);}return false;}
// Record identity and processx markers, not only the immediate child PID:
// canceled cache-warm forks can be reparented and still retain the marker.
function fixtureProcess(pid){
 try{
  const base='/proc/'+pid,stat=fs.readFileSync(base+'/stat','utf8'),parts=stat.slice(stat.lastIndexOf(')')+2).trim().split(/\s+/);
  const env=Object.fromEntries(fs.readFileSync(base+'/environ','utf8').split('\0').filter(Boolean).map(value=>{const at=value.indexOf('=');return[value.slice(0,at),value.slice(at+1)];}));
  if(env.COPS_DEV_INSTANCE!=='1'||env.COPS_COLLECTION_DIR!==path.join(WORK,'collection')||env.COPS_APP_DIR!==process.env.COPS_APP_DIR)return null;
  return{pid:Number(pid),ppid:Number(parts[1]),state:parts[0],startTicks:parts[19],args:fs.readFileSync(base+'/cmdline','utf8').split('\0').filter(Boolean),markers:Object.keys(env).filter(key=>key.startsWith('PROCESSX_PS')&&env[key]==='YES').sort()};
 }catch(_){return null;}
}
function fixtureProcesses(){return fs.readdirSync('/proc').filter(id=>/^\d+$/.test(id)).map(fixtureProcess).filter(Boolean);}
function sameProcess(item){const now=fixtureProcess(item.pid);return now&&now.startTicks===item.startTicks;}
function workerMembers(job){
 const known=new Map((job.processes||[]).map(item=>[item.pid,item.startTicks]));known.set(job.pid,job.startTicks);
 return fixtureProcesses().filter(item=>known.get(item.pid)===item.startTicks||(job.markers||[]).some(marker=>item.markers.includes(marker)));
}
function recordWorker(job){
 const processes=workerMembers(job);job.processes=[...new Map([...(job.processes||[]),...processes].map(item=>[item.pid+':'+item.startTicks,item])).values()];return job;
}
function workerGone(job){return!!job&&!workerMembers(recordWorker(job)).length&&!fs.existsSync(job.result);}
function readChildren(){
 const pid=Number(fs.readFileSync(path.join(WORK,'.fixture-pids'),'utf8').trim().split(/\s+/)[0]);
 return fixtureProcesses().filter(item=>item.ppid===pid&&item.args.some(arg=>/^\/tmp\/.*\/cops-collection-status-[^/]+\.rds$/.test(arg))).map(item=>recordWorker({...item,result:item.args[item.args.length-1],processes:[]}));
}
async function section(page,key,theme,timeout=8000){
 const at=Date.now();await page.locator('.cops-admin-nav a[data-admin-section='+JSON.stringify(key)+']').click();
 const mounted=await page.waitForSelector('.cops-admin-section[data-admin-section='+JSON.stringify(key)+']',{timeout}).then(()=>true).catch(()=>false);
 const elapsed=Date.now()-at;timings.push({theme,key,mounted,elapsed});check(theme+'/'+key+' actual navigation mounts',mounted,elapsed+'ms');return mounted;
}
async function shot(page,theme,name){
 const dir=path.join(OUT,theme,'1440');fs.mkdirSync(dir,{recursive:true});
 if(/collection-|ordinary-service-error/.test(name))await page.locator('#cfg_oob_summary').scrollIntoViewIfNeeded();
 const data=await page.evaluate(()=>({section:document.querySelector('.cops-admin-section')?.dataset.adminSection,text:document.querySelector('.cops-admin-section')?.innerText,bodyOverflow:document.body.scrollWidth-document.body.clientWidth,documentOverflow:document.documentElement.scrollWidth-innerWidth}));
 await page.screenshot({path:path.join(dir,name+'.png'),animations:'disabled'});fs.writeFileSync(path.join(dir,name+'.json'),JSON.stringify(data,null,2));captures.push({theme,name,...data});
 check(theme+'/'+name+' no document overflow',data.bodyOverflow<=1&&data.documentOverflow<=1,JSON.stringify({body:data.bodyOverflow,document:data.documentOverflow}));
}
async function pending(page,theme){
 const original=await page.locator('#sec_internal_proxy_port').inputValue(),edited=String(Number(original)+1);
 const stage=async()=>{await page.locator('#sec_internal_proxy_port').fill(edited);await page.locator('#sec_internal_proxy_port').press('Tab');await page.waitForFunction(()=>window.CopsPending?.count()>0,null,{timeout:10000});};
 await stage();await page.waitForSelector('#cops-pending-bar:not([hidden])',{timeout:10000});check(theme+' real field stages server-backed pending change',await page.locator('#cops-pending-bar').isVisible());await page.evaluate(()=>{window.__mcpEvents=[];});
 let cancel='';page.once('dialog',async d=>{cancel=d.message();await d.dismiss();});await page.locator('.cops-admin-nav a[data-admin-section="assets"]').click();
 check(theme+' cancel navigation retains draft, section, URL and full value',cancel.includes('unsaved staged change')&&await page.evaluate(value=>CopsPending.count()>0&&document.querySelector('.cops-admin-section')?.dataset.adminSection==='network-boundary'&&new URL(location.href).searchParams.get('admin')==='network-boundary'&&document.getElementById('sec_internal_proxy_port').value===value&&!__mcpEvents.some(e=>['admin_section','cops_pending_discard'].includes(e.id)),edited));
 await page.locator('[data-cops-pending="apply"]').click();await page.waitForSelector('.modal.in .cops-draft-diff',{timeout:10000});const diff=await page.locator('.modal.in').innerText();
 check(theme+' Apply opens actual field diff before save',['Review staged changes','Internal proxy port',original,edited].every(x=>diff.includes(x)));
 await page.locator('.modal.in .modal-footer [data-dismiss="modal"]').click();await page.waitForSelector('.modal.in',{state:'detached'});check(theme+' Keep editing retains pending draft',await page.evaluate(()=>CopsPending.count()>0));
 await page.locator('[data-cops-pending="discard"]').click();await page.waitForFunction(value=>CopsPending.count()===0&&document.getElementById('sec_internal_proxy_port').value===value,original,{timeout:10000});check(theme+' Discard restores saved value and clears draft',true);
 await stage();await page.evaluate(()=>{window.__mcpEvents=[];});let accepted='';page.once('dialog',async d=>{accepted=d.message();await d.accept();});await page.locator('.cops-admin-nav a[data-admin-section="assets"]').click();await page.waitForSelector('.cops-admin-section[data-admin-section="assets"]',{timeout:10000});
 check(theme+' accept navigation discards through server and routes once',accepted===cancel&&await page.evaluate(()=>CopsPending.count()===0&&__mcpEvents.filter(e=>e.id==='cops_pending_discard').length===1&&__mcpEvents.filter(e=>e.id==='admin_section').length===1&&__mcpEvents.find(e=>e.id==='admin_section').value==='assets'));
 await section(page,'network-boundary',theme);await page.waitForSelector('#sec_internal_proxy_port');check(theme+' discarded value never changes persisted setting',await page.locator('#sec_internal_proxy_port').inputValue()===original);check(theme+' pending workflow never triggers Security save',await page.evaluate(()=>!__mcpAllEvents.some(e=>['sec_save_apply','cops_draft_confirm'].includes(e.id))));await shot(page,theme,'pending-guard');
}
function expected(st){return{
 'FreeIPMI':'v'+(st.freeipmi.version||'?')+(st.freeipmi.ok?'':' (incomplete)'),
 'Collection mode':st.mode[0].toUpperCase()+st.mode.slice(1),
 'BMC bindings':st.coverage.mapped+' of '+st.coverage.total+' assets',
 'Credential coverage':st.coverage.credentialed+' bound, '+st.coverage.credential_missing+' missing',
 'Reachable BMCs':String(st.coverage.reachable),'IPMI 2.0 / 1.5':st.protocol_coverage.ipmi20+' / '+st.protocol_coverage.ipmi15,
 'Last sweep':st.last_run?.finished_at||'never','Stale assets':String(st.stale_assets?.length||0),
 'Failures':Object.keys(st.failures_by_reason||{}).length?null:'none',
 'Concurrency':st.workers+' workers, '+st.rate_limit_bmc_sec+'s per-BMC rate'};}
module.exports={pending,section,shot,results,errors,captures,expected,readChildren,fixtureProcess,fixtureProcesses,sameProcess,workerMembers,recordWorker,workerGone,until};
if(require.main===module)(async()=>{
 let browser,context,referenceProc;const truth=path.join(OUT,'collection-service-truth.json');
 try{
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  // Ordinary mixed fixture: the existing service has a repeat-failure tally
  // bug. Prove honest error/Retry and responsive routing, without changing it.
  context=await browser.newContext({viewport:{width:1440,height:900}});await context.addInitScript(token=>{localStorage.setItem('cops_session_token',token);localStorage.setItem('cops-theme','light');},TOKEN);let probe=await context.newPage();probe.on('pageerror',e=>errors.push(e.message));probe.on('console',m=>{if(m.type()==='error')errors.push(m.text());});
  await probe.goto(BASE+'/?tab=Config&admin=collection',{waitUntil:'domcontentloaded'});await probe.waitForSelector('#cfg_oob_summary .cops-state-loading',{timeout:90000});await section(probe,'auth-status','ordinary');await section(probe,'collection','ordinary');await probe.waitForSelector('#cfg_oob_summary .cops-state-error #cfg_oob_retry',{timeout:180000});check('ordinary mixed fixture renders explicit existing-service error with Retry',true);await shot(probe,'light','ordinary-service-error');await context.close();context=null;
  const seeded=await run('Rscript',['--vanilla','tests/ui/mission-control-collection-seed.R',WORK]);check('dedicated all-bound fixture seed succeeds without endpoint contact',seeded.code===0);if(seeded.code!==0)throw Error('All-bound fixture seed failed');
  const expr='args <- commandArgs(TRUE); setwd(args[1]); source("R/site.R"); source("R/utils.R"); source("R/startup_guard.R"); cops_production_guard(); cops_fixture_guard(); suppressPackageStartupMessages(library(shiny)); for (expr in parse("R/app_sources.R")) { if (is.call(expr) && identical(expr[[1L]], quote(cops_rbc_warm))) next; eval(expr, envir=.GlobalEnv) }; jsonlite::write_json(cops_oob_collection_status(), args[2], auto_unbox=TRUE, null="null")';
  referenceProc=spawn('Rscript',['--vanilla','-e',expr,process.env.COPS_APP_DIR,truth],{env:process.env,stdio:['ignore',fs.openSync(path.join(OUT,'truth-stdout.log'),'w'),fs.openSync(path.join(OUT,'truth-stderr.log'),'w')]});
  for(const theme of ['light','dark']){
   context=await browser.newContext({viewport:{width:1440,height:900}});await context.addInitScript(({token,theme})=>{localStorage.setItem('cops_session_token',token);localStorage.setItem('cops-theme',theme);},{token:TOKEN,theme});await context.tracing.start({screenshots:true,snapshots:true});const page=await context.newPage();page.on('pageerror',e=>errors.push(e.message));page.on('console',m=>{if(m.type()==='error')errors.push(m.text());});
   await page.goto(BASE+'/?tab=Config&admin=assets',{waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-admin-section[data-admin-section="assets"]',{timeout:90000});await page.waitForSelector('#cfg_inv_search',{timeout:20000});
   await page.evaluate(()=>{window.__mcpEvents=[];window.__mcpAllEvents=[];const original=Shiny.setInputValue;Shiny.setInputValue=function(id,value,opts){if(['admin_section','config_tabs','cops_pending_discard','sec_save_apply','cops_draft_confirm'].includes(id)){const item={id,value};__mcpEvents.push(item);__mcpAllEvents.push(item);}return original.call(this,id,value,opts);};});
   await section(page,'collection',theme);await page.waitForSelector('#cfg_oob_summary .cops-state-loading',{timeout:10000});check(theme+' Collection honestly loads without invented counts',true);await shot(page,theme,'collection-loading');
   const started=await until(()=>readChildren().length===1,10000),job=readChildren()[0];if(job)children.push({theme,...job});check(theme+' exactly one supervised metadata read runs',started&&readChildren().length===1,JSON.stringify(readChildren()));
   const at=Date.now(),auth=await section(page,'auth-status',theme);check(theme+' Collection → first Auth responds while read remains active',auth&&Date.now()-at<8000&&!!job&&alive(job.pid),'elapsed '+(Date.now()-at)+'ms');await page.waitForSelector('#auth_status_summary .cops-ds-dt',{timeout:15000});await shot(page,theme,'auth-status');
   await section(page,'users-capabilities',theme);await page.waitForSelector('#auth_user_search');await shot(page,theme,'users-capabilities');await section(page,'network-boundary',theme);await page.waitForSelector('#sec_internal_proxy_port');await pending(page,theme);
   await section(page,'collection',theme);const ready=await page.waitForSelector('#cfg_oob_summary .cops-config-kv-grid',{timeout:180000}).then(()=>true).catch(()=>false);check(theme+' Collection eventually renders real metadata',ready,await page.locator('#cfg_oob_summary').innerText());
   if(ready){check('independent unchanged service truth read completes',await until(()=>fs.existsSync(truth),180000));const want=expected(JSON.parse(fs.readFileSync(truth)));const got=await page.locator('#cfg_oob_summary').evaluate(root=>Object.fromEntries([...root.querySelectorAll('.cops-ds-dt')].map(el=>[el.textContent.trim(),el.nextElementSibling?.textContent.trim()])));check(theme+' ten original fields exactly match unchanged service truth',Object.keys(want).length===10&&Object.keys(want).every(k=>want[k]===null?Object.hasOwn(got,k):got[k]===want[k]),JSON.stringify({want,got}));await shot(page,theme,'collection-ready');check(theme+' completed worker, marked descendants and private RDS are gone',!!job&&await until(()=>workerGone(job),10000));}
   await page.evaluate(()=>Shiny.setInputValue('cfg_oob_retry',Date.now(),{priority:'event'}));await until(()=>readChildren().length===1,10000);const closing=readChildren()[0];if(closing)children.push({theme,closing:true,...closing});await context.tracing.stop({path:path.join(OUT,theme,'workflow.zip')});await context.close();context=null;check(theme+' session close stops/reaps worker and marked descendants and deletes result',!!closing&&await until(()=>workerGone(closing),10000),JSON.stringify(closing));
  }
  const switches=await run(process.execPath,['tests/ui/mission-control-admin-switch.js',BASE,TOKEN,RESULTS,WORK]);fs.writeFileSync(path.join(OUT,'complete-switch.log'),switches.out);check('complete existing Administration/Inventory switch suite passes',switches.code===0);
 }catch(e){check('admin asynchronous workflow completes',false,e.stack);}
 finally{
  if(context){await context.tracing.stop({path:path.join(OUT,'failure.zip')}).catch(()=>{});await context.close();}if(browser)await browser.close();if(referenceProc&&referenceProc.exitCode===null){referenceProc.kill('SIGTERM');await until(()=>referenceProc.exitCode!==null,3000);}
  check('zero admin console/page errors',errors.length===0,JSON.stringify(errors));fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,captures,timings,children,limits:['Guarded fixture; actual Security drafts reviewed/discarded, never saved/applied; no infrastructure operation.']},null,2));const passed=results.filter(r=>r.ok).length;console.log('Mission Control async admin: '+passed+'/'+results.length+' passed');process.exitCode=passed===results.length?0:1;
 }
})();
