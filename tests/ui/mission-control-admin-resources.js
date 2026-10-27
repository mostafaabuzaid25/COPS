// Actual browser proof for the final presentation worker, in an isolated fixture.
// Existing Retry input drives controller reset; no operational action is sent.
const fs=require('fs'),path=require('path'),{spawn}=require('child_process'),{chromium}=require('playwright');
const suite=require('./mission-control-admin-async');
const configureContext=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2),OUT=path.join(RESULTS,'mission-control-admin-resources');
fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],jobs=[],captures=[],timings=[],cleanup=[];
const harness=suite.fixtureProcess(fs.readFileSync(path.join(WORK,'.fixture-pids'),'utf8').trim().split(/\s+/)[0]);
const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
const sleep=ms=>new Promise(resolve=>setTimeout(resolve,ms));
let browser,context,reference,referenceIdentity;
async function run(command,args){return new Promise((resolve,reject)=>{const child=spawn(command,args,{env:process.env});let out='';child.stdout.on('data',x=>out+=x);child.stderr.on('data',x=>out+=x);child.on('error',reject);child.on('close',code=>{console.log(out);resolve(code);});});}
async function section(page,key,theme){const at=Date.now();await page.locator('.cops-admin-nav a[data-admin-section='+JSON.stringify(key)+']').click();await page.waitForSelector('.cops-admin-section[data-admin-section='+JSON.stringify(key)+']',{timeout:8000});timings.push({theme,key,elapsed:Date.now()-at});return Date.now()-at;}
async function worker(theme,reason){
 const found=await suite.until(()=>suite.readChildren().length===1,10000),job=suite.readChildren()[0];
 check(theme+'/'+reason+' exactly one direct worker starts',found&&!!job&&suite.readChildren().length===1);
 if(!job)throw Error('No actual worker');
 job.theme=theme;job.reason=reason;jobs.push(job);
 await sleep(350);suite.recordWorker(job);
 check(theme+'/'+reason+' records exact PID/start identity and processx marker',!!job.startTicks&&job.markers.length>0,JSON.stringify({pid:job.pid,startTicks:job.startTicks,markers:job.markers,processes:job.processes.map(x=>({pid:x.pid,ppid:x.ppid,startTicks:x.startTicks,state:x.state}))}));
 check(theme+'/'+reason+' sequential bootstrap creates no fork descendants',suite.workerMembers(job).every(item=>item.pid===job.pid),JSON.stringify(suite.workerMembers(job).map(x=>({pid:x.pid,ppid:x.ppid,startTicks:x.startTicks}))));
 return job;
}
async function shot(page,theme,name){const dir=path.join(OUT,theme,'1440');fs.mkdirSync(dir,{recursive:true});const data=await page.evaluate(()=>({bodyOverflow:document.body.scrollWidth-document.body.clientWidth,documentOverflow:document.documentElement.scrollWidth-innerWidth,section:document.querySelector('.cops-admin-section')?.dataset.adminSection,text:document.querySelector('#cfg_oob_summary')?.textContent}));await page.screenshot({path:path.join(dir,name+'.png'),animations:'disabled'});captures.push({theme,name,...data});check(theme+'/'+name+' has no document overflow',data.bodyOverflow<=1&&data.documentOverflow<=1);}
async function assertGone(job,label){const gone=await suite.until(()=>suite.workerGone(job),10000);check(label+' removes direct worker, all marker descendants and private RDS',gone,JSON.stringify({pid:job.pid,startTicks:job.startTicks,result:job.result,remaining:suite.workerMembers(job).map(x=>({pid:x.pid,ppid:x.ppid,startTicks:x.startTicks})),resultExists:fs.existsSync(job.result)}));return gone;}
async function cleanupOwnedWorkers(){
 for(const job of jobs){
  suite.recordWorker(job);
  for(const item of suite.workerMembers(job)){
   const now=suite.fixtureProcess(item.pid);
   // No process-name matching: exact start identity, fixture paths, recorded
   // processx marker and this known result argument are all required.
   if(!now||now.startTicks!==item.startTicks||!job.markers.some(k=>now.markers.includes(k))||!now.args.includes(job.result)){cleanup.push({pid:item.pid,refused:true});continue;}
   cleanup.push({pid:item.pid,startTicks:item.startTicks,signal:'SIGTERM'});process.kill(item.pid,'SIGTERM');
  }
 }
 await sleep(500);
 for(const job of jobs)for(const item of suite.workerMembers(job)){
  const now=suite.fixtureProcess(item.pid);
  if(now&&now.startTicks===item.startTicks&&job.markers.some(k=>now.markers.includes(k))&&now.args.includes(job.result)){cleanup.push({pid:item.pid,startTicks:item.startTicks,signal:'SIGKILL'});process.kill(item.pid,'SIGKILL');}
 }
}
(async()=>{
 try{
  const seed=await run('Rscript',['--vanilla','tests/ui/mission-control-collection-seed.R',WORK]);check('guarded legitimate all-bound metadata fixture seeds',seed===0);if(seed!==0)throw Error('Seed failed');
  const truth=path.join(OUT,'independent-service-truth.json');if(fs.existsSync(truth))fs.unlinkSync(truth);
  const expr='args <- commandArgs(TRUE); setwd(args[1]); source("R/site.R"); source("R/utils.R"); source("R/startup_guard.R"); cops_production_guard(); cops_fixture_guard(); suppressPackageStartupMessages(library(shiny)); for (expr in parse("R/app_sources.R")) { if (is.call(expr) && identical(expr[[1L]], quote(cops_rbc_warm))) next; eval(expr, envir=.GlobalEnv) }; jsonlite::write_json(cops_oob_collection_status(), args[2], auto_unbox=TRUE, null="null")';
  reference=spawn('Rscript',['--vanilla','-e',expr,process.env.COPS_APP_DIR,truth],{env:process.env,stdio:'ignore'});let referenceExit;const referenceDone=new Promise(resolve=>reference.on('close',code=>{referenceExit=code;resolve();}));await sleep(100);referenceIdentity=suite.fixtureProcess(reference.pid);
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage','--disable-site-isolation-trials']});
  for(const theme of ['light','dark']){
   context=await browser.newContext({viewport:{width:1440,height:900}});await configureContext(context,errors,'resources/'+theme,{token:TOKEN,appearance:theme});const page=await context.newPage();
   await page.goto(BASE+'/?tab=Config&admin=assets',{waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-admin-section[data-admin-section="assets"]',{timeout:90000});
   await section(page,'collection',theme);await page.waitForSelector('#cfg_oob_summary .cops-state-loading',{timeout:10000});const first=await worker(theme,'reset');
   const elapsed=await section(page,'auth-status',theme);check(theme+' Collection → Auth remains responsive while worker runs',elapsed<8000&&!!suite.sameProcess(first),elapsed+'ms');
   await section(page,'users-capabilities',theme);await page.waitForSelector('#auth_user_search');await section(page,'network-boundary',theme);await page.waitForSelector('#sec_internal_proxy_port');
   suite.recordWorker(first);await page.evaluate(()=>Shiny.setInputValue('cfg_oob_retry',Date.now(),{priority:'event'}));await assertGone(first,theme+' existing Retry-input reset while output is hidden');check(theme+' hidden reset defers replacement worker',suite.readChildren().length===0);
   await section(page,'collection',theme);await page.waitForSelector('#cfg_oob_summary .cops-state-loading',{timeout:10000});const completed=await worker(theme,'completion');await page.waitForSelector('#cfg_oob_summary .cops-config-kv-grid',{timeout:180000});
   await referenceDone;check(theme+' independent unchanged-service read succeeds',referenceExit===0&&fs.existsSync(truth));const want=suite.expected(JSON.parse(fs.readFileSync(truth))),got=await page.locator('#cfg_oob_summary').evaluate(root=>Object.fromEntries([...root.querySelectorAll('.cops-ds-dt')].map(el=>[el.textContent.trim(),el.nextElementSibling?.textContent.trim()])));
   check(theme+' all ten original field labels/units/values equal independent service',Object.keys(got).length===10&&Object.keys(want).every(key=>want[key]===null?Object.hasOwn(got,key):want[key]===got[key]),JSON.stringify({want,got}));await page.locator('#cfg_oob_summary').scrollIntoViewIfNeeded();await shot(page,theme,'collection-final-fields');await assertGone(completed,theme+' completed metadata read');
   await page.locator('#cops-account-menu > summary').click().catch(()=>{});await page.locator('#cops-theme-toggle').click();const after=await page.locator('#cfg_oob_summary').evaluate(root=>Object.fromEntries([...root.querySelectorAll('.cops-ds-dt')].map(el=>[el.textContent.trim(),el.nextElementSibling?.textContent.trim()])));check(theme+' appearance switch preserves exact metadata',JSON.stringify(after)===JSON.stringify(got));await page.locator('#cops-account-menu > summary').click().catch(()=>{});await page.locator('#cops-theme-toggle').click();
   await page.evaluate(()=>Shiny.setInputValue('cfg_oob_retry',Date.now(),{priority:'event'}));await page.waitForSelector('#cfg_oob_summary .cops-state-loading',{timeout:10000});const closing=await worker(theme,'session-close');suite.recordWorker(closing);await context.close();context=null;await assertGone(closing,theme+' session close during actual source bootstrap');
  }
 }catch(e){check('descendant-aware actual browser workflow completes',false,e.stack);}
 finally{
  if(context)await context.close();if(browser)await browser.close();
  if(reference&&reference.exitCode===null&&referenceIdentity&&suite.sameProcess(referenceIdentity)){reference.kill('SIGTERM');await suite.until(()=>!suite.sameProcess(referenceIdentity),3000);}
  const before=jobs.flatMap(job=>suite.workerMembers(suite.recordWorker(job)).map(item=>({pid:item.pid,startTicks:item.startTicks})));check('harness guard finds zero remaining recorded/marked workers before fallback cleanup',before.length===0,JSON.stringify(before));
  await cleanupOwnedWorkers();check('fallback process cleanup was unnecessary',cleanup.length===0,JSON.stringify(cleanup));check('zero browser console/page errors',errors.length===0,JSON.stringify(errors));
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,harness,jobs,timings,captures,cleanup,limits:['Actual fixture-only admin browser; controller reset uses its existing Retry Shiny input, not an operational collection action. Exact PID/start/fixture/marker guards apply to emergency cleanup.']},null,2));const passed=results.filter(x=>x.ok).length;console.log('Mission Control descendant-aware admin browser: '+passed+'/'+results.length+' passed');process.exitCode=passed===results.length?0:1;
 }
})();
