// Actual lazy network bundle race regression. No backend or node connections.
const fs=require('fs'),path=require('path'),os=require('os'),{spawnSync}=require('child_process');
const ROOT=path.resolve(__dirname,'..'),SOURCE=path.resolve(process.argv[2]||ROOT);
const phase=SOURCE===ROOT?'after':'baseline',OUT=path.join(ROOT,'tests/ui/results/mission-control-network-ready',phase);
fs.mkdirSync(OUT,{recursive:true});
function chromium(){for(const m of ['playwright','playwright-core'])try{return require(m).chromium;}catch{}
const cache=path.join(os.homedir(),'.npm/_npx');if(fs.existsSync(cache))for(const e of fs.readdirSync(cache))try{return require(path.join(cache,e,'node_modules/playwright')).chromium;}catch{}
throw Error('UI NOT VERIFIED: Playwright unavailable');}
const jquery=spawnSync('Rscript',['--vanilla','-e','cat(system.file("www/shared/jquery.min.js",package="shiny"))'],{encoding:'utf8'}).stdout.trim();
if(!fs.existsSync(jquery))throw Error('Existing Shiny jquery dependency unavailable');
const results=[],errors=[],evidence=[];
const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
(async()=>{const browser=await chromium().launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox']});
try{for(const theme of ['light','dark'])for(const order of ['DOM-before-bundle','DOM-after-bundle','async-DOM-after-value']){
const page=await browser.newPage({viewport:{width:1440,height:900}});page.on('pageerror',e=>errors.push(e.message));page.on('console',m=>{if(m.type()==='error')errors.push(m.text());});
await page.setContent('<!doctype html><html data-theme="'+theme+'"><body><div id="network_body"></div></body></html>');
await page.addStyleTag({path:path.join(ROOT,'www/theme.css')});await page.addStyleTag({path:path.join(ROOT,'www/network-topology.css')});await page.addScriptTag({path:jquery});
await page.evaluate(()=>{
window.frame='<div id="cops-net-flow-frame"><div id="cops-net-flow-viewport" style="width:1200px;height:600px;overflow:auto"><div id="cops-net-flow-stage"><svg id="cops-net-flow-connectors"></svg><div id="cops-net-flow-root"></div><div id="cops-net-flow-domains"></div></div></div><div id="cops-net-flow-status">Loading network topology…</div></div>';
window.model={fingerprint:'fixture-structure',root:{label:'COPS',subtitle:'Network Discovery'},summary:[{value:1,label:'Nodes'}],domains:[{group:'private',label:'Private networks',color:'#2463D8',status:{kind:'good',text:'Healthy'},findings:{},node_count:1,subnet_count:1,subnets:[{cidr:'198.18.10.0/24',label:'198.18.10.0/24',node_count:1,hasChildren:true}]}]};
window.handlers={};window.messages=[];
window.Shiny={addCustomMessageHandler:(name,fn)=>handlers[name]=fn,setInputValue:(id,value,options)=>{
messages.push({id,value,options});
if(id==='cops_flow_model_request')setTimeout(()=>handlers['cops:flow-model']?.(model),10);
if(id==='cops_network_flow_expand')setTimeout(()=>handlers['cops:flow-nodes']?.({fingerprint:model.fingerprint,cidr:value,nodes:[{hostname:'hv-mcp01',hardware_group:'MANAGEMENT',cluster:'fixture',interfaces:'virt0',addresses:'198.18.10.1',interface_count:1,primary_interface:'virt0',findings:{}}]}),10);
}};
});
if(order==='DOM-before-bundle')await page.evaluate(()=>document.getElementById('network_body').innerHTML=frame);
await page.addScriptTag({path:path.join(SOURCE,'www/network-topology.js')});
if(order==='DOM-after-bundle'){await page.waitForTimeout(50);await page.evaluate(()=>{document.getElementById('network_body').innerHTML=frame;$(document).trigger($.Event('shiny:value',{name:'network_body'}));});}
if(order==='async-DOM-after-value'){await page.evaluate(()=>{$(document).trigger($.Event('shiny:value',{name:'network_body'}));setTimeout(()=>{document.getElementById('network_body').innerHTML=frame;},75);});}
const prefix=theme+'/'+order;
const automatic=await page.waitForFunction(()=>document.querySelectorAll('.cops-net-flow-domain').length===1,null,{timeout:1200}).then(()=>true).catch(()=>false);
check(prefix+' initial flow hydrates without replay/resize/tab toggle',automatic);
check(prefix+' initial viewport binds and requests current model',await page.evaluate(()=>document.getElementById('cops-net-flow-viewport').dataset.flowBound==='true'&&messages.some(m=>m.id==='cops_flow_model_request'&&m.options.priority==='event')));
if(!automatic)await page.evaluate(()=>handlers['cops:flow-model'](model));
check(prefix+' source root/subnet labels retained',(await page.locator('#cops-net-flow-root').innerText()).includes('Network Discovery')&&(await page.locator('.cops-net-cidr').innerText())==='198.18.10.0/24');
await page.locator('.cops-net-flow-toggle').click();await page.waitForSelector('.cops-net-flow-hardware-group',{timeout:2000});
check(prefix+' subnet click requests and renders existing lazy node path',await page.evaluate(()=>messages.some(m=>m.id==='cops_network_flow_expand'&&m.value==='198.18.10.0/24')&&document.querySelector('.cops-net-flow-node-name').textContent==='hv-mcp01'));
await page.locator('.cops-net-flow-hardware-group>summary').focus();await page.keyboard.press('Enter');
check(prefix+' native keyboard opens hardware and cluster metadata',await page.locator('.cops-net-flow-hardware-group').evaluate(el=>el.open));
const node=page.locator('.cops-net-flow-node');await node.waitFor({state:'visible'});await node.focus();await page.keyboard.press('Enter');await page.waitForTimeout(30);
check(prefix+' node keyboard dispatches matching interface and drawer inputs',await page.evaluate(()=>messages.some(m=>m.id==='cops_network_flow_node_target'&&m.value.hostname==='hv-mcp01'&&m.value.interface==='virt0')&&messages.some(m=>m.id==='node_click'&&m.value==='hv-mcp01')));
await page.evaluate(()=>copsFlowZoom(1.1));check(prefix+' graph zoom changes existing stage scale',await page.locator('#cops-net-flow-stage').evaluate(el=>el.style.transform==='scale(1.1)'));
await page.evaluate(()=>copsFlowFit());check(prefix+' Fit restores original scale',await page.locator('#cops-net-flow-stage').evaluate(el=>el.style.transform==='scale(1)'));
const untouched=await page.evaluate(()=>{window.previousFrame=document.getElementById('cops-net-flow-frame');window.previousModelRequests=messages.filter(m=>m.id==='cops_flow_model_request').length;document.getElementById('network_body').appendChild(document.createElement('span'));return previousModelRequests;});
await page.waitForTimeout(50);
check(prefix+' unrelated output mutations do not rebuild or re-request',await page.evaluate(()=>previousFrame===document.getElementById('cops-net-flow-frame')&&messages.filter(m=>m.id==='cops_flow_model_request').length===previousModelRequests));
await page.evaluate(()=>document.getElementById('network_body').innerHTML=frame);
const remounted=await page.waitForFunction(()=>document.querySelectorAll('.cops-net-flow-domain').length===1&&document.getElementById('cops-net-flow-viewport').dataset.flowBound==='true',null,{timeout:1200}).then(()=>true).catch(()=>false);
check(prefix+' async frame replacement restores cached source model',remounted);
check(prefix+' frame replacement binds without duplicate model requests',await page.evaluate(()=>previousFrame!==document.getElementById('cops-net-flow-frame')&&document.getElementById('cops-net-flow-viewport').dataset.flowBound==='true'&&messages.filter(m=>m.id==='cops_flow_model_request').length===previousModelRequests));
evidence.push({theme,order,automatic,messages:await page.evaluate(()=>messages)});
await page.screenshot({path:path.join(OUT,theme+'-'+order+'.png'),animations:'disabled'});await page.close();
}
check('Network lazy bundle browser console/page errors',errors.length===0,JSON.stringify(errors));
}catch(e){check('Network-ready browser workflow',false,e.stack);}finally{await browser.close();}
fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,evidence,limits:['Actual network JS with recording Shiny model/node adapter; no backend/infrastructure actions.']},null,2));
const pass=results.filter(r=>r.ok).length;console.log('Network lazy-ready regression: '+pass+'/'+results.length+' passed');process.exitCode=pass===results.length?0:1;})();
