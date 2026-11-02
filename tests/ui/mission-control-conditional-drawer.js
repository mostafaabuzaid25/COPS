// Real conditional drawer/API proof. All state and mock endpoints are private.
const fs=require('fs'),path=require('path'),http=require('http'),{execFileSync}=require('child_process');
const {chromium}=require('playwright'),configureContext=require('./mission-control-browser-context');
const {PNG}=require(path.join(path.dirname(require.resolve('playwright-core')),'lib/utilsBundle.js'));
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Guarded private loopback fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY','COPS_COLLECTION_DIR','COPS_RETIRED_ASSETS_DIR'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Private '+key+' required');
const clusterOnly=process.env.COPS_MCP_SURFACES==='cluster-layout';
const OUT=path.join(RESULTS,'mission-control-conditional-drawer');fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],failedRequests=[],mockRequests=[],captures=[],clusterContrasts=[];
const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
const activity={active_users:2,active_sessions:3,login_rate_per_hour:1.25,auth_failures_per_hour:0,users:[
 {user:'fixture-login-alice',sessions:2,cpu_pct:0,memory_mb:256,processes:3,longest_session:'1h 02m',source:'sshd'},
 {user:'fixture-login-bob',sessions:1,cpu_pct:12.5,memory_mb:4096,processes:17,longest_session:'0h 10m',source:'sshd'}]};
const cluster={
 '/api/v1/slurm/cluster_name':{cluster_name:'fixture-conditional-cluster'},
 '/api/v1/slurm/health':{status:'ok',version:'24.11.5'},
 '/api/v1/slurm/jobs':{jobs:[{state:'RUNNING'},{state:'RUNNING'},{state:'PENDING'}]},
 '/api/v1/slurm/nodes':{nodes:[{name:'fixture-cpu01'},{name:'fixture-cpu02'},{name:'fixture-gpu01'},{name:'fixture-login01'}]},
 '/api/v1/slurm/partitions':{partitions:[{name:'fixture-main',state:'up'},{name:'fixture-gpu',state:'down'}]}};
