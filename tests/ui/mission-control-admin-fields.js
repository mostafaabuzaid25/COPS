// Exact DOM textContent checks: innerText includes the stylesheet's uppercase
// label transformation and must not be compared with source-label casing.
const fs=require('fs'),path=require('path'),{spawn}=require('child_process'),{chromium}=require('playwright');
const suite=require('./mission-control-admin-async');
(async()=>{
 const results=[],errors=[],fields=[];const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
 let browser,reference;
 try{
  const seed=await new Promise((resolve,reject)=>{const proc=spawn('Rscript',['--vanilla','tests/ui/mission-control-collection-seed.R',process.argv[5]],{env:process.env});let out='';proc.stdout.on('data',x=>{out+=x;});proc.stderr.on('data',x=>{out+=x;});proc.on('error',reject);proc.on('close',code=>{console.log(out);resolve(code);});});check('dedicated guarded all-bound fixture seeds',seed===0);if(seed!==0)throw Error('Fixture seed failed');
  const file=path.join(process.argv[4],'mission-control-admin-async','field-service-truth.json');if(fs.existsSync(file))fs.unlinkSync(file);
  const expr='args <- commandArgs(TRUE); setwd(args[1]); source("R/site.R"); source("R/utils.R"); source("R/startup_guard.R"); cops_production_guard(); cops_fixture_guard(); suppressPackageStartupMessages(library(shiny)); source("R/app_sources.R"); jsonlite::write_json(cops_oob_collection_status(), args[2], auto_unbox=TRUE, null="null")';
  reference=spawn('Rscript',['--vanilla','-e',expr,process.env.COPS_APP_DIR,file],{env:process.env,stdio:'ignore'});let referenceExit;const referenceDone=new Promise(resolve=>reference.on('close',code=>{referenceExit=code;resolve();}));
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox']});
  const page=await browser.newPage({viewport:{width:1440,height:900}});page.on('pageerror',e=>errors.push(e.message));page.on('console',m=>{if(m.type()==='error')errors.push(m.text());});await page.addInitScript(token=>{localStorage.setItem('cops_session_token',token);localStorage.setItem('cops-theme','light');},process.argv[3]);
  await page.goto(process.argv[2]+'/?tab=Config&admin=collection',{waitUntil:'domcontentloaded'});await page.waitForSelector('#cfg_oob_summary .cops-config-kv-grid',{timeout:180000});
  await referenceDone;check('independent service truth child succeeds',referenceExit===0&&fs.existsSync(file));const truth=JSON.parse(fs.readFileSync(file)),want=suite.expected(truth);let previous=null;
  for(const theme of ['light','dark']){
   if(await page.getAttribute('html','data-theme')!==theme){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};
   const got=await page.locator('#cfg_oob_summary').evaluate(root=>Object.fromEntries([...root.querySelectorAll('.cops-ds-dt')].map(el=>[el.textContent.trim(),el.nextElementSibling?.textContent.trim()])));fields.push({theme,want,got});check(theme+' all ten exact source labels/units/values equal independent unchanged service',Object.keys(got).length===10&&Object.keys(want).every(k=>want[k]===null?Object.hasOwn(got,k):got[k]===want[k]),JSON.stringify(got));
   if(previous)check('appearance switch preserves identical operational metadata',JSON.stringify(previous)===JSON.stringify(got));previous=got;await suite.shot(page,theme,'collection-fields-verified');
  }
 }catch(e){check('exact field browser workflow completes',false,e.stack);}
 finally{if(browser)await browser.close();if(reference&&reference.exitCode===null)reference.kill('SIGTERM');check('zero exact-field console/page errors',errors.length===0,JSON.stringify(errors));const all=results.concat(suite.results);fs.writeFileSync(path.join(process.argv[4],'mission-control-admin-async','field-followup-results.json'),JSON.stringify({results:all,errors,fields,captures:suite.captures},null,2));const passed=all.filter(r=>r.ok).length;console.log('Mission Control exact Collection fields: '+passed+'/'+all.length+' passed');process.exitCode=passed===all.length?0:1;}
})();
