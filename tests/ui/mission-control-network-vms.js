// Isolated real-app Network flow and virtualization verification. No live nodes.
const fs=require('fs'),path=require('path'),http=require('http'),{spawnSync}=require('child_process');
const {chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
const OUT=path.join(RESULTS,'mission-control-network-vms');
if(process.env.COPS_DEV_INSTANCE!=='1'||!WORK.startsWith('/tmp/cops-ui-verify.')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Guarded loopback fixture required');
fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],captures=[],requests=[],flowMessages=[];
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
  let leftSeen=false,rightSeen=false;
  for(let step=0;step<32;step++){
    const outer=await wrap.boundingBox(),inner=await cell.boundingBox();
    leftSeen=leftSeen||(inner.x>=outer.x-1&&inner.x<=outer.x+outer.width);
    rightSeen=rightSeen||(inner.x+inner.width<=outer.x+outer.width+1&&inner.x+inner.width>=outer.x);
    if(leftSeen&&rightSeen)return true;
    await wrap.hover();await page.mouse.wheel(!leftSeen&&inner.x<outer.x?-180:180,0);await page.waitForTimeout(50);
  }
  return false;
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
    browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
    for(const theme of ['light','dark']){
      context=await browser.newContext({viewport:{width:1440,height:900}});
      await configureContext(context,errors,'network-vms-'+theme,{token:TOKEN,appearance:theme});
      await context.tracing.start({screenshots:true,snapshots:true});
      const page=await context.newPage();
      page.on('websocket',ws=>ws.on('framereceived',f=>{try{const m=JSON.parse(f.payload);if(m.custom)for(const k of Object.keys(m.custom))if(k.startsWith('cops:flow'))flowMessages.push({theme,type:k,at:Date.now(),fingerprint:m.custom[k]?.fingerprint});}catch{}}));
      await page.goto(BASE+'/?tab=Racks',{waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-refresh-badge',{timeout:90000});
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
      await context.tracing.stop({path:path.join(OUT,theme,'workflow.zip')});await context.close();context=null;
    }
    check('VM reads used only loopback GET and existing /api/v1/vms route',requests.some(r=>r.path==='/api/v1/vms')&&requests.every(r=>r.method==='GET'),JSON.stringify(requests));
  }catch(e){check('Network/VM browser workflow completes',false,e.stack);}
  finally{
    check('Network/VM browser console/page errors',errors.length===0,JSON.stringify(errors));
    if(context){await context.tracing.stop({path:path.join(OUT,'failure.zip')}).catch(()=>{});await context.close();}
    if(browser)await browser.close();await new Promise(resolve=>server.close(resolve));
    fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,captures,requests,flowMessages,limits:['Dedicated guarded temporary registry/snapshot and loopback-only mock agent; no production or VM lifecycle actions.']},null,2));
    const failed=results.filter(r=>!r.ok).length;console.log('Mission Control Network/VM: '+(results.length-failed)+'/'+results.length+' passed');process.exitCode=failed?1:0;
  }
})();
