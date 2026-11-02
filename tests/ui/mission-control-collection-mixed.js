// Real Collection metadata UI with the ordinary mixed harness seed.
// No all-bound preparation or operational collector action is used here.
const fs = require('fs'), path = require('path'), crypto = require('crypto'), {spawn,execFileSync} = require('child_process');
const {chromium} = require('playwright');
const suite = require('./mission-control-admin-async');
const [BASE, TOKEN, RESULTS, WORK] = process.argv.slice(2);
if (process.env.COPS_DEV_INSTANCE !== '1' || !/\/cops-ui-verify\.[^/]+$/.test(WORK||'') || new URL(BASE).hostname !== '127.0.0.1') throw Error('Guarded loopback fixture required');
for (const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY','COPS_RACKS']) if (!process.env[key]?.startsWith(WORK+'/')) throw Error('Fixture path required: '+key);
const OUT = path.join(RESULTS, 'mission-control-collection-mixed');
fs.mkdirSync(OUT, {recursive:true});
const results = [], errors = [], captures = [], jobs = [], timings = [];
const check = (name, ok, detail='') => { results.push({name,ok:!!ok,detail}); console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:'')); };
const inputs=[];
function inputState(label) {
 const code='import sqlite3,json,sys; c=sqlite3.connect("file:"+sys.argv[1]+"?mode=ro",uri=True); out={}; fields={"assets":["asset_id","canonical_hostname","inventory_name","bmc_ip","bmc_ip_assigned","agent_bmc_ip","profile","lifecycle"],"inventory_rows":["asset_id","hostname","bmc_ip","profile","rack","ru","height","lifecycle"],"aliases":["asset_id","alias","active","source"]}\nfor table,names in fields.items():\n cols=[r[1] for r in c.execute("PRAGMA table_info("+table+")")]; names=[n for n in names if n in cols]; out[table]=sorted(c.execute("SELECT "+",".join(names)+" FROM "+table).fetchall(),key=repr)\nprint(json.dumps(out,sort_keys=True)); c.close()';
 const tables=JSON.parse(execFileSync('python3.12',['-c',code,process.env.COPS_AGENT_REGISTRY],{encoding:'utf8'}));
 const files=Object.fromEntries(['COPS_RACKS','COPS_BMC_MAP_FILE','COPS_BMC_CREDS_FILE','COPS_COLLECTION_FILE'].map(key=>[key,fs.existsSync(process.env[key])?crypto.createHash('sha256').update(fs.readFileSync(process.env[key])).digest('hex'):'absent']));
 const data={tables,files},sha256=crypto.createHash('sha256').update(JSON.stringify(data)).digest('hex');inputs.push({label,sha256,...data});return sha256;
}
let browser, context, reference, referenceIdentity;
(async () => {
 try {
  const expression = 'args <- commandArgs(TRUE); setwd(args[1]); source("R/site.R"); source("R/utils.R"); source("R/startup_guard.R"); cops_production_guard(); cops_fixture_guard(); suppressPackageStartupMessages(library(shiny)); for (expr in parse("R/app_sources.R")) { if (is.call(expr) && identical(expr[[1L]], quote(cops_rbc_warm))) next; eval(expr, envir=.GlobalEnv) }; st <- cops_oob_collection_status(); labels <- setNames(lapply(names(st$failures_by_reason), cops_display_label), names(st$failures_by_reason)); jsonlite::write_json(list(status=st, failure_labels=labels), args[2], auto_unbox=TRUE, null="null")';
  browser = await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  for (const theme of ['light','dark']) {
   context = await browser.newContext({viewport:{width:1440,height:900}});
   context.on('weberror', event => errors.push({theme,type:'pageerror',message:event.error().message}));
   context.on('console', message => {if(message.type()==='error')errors.push({theme,type:'console',message:message.text()});});
   await context.addInitScript(({token,theme}) => {try {localStorage.setItem('cops_session_token',token);localStorage.setItem('cops-theme',theme);} catch(error) {if(location.href!=='about:blank'||error.name!=='SecurityError')throw error;}}, {token:TOKEN,theme});
   const page = await context.newPage();
   await context.tracing.start({screenshots:true,snapshots:false});
   await page.goto(BASE+'/?tab=Config&admin=assets',{waitUntil:'domcontentloaded'});
   await page.waitForSelector('.cops-admin-section[data-admin-section="assets"]',{timeout:90000});
   // Authentication starts the ordinary canonical inventory refresh. Read a
   // fresh independent truth for this session, rather than comparing the
   // second session to the first session's earlier input state.
   const beforeInputs=inputState(theme+' before independent/UI reads');
   const truth=path.join(OUT,'independent-service-truth-'+theme+'.json');
   reference=spawn('Rscript',['--vanilla','-e',expression,process.env.COPS_APP_DIR,truth],{env:process.env,stdio:'ignore'});
   let referenceExit;const referenceDone=new Promise(resolve=>reference.on('close',code=>{referenceExit=code;resolve();}));
   await new Promise(resolve=>setTimeout(resolve,100));referenceIdentity=suite.fixtureProcess(reference.pid);
   await page.locator('.cops-admin-nav a[data-admin-section="collection"]').click();
   await page.waitForSelector('#cfg_oob_summary .cops-state-loading',{timeout:10000});
   check(theme+' ordinary mixed fixture starts an honest loading state', true);
   await suite.until(()=>suite.readChildren().length===1,10000);
   const job=suite.readChildren()[0];if(!job)throw Error('Missing supervised metadata worker');jobs.push(job);
   check(theme+' starts exactly one metadata worker',suite.readChildren().length===1);
   const at=Date.now();await page.locator('.cops-admin-nav a[data-admin-section="auth-status"]').click();
   await page.waitForSelector('.cops-admin-section[data-admin-section="auth-status"]',{timeout:8000});
   const elapsed=Date.now()-at;timings.push({theme,key:'auth-status',elapsed});
   check(theme+' Collection → Auth stays responsive during mixed metadata read',elapsed<8000&&!!suite.sameProcess(job),elapsed+'ms');
   await page.locator('.cops-admin-nav a[data-admin-section="collection"]').click();
   await page.waitForSelector('#cfg_oob_summary .cops-config-kv-grid',{timeout:180000});
   await referenceDone;
   check(theme+' both reads retain identical canonical binding inputs',inputState(theme+' after independent/UI reads')===beforeInputs);
   check(theme+' independent mixed metadata read succeeds',referenceExit===0&&fs.existsSync(truth));
   const independent=JSON.parse(fs.readFileSync(truth)),st=independent.status,want=suite.expected(st);
   want.Failures=Object.keys(st.failures_by_reason||{}).map(key=>independent.failure_labels[key]+': '+st.failures_by_reason[key]).join(', ')||'none';
   const got=await page.locator('#cfg_oob_summary').evaluate(root=>Object.fromEntries([...root.querySelectorAll('.cops-ds-dt')].map(el=>[el.textContent.trim(),el.nextElementSibling?.textContent.trim()])));
   check(theme+' ordinary mixed fixture preserves all ten exact service fields',Object.keys(got).length===10&&Object.keys(want).every(key=>got[key]===want[key]),JSON.stringify({want,got}));
   check(theme+' repeated missing bindings are honestly tallied',Object.values(st.failures_by_reason||{}).some(value=>Number(value)>1),JSON.stringify(st.failures_by_reason));
   check(theme+' successful mixed metadata has no error fallback',await page.locator('#cfg_oob_summary .cops-state-error').count()===0);
   await page.locator('#cfg_oob_summary').scrollIntoViewIfNeeded();
   const file=theme+'-collection-mixed.png';await page.screenshot({path:path.join(OUT,file),animations:'disabled'});captures.push({theme,file,fields:got});
   check(theme+' completed mixed worker and private result are reaped',await suite.until(()=>suite.workerGone(job),10000));
   await context.tracing.stop({path:path.join(OUT,theme+'.zip')});await context.close();context=null;
  }
 } catch(error) {check('ordinary mixed Collection browser workflow completes',false,error.stack);}
 finally {
  if(context){await context.tracing.stop({path:path.join(OUT,'incomplete.zip')}).catch(()=>{});await context.close();}
  if(browser)await browser.close();
  if(reference&&reference.exitCode===null&&referenceIdentity&&suite.sameProcess(referenceIdentity)){reference.kill('SIGTERM');await suite.until(()=>!suite.sameProcess(referenceIdentity),3000);}
  check('no recorded worker descendants or private result remain',jobs.every(job=>suite.workerGone(job)));
  check('zero browser context errors',errors.length===0,JSON.stringify(errors));
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,jobs,captures,timings,inputs,limits:['Ordinary synthetic fixture metadata only; no operational collection or live endpoint request.']},null,2));
  const passed=results.filter(row=>row.ok).length;console.log('Mixed Collection browser: '+passed+'/'+results.length+' passed');process.exitCode=passed===results.length?0:1;
 }
})();
