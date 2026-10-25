// One cold Config/Templates navigation; diagnostic only, no actions or replay.
const fs=require('fs'),path=require('path'),crypto=require('crypto');
const {chromium}=require('playwright');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
const EVIDENCE='/opt/COPS/.worktrees/mission-control-pro';
if(process.env.COPS_DEV_INSTANCE!=='1'||!WORK.startsWith('/tmp/cops-ui-verify.')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Guarded loopback fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY','COPS_RACKS'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Unisolated '+key);
const phase=process.env.COPS_APP_DIR===EVIDENCE?'candidate':'baseline';
const OUT=path.join(EVIDENCE,'tests/ui/results/mission-control-pro-gap-closure/cold-templates',phase);
fs.mkdirSync(OUT,{recursive:true});
const errors=[],ws=[],samples=[],events=[],at=Date.now();let ready=false,browser,context,page,failure=null;
function scrub(value){if(typeof value==='string')return value.split(TOKEN).join('[FIXTURE_TOKEN_REDACTED]');if(Array.isArray(value))return value.map(scrub);if(value&&typeof value==='object')return Object.fromEntries(Object.entries(value).map(([k,v])=>[k,/token|password|secret/i.test(k)?'[REDACTED]':scrub(v)]));return value;}
const relevant=/main_nav|admin_section|config_tabs|notify_section|notify_template|main_app|config_view|admin_body/;
function frame(direction,payload){const raw=typeof payload==='string'?payload:payload.toString();let value;try{value=JSON.parse(raw);}catch{return;}let selected={};if(direction==='sent'){for(const [k,v]of Object.entries(value.data||{}))if(relevant.test(k))selected[k]=v;}else{for(const [k,v]of Object.entries(value.values||{}))if(relevant.test(k))selected[k]=v;for(const k of ['errors','busy','progress','inputMessages'])if(value[k])selected[k]=value[k];}if(Object.keys(selected).length)ws.push({ms:Date.now()-at,direction,method:value.method,rawBytes:Buffer.byteLength(raw),rawSha256:crypto.createHash('sha256').update(raw).digest('hex'),payload:scrub(selected)});}
(async()=>{try{
 browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-site-isolation-trials']});
 context=await browser.newContext({viewport:{width:1440,height:900}});
 context.on('weberror',event=>errors.push({ms:Date.now()-at,type:'weberror',text:event.error().message,url:event.page()?.url()}));
 context.on('console',message=>{if(message.type()==='error')errors.push({ms:Date.now()-at,type:'console',text:message.text(),url:message.location().url});});
 const assetDir=path.join(EVIDENCE,'tests/ui/results/mission-control-preview-assets'),asset=JSON.parse(fs.readFileSync(path.join(assetDir,'manifest.json'))),bytes=fs.readFileSync(path.join(assetDir,asset.file));
 if(crypto.createHash('sha256').update(bytes).digest('hex')!==asset.sha256)throw Error('Cached source image digest mismatch');
 await context.route(asset.url,route=>route.fulfill({status:200,contentType:'image/png',body:bytes}));
 await context.tracing.start({screenshots:true,snapshots:false});
 await context.addInitScript(token=>{if(window.top!==window)return;window.__coldInit={url:location.href};try{localStorage.setItem('cops_session_token',token);localStorage.setItem('cops-theme','light');window.__coldInit.storage='written';}catch(error){window.__coldInit.storage=error.name;if(location.href!=='about:blank'||error.name!=='SecurityError')throw error;}document.addEventListener('DOMContentLoaded',()=>{const bind=()=>{if(!window.jQuery)return setTimeout(bind,50);window.__coldEvents=[];jQuery(document).on('shiny:value.cold',event=>{if(/main_app|admin|config|notify/.test(event.name||''))window.__coldEvents.push({at:performance.now(),event:'value',name:event.name});}).on('shiny:busy.cold shiny:idle.cold',event=>window.__coldEvents.push({at:performance.now(),event:event.type}));};bind();});},TOKEN);
 page=await context.newPage();
 page.on('websocket',socket=>{events.push({ms:Date.now()-at,event:'websocket-open',url:socket.url()});socket.on('framesent',event=>frame('sent',event.payload));socket.on('framereceived',event=>frame('received',event.payload));socket.on('close',()=>events.push({ms:Date.now()-at,event:'websocket-close'}));});
 const navigation=Date.now();await page.goto(BASE+'/?tab=Config&admin=comms-templates',{waitUntil:'domcontentloaded',timeout:60000});
 const deadline=navigation+60000;
 while(Date.now()<deadline){
  const state=await page.evaluate(()=>{const visible=e=>e&&e.getClientRects().length>0;const sections=[...document.querySelectorAll('.cops-admin-section[data-admin-section="comms-templates"]')];const section=sections.find(e=>visible(e)&&e.querySelector('input[name="notify_template_choice"]:checked'))||sections.find(visible);const radio=section?.querySelector('input[name="notify_template_choice"]:checked'),zoom=section?.querySelector('#notify_template_zoom'),frame=section?.querySelector('iframe.cops-notify-template-frame'),label=radio?.closest('label')?.textContent.trim(),frameLabel=frame?.getAttribute('aria-label')||'';return {url:location.href,init:window.__coldInit,section:!!section,sectionCount:sections.length,choice:radio?.value,label,zoom:zoom?.value,zoomBound:zoom?.classList.contains('shiny-bound-input'),frameLabel,htmlLength:frame?.getAttribute('srcdoc')?.length||0,matchingPreview:!!label&&frameLabel===label+' HTML preview',socket:window.Shiny?.shinyapp?.$socket?.readyState,outputs:[...document.querySelectorAll('.shiny-bound-output')].map(e=>e.id).filter(x=>/main_app|admin|config|notify/.test(x)),body:document.body.innerText.slice(0,6500)};});
  samples.push({ms:Date.now()-navigation,...state});
  if(state.section&&state.choice&&state.zoomBound&&state.htmlLength>1000&&state.matchingPreview){ready=true;break;}
  await page.waitForTimeout(Math.min(1000,Math.max(1,deadline-Date.now())));
 }
 events.push(...await page.evaluate(()=>window.__coldEvents||[]));
 await page.screenshot({path:path.join(OUT,'final.png'),fullPage:true});
 fs.writeFileSync(path.join(OUT,'final-dom.html'),scrub(await page.content()));
}catch(error){failure=scrub(error.stack);if(page)await page.screenshot({path:path.join(OUT,'failure.png'),fullPage:true}).catch(()=>{});}
finally{
 if(context){await context.tracing.stop({path:path.join(OUT,'cold.zip')}).catch(()=>{});await context.close().catch(()=>{});}if(browser)await browser.close();
 if(fs.existsSync(path.join(WORK,'app.log')))fs.writeFileSync(path.join(OUT,'app.log'),scrub(fs.readFileSync(path.join(WORK,'app.log'),'utf8')));
 const value={phase,result:ready?'PASS':'FAIL',ready,elapsedMs:Date.now()-at,readinessWithin60s:ready&&samples[samples.length-1]?.ms<=60000,errors:scrub(errors),failure,samples:scrub(samples),events:scrub(events),wsFrames:ws,sourceHashes:Object.fromEntries(['app.R','R/app_server.R','R/notification_ui.R','www/cops-url-state.js','www/styles.css'].map(f=>[f,crypto.createHash('sha256').update(fs.readFileSync(path.join(process.env.COPS_APP_DIR,f))).digest('hex')])),scope:'One cold direct-link request on first fixture browser session; no controls driven/no navigation replay/no backend actions. Harness capture exits0 so final immutability check runs; diagnostic outcome is explicit above.'};
 fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify(value,null,2));
 console.log('Cold Templates '+phase+': '+value.result+', readiness '+(samples.at(-1)?.ms||'none')+'ms, contextErrors '+errors.length+', relevantWSFrames '+ws.length);
 process.exitCode=0;
}})();
