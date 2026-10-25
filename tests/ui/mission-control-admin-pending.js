// Reuse the complete actual-UI draft workflow after waiting for the server's
// pending-bar render (the client count precedes that asynchronous output).
const fs=require('fs'),path=require('path'),{chromium}=require('playwright');
const suite=require('./mission-control-admin-async');
(async()=>{
 const browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox']});
 try{
  for(const theme of ['light','dark']){
   const context=await browser.newContext({viewport:{width:1440,height:900}});
   await context.addInitScript(({token,theme})=>{localStorage.setItem('cops_session_token',token);localStorage.setItem('cops-theme',theme);},{token:process.argv[3],theme});const page=await context.newPage();page.on('pageerror',e=>suite.errors.push(e.message));page.on('console',m=>{if(m.type()==='error')suite.errors.push(m.text());});
   await page.goto(process.argv[2]+'/?tab=Config&admin=network-boundary',{waitUntil:'domcontentloaded'});await page.waitForSelector('#sec_internal_proxy_port',{timeout:90000});
   await page.evaluate(()=>{window.__mcpEvents=[];window.__mcpAllEvents=[];const original=Shiny.setInputValue;Shiny.setInputValue=function(id,value,opts){if(['admin_section','config_tabs','cops_pending_discard','sec_save_apply','cops_draft_confirm'].includes(id)){const item={id,value};__mcpEvents.push(item);__mcpAllEvents.push(item);}return original.call(this,id,value,opts);};});
   await suite.pending(page,theme);await context.close();
  }
 }catch(e){suite.results.push({name:'pending browser workflow completes',ok:false,detail:e.stack});console.log(e.stack);}
 finally{
  await browser.close();suite.results.push({name:'zero pending console/page errors',ok:suite.errors.length===0,detail:JSON.stringify(suite.errors)});const out=path.join(process.argv[4],'mission-control-admin-async','pending-followup-results.json');fs.writeFileSync(out,JSON.stringify({results:suite.results,errors:suite.errors,captures:suite.captures},null,2));const passed=suite.results.filter(r=>r.ok).length;console.log('Mission Control complete pending guard: '+passed+'/'+suite.results.length+' passed');process.exitCode=passed===suite.results.length?0:1;
 }
})();