const port=Number(process.env.COPS_AGENT_PORT);if(!port||port===3835)throw Error('Ephemeral fixture Agent port required');
const server=http.createServer((req,res)=>{
 mockRequests.push({method:req.method,path:req.url,at:Date.now()});res.setHeader('Content-Type','application/json');
 if(req.method!=='GET'){res.writeHead(405);res.end(JSON.stringify({ok:false,error:'read-only fixture'}));return;}
 const value=req.url==='/api/v1/agent/user-activity'?{ok:true,data:activity}:cluster[req.url]?{ok:true,data:cluster[req.url]}:
  {ok:true,node:'fixture-conditional',collected_at:new Date().toISOString(),cpu:{packages:[]},memory:{used_pct:0}};
 res.end(JSON.stringify(value));
});
let browser,context,page,truth,sessions;
async function nav(value){
 const enteringConfig=value==='Config'&&await page.locator('#main_nav li.active a').getAttribute('data-value')!=='Config';
 if(enteringConfig)await page.evaluate(()=>window.__conditionalConfigBefore=document.querySelector('#config_view>.cops-admin-root'));
 if(await page.locator('.cops-nav-toggle').isVisible()){
  if(await page.locator('.cops-nav-menu').getAttribute('open')===null)await page.locator('.cops-nav-toggle').click();
  await page.locator('.cops-nav-menu-list [data-nav-value='+JSON.stringify(value)+']').click();
 }else await page.locator('#main_nav a[data-value='+JSON.stringify(value)+']').click();
 await page.waitForFunction(v=>document.querySelector('#main_nav li.active a')?.dataset.value===v,value);
 // config_view depends on main_nav. Re-entry replaces its cached root; do
 // not click a nested control in the old root before that real output arrives.
 if(enteringConfig)await page.waitForFunction(()=>{const root=document.querySelector('#config_view>.cops-admin-root');return root&&root!==window.__conditionalConfigBefore&&!document.querySelector('#config_view.recalculating');},null,{timeout:30000});
}
async function adminAssets(){
 const current=await page.evaluate(()=>document.querySelector('#admin_body>.cops-admin-section')?.dataset.adminSection);
 if(current!=='assets'){
  await page.evaluate(()=>window.__conditionalAssetsBefore=document.querySelector('#admin_body>.cops-admin-section'));
  const link=page.locator('.cops-admin-nav a[data-admin-section="assets"]');
  if(await link.isVisible())await link.click();else{
   if(await page.locator('.cops-admin-nav-drawer').getAttribute('open')===null)await page.locator('.cops-admin-nav-toggle').click();
   await page.locator('.cops-admin-nav-drawer a[data-admin-section="assets"]').click();
  }
  await page.waitForFunction(()=>{const root=document.querySelector('#admin_body:not(.recalculating)>.cops-admin-section[data-admin-section="assets"]');return root&&root!==window.__conditionalAssetsBefore;},null,{timeout:30000});
 }
 // A repeated click on the current Assets nav sends a new priority event and
 // remounts its body. Avoid that unrelated action; wait for the real child UI.
 await page.waitForSelector('#admin_body:not(.recalculating)>.cops-admin-section[data-admin-section="assets"] #inventory_view:not(.recalculating) #cfg_inventory_asset_tabs.shiny-bound-input',{timeout:30000});
}
async function appearance(value){if(await page.getAttribute('html','data-theme')!==value){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};await page.waitForFunction(v=>document.documentElement.dataset.theme===v,value);}
async function tab(value){await page.locator('.modal.in #node_tabs a[data-value='+JSON.stringify(value)+']').click();await page.waitForFunction(v=>document.querySelector('.modal.in #node_tabs li.active a')?.dataset.value===v,value);}
async function close(){await page.locator('.modal.in .modal-footer [data-dismiss="modal"]').click();await page.waitForSelector('.modal.in',{state:'detached'});}
async function shot(role,mode,width,name){
 const directory=path.join(OUT,role,mode,String(width));fs.mkdirSync(directory,{recursive:true});
 const dom=await page.evaluate(()=>({theme:document.documentElement.dataset.theme,viewport:innerWidth,
  activeTab:document.querySelector('.modal.in #node_tabs li.active a')?.dataset.value,
  text:document.querySelector('.modal.in')?.innerText||'',documentOverflow:document.documentElement.scrollWidth-innerWidth,
  bodyOverflow:document.body.scrollWidth-document.body.clientWidth,
  ids:[...document.querySelectorAll('.modal.in [id]')].map(e=>e.id),
  header:(()=>{const b=document.querySelector('.modal.in .modal-body'),h=b?.querySelector('.cops-node-hero');return b&&h?{bodyTop:b.getBoundingClientRect().top,heroTop:h.getBoundingClientRect().top,bodyScrollTop:b.scrollTop}:null;})()}));
 await page.screenshot({path:path.join(directory,name+'.png'),animations:'disabled'});
 fs.writeFileSync(path.join(directory,name+'.json'),JSON.stringify(dom,null,2));captures.push({role,mode,width,name,...dom});
 check(role+'/'+mode+'/'+width+'/'+name+' full viewport contains drawer',dom.documentOverflow<=1&&dom.bodyOverflow<=1,JSON.stringify({document:dom.documentOverflow,body:dom.bodyOverflow}));
 if(dom.header)check(role+'/'+mode+'/'+width+'/'+name+' identity remains pinned',dom.header.bodyScrollTop===0&&dom.header.heroTop>=dom.header.bodyTop-1,JSON.stringify(dom.header));return dom;
}
async function clusterGeometry(mode,width){
 const cards=await page.locator('.modal.in .tab-pane.active .cops-ds-kpi').evaluateAll(els=>els.map(card=>{
  const el=card.querySelector('.cops-ds-kpi-value'),range=document.createRange();range.selectNodeContents(el);
  const b=card.getBoundingClientRect();return{label:card.querySelector('.cops-ds-kpi-label')?.textContent.trim(),value:el.textContent.trim(),left:b.left,right:b.right,
   client:el.clientWidth,scroll:el.scrollWidth,lines:[...range.getClientRects()].map(r=>({left:r.left,right:r.right,top:r.top,bottom:r.bottom}))};
 }));
 const expected=[['Cluster','fixture-conditional-cluster'],['Slurm','24.11.5'],['Nodes','4'],['Partitions','2'],['Jobs','3']];
 check(mode+'/'+width+' all Cluster KPI labels and complete values remain exact',
  JSON.stringify(cards.map(c=>[c.label,c.value]))===JSON.stringify(expected),JSON.stringify(cards));
 check(mode+'/'+width+' every KPI text range stays inside its own card boundary',
  cards.length===5&&cards.every(c=>c.scroll<=c.client+1&&c.lines.every(r=>r.left>=c.left-1&&r.right<=c.right+1)),JSON.stringify(cards));
 const inner=page.locator('.modal.in .cops-node-tabs>.tabbable>.tab-content');
 const last=page.locator('.modal.in .tab-pane.active code').last();await last.scrollIntoViewIfNeeded();
 const point=await inner.evaluate(el=>{const b=el.getBoundingClientRect();return{x:b.right-20,y:Math.min(innerHeight-75,b.bottom-15)};});
 await page.mouse.move(point.x,point.y);
 for(let n=0;n<4;n++){await page.mouse.wheel(0,5000);if(await inner.evaluate(el=>el.scrollTop>=el.scrollHeight-el.clientHeight-1))break;await page.waitForFunction(()=>{const el=document.querySelector('.modal.in .cops-node-tabs>.tabbable>.tab-content');return el.scrollTop>=el.scrollHeight-el.clientHeight-1;},null,{timeout:500}).catch(()=>{});}
 const pan=await last.evaluate(el=>{const b=el.getBoundingClientRect(),inner=el.closest('.tab-content'),i=inner.getBoundingClientRect(),body=el.closest('.modal-body'),h=body.querySelector('.cops-node-hero').getBoundingClientRect();return{last:el.textContent,lastTop:b.top,lastBottom:b.bottom,innerTop:i.top,innerBottom:i.bottom,scroll:inner.scrollTop,max:inner.scrollHeight-inner.clientHeight,bodyScroll:body.scrollTop,bodyTop:body.getBoundingClientRect().top,heroTop:h.top};});
 check(mode+'/'+width+' native pane reaches the final partition with pinned identity',
  pan.last==='fixture-gpu'&&pan.lastTop>=pan.innerTop-1&&pan.lastBottom<=pan.innerBottom+1&&pan.scroll>=pan.max-1&&pan.bodyScroll===0&&pan.heroTop>=pan.bodyTop-1,JSON.stringify(pan));
 await shot('root',mode,width,'mcp-head01-Cluster-final-partition');
}
async function clusterContrast(mode,width){
 const badge=page.locator('.modal.in .cops-node-cluster-label').first();
 if(!await badge.count()){check(mode+'/'+width+' source cluster label exists',false);return;}
 const style=await badge.evaluate(el=>{
  const s=getComputedStyle(el),c=document.createElement('canvas'),ctx=c.getContext('2d');c.width=1;c.height=1;
  ctx.fillStyle=s.color;ctx.fillRect(0,0,1,1);
  return{text:el.textContent,foreground:s.color,foregroundRGBA:[...ctx.getImageData(0,0,1,1).data],background:s.backgroundColor,border:s.borderTopColor,customHue:s.getPropertyValue('--node-cluster-color').trim(),fontSize:s.fontSize};
 });
 const folder=path.join(OUT,'contrast',mode,String(width));fs.mkdirSync(folder,{recursive:true});
 const file=path.join(folder,'actual-node-cluster-label.png');
 const png=PNG.sync.read(await badge.screenshot({path:file,animations:'disabled'}));
 const lum=rgb=>{const c=rgb.map(x=>{x=x/255;return x<=.04045?x/12.92:Math.pow((x+.055)/1.055,2.4);});return c[0]*.2126+c[1]*.7152+c[2]*.0722;};
 const samples=[];
 for(const y of [2,png.height-3])for(const fraction of [.3,.5,.7]){
  const x=Math.min(png.width-1,Math.max(0,Math.floor(png.width*fraction))),i=(y*png.width+x)*4,bg=[...png.data.slice(i,i+3)],alpha=style.foregroundRGBA[3]/255;
  const fg=style.foregroundRGBA.slice(0,3).map((c,n)=>c*alpha+bg[n]*(1-alpha)),a=lum(fg),b=lum(bg);
  samples.push({x,y,backgroundRGB:bg,contrast:(Math.max(a,b)+.05)/(Math.min(a,b)+.05)});
 }
 const value={mode,width,...style,samples,minimumContrast:Math.min(...samples.map(s=>s.contrast)),file:path.relative(OUT,file)};
 clusterContrasts.push(value);fs.writeFileSync(path.join(folder,'actual-node-cluster-label.json'),JSON.stringify(value,null,2));
 check(mode+'/'+width+' actual cluster label has AA foreground against composited badge background',value.minimumContrast>=4.5,JSON.stringify(value));
}
async function tablePan(selector,label){
 const wrap=page.locator(selector);await wrap.scrollIntoViewIfNeeded();
 const before=await wrap.evaluate(el=>({max:el.scrollWidth-el.clientWidth,overflow:getComputedStyle(el).overflowX,cells:[...el.querySelectorAll('th,td')].map(c=>c.textContent)}));
 if(before.max>1){
  const point=await wrap.evaluate(el=>{const b=el.getBoundingClientRect();return{x:Math.min(innerWidth-30,b.right-20),y:Math.max(b.top+12,Math.min(innerHeight-85,b.bottom-12))};});
  await page.mouse.move(point.x,point.y);
  for(let i=0;i<5;i++){await page.mouse.wheel(5000,0);if(await wrap.evaluate(el=>el.scrollLeft>=el.scrollWidth-el.clientWidth-1))break;await page.waitForFunction(selector=>{const el=document.querySelector(selector);return el.scrollLeft>=el.scrollWidth-el.clientWidth-1;},selector,{timeout:500}).catch(()=>{});}
 }
 const after=await wrap.evaluate(el=>({left:el.scrollLeft,max:el.scrollWidth-el.clientWidth,right:el.getBoundingClientRect().right,last:el.querySelector('tbody tr:last-child td:last-child').getBoundingClientRect().right,cells:[...el.querySelectorAll('th,td')].map(c=>c.textContent)}));
 check(label+' native dense-table access retains every full cell through the final column',
  before.overflow==='auto'&&after.left>=after.max-1&&after.last<=after.right+1&&JSON.stringify(before.cells)===JSON.stringify(after.cells),JSON.stringify({before,after}));
}
async function open(node){
 await page.locator('#rack_search').fill('MC-COND');
 await page.waitForSelector('.cops-slot[data-cops-value='+JSON.stringify(node.name)+']',{timeout:30000});
 await page.locator('.cops-slot[data-cops-value='+JSON.stringify(node.name)+']').click();
 await page.waitForSelector('.modal.in .cops-node-workspace',{timeout:30000});
 const actual=await page.locator('.modal.in #node_tabs a[data-value]').evaluateAll(els=>els.map(e=>e.dataset.value));
 check(node.name+' exact conditional tab contract',JSON.stringify(actual)===JSON.stringify(node.expected_tabs),JSON.stringify(actual));
}
(async()=>{
 try{
  await new Promise(resolve=>server.listen(port,'127.0.0.1',resolve));
  const roles=execFileSync('Rscript',['--vanilla','tests/ui/mission-control-role-seed.R',WORK],{env:process.env,encoding:'utf8',timeout:60000});
  sessions=JSON.parse(roles.split('\n').find(s=>s.startsWith('ROLE_SESSIONS=')).slice('ROLE_SESSIONS='.length));
  console.log(execFileSync('Rscript',['--vanilla','tests/ui/mission-control-conditional-drawer-seed.R',WORK],{env:process.env,encoding:'utf8',timeout:120000}));
  truth=JSON.parse(fs.readFileSync(path.join(WORK,'conditional-truth.json'),'utf8'));fs.writeFileSync(path.join(OUT,'source-truth.json'),JSON.stringify(truth,null,2));
  check('canonical conditional fixture preserves all original source records',truth.original_placements_preserved&&truth.original_snapshots_preserved);
  check('actual Activity service rejects restricted principal before transport',truth.denied_activity.ok===false&&truth.denied_activity.error.status==='forbidden');
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  for(const role of (clusterOnly?['root']:['root','viewer'])){
   const principal=sessions.find(s=>s.role===role);context=await browser.newContext({viewport:{width:1920,height:1080}});
   await configureContext(context,errors,'conditional-'+role,{token:principal.token,appearance:'light'});
   context.on('requestfailed',r=>failedRequests.push({url:r.url(),error:r.failure()?.errorText}));
   await context.tracing.start({screenshots:true,snapshots:false,sources:true});page=await context.newPage();
   await page.goto(BASE+'/?tab=Racks',{waitUntil:'domcontentloaded'});await page.waitForSelector('#rack_view .cops-rack-wrap',{timeout:90000});
   for(const width of [1920,1440,768,390])for(const mode of ['light','dark']){
    await page.setViewportSize({width,height:width===1920?1080:width===1440?900:width===768?1024:844});await appearance(mode);await nav('Racks');
    for(const node of truth.nodes.filter(n=>clusterOnly?n.name==='mcp-head01':n.tab!=='Retirement'&&(role==='root'||n.tab==='Activity'))){
     await open(node);if(role==='root'&&node.name==='mcp-head01')await clusterContrast(mode,width);await tab(node.tab);
     if(node.tab==='Cluster'){
      await page.waitForFunction(()=>document.querySelector('.modal.in .tab-pane.active')?.innerText.includes('fixture-conditional-cluster'),null,{timeout:30000});
      const dom=await shot(role,mode,width,node.name+'-Cluster');
      check(role+'/'+mode+'/'+width+'/'+node.name+' actual Agent cluster endpoints preserve data',
       ['fixture-conditional-cluster','24.11.5','RUNNING: 2','PENDING: 1','fixture-main','fixture-gpu'].every(v=>dom.text.includes(v)),dom.text);
      if(clusterOnly)await clusterGeometry(mode,width);
     }else if(node.tab==='Group'){
      await page.waitForFunction(()=>document.querySelector('.modal.in .tab-pane.active')?.innerText.includes('Fixture storage hardware group'),null,{timeout:15000});
      const dom=await shot(role,mode,width,node.name+'-Group');
      check(role+'/'+mode+'/'+width+' non-Slurm Group retains canonical name and type',dom.text.includes('Fixture storage hardware group')&&dom.text.includes('Hardware (non-Slurm)'),dom.text);
     }else if(role==='root'){
      await page.waitForFunction(()=>{const pane=document.querySelector('.modal.in .tab-pane.active');return pane&&(pane.querySelector('#activity_load')||pane.textContent.includes('fixture-login-alice'));},null,{timeout:15000});
      if(await page.locator('.modal.in #activity_load').count())await page.locator('.modal.in #activity_load').click();
      await page.waitForFunction(()=>document.querySelector('.modal.in #node_activity_body')?.innerText.includes('fixture-login-alice'),null,{timeout:20000});
      const dom=await shot(role,mode,width,node.name+'-Activity');
      const table=await page.locator('.modal.in #node_activity_body table').evaluate(el=>({headers:[...el.querySelectorAll('th')].map(e=>e.textContent.trim()),rows:[...el.querySelectorAll('tbody tr')].map(r=>[...r.cells].map(c=>c.textContent.trim()))}));
      check(role+'/'+mode+'/'+width+' authorized Activity retains every field and genuine zero',
       JSON.stringify(table.headers)===JSON.stringify(['User','Sessions','CPU %','Memory MB','Processes','Longest session','Source'])&&
       JSON.stringify(table.rows)===JSON.stringify([
        ['fixture-login-alice','2','0','256','3','1h 02m','Sshd'],
        ['fixture-login-bob','1','12.5','4096','17','0h 10m','Sshd']])&&dom.text.includes('1.25'),JSON.stringify(table));
      await tablePan('.modal.in #node_activity_body .cops-table-wrap',role+'/'+mode+'/'+width+'/Activity');
     }else{
      await page.waitForFunction(()=>document.querySelector('.modal.in .tab-pane.active')?.innerText.includes('user:activity:read'),null,{timeout:15000});
      const dom=await shot(role,mode,width,node.name+'-Activity-denied');
      check(role+'/'+mode+'/'+width+' Activity grant boundary has reason and no protected users/control',
       dom.text.includes('user:activity:read')&&!dom.text.includes('fixture-login-alice')&&await page.locator('.modal.in #activity_load').count()===0,dom.text);
     }
     await close();
    }
    if(role==='root'&&!clusterOnly){
     await nav('Config');await page.waitForSelector('.cops-admin-root',{timeout:30000});await adminAssets();
     await page.locator('.cops-admin-section[data-admin-section="assets"] .nav a[data-value="Retired Assets"]').click();
     await page.waitForFunction(()=>document.querySelector('#admin_body .nav li.active>a')?.dataset.value==='Retired Assets',null,{timeout:15000});
     const row=page.locator('#retired_inventory_table tbody tr').filter({hasText:'mcp-retired01'});
     await row.waitFor({timeout:30000});await row.locator('td').first().click();await page.waitForSelector('.modal.in .cops-node-workspace',{timeout:30000});
     const node=truth.nodes.find(n=>n.tab==='Retirement'),actual=await page.locator('.modal.in #node_tabs a[data-value]').evaluateAll(els=>els.map(e=>e.dataset.value));
     check(mode+'/'+width+' exact retired conditional tab contract',JSON.stringify(actual)===JSON.stringify(node.expected_tabs),JSON.stringify(actual));
     await tab('Retirement');await page.waitForFunction(()=>document.querySelector('.modal.in .tab-pane.active')?.innerText.includes('Synthetic lifecycle archive verification'),null,{timeout:15000});
     const retirement=await shot(role,mode,width,'mcp-retired01-Retirement');
     check(mode+'/'+width+' archive retains reason/identity/location with operational controls absent',
      ['Synthetic lifecycle archive verification','mcp-retired01','MC-COND','24','root'].every(v=>retirement.text.includes(v))&&
      !['refresh_node','retire_node','edit_layout','drain_node','resume_node'].some(id=>retirement.ids.includes(id)),retirement.text);
     await tab('Topology');await page.waitForSelector('.modal.in .cops-topology-canvas>svg',{timeout:15000});
     const svg=await page.locator('.modal.in .cops-topology-canvas>svg').evaluate(el=>({width:el.viewBox.baseVal.width,height:el.viewBox.baseVal.height,
      components:[...el.querySelectorAll(':scope>g.cops-topo-component')].map(g=>({id:g.dataset.id,type:g.dataset.type,index:g.dataset.idx,label:g.dataset.label})),
      buttons:el.querySelectorAll('[role="button"],[tabindex]').length}));
     await shot(role,mode,width,'mcp-retired01-Topology-read-only');
     check(mode+'/'+width+' archived topology remains exact and has no inert component buttons',svg.width===truth.retired_svg.width&&svg.height===truth.retired_svg.height&&
      JSON.stringify(svg.components)===JSON.stringify(truth.retired_svg.components)&&svg.buttons===0&&await page.locator('.modal.in #cops_topology_main,.modal.in #cops_topo_callout').count()===0,JSON.stringify(svg));
     await tab('SEL');await page.waitForSelector('.modal.in .cops-sel-table',{timeout:15000});const sel=await shot(role,mode,width,'mcp-retired01-SEL-read-only');
     check(mode+'/'+width+' archived SEL preserves full evidence and no live controls',
      ['2026-10-01 08:30:00','CPU1 Temperature','Fixture archived upper critical temperature event','Controls are disabled for retired assets.'].every(v=>sel.text.includes(v))&&/\bCRITICAL\b/.test(sel.text)&&
      await page.locator('.modal.in #sel_refresh_btn,.modal.in #sel_clear_btn,.modal.in #sel_export_btn').count()===0,sel.text);
     await tablePan('.modal.in .cops-sel-table-wrap',mode+'/'+width+'/archivedSEL');await close();
    }
   }
   await context.tracing.stop({path:path.join(OUT,role+'-workflow.zip')});await context.close();context=null;
  }
 }catch(error){check('conditional drawer workflow completes',false,error.stack);if(page){await page.screenshot({path:path.join(OUT,'failure.png'),animations:'disabled'}).catch(()=>{});fs.writeFileSync(path.join(OUT,'failure-dom.html'),await page.content().catch(()=>''));}}
 finally{
  if(context){await context.tracing.stop({path:path.join(OUT,'incomplete-workflow.zip')});await context.close();}if(browser)await browser.close();await new Promise(resolve=>server.close(resolve));
  check('all mock Agent requests remain read-only',mockRequests.every(r=>r.method==='GET'),JSON.stringify(mockRequests));
  check('actual Cluster renderer consumes all five Agent endpoints',Object.keys(cluster).every(p=>mockRequests.some(r=>r.path===p)),JSON.stringify(mockRequests.map(r=>r.path)));
  if(!clusterOnly)check('authorized Activity control reaches the real Agent service transport',mockRequests.some(r=>r.path==='/api/v1/agent/user-activity'));
  check('entire-context console/page errors',errors.length===0,JSON.stringify(errors));check('no failed browser requests',failedRequests.length===0,JSON.stringify(failedRequests));
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,failedRequests,mockRequests,captures,clusterContrasts,truth,limits:[...(clusterOnly?['Focused Cluster layout/contrast family only; Activity, viewer and archive workflows refer to complete conditional-after04 proof.']:[]),'Private canonical fixture only; no live identity/configuration or node was changed.','Only read requests reach the loopback mock Agent; archive creation occurs in guarded fixture preparation.',clusterOnly?'Only root browser rendering is exercised in this focused mode; complete viewer UI evidence is conditional-after04.':'Root and existing default viewer capability maps are tested.']},null,2));
  console.log('Conditional drawer proof: '+results.filter(r=>r.ok).length+'/'+results.length+' passed');if(results.some(r=>!r.ok))process.exitCode=1;
 }
})();
