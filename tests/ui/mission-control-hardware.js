// Actual Shiny hardware topology, conditional drawer and physical rack proof.
// All writes are confined to the guarded private fixture before browser reads.
const fs=require('fs'),path=require('path'),{execFileSync}=require('child_process'),{chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Guarded loopback fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY','COPS_RACKS','COPS_COLLECTION_DIR'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Private fixture path required: '+key);
const OUT=path.join(RESULTS,'mission-control-hardware');fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],captures=[],rackGeometry=[],componentEvidence=[],requests=[];
const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
const modes=['overview','slurm','health','power_state','temperature','power','cpu','gpu'];
const polishOnly=process.env.COPS_MCP_SURFACES==='hardware-polish';
const headings={overview:'Overview',slurm:'Slurm State',health:'Health',power_state:'Power State',temperature:'Temperature',power:'Power',cpu:'CPU',gpu:'GPU'};
let browser,context,page,truth;
async function theme(mode){if(await page.getAttribute('html','data-theme')!==mode){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};await page.waitForFunction(m=>document.documentElement.dataset.theme===m,mode);}
async function shot(mode,width,name){
 const folder=path.join(OUT,mode,String(width));fs.mkdirSync(folder,{recursive:true});
 const data=await page.evaluate(()=>({theme:document.documentElement.dataset.theme,viewport:innerWidth,
  activeDrawerTab:document.querySelector('.modal.in .nav li.active>a[data-value]')?.dataset.value,
  documentOverflow:document.documentElement.scrollWidth-innerWidth,
  bodyOverflow:document.body.scrollWidth-document.body.clientWidth,
  text:(document.querySelector('.modal.in')||document.querySelector('#cops-main .tab-content>.tab-pane.active')).innerText,
  drawerGeometry:(()=>{const body=document.querySelector('.modal.in .modal-body'),hero=document.querySelector('.modal.in .cops-node-hero'),inner=document.querySelector('.modal.in .cops-node-tabs .tab-content');if(!body||!hero)return null;const b=body.getBoundingClientRect(),h=hero.getBoundingClientRect();return{bodyTop:b.top,bodyBottom:b.bottom,heroTop:h.top,heroBottom:h.bottom,bodyScrollTop:body.scrollTop,bodyScrollHeight:body.scrollHeight,bodyClientHeight:body.clientHeight,innerScrollTop:inner?.scrollTop};})()}));
 await page.screenshot({path:path.join(folder,name+'.png'),animations:'disabled'});
 fs.writeFileSync(path.join(folder,name+'.json'),JSON.stringify(data,null,2));captures.push({theme:mode,width,name,file:mode+'/'+width+'/'+name+'.png',...data});
 check(mode+'/'+width+'/'+name+' body remains within viewport',data.documentOverflow<=1&&data.bodyOverflow<=1,JSON.stringify({document:data.documentOverflow,body:data.bodyOverflow}));
 if(data.drawerGeometry)check(mode+'/'+width+'/'+name+' identity stays pinned above the inner scroller',data.drawerGeometry.heroTop>=data.drawerGeometry.bodyTop-1&&data.drawerGeometry.heroBottom<=data.drawerGeometry.bodyBottom+1,JSON.stringify(data.drawerGeometry));
 return data;
}
async function mode(value){
 if(!await page.locator('#mode_'+value).evaluate(el=>el.classList.contains('active'))){
  await page.locator('#mode_'+value).click();
 }
 // The button updates before the server output. Credit only the actual rendered legend.
 await page.waitForFunction(({value,heading})=>document.getElementById('mode_'+value)?.classList.contains('active')&&
  document.querySelector('#rack_view .cops-rack-key-current')?.textContent.trim()===heading&&
  !document.querySelector('#rack_view.recalculating'),{value,heading:headings[value]},{timeout:30000});
}
async function rackEdges(label){
 const panel=page.locator('.cops-racks-panel-body');await panel.scrollIntoViewIfNeeded();
 // Reset only the initial state; both edge-reach checks then use native wheel input.
 await page.evaluate(()=>document.querySelectorAll('.cops-racks-panel-body,.cops-rack-view-wrap').forEach(el=>el.scrollLeft=0));
 const measure=()=>page.evaluate(()=>{
  const panel=document.querySelector('.cops-racks-panel-body'),wrap=document.querySelector('.cops-rack-view-wrap'),racks=[...document.querySelectorAll('.cops-rack-grid>.cops-rack-wrap')],box=panel.getBoundingClientRect();
  return {renderedMode:document.querySelector('#rack_view .cops-rack-key-current')?.textContent.trim(),selectedMode:document.querySelector('.cops-mode-btn.active')?.id,left:box.left,right:box.right,clientWidth:panel.clientWidth,
   first:racks[0]?{name:racks[0].querySelector('.cops-rack-name')?.textContent,left:racks[0].getBoundingClientRect().left}:null,
   last:racks.at(-1)?{name:racks.at(-1).querySelector('.cops-rack-name')?.textContent,right:racks.at(-1).getBoundingClientRect().right}:null,
   scroll:[panel,wrap].map(el=>({left:el.scrollLeft,max:el.scrollWidth-el.clientWidth})),
   slots:[...document.querySelectorAll('.cops-slot[data-cops-value]')].map(el=>({node:el.dataset.copsValue,title:el.title,style:el.getAttribute('style')}))};
 });
 const initial=await measure();check(label+' server-rendered mode matches the requested source heading',initial.renderedMode===headings[label.split('/').at(-1)],JSON.stringify({requested:label.split('/').at(-1),rendered:initial.renderedMode}));check(label+' first chassis and its left rail start inside native canvas',!!initial.first&&initial.first.left>=initial.left-1,JSON.stringify(initial.first));
 const point=await panel.evaluate(el=>{
  const wrap=el.querySelector('.cops-rack-view-wrap'),b=wrap.getBoundingClientRect();
  const left=Math.max(0,b.left),right=Math.min(innerWidth,b.right),top=Math.max(0,b.top),bottom=Math.min(innerHeight,b.bottom);
  for(const y of [(top+bottom)/2,Math.max(top+24,180),bottom-40])for(const x of [(left+right)/2,left+24,right-24]){
   const hit=document.elementFromPoint(x,y);if(hit&&wrap.contains(hit))return{x,y,hit:hit.className.baseVal||hit.className,valid:true};
  }
  return{x:(left+right)/2,y:(top+bottom)/2,valid:false};
 });
 check(label+' native pan targets the visible rack canvas',point.valid,JSON.stringify(point));
 await page.mouse.move(point.x,point.y);
 for(let n=0;n<5;n++){await page.mouse.wheel(5000,0);if(await page.waitForFunction(()=>{const p=document.querySelector('.cops-racks-panel-body'),r=[...document.querySelectorAll('.cops-rack-grid>.cops-rack-wrap')].at(-1);return r&&r.getBoundingClientRect().right<=p.getBoundingClientRect().right+1;},null,{timeout:500}).then(()=>true).catch(()=>false))break;}
 const right=await measure();check(label+' last chassis is reachable by native horizontal pan',!!right.last&&right.last.right<=right.right+1,JSON.stringify({last:right.last,scroll:right.scroll}));
 for(let n=0;n<5;n++){await page.mouse.wheel(-5000,0);if(await page.waitForFunction(()=>{const p=document.querySelector('.cops-racks-panel-body'),r=document.querySelector('.cops-rack-grid>.cops-rack-wrap');return r&&r.getBoundingClientRect().left>=p.getBoundingClientRect().left-1;},null,{timeout:500}).then(()=>true).catch(()=>false))break;}
 const left=await measure();check(label+' first chassis returns through native horizontal pan',!!left.first&&left.first.left>=left.left-1,JSON.stringify({first:left.first,scroll:left.scroll}));
 rackGeometry.push({label,point,initial,right,left});
}
async function selectTab(value){await page.locator('.modal.in .nav a[data-value='+JSON.stringify(value)+']').click();await page.waitForFunction(v=>document.querySelector('.modal.in .nav li.active>a[data-value]')?.dataset.value===v,value);}
async function back(){await page.locator('.modal.in #cops_topo_callout_close').click();await page.waitForSelector('.modal.in #cops_topo_callout .cops-topology-callout',{state:'hidden'});}
async function detail(component,method,label,expectedHtml){
 const selector='.modal.in #cops_topology_main .cops-topo-component[data-id='+JSON.stringify(component.id)+']';
 const item=page.locator(selector);const before=await page.evaluate(()=>window.__hardwareInputs.length);
 if(method==='pointer')await item.click();
 else{await item.focus();await page.keyboard.press('Tab');await page.keyboard.press('Shift+Tab');await page.keyboard.press(method);}
 const dispatched=await page.waitForFunction(before=>window.__hardwareInputs.length>before,before,{timeout:2000}).then(()=>true).catch(()=>false);
 if(!dispatched){
  const diagnostic=await page.evaluate(()=>({bound:window.__copsTopologyClickBound,inputs:window.__hardwareInputs,targets:window.__hardwareTargets,
   shinyValue:Shiny.shinyapp.$inputValues.cops_topo_click,
   scripts:[...document.scripts].filter(s=>s.textContent.includes('__copsTopologyClickBound')).map(s=>s.textContent),
   output:document.querySelector('.modal.in #cops_topo_callout')?.outerHTML}));
  fs.writeFileSync(path.join(OUT,'component-dispatch-failure.json'),JSON.stringify({label,method,diagnostic},null,2));
  check(label+' '+method+' reaches the existing Shiny input',false,JSON.stringify(diagnostic));
 }
 await page.waitForSelector('.modal.in #cops_topo_callout .cops-topology-callout',{timeout:15000});
 const value=await page.evaluate(html=>{const expected=document.createElement('div');expected.innerHTML=html;const row=document.querySelector('.modal.in .cops-topology-callout>.row');return{inputs:window.__hardwareInputs.slice(),text:document.querySelector('.modal.in .cops-topology-callout')?.innerText,heading:document.querySelector('.modal.in .cops-topology-callout-header strong')?.textContent,detailText:document.querySelector('.modal.in .cops-topology-detail')?.textContent.replace(/\s+/g,''),expectedText:expected.textContent.replace(/\s+/g,''),layout:{viewport:innerWidth,before:getComputedStyle(row,'::before').display,after:getComputedStyle(row,'::after').display,columns:[...row.children].map(el=>{const b=el.getBoundingClientRect();return{left:b.left,right:b.right,top:b.top,bottom:b.bottom};})}};},expectedHtml);
 const expected={id:component.id,type:component.type,idx:component.index,label:component.label};
 check(label+' '+method+' dispatches exactly one unchanged component payload',value.inputs.length===before+1&&JSON.stringify(value.inputs.at(-1))===JSON.stringify(expected),JSON.stringify(value.inputs.slice(before)));
 check(label+' '+method+' actual server-rendered inspector matches component',value.heading===component.label&&!!value.text,JSON.stringify({heading:value.heading,label:component.label}));
 check(label+' '+method+' every source-backed detail label/value/unit remains exact',value.detailText===value.expectedText&&!value.text.includes('Error rendering details:'),value.detailText===value.expectedText?'Exact actual-renderer text retained':JSON.stringify({actual:value.detailText,expected:value.expectedText}));
 const [zoom,fields]=value.layout.columns;
 check(label+' '+method+' actual diagram and fields occupy the intended grid cells',value.layout.before==='none'&&value.layout.after==='none'&&!!zoom&&!!fields&&
  (value.layout.viewport>760?Math.abs(zoom.top-fields.top)<=1&&fields.left>=zoom.right+8:Math.abs(zoom.left-fields.left)<=1&&fields.top>=zoom.bottom-1),JSON.stringify(value.layout));
 componentEvidence.push({label,method,expected,...value});return value;
}
async function drivePan(label){
 const scroller=page.locator('.modal.in .cops-topology-detail .cops-section').filter({has:page.locator('table')}).last();
 const before=await scroller.evaluate(el=>({overflow:getComputedStyle(el).overflowX,max:el.scrollWidth-el.clientWidth,
  headers:[...el.querySelectorAll('th')].map(c=>c.textContent.trim()),cells:[...el.querySelectorAll('td')].map(c=>c.textContent)}));
 check(label+' every drive table column is retained inside a native scroll region',before.overflow==='auto'&&JSON.stringify(before.headers)===JSON.stringify(['Name','Model','Vendor','Media','Size','State','Protocol','Serial']),JSON.stringify(before));
 if(before.max>1){
  await page.locator('.modal.in #cops_topo_callout_close').focus();await page.keyboard.press('Tab');
  const focused=await scroller.evaluate(el=>document.activeElement===el);
  if(focused){await page.keyboard.press('ArrowRight');await page.waitForFunction(()=>{const t=document.querySelector('.modal.in .cops-topology-detail table');return t.closest('.cops-section').scrollLeft>0;},null,{timeout:2000});}
  check(label+' dense drive table is reachable and pannable with native keyboard',focused);
  await scroller.scrollIntoViewIfNeeded();
  const point=await scroller.evaluate(el=>{const b=el.getBoundingClientRect(),l=Math.max(0,b.left),r=Math.min(innerWidth,b.right),t=Math.max(0,b.top),bottom=Math.min(innerHeight,b.bottom);for(const y of [(t+bottom)/2,t+30,bottom-30]){const x=(l+r)/2,hit=document.elementFromPoint(x,y);if(hit&&el.contains(hit))return{x,y};}return{x:(l+r)/2,y:(t+bottom)/2};});
  await page.mouse.move(point.x,point.y);
  for(let i=0;i<6;i++){await page.mouse.wheel(5000,0);if(await page.waitForFunction(()=>{const el=document.querySelector('.modal.in .cops-topology-detail table').closest('.cops-section');return el.scrollLeft>=el.scrollWidth-el.clientWidth-1;},null,{timeout:700}).then(()=>true).catch(()=>false))break;}
  const after=await scroller.evaluate(el=>({left:el.scrollLeft,max:el.scrollWidth-el.clientWidth,right:el.getBoundingClientRect().right,
   last:el.querySelector('th:last-child').getBoundingClientRect().right,cells:[...el.querySelectorAll('td')].map(c=>c.textContent)}));
  check(label+' native pan reaches full Serial column with every cell unchanged',after.left>=after.max-1&&after.last<=after.right+1&&JSON.stringify(after.cells)===JSON.stringify(before.cells),JSON.stringify(after));
 }
}
async function drawerPan(label){
 const inner=page.locator('.modal.in .cops-node-tabs>.tabbable>.tab-content');
 const snapshot=()=>page.evaluate(()=>{
  const inner=document.querySelector('.modal.in .cops-node-tabs>.tabbable>.tab-content'),body=document.querySelector('.modal.in .modal-body'),hero=document.querySelector('.modal.in .cops-node-hero'),last=document.querySelector('.modal.in .cops-topology-detail table tbody tr:last-child');
  const rect=el=>{const r=el.getBoundingClientRect();return{top:r.top,bottom:r.bottom,left:r.left,right:r.right};};
  return{inner:{...rect(inner),client:inner.clientHeight,height:inner.scrollHeight,left:inner.scrollLeft,topScroll:inner.scrollTop,overflow:getComputedStyle(inner).overflowY},body:{...rect(body),topScroll:body.scrollTop,overflow:getComputedStyle(body).overflowY},hero:rect(hero),last:last?rect(last):null,
   parents:[inner.parentElement,inner.parentElement.parentElement,inner.closest('.cops-node-workspace')].map(el=>({class:el.className,client:el.clientHeight,height:el.scrollHeight,display:getComputedStyle(el).display,minHeight:getComputedStyle(el).minHeight,flex:getComputedStyle(el).flex}))};
 });
 const before=await snapshot();
 const point=await inner.evaluate(el=>{const r=el.getBoundingClientRect();return{x:Math.min(innerWidth-20,r.right-20),y:Math.min(innerHeight-75,r.bottom-20)};});
 await page.mouse.move(point.x,point.y);
 for(let i=0;i<5;i++){await page.mouse.wheel(0,5000);if(await inner.evaluate(el=>el.scrollTop>=el.scrollHeight-el.clientHeight-1))break;await page.waitForFunction(()=>{const el=document.querySelector('.modal.in .cops-node-tabs>.tabbable>.tab-content');return el.scrollTop>=el.scrollHeight-el.clientHeight-1;},null,{timeout:500}).catch(()=>{});}
 const bottom=await snapshot();
 check(label+' native inner vertical pan reaches the final drive row while identity stays pinned',
  bottom.inner.overflow==='auto'&&bottom.inner.topScroll>=bottom.inner.height-bottom.inner.client-1&&bottom.last&&bottom.last.bottom<=Math.min(bottom.inner.bottom,bottom.body.bottom)+1&&
  bottom.body.topScroll===0&&bottom.hero.top>=bottom.body.top-1,JSON.stringify({before,bottom}));
 // Returning focus to the original Back control must scroll only the inner pane.
 await page.locator('.modal.in #cops_topo_callout_close').focus();await page.keyboard.press('Tab');await page.keyboard.press('Shift+Tab');
 const focused=await snapshot();
 check(label+' inspector controls remain keyboard reachable without moving the outer identity',
  await page.locator('.modal.in #cops_topo_callout_close').evaluate(el=>document.activeElement===el)&&focused.body.topScroll===0&&focused.hero.top>=focused.body.top-1,JSON.stringify(focused));
}
async function maintenanceAccess(label){
 for(const id of ['oob_power_stat','sol_open_ssh']){
  const control=page.locator('.modal.in #'+id);
  await control.focus();await page.keyboard.press('Tab');await page.keyboard.press('Shift+Tab');
  const geometry=await control.evaluate(el=>{
   const body=el.closest('.modal-body'),hero=body.querySelector('.cops-node-hero'),inner=body.querySelector('.cops-node-tabs>.tabbable>.tab-content'),b=body.getBoundingClientRect(),h=hero.getBoundingClientRect(),i=inner.getBoundingClientRect(),c=el.getBoundingClientRect();
   return{focused:document.activeElement===el,bodyTop:b.top,bodyScrollTop:body.scrollTop,heroTop:h.top,innerTop:i.top,innerBottom:i.bottom,innerScrollTop:inner.scrollTop,innerClient:inner.clientHeight,innerHeight:inner.scrollHeight,innerOverflow:getComputedStyle(inner).overflowY,controlTop:c.top,controlBottom:c.bottom,
    parents:[inner.parentElement,inner.parentElement.parentElement,inner.closest('.cops-node-workspace')].map(n=>({class:n.className,client:n.clientHeight,height:n.scrollHeight,flex:getComputedStyle(n).flex,minHeight:getComputedStyle(n).minHeight}))};
  });
  check(label+' full Maintenance '+id+' stays keyboard reachable inside native pane with pinned identity',
   geometry.focused&&geometry.bodyScrollTop===0&&geometry.heroTop>=geometry.bodyTop-1&&geometry.innerOverflow==='auto'&&
   geometry.controlTop>=geometry.innerTop-1&&geometry.controlBottom<=geometry.innerBottom+1,JSON.stringify(geometry));
 }
}
(async()=>{
 try{
  const seeded=execFileSync('Rscript',['--vanilla','tests/ui/mission-control-hardware-seed.R',WORK],{env:process.env,encoding:'utf8',timeout:90000});
  console.log(seeded);truth=JSON.parse(fs.readFileSync(path.join(WORK,'hardware-truth.json'),'utf8'));
  fs.writeFileSync(path.join(OUT,'source-truth.json'),JSON.stringify(truth,null,2));
  check('canonical hardware fixture preserves every original placement and snapshot',truth.original_placements_preserved&&truth.original_snapshots_preserved&&truth.canonical.length===3);
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  context=await browser.newContext({viewport:{width:1920,height:1080}});await configureContext(context,errors,'hardware',{token:TOKEN,appearance:'light'});
  context.on('requestfailed',r=>requests.push({url:r.url(),error:r.failure()?.errorText}));
  await context.tracing.start({screenshots:true,snapshots:false,sources:true});page=await context.newPage();
  await page.goto(BASE+'/?tab=Racks',{waitUntil:'domcontentloaded'});
  await page.waitForSelector('#rack_view .cops-rack-wrap',{timeout:90000});
  await page.evaluate(()=>{window.__hardwareInputs=[];window.__hardwareTargets=[];
   document.addEventListener('click',e=>{const el=e.target.closest&&e.target.closest('.cops-topo-component');if(el)window.__hardwareTargets.push({id:el.dataset.id,type:el.dataset.type,label:el.dataset.label,target:e.target.tagName});},true);
   jQuery(document).on('shiny:inputchanged.hardwareProof',function(e){if(e.name==='cops_topo_click')window.__hardwareInputs.push(JSON.parse(JSON.stringify(e.value)));});});
  for(const width of [1920,1440,768,390])for(const appearance of ['light','dark']){
   await page.setViewportSize({width,height:width===390?844:width===768?1024:width===1920?1080:900});await theme(appearance);
   await page.locator('#rack_search').fill('');await page.waitForFunction(()=>document.querySelectorAll('.cops-rack-grid>.cops-rack-wrap').length>1);
   if(!polishOnly)for(const value of modes){await mode(value);await rackEdges(appearance+'/'+width+'/'+value);}
   await mode('overview');await page.locator('#rack_search').fill('MC-HW');
   await page.waitForFunction(()=>{const n=[...document.querySelectorAll('.cops-rack-grid .cops-rack-name')];return n.length===1&&n[0].textContent.trim()==='MC-HW';},{},{timeout:15000});
   await shot(appearance,width,'Racks-hardware');
   for(const node of truth.nodes){
    await page.locator('.cops-slot[data-cops-value='+JSON.stringify(node.name)+']').click();
    await page.waitForSelector('.modal.in .cops-node-workspace',{timeout:30000});await selectTab('Overview');
    await page.waitForSelector('.modal.in .tab-pane.active .cops-ds-card',{timeout:15000});
    const overview=await shot(appearance,width,node.name+'-Overview');
    const tabs=await page.locator('.modal.in .nav a[data-value]').evaluateAll(els=>els.map(el=>el.dataset.value));
    check(appearance+'/'+width+'/'+node.name+' complete conditional tab contract survives',JSON.stringify(tabs)===JSON.stringify(node.expected_tabs),JSON.stringify(tabs));
    check(appearance+'/'+width+'/'+node.name+' canonical identity and genuine zero remain visible',overview.text.includes(node.name)&&overview.text.includes('MC-HW / U'+node.ru)&&overview.text.includes('0%'),overview.text);
    await selectTab('Topology');await page.waitForSelector('.modal.in #cops_topology_main svg .cops-topo-component',{timeout:30000});
    await page.waitForFunction(expected=>{
     const svg=document.querySelector('.modal.in #cops_topology_main svg');if(!svg)return false;
     const actual=[...svg.querySelectorAll(':scope>g.cops-topo-component')].map(g=>({id:g.dataset.id,type:g.dataset.type,index:g.dataset.idx,label:g.dataset.label,tooltip:g.querySelector(':scope>title')?.textContent||null}));
     return JSON.stringify(actual)===JSON.stringify(expected);
    },node.svg.components,{timeout:30000});
    const topology=await page.locator('.modal.in #cops_topology_main svg').evaluate(svg=>({
     width:svg.viewBox.baseVal.width,height:svg.viewBox.baseVal.height,
     components:[...svg.querySelectorAll(':scope>g.cops-topo-component')].map(g=>({id:g.dataset.id,type:g.dataset.type,index:g.dataset.idx,label:g.dataset.label,tooltip:g.querySelector(':scope>title')?.textContent||null,role:g.getAttribute('role'),tabindex:g.getAttribute('tabindex'),aria:g.getAttribute('aria-label')})),
     cssLoaded:[...document.styleSheets].some(s=>s.href?.includes('topology.css')),
     commonCss:(window.COPS_ASSET_MANIFEST?.common?.css||[]).some(s=>s.includes('topology.css')),
     canvas:(()=>{const c=svg.closest('.cops-topology-canvas'),r=c.getBoundingClientRect();return{width:c.clientWidth,scrollWidth:c.scrollWidth,tabindex:c.getAttribute('tabindex'),overflow:getComputedStyle(c).overflowX,left:r.left,right:r.right,svgWidth:svg.getBoundingClientRect().width};})()
    }));
    const metadata=topology.components.map(({role,tabindex,aria,...values})=>values);
    check(appearance+'/'+width+'/'+node.name+' topology loads in common bundle before any Network visit',topology.commonCss&&topology.cssLoaded&&topology.canvas.overflow==='auto',JSON.stringify({common:topology.commonCss,...topology.canvas}));
    check(appearance+'/'+width+'/'+node.name+' exact source SVG geometry and every component label/tooltip survive',topology.width===node.svg.width&&topology.height===node.svg.height&&JSON.stringify(metadata)===JSON.stringify(node.svg.components),topology.components.length+' components');
    await shot(appearance,width,node.name+'-Topology');
    const types=['cpu','dimm','gpu','nic','psu','fan','drive'].filter(t=>topology.components.some(c=>c.type===t));
    for(const type of types){
     const component=topology.components.find(c=>c.type===type);
     const label=appearance+'/'+width+'/'+node.name+'/'+type;
     await detail(component,'pointer',label,node.detail_html[component.id]);
     if(node.profile==='storage'&&type==='drive'){await drivePan(label);await drawerPan(label);}
     if(type==='cpu'||type==='gpu'||(node.profile==='storage'&&type==='drive'))await shot(appearance,width,node.name+'-'+type+'-detail');
     await back();
     if(type==='cpu'){
      const focusable=component.role==='button'&&component.tabindex==='0'&&!!component.aria;
      check(label+' existing component is keyboard reachable with source-derived accessible name',focusable,JSON.stringify(component));
      if(focusable){await detail(component,'Enter',label,node.detail_html[component.id]);await back();await detail(component,'Space',label,node.detail_html[component.id]);await back();}
      else{check(label+' Enter activates the actual existing inspector',false,'No keyboard semantics in this source');check(label+' Space activates the actual existing inspector',false,'No keyboard semantics in this source');}
     }
    }
    if(width===390){
     const canvas=page.locator('.modal.in .cops-topology-canvas');await canvas.scrollIntoViewIfNeeded();
     if(topology.canvas.tabindex==='0'){
      await canvas.focus();await page.keyboard.press('ArrowRight');
      await page.waitForFunction(()=>document.querySelector('.modal.in .cops-topology-canvas').scrollLeft>0,null,{timeout:2000});
      const keyboard=await canvas.evaluate(el=>el.scrollLeft);check(appearance+'/'+node.name+' native keyboard pans detailed canvas',keyboard>0,String(keyboard));
      await canvas.hover();for(let i=0;i<6;i++){await page.mouse.wheel(5000,0);if(await page.waitForFunction(()=>{const el=document.querySelector('.modal.in .cops-topology-canvas');return el.scrollLeft>=el.scrollWidth-el.clientWidth-1;},null,{timeout:700}).then(()=>true).catch(()=>false))break;}
      const end=await canvas.evaluate(el=>({left:el.scrollLeft,max:el.scrollWidth-el.clientWidth,svgRight:el.querySelector('svg').getBoundingClientRect().right,right:el.getBoundingClientRect().right}));
      check(appearance+'/'+node.name+' native pan reaches the full hardware diagram right edge',end.max>0&&end.left>=end.max-1&&end.svgRight<=end.right+1,JSON.stringify(end));
     }else check(appearance+'/'+node.name+' detailed canvas is keyboard pannable',false,'Canvas not keyboard focusable in this source');
    }
    await page.locator('.modal.in .modal-footer [data-dismiss="modal"]').click();await page.waitForSelector('.modal.in',{state:'hidden'});
   }
   // Existing fixture evidence remains separate from the rich synthetic nodes:
   // a registered Agent and a powered-off host without a collected reading.
   await page.locator('#rack_search').fill('KH03');
   await page.waitForSelector('.cops-slot[data-cops-value="node340"]',{timeout:15000});
   await page.locator('.cops-slot[data-cops-value="node340"]').click();
   await page.waitForSelector('.modal.in .cops-node-workspace',{timeout:30000});await selectTab('Agent');
   await page.waitForSelector('.modal.in .tab-pane.active .cops-ds-card',{timeout:15000});
   const agent=await shot(appearance,width,'node340-Agent');
   check(appearance+'/'+width+' full registered Agent retains actual identity/version fields',
    [truth.full_agent.asset_id,truth.full_agent.agent_id,truth.full_agent.agent_version].every(v=>!!v&&agent.text.includes(v))&&
    ['Agent version','Certificate','Asset ID','Agent ID','Profile diagnostics'].every(v=>agent.text.toLowerCase().includes(v.toLowerCase())),agent.text);
   await selectTab('Maintenance');await page.waitForSelector('.modal.in .tab-pane.active .cops-section',{timeout:15000});
   await shot(appearance,width,'node340-Maintenance');
   const maintenance=await page.locator('.modal.in .tab-pane.active .cops-node-tab-pane').evaluate(el=>{
    const layout=el.querySelector(':scope>.shiny-html-output')||el;return{
    display:getComputedStyle(layout).display,columns:getComputedStyle(layout).gridTemplateColumns,lazy:layout!==el,
    sections:[...layout.querySelectorAll(':scope>.cops-section')].map(s=>{const b=s.getBoundingClientRect();return{title:s.querySelector('.cops-section-title')?.textContent,left:b.left,right:b.right,top:b.top,bottom:b.bottom};}),
    ids:[...el.querySelectorAll('[id]')].map(n=>n.id)};});
   const slurm=maintenance.sections.find(s=>s.title==='Slurm Maintenance'),oob=maintenance.sections.find(s=>s.title==='Out-of-Band Management');
   check(appearance+'/'+width+' actual Maintenance sections use the intended responsive layout',!!slurm&&!!oob&&(width>=1440?
    maintenance.display==='grid'&&oob.left>=slurm.right+8&&Math.abs(oob.top-slurm.top)<=1:
    Math.abs(oob.left-slurm.left)<=1&&oob.top>=slurm.bottom-1),JSON.stringify(maintenance));
   const shell=maintenance.sections.find(s=>s.title==='Shell');
   if(width>=1440)check(appearance+'/'+width+' Maintenance Shell follows Slurm without stretched rows',!!shell&&shell.top-slurm.bottom>=0&&shell.top-slurm.bottom<=20,JSON.stringify(maintenance.sections));
   if(width===390){const keys=await page.locator('.modal.in .tab-pane.active .cops-control-grid>.cops-kv>.cops-kv-key').evaluateAll(els=>els.map(el=>({text:el.textContent,height:el.getBoundingClientRect().height,basis:getComputedStyle(el).flexBasis})));check(appearance+'/'+width+' Maintenance labels retain content without inherited desktop-height gaps',keys.length>0&&keys.every(k=>k.basis==='auto'&&k.height<90),JSON.stringify(keys));}
   await maintenanceAccess(appearance+'/'+width);await shot(appearance,width,'node340-Maintenance-last-controls');
   await page.locator('.modal.in .modal-footer [data-dismiss="modal"]').click();await page.waitForSelector('.modal.in',{state:'hidden'});
   await page.locator('.cops-slot[data-cops-value="node341"]').click();
   await page.waitForSelector('.modal.in .cops-node-workspace',{timeout:30000});await selectTab('Overview');
   await page.waitForSelector('.modal.in .tab-pane.active .cops-ds-card',{timeout:15000});
   const unavailable=await shot(appearance,width,'node341-Overview-unavailable');
   const power=await page.locator('.modal.in .tab-pane.active .cops-ds-card').filter({has:page.locator('.cops-ds-card-header',{hasText:/^Power$/})}).innerText();
   check(appearance+'/'+width+' powered-off no-reading state remains distinct from zero',
    truth.unavailable.power_state==='off'&&truth.unavailable.power_status==='not_collected'&&
    unavailable.text.toUpperCase().includes('OFF')&&power.toLowerCase().includes('not collected')&&!/\b0\s*W\b/.test(power),power);
   await page.locator('.modal.in .modal-footer [data-dismiss="modal"]').click();await page.waitForSelector('.modal.in',{state:'hidden'});
  }
 }catch(error){check('actual hardware workflow completes',false,error.stack);if(page){await page.screenshot({path:path.join(OUT,'failure.png'),animations:'disabled'}).catch(()=>{});
  fs.writeFileSync(path.join(OUT,'failure-dom.html'),await page.content().catch(()=>''));}}
 finally{
  const audit=path.join(WORK,'hardware-placement-audit.json');if(fs.existsSync(audit))fs.copyFileSync(audit,path.join(OUT,'placement-audit.json'));
  if(context){await context.tracing.stop({path:path.join(OUT,'workflow.zip')});await context.close();}if(browser)await browser.close();
  check('entire-context console/page errors',errors.length===0,JSON.stringify(errors));
  check('no failed browser resource requests',requests.length===0,JSON.stringify(requests));
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,requests,captures,rackGeometry,componentEvidence,truth,limits:[...(polishOnly?['Focused drawer polish proof; rack modes intentionally not repeated in this run.']:[]),'Private synthetic hardware fixture only; original placements/snapshots preserved.','No operational control, enrollment, collection or live endpoint action was dispatched.','Before source may fail newly required focus/contrast/layout checks; raw outcomes are retained.']},null,2));
  console.log('Mission Control actual hardware: '+results.filter(r=>r.ok).length+'/'+results.length+' passed');if(results.some(r=>!r.ok))process.exitCode=1;
 }
})();
