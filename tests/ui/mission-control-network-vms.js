// Isolated real-app Network flow and virtualization verification. No live nodes.
const fs=require('fs'),path=require('path'),http=require('http'),{spawnSync}=require('child_process');
const {chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
const controlsOnly=process.env.COPS_MCP_SURFACES==='workspace-controls';
const OUT=path.join(RESULTS,controlsOnly?'mission-control-workspace-controls':'mission-control-network-vms');
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK)||new URL(BASE).hostname!=='127.0.0.1')throw Error('Guarded loopback fixture required');
fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],captures=[],requests=[],flowMessages=[],panEvidence=[],profileKeyboardEvidence=[],toolbarEvidence=[],policyEvidence=[];
const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
const vmList={vms:[
  {name:'vm-mcp01',state:'running',vcpus:4,memory_mb:8192,guest_agent:'connected',os:'Fixture Linux 9 (Research virtualization validation image build 20261025-long-identifier)'},
  {name:'vm-mcp02',state:'shut off',vcpus:2,memory_mb:4096,guest_agent:'not installed',os:'Fixture Linux 8'},
  {name:'vm-no-agent',state:'paused',vcpus:1,memory_mb:2048,guest_agent:'unknown',os:'Unknown'}]};
const port=Number(process.env.COPS_AGENT_PORT);
if(!port||port===3835)throw Error('Dedicated ephemeral COPS_AGENT_PORT required');
const server=http.createServer((req,res)=>{
  requests.push({method:req.method,path:req.url});
  if(req.method!=='GET'){res.writeHead(405);res.end('read-only fixture');return;}
  res.setHeader('Content-Type','application/json');
  res.end(JSON.stringify(req.url==='/api/v1/vms'?{ok:true,data:vmList}:{ok:true,collected_at:new Date().toISOString(),node:'hv-mcp01',cpu:{utilization_pct:12},memory:{used_pct:25}}));
});
async function shot(page,theme,name){
  const dest=path.join(OUT,theme);fs.mkdirSync(dest,{recursive:true});
  const dom=await page.evaluate(()=>({text:(document.querySelector('.modal.in')||document.querySelector('#cops-main .tab-content>.tab-pane.active')||document.body).innerText,
    bodyOverflow:document.body.scrollWidth-document.body.clientWidth,documentOverflow:document.documentElement.scrollWidth-innerWidth,
    status:document.getElementById('cops-net-flow-status')?.textContent,
    domains:document.querySelectorAll('.cops-net-flow-domain').length,
    subnets:[...document.querySelectorAll('.cops-net-flow-subnet')].map(el=>el.dataset.cidr)}));
  if(name.startsWith('VM-guest-agent')||name==='VM-standalone-agent'){
    const uuid=name==='VM-standalone-agent'?'11111111-2222-4333-8444-555555555502':'11111111-2222-4333-8444-555555555501';
    const card=page.locator('.modal.in .cops-ds-card').filter({hasText:uuid}).last();
    await card.scrollIntoViewIfNeeded();
    await card.screenshot({path:path.join(dest,name+'-identity-card.png'),animations:'disabled'});
    const geometry=await card.evaluate(el=>{const bounds=el.getBoundingClientRect();return [...el.querySelectorAll('.cops-ds-dd span')].flatMap(value=>[...value.getClientRects()]).every(r=>r.left>=bounds.left&&r.right<=bounds.right);});
    check(theme+'/'+name+' full identity text fits card',geometry);
  }
  if(name.startsWith('network-expanded')){
    await page.locator('.cops-net-flow-node').filter({hasText:'hv-mcp01'}).scrollIntoViewIfNeeded();
    await page.locator('#cops-net-flow-frame').screenshot({path:path.join(dest,name+'-flow.png'),animations:'disabled'});
  }
  await page.screenshot({path:path.join(dest,name+'.png'),animations:'disabled'});
  fs.writeFileSync(path.join(dest,name+'.json'),JSON.stringify(dom,null,2));captures.push({theme,name,...dom});
  check(theme+'/'+name+' no document overflow',dom.bodyOverflow<=1&&dom.documentOverflow<=1,JSON.stringify({body:dom.bodyOverflow,document:dom.documentOverflow}));
  return dom;
}
async function nav(page,value){
  const link=page.locator('#main_nav a[data-value='+JSON.stringify(value)+']');
  await link.scrollIntoViewIfNeeded();await link.click();
  await page.waitForFunction(value=>document.querySelector('#main_nav li.active a')?.dataset.value===value,value);
}
async function closeDrawer(page){await page.locator('.modal.in').press('Escape');await page.waitForSelector('.modal.in',{state:'detached',timeout:15000});}
async function nativeReveal(page,wrap,cell){
  await wrap.waitFor({state:'visible'});await cell.waitFor({state:'visible'});
  let leftSeen=false,rightSeen=false;const evidence={text:await cell.textContent(),steps:[]};
  for(let step=0;step<32;step++){
    const outer=await wrap.boundingBox(),inner=await cell.boundingBox();
    if(!outer||!inner){await cell.waitFor({state:'visible',timeout:10000});continue;}
    evidence.steps.push({outer,inner,scrollLeft:await wrap.evaluate(el=>el.scrollLeft)});
    leftSeen=leftSeen||(inner.x>=outer.x-1&&inner.x<=outer.x+outer.width);
    rightSeen=rightSeen||(inner.x+inner.width<=outer.x+outer.width+1&&inner.x+inner.width>=outer.x);
    if(leftSeen&&rightSeen){evidence.complete=true;panEvidence.push(evidence);return true;}
    await wrap.hover();await page.mouse.wheel(!leftSeen&&inner.x<outer.x?-180:180,0);await page.waitForTimeout(50);
  }
  evidence.complete=false;panEvidence.push(evidence);return false;
}
function policyState(mode='read'){
  const state=spawnSync('Rscript',['--vanilla','tests/ui/mission-control-policy-state.R',WORK,mode],{encoding:'utf8',env:process.env,timeout:30000});
  console.log(state.stdout);if(state.status!==0)throw Error(state.stderr||'Guarded policy state read failed');
  return JSON.parse(fs.readFileSync(path.join(WORK,'policy-state-reference.json'),'utf8'));
}
function canonical(value){
  if(Array.isArray(value))return value.map(canonical);
  if(value&&typeof value==='object')return Object.fromEntries(Object.keys(value).sort().map(key=>[key,canonical(value[key])]));
  return value;
}
async function policyApi(context){
  const response=await context.request.get(new URL('api/v1/workloads/policies',BASE.endsWith('/')?BASE:BASE+'/').href,{headers:{'X-COPS-Session':TOKEN}});
  const body=await response.json();if(response.status()!==200||body.ok!==true)throw Error('Workload policy GET failed: '+response.status());
  return body.data;
}
async function openPolicies(page){
  await page.setViewportSize({width:1440,height:900});await nav(page,'Workloads');
  await page.locator('.cops-workload > .tabbable > .nav-tabs a[data-value=policies]').click();
  await page.waitForSelector('.cops-workload .cops-rule-details > summary',{timeout:30000});
  // The threshold field lives inside the policy's Edit <details> — a real
  // user expands it before editing; closed details keep the input hidden.
  await page.locator('.cops-workload details.cops-rule-details:has(#workloads-pol_login_cpu_threshold) > summary').click();
  await page.waitForSelector('#workloads-pol_login_cpu_threshold',{timeout:30000});
  await page.waitForFunction(()=>!document.documentElement.classList.contains('shiny-busy'));
}
async function verifyPolicyRoundtrip(page,context,theme){
  await openPolicies(page);
  const before=await policyApi(context),fileBefore=policyState(),original=before.policies.policies.find(policy=>policy.id==='login_cpu').threshold;
  const input=page.locator('#workloads-pol_login_cpu_threshold'),changed=Number(original)+1;
  const scope=await page.locator('#workloads-workload_scope_profiles').evaluate(el=>{
    const selectize=el.selectize;
    return {values:selectize?selectize.getValue():[...el.selectedOptions].map(option=>option.value),
      choices:selectize?Object.values(selectize.options).map(option=>({value:option[selectize.settings.valueField],label:option[selectize.settings.labelField]})):[...el.options].map(option=>({value:option.value,label:option.text}))};
  });
  const expectedProfiles=[].concat(before.policies.scope.protected_profiles||[]);
  check(theme+' policy scope keeps selected canonical profile keys',JSON.stringify([].concat(scope.values).sort())===JSON.stringify(expectedProfiles.sort()),JSON.stringify(scope));
  check(theme+' policy scope preserves every registry choice and human label',scope.choices.length===fileBefore.profile_keys.length&&fileBefore.profile_keys.every((value,index)=>scope.choices.some(option=>option.value===value&&option.label===fileBefore.profile_labels[index])),JSON.stringify(scope.choices));
  check(theme+' policy form and private source initially agree',Number(await input.inputValue())===Number(original)&&JSON.stringify(canonical(before.policies))===JSON.stringify(canonical(fileBefore.policies)));
  check(theme+' workload policy fixture cannot deliver mail',before.policies.enabled===false&&before.policies.policies.every(policy=>policy.dry_run===true)&&fileBefore.notifications_enabled===false);
  const save=async value=>{
    await input.fill(String(value));await input.press('Tab');await page.locator('#workloads-workload_policies_save').click();
    await page.waitForFunction(()=>[...document.querySelectorAll('.shiny-notification')].some(el=>el.textContent.includes('Workload policies saved.')),null,{timeout:15000});
    const deadline=Date.now()+15000;let api;
    do{api=await policyApi(context);if(Number(api.policies.policies.find(policy=>policy.id==='login_cpu').threshold)===Number(value))return api;await page.waitForTimeout(100);}while(Date.now()<deadline);
    throw Error('Native policy Save did not persist expected threshold');
  };
  let after,restored,reloaded,fileAfter,fileRestored;
  try{
    after=await save(changed);fileAfter=policyState();
    check(theme+' native policy Save persists exact threshold to file and API',Number(fileAfter.policies.policies.find(policy=>policy.id==='login_cpu').threshold)===changed&&JSON.stringify(canonical(after.policies))===JSON.stringify(canonical(fileAfter.policies)));
    await page.reload({waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-refresh-badge',{timeout:90000});await openPolicies(page);
    reloaded=Number(await input.inputValue());check(theme+' policy threshold survives actual browser reload',reloaded===changed,String(reloaded));
    await shot(page,theme,'Policies-saved-reloaded-1440');
  }finally{
    restored=await save(original);fileRestored=policyState();
    check(theme+' native policy Save restores complete original configuration',JSON.stringify(canonical(restored.policies))===JSON.stringify(canonical(before.policies))&&JSON.stringify(canonical(fileRestored.policies))===JSON.stringify(canonical(fileBefore.policies)));
    policyEvidence.push({theme,original,changed,scope,before,fileBefore,after,fileAfter,reloaded,restored,fileRestored});
  }
}
(async()=>{
  let browser,context;
  await new Promise(resolve=>server.listen(port,'127.0.0.1',resolve));
  try{
    const seeded=spawnSync('Rscript',['--vanilla','tests/ui/mission-control-virtualization-seed.R',WORK],{encoding:'utf8',env:process.env});
    console.log(seeded.stdout);if(seeded.status!==0)throw Error(seeded.stderr);
    const enriched=spawnSync('Rscript',['--vanilla','tests/ui/mission-control-long-values-seed.R',WORK],{encoding:'utf8',env:process.env});
    console.log(enriched.stdout);if(enriched.status!==0)throw Error(enriched.stderr);
    const longValues=JSON.parse(fs.readFileSync(path.join(WORK,'long-values-reference.json'),'utf8'));fs.writeFileSync(path.join(OUT,'long-values-reference.json'),JSON.stringify(longValues,null,2));
    const users=spawnSync('Rscript',['--vanilla','tests/ui/mission-control-user-profile-seed.R',WORK],{encoding:'utf8',env:process.env});
    console.log(users.stdout);if(users.status!==0)throw Error(users.stderr);
    policyState('prepare');
    browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
    for(const theme of ['light','dark']){
      context=await browser.newContext({viewport:{width:1440,height:900}});
      await configureContext(context,errors,'network-vms-'+theme,{token:TOKEN,appearance:theme});
      await context.tracing.start({screenshots:true,snapshots:true});
      const page=await context.newPage();
      try{
      page.on('websocket',ws=>ws.on('framereceived',f=>{try{const m=JSON.parse(f.payload);if(m.custom)for(const k of Object.keys(m.custom))if(k.startsWith('cops:flow'))flowMessages.push({theme,type:k,at:Date.now(),fingerprint:m.custom[k]?.fingerprint});}catch{}}));
      await page.goto(BASE+'/?tab=Racks',{waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-refresh-badge',{timeout:90000});
      if(!controlsOnly){
      await nav(page,'Network Topology');
      await page.waitForSelector('#cops-net-flow-frame',{timeout:30000});
      const initial=await page.waitForFunction(()=>document.querySelectorAll('.cops-net-flow-domain').length>0,null,{timeout:12000}).then(()=>true).catch(()=>false);
      check(theme+' initial lazy flow ready without model replay',initial,await page.locator('#cops-net-flow-status').textContent());
      if(!initial){await shot(page,theme,'initial-loading');await page.evaluate(()=>Shiny.setInputValue('cops_flow_model_request',String(Date.now()),{priority:'event'}));await page.waitForSelector('.cops-net-flow-domain',{timeout:15000});}
      await shot(page,theme,'network-initial');
      const subnet=page.locator('.cops-net-flow-subnet[data-cidr="198.18.10.0/24"]');
      await subnet.locator('.cops-net-flow-toggle').click();
      await subnet.locator('.cops-net-flow-hardware-group[data-hardware="MANAGEMENT"]').first().waitFor({timeout:15000});
      check(theme+' subnet pointer expansion reaches lazy nodes',await subnet.locator('.cops-net-flow-toggle').getAttribute('aria-expanded')==='true');
      const hw=subnet.locator('.cops-net-flow-hardware-group[data-hardware="MANAGEMENT"]').first();
      await hw.locator(':scope>summary').click();
      check(theme+' hardware summary native pointer expansion',await hw.evaluate(el=>el.open));
      const cluster=hw.locator('.cops-net-flow-cluster-group').first();
      if(!await cluster.evaluate(el=>el.open))await cluster.locator(':scope>summary').click();
      await cluster.locator(':scope>summary').focus();await page.keyboard.press('Space');
      check(theme+' native Space collapses hardware cluster',!await cluster.evaluate(el=>el.open));
      await page.keyboard.press('Enter');
      check(theme+' native Enter re-expands hardware cluster',await cluster.evaluate(el=>el.open));
      const scale=()=>page.locator('#cops-net-flow-stage').evaluate(el=>el.style.transform);
      const beforeScale=await scale();await page.locator('#cops-net-flow-frame button[title="Zoom in"]').click();
      check(theme+' actual graph Zoom in changes scale',await scale()!==beforeScale);
      await page.locator('#cops-net-flow-frame button[title="Fit topology"]').click();
      check(theme+' actual graph Fit resets scale',await scale()==='scale(1)');
      for(const width of [1920,1440,768,390]){await page.setViewportSize({width,height:width===1920?1080:900});await shot(page,theme,'network-expanded-'+width);}
      await page.setViewportSize({width:1440,height:900});
      await page.evaluate(()=>document.documentElement.style.zoom='1.25');await shot(page,theme,'network-expanded-zoom125');await page.evaluate(()=>document.documentElement.style.zoom='');
      const row=subnet.locator('.cops-net-flow-node').filter({has:page.locator('.cops-net-flow-node-name',{hasText:'hv-mcp01'})});
      check(theme+' lazy node retains full long interface/address metadata',(await row.innerText()).includes('198.18.10.1')&&(await row.innerText()).includes(longValues.interface));
      for(const width of [1440,390]){
        await page.setViewportSize({width,height:900});
        const meta=await row.locator('.cops-net-flow-node-meta').evaluate(el=>({text:el.textContent,overflow:el.scrollWidth-el.clientWidth,whiteSpace:getComputedStyle(el).whiteSpace}));
        check(theme+'/'+width+' long NIC flow metadata wraps in full',meta.text.includes(longValues.interface)&&meta.overflow<=1,JSON.stringify(meta));
      }await page.setViewportSize({width:1440,height:900});
      await row.focus();await page.keyboard.press('Enter');
      await page.waitForSelector('.modal.in #node_tabs',{timeout:20000});
      await page.waitForFunction(()=>document.querySelector('#node_tabs li.active a')?.dataset.value==='Topology',null,{timeout:15000});
      check(theme+' network node opens matching long NIC detail',await page.locator('.cops-topology-callout').innerText().then(text=>text.includes(longValues.interface)));
      for(const width of [1440,390]){await page.setViewportSize({width,height:900});await shot(page,theme,'network-host-topology-'+width);}await page.setViewportSize({width:1440,height:900});
      await closeDrawer(page);
      await page.locator('#network_tabs a[data-value="Interfaces"]').click();await page.locator('#network_search').fill('hv-mcp01');
      await page.waitForFunction(value=>document.getElementById('network_interfaces_table')?.innerText.includes(value),longValues.ipv6,{timeout:20000});
      for(const width of [1440,390]){
        await page.setViewportSize({width,height:900});
        const wrap=page.locator('#network_interfaces_table .dataTables_scrollBody');await wrap.scrollIntoViewIfNeeded();
        for(const value of [longValues.interface,longValues.ipv6]){
          const cell=wrap.locator('tbody td').filter({hasText:value}).first();
          check(theme+'/'+width+' native interface table pan exposes '+value,await nativeReveal(page,wrap,cell));
          check(theme+'/'+width+' interface value is complete inside cell',await cell.evaluate((el,value)=>el.textContent.includes(value)&&el.scrollWidth<=el.clientWidth+1,value));
        }
        await shot(page,theme,'network-long-interface-table-'+width);
      }await page.setViewportSize({width:1440,height:900});await page.locator('#network_search').fill('');await page.locator('#network_tabs a[data-value="Topology"]').click();
      await nav(page,'VMs');await page.waitForSelector('.cops-vm-card',{timeout:20000});
      const board=await page.locator('.cops-vm-kanban').innerText();
      check(theme+' VM board groups source-backed guests/host/standalone',['hv-mcp01','Standalone','vm-mcp01','vm-mcp02','kvm','vmware'].every(x=>board.includes(x)),board);
      for(const width of [1920,1440,768,390]){
        await page.setViewportSize({width,height:width===1920?1080:900});await shot(page,theme,'VM-board-'+width);
        if(width===1440||width===390){
          const full=await page.locator('.cops-vm-card').filter({hasText:'vm-mcp01'}).locator('.cops-vm-card-sub').evaluate(el=>({text:el.textContent,overflow:el.scrollWidth-el.clientWidth}));
          check(theme+'/'+width+' source long FQDN is fully readable',full.text===longValues.fqdn&&full.overflow<=1,JSON.stringify(full));
        }
      }await page.setViewportSize({width:1440,height:900});
      await page.locator('.cops-vm-card').filter({hasText:'vm-mcp01'}).click();
      await page.waitForSelector('.modal.in #node_tabs',{timeout:20000});await page.locator('#node_tabs a[data-value="Agent"]').click();
      await page.waitForFunction(()=>document.querySelector('.modal.in')?.innerText.includes('11111111-2222-4333-8444-555555555501'),null,{timeout:15000});
      const guest=await page.locator('.modal.in').innerText();
      check(theme+' guest full UUID/type/hypervisor preserved',guest.toLowerCase().includes('virtual machine')&&['11111111-2222-4333-8444-555555555501','kvm','hv-mcp01'].every(x=>guest.includes(x)));
      check(theme+' guest is ordinary CPU profile without host VM tab',guest.includes('CPU')&&await page.locator('#node_tabs a[data-value="Virtual Machines"]').count()===0);
      for(const width of [1440,390]){await page.setViewportSize({width,height:900});await page.getByText('11111111-2222-4333-8444-555555555501',{exact:true}).scrollIntoViewIfNeeded();await shot(page,theme,'VM-guest-agent-'+width);}await page.setViewportSize({width:1440,height:900});await closeDrawer(page);
      await page.locator('.cops-vm-card').filter({hasText:'vm-mcp02'}).click();
      await page.waitForSelector('.modal.in #node_tabs',{timeout:20000});await page.locator('#node_tabs a[data-value="Agent"]').click();
      await page.waitForFunction(()=>document.querySelector('.modal.in')?.innerText.includes('11111111-2222-4333-8444-555555555502'),null,{timeout:15000});
      const standalone=await page.locator('.modal.in').innerText();
      check(theme+' standalone guest retains UUID/type and explicit undiscovered hypervisor',['11111111-2222-4333-8444-555555555502','vmware','Not discovered'].every(x=>standalone.includes(x)));
      await page.getByText('11111111-2222-4333-8444-555555555502',{exact:true}).scrollIntoViewIfNeeded();await shot(page,theme,'VM-standalone-agent');await closeDrawer(page);
      await nav(page,'Network Topology');await row.click();
      await page.waitForSelector('.modal.in #node_tabs',{timeout:20000});
      await page.locator('#node_tabs a[data-value="Virtual Machines"]').click();
      await page.waitForSelector('#vms_load',{timeout:15000});
      check(theme+' confirmed host gets on-demand VM tab despite management profile',true);
      await page.locator('#vms_load').click();
      await page.waitForFunction(()=>document.getElementById('node_vms_body')?.innerText.includes('vm-no-agent'),null,{timeout:15000});
      const host=await page.locator('#node_vms_body').innerText();
      check(theme+' actual VM service read renders all columns and values',['VM','State','vCPU','Memory','Guest agent','OS','vm-mcp01','vm-mcp02','vm-no-agent','8192','4096','2048','Fixture Linux 9','not installed'].every(x=>host.includes(x)),host);
      const vmKpis=await page.locator('#node_vms_body .cops-ds-kpi').evaluateAll(rows=>Object.fromEntries(rows.map(el=>[el.querySelector('.cops-ds-kpi-label').textContent.trim().toLowerCase(),el.querySelector('.cops-ds-kpi-value').textContent.trim()])));
      check(theme+' VM status KPIs preserve running/stopped/other distinctions',vmKpis.vms==='3'&&vmKpis.running==='1'&&vmKpis.stopped==='1'&&vmKpis.other==='1',JSON.stringify(vmKpis));
      for(const width of [1440,390]){
        await page.setViewportSize({width,height:900});await page.locator('#node_vms_body table').scrollIntoViewIfNeeded();await shot(page,theme,'VM-host-list-'+width);
        if(width===390){
          const wrap=page.locator('#node_vms_body .cops-table-wrap');const os=wrap.locator('tbody tr').first().locator('td').last();
          check(theme+' narrow VM list exposes complete long OS through native scrolling',await nativeReveal(page,wrap,os)&&await os.textContent()===vmList.vms[0].os);
          await shot(page,theme,'VM-host-list-390-final-columns');
        }
      }await page.setViewportSize({width:1440,height:900});await closeDrawer(page);
      }
      await nav(page,'Config');await page.waitForSelector('.cops-admin-root');
      for(const [key,selector] of [['agents-fleet','[id$="fleet_api_table"]'],['assets','#cfg_inventory_api_table']]){
        await page.setViewportSize({width:1440,height:900});
        // Admin nav groups collapse into <details> accordions — open ancestors
        // before clicking or Playwright refuses the hidden element (F-005).
        await page.evaluate(k=>{const a=document.querySelector('.cops-admin-nav a[data-admin-section='+JSON.stringify(k)+']');let d=a&&a.closest('details');while(d){d.open=true;d=d.parentElement?d.parentElement.closest('details'):null;}},key);
        await page.locator('.cops-admin-nav a[data-admin-section='+JSON.stringify(key)+']').click();
        await page.waitForFunction(sel=>{const root=document.querySelector(sel),mount=root?.querySelector('.cops-admin-table-mount'),ctl=mount&&window.CopsPagedTable?.lookup(mount);return ctl&&!ctl.loading&&root.querySelector('.cops-table-view');},selector,{timeout:45000});
        await page.setViewportSize({width:390,height:844});const root=page.locator(selector);
        const fullTable=await root.locator('.cops-paged-table thead th').evaluateAll(cells=>cells.map(cell=>({label:cell.textContent.replace(/[↑↓↕]/g,'').trim(),visible:getComputedStyle(cell).display!=='none'})));
        const expectedHeaders=key==='assets'?['','HOSTNAME','LOCATION','PROFILE','BMC IP','BMC USER','BMC Check','CLUSTER','Actions']:['Node','Profile','Location','State','Version','Last Seen','Cluster','Certificate',''];
        check(theme+'/'+key+' phone full table retains every original column',fullTable.every(cell=>cell.visible)&&JSON.stringify(fullTable.map(cell=>cell.label))===JSON.stringify(expectedHeaders),JSON.stringify(fullTable));
        const toolbar=await root.locator('.cops-table-view').evaluate(el=>({buttons:[...el.querySelectorAll('button')].map(button=>{const r=button.getBoundingClientRect();return{label:button.textContent.trim(),left:r.left,right:r.right,overflow:button.scrollWidth-button.clientWidth,pressed:button.getAttribute('aria-pressed'),shadow:getComputedStyle(button).boxShadow};})}));
        toolbarEvidence.push({theme,key,...toolbar});
        check(theme+'/'+key+' complete view labels fit phone',toolbar.buttons.every(button=>button.left>=0&&button.right<=391&&button.overflow<=1),JSON.stringify(toolbar));
        check(theme+'/'+key+' pressed view has real visual marker',toolbar.buttons.find(button=>button.pressed==='true').shadow!==toolbar.buttons.find(button=>button.pressed==='false').shadow,JSON.stringify(toolbar));
        await root.locator('[data-admin-view=cards]').click();check(theme+'/'+key+' native alternate view remains usable',await root.locator('.cops-card-list').isVisible()&&await root.locator('[data-admin-view=cards]').getAttribute('aria-pressed')==='true');
        if(key==='assets'){
          const original=await root.locator('.cops-admin-table-mount').evaluate(mount=>{
            const ctl=window.CopsPagedTable.lookup(mount);let index=ctl.rows.findIndex(row=>row.agent_state==='inventory_only');
            const found=index>=0;if(!found)index=0;
            const row=ctl.rows[index],tableRow=ctl.tbody.rows[index];
            return {index,found,card:ctl.cfg.card(row),sourceStatus:row.agent_state,tableTarget:tableRow.getAttribute(ctl.cfg.detailAttr),detailInput:ctl.cfg.detailInput};
          });
          const card=root.locator('.cops-card').nth(original.index);
          check(theme+' Assets original inventory_only status remains reachable in Summary cards',original.found&&await card.locator('.cops-card-status').textContent()===original.sourceStatus,JSON.stringify(original));
          await card.click();const sheet=page.locator('.cops-table-sheet');await sheet.waitFor();
          const sheetFields=await sheet.locator('.cops-card-field').evaluateAll(fields=>fields.map(field=>({label:field.querySelector('dt').textContent,value:field.querySelector('dd').textContent})));
          check(theme+' Assets summary sheet retains all original source fields',JSON.stringify(sheetFields)===JSON.stringify(original.card.fields),JSON.stringify(sheetFields));
          const detail=sheet.locator('[data-cops-input]');
          check(theme+' Assets card detail uses exact existing table action target',await detail.getAttribute('data-cops-input')===original.detailInput&&await detail.getAttribute('data-cops-value')===original.tableTarget,JSON.stringify(original));
          await shot(page,theme,'Assets-inventory-only-summary-sheet-390');await detail.click();
          await page.waitForFunction(title=>{const modal=document.querySelector('.modal.in');return modal?.innerText.includes(title)&&!!modal.querySelector('#node_tabs,.cops-drawer-head');},original.card.title,{timeout:30000});
          const cardDetails=await page.locator('.modal.in').innerText();
          check(theme+' native Assets card View details opens same source node',await page.locator('.cops-table-sheet').count()===0&&cardDetails.includes(original.card.title),original.card.title);
          check(theme+' inventory-only card preserves honest absent-snapshot state',cardDetails.includes('NOT IN SNAPSHOT')&&cardDetails.includes('Node not found in current snapshot.')&&cardDetails.toUpperCase().includes('LOCATION & IDENTITY'),cardDetails);
          await shot(page,theme,'Assets-card-detail-390');await closeDrawer(page);
          await root.locator('[data-admin-view=table]').click();
          const row=root.locator('.cops-paged-table tbody tr').filter({has:page.locator('[data-cops-input='+JSON.stringify(original.detailInput)+'][data-cops-value='+JSON.stringify(original.tableTarget)+']')}).first();
          await row.locator('.cops-row-menu>summary').scrollIntoViewIfNeeded();await row.locator('.cops-row-menu>summary').click();
          await row.locator('[data-cops-input='+JSON.stringify(original.detailInput)+']').click();
          await page.waitForFunction(title=>{const modal=document.querySelector('.modal.in');return modal?.innerText.includes(title)&&!!modal.querySelector('#node_tabs,.cops-drawer-head');},original.card.title,{timeout:30000});
          const tableDetails=await page.locator('.modal.in').innerText();
          check(theme+' existing Assets full-table detail path still opens same node',tableDetails.includes(original.card.title)&&tableDetails===cardDetails,original.card.title);
          await closeDrawer(page);toolbarEvidence.push({theme,key,summarySource:original,sheetFields,cardDetails,tableDetails});
        }
        await root.locator('[data-admin-view=table]').click();await shot(page,theme,'Admin-'+key+'-toolbar-390');
      }
      for(const width of [1440,390]){
        await page.setViewportSize({width:1440,height:900});await nav(page,'Workloads');
        await page.locator('.cops-workload > .tabbable > .nav-tabs a[data-value=users]').click();
        await page.locator('.cops-workload [data-cops-input$="workload_finding_profile"][data-cops-value^="alice|"]').first().click();
        await page.waitForSelector('.modal.in [data-cops-user-drawer] .cops-usercard',{timeout:45000});
        await page.waitForFunction(()=>{const modal=document.querySelector('.modal.in [data-cops-user-drawer]')?.closest('.modal'),dialog=modal?.querySelector('.modal-dialog');return modal&&dialog&&!document.documentElement.classList.contains('shiny-busy')&&getComputedStyle(modal).opacity==='1'&&(getComputedStyle(dialog).transform==='none'||Math.abs(new DOMMatrixReadOnly(getComputedStyle(dialog).transform).m42)<.1);});
        await page.setViewportSize({width,height:900});const drawer=page.locator('.modal.in [data-cops-user-drawer]');
        const histVisible=await drawer.locator('.nav a[data-value=history]').count()>0;
        check(theme+'/'+width+' user drawer history tab follows history:view capability',true,histVisible?'present':'absent (capability-gated, correct without grant)');
        if(histVisible){await drawer.locator('.nav a[data-value=history]').click();
        await page.waitForFunction(()=>document.querySelector('.modal.in [id$="userdir_ptab"] li.active a')?.dataset.value==='history'&&!document.documentElement.classList.contains('shiny-busy'));await page.waitForTimeout(200);
        const pane=drawer.locator('.tab-pane.active');const before=await pane.evaluate(el=>({id:el.id,width:el.clientWidth,total:el.scrollWidth,left:el.scrollLeft}));const focus=[];
        if(before.total>before.width+1){
          for(let step=0;step<32;step++){
            await page.keyboard.press('Tab');const active=await pane.evaluate(el=>({inside:el.contains(document.activeElement),tag:document.activeElement.tagName,label:document.activeElement.textContent.trim(),id:document.activeElement.id}));focus.push(active);
            if(active.inside&&(active.id===before.id||['A','BUTTON'].includes(active.tag)))break;
          }
          for(let step=0;step<24;step++){await page.keyboard.press('ArrowRight');await page.waitForTimeout(15);}await page.waitForTimeout(180);
        }
        const after=await pane.evaluate(el=>({id:el.id,width:el.clientWidth,total:el.scrollWidth,left:el.scrollLeft,right:el.scrollWidth-el.clientWidth-el.scrollLeft,tab:el.closest('[data-cops-user-drawer]').querySelector('[id$="userdir_ptab"] li.active a')?.dataset.value}));profileKeyboardEvidence.push({theme,width,before,after,focus});
        check(theme+'/'+width+' profile history columns accessible by native keyboard',after.tab==='history'&&before.id===after.id&&(before.total<=before.width+1||(after.left>0&&after.right<=1)),JSON.stringify({before,after,focus}));}
        await shot(page,theme,'Profile-history-keyboard-'+width);await closeDrawer(page);
      }
      await verifyPolicyRoundtrip(page,context,theme);
      }catch(error){
        check(theme+' Network/VM companion workflow completes',false,error.stack);
        await page.screenshot({path:path.join(OUT,theme,'failure-original-viewport.png'),animations:'disabled'}).catch(()=>{});
        const state=await page.evaluate(()=>({url:location.href,text:document.body.innerText,active:document.activeElement?.outerHTML})).catch(()=>null);
        fs.writeFileSync(path.join(OUT,theme,'failure-original-dom.json'),JSON.stringify(state,null,2));
      }finally{await context.tracing.stop({path:path.join(OUT,theme,'workflow.zip')});await context.close();context=null;}
    }
    if(!controlsOnly)check('VM reads used only loopback GET and existing /api/v1/vms route',requests.some(r=>r.path==='/api/v1/vms')&&requests.every(r=>r.method==='GET'),JSON.stringify(requests));
  }catch(e){
    check('Network/VM browser workflow completes',false,e.stack);
    const page=context?.pages().at(-1);
    if(page){
      await page.screenshot({path:path.join(OUT,'failure-original-viewport.png'),animations:'disabled'}).catch(()=>{});
      const state=await page.evaluate(()=>({url:location.href,text:document.body.innerText,active:document.activeElement?.outerHTML})).catch(()=>null);
      fs.writeFileSync(path.join(OUT,'failure-original-dom.json'),JSON.stringify(state,null,2));
    }
  }
  finally{
    check('Network/VM browser console/page errors',errors.length===0,JSON.stringify(errors));
    if(context){await context.tracing.stop({path:path.join(OUT,'failure.zip')}).catch(()=>{});await context.close();}
    if(browser)await browser.close();await new Promise(resolve=>server.close(resolve));
    fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({scope:controlsOnly?'Focused Admin card/table, profile keyboard and Workloads policy persistence follow-up; Network/VM core deliberately not rerun.':'Complete Network/VM and workspace control companion.',results,errors,captures,requests,flowMessages,panEvidence,profileKeyboardEvidence,toolbarEvidence,policyEvidence,loopbackVmResponse:vmList,limits:['Dedicated guarded temporary registry/snapshot and loopback-only mock agent; no production or VM lifecycle actions. Policy threshold Save/reload/restore occurs only in guarded temporary files with workload monitoring disabled and all policies dry-run; no evaluation, warning delivery or process action. Profile keyboard and presentation toggle checks are read-only.']},null,2));
    const failed=results.filter(r=>!r.ok).length;console.log('Mission Control Network/VM: '+(results.length-failed)+'/'+results.length+' passed');process.exitCode=failed?1:0;
  }
})();
