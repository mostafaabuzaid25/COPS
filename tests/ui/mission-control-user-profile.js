// Real Active Users click -> canonical profile; read-only tabs, no warning send.
const fs=require('fs'),path=require('path'),{spawnSync}=require('child_process');
const {chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const BASE=process.argv[2],TOKEN=process.argv[3],WORK=process.argv[5];
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Private loopback fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY','COPS_LIB_DIR','COPS_WORKLOAD_DB'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Private '+key+' required');
const OUT=path.join(process.argv[4],'mission-control-user-profile');fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],captures=[],dismissals=[];
function check(name,ok,detail=''){results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));}
async function navigate(page,value){
 if(await page.locator('.cops-nav-toggle').isVisible()){
  if(await page.locator('.cops-nav-menu').getAttribute('open')===null)await page.locator('.cops-nav-toggle').click();
  await page.locator('.cops-nav-menu-list [data-nav-value='+JSON.stringify(value)+']').click();
 }else await page.locator('#main_nav a[data-value='+JSON.stringify(value)+']').click();
 await page.waitForFunction(v=>document.querySelector('#main_nav li.active a')?.dataset.value===v,value);
}
(async()=>{
 let browser,context;
 try{
  const seed=spawnSync('Rscript',['--vanilla','tests/ui/mission-control-user-profile-seed.R',WORK],{encoding:'utf8',env:process.env});console.log(seed.stdout);if(seed.status!==0)throw Error('Guarded profile fixture failed: '+seed.stderr);
  const reference=JSON.parse(fs.readFileSync(path.join(WORK,'user-profile-reference.json'),'utf8'));fs.writeFileSync(path.join(OUT,'reference.json'),JSON.stringify(reference,null,2));
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  context=await browser.newContext({viewport:{width:1920,height:1080}});await configureContext(context,errors,'user-profile',{token:TOKEN,appearance:'light'});await context.tracing.start({screenshots:true,snapshots:false});
  const page=await context.newPage();page.setDefaultTimeout(25000);await page.goto(BASE,{waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-refresh-badge',{timeout:90000});
  for(const mode of ['light','dark']){
   if(await page.getAttribute('html','data-theme')!==mode){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};await page.waitForFunction(v=>document.documentElement.dataset.theme===v,mode);
   for(const width of [1920,1440,768,390]){
    await page.setViewportSize({width,height:width===1920?1080:width===1440?900:844});await navigate(page,'Workloads');
    await page.locator('.cops-workload > .tabbable > .nav-tabs a[data-value=users]').click();
    const link=page.locator('.cops-workload [data-cops-input$="workload_finding_profile"][data-cops-value^="alice|"]').first();await link.waitFor({state:'visible',timeout:45000});await link.click();
    await page.waitForSelector('.modal.in [data-cops-user-drawer] .cops-usercard',{timeout:45000});
    // Bootstrap emits the modal before its fade/slide transition has settled.
    await page.waitForFunction(()=>{const modal=document.querySelector('.modal.in [data-cops-user-drawer]')?.closest('.modal');const dialog=modal?.querySelector('.modal-dialog');if(!modal||!dialog)return false;const transform=getComputedStyle(dialog).transform;return getComputedStyle(modal).opacity==='1'&&(transform==='none'||Math.abs(new DOMMatrixReadOnly(transform).m42)<.1);});
    const drawer=page.locator('.modal.in [data-cops-user-drawer]');
    // Capture the actual hero independently of the retained modal scroll position.
    await drawer.evaluate(el=>{for(let node=el;node;node=node.parentElement)if(node.scrollTop)node.scrollTop=0;});
    const destination=path.join(OUT,mode,String(width));fs.mkdirSync(destination,{recursive:true});
    await page.screenshot({path:path.join(destination,'hero.png'),fullPage:false});captures.push({mode,width,tab:'hero',path:mode+'/'+width+'/hero.png'});
    check(mode+'/'+width+': real username opens canonical user',await drawer.getAttribute('data-cops-user-drawer')===reference.user.canonical_user_id);
    const identity=await drawer.innerText();
    const idText=identity.toLowerCase();
    check(mode+'/'+width+': identity/reputation facts match canonical store',[reference.user.display_name,reference.user.email,reference.user.department,'Reputation Credit','88','Pending review','Credits deducted'].every(s=>idText.includes(String(s).toLowerCase())),identity.slice(0,1500));
    for(const tab of ['profile','warnings','history']){
     await drawer.locator('.nav a[data-value='+JSON.stringify(tab)+']').click();
     await page.waitForFunction(t=>document.querySelector('.modal.in [id$="userdir_ptab"] li.active a')?.dataset.value===t,tab);
     await page.waitForTimeout(200);
     const state=await drawer.evaluate(el=>{
      const active=el.querySelector('.tab-pane.active'),modal=el.closest('.modal-content');
      const kv=active.querySelector('table.cops-kv');
      return{activeText:active?.innerText||'',sourceText:active?.textContent||'',headers:[...active.querySelectorAll('th')].map(x=>x.textContent.trim()),controls:[...el.querySelectorAll('button,input,select')].map(x=>({id:x.id,label:x.textContent.trim(),type:x.type,disabled:x.disabled})),documentOverflow:Math.max(document.documentElement.scrollWidth,document.body.scrollWidth)-innerWidth,modalOverflow:modal.scrollWidth-modal.clientWidth,kv:kv?{display:getComputedStyle(kv).display,width:kv.getBoundingClientRect().width,available:active.clientWidth}:null};
     });
     const prefix=mode+'/'+width+'/'+tab;
     if(tab==='profile')check(prefix+': every identity field and unit retained',['Title','Department','UID / GID','Primary group','Groups','Slurm','Clusters','Identity verified','1001/1001','ui-research','2 running, 1 pending'].every(s=>state.sourceText.includes(s)),state.activeText);
     if(tab==='profile')check(prefix+': identity table occupies available width',state.kv?.display==='table'&&Math.abs(state.kv.width-state.kv.available)<=1,JSON.stringify(state.kv));
     if(tab==='warnings')check(prefix+': full suppressed-notice history retained',JSON.stringify(state.headers)===JSON.stringify(['Queued','Template','Severity','Credit','Origin','Status'])&&state.activeText.includes('user_cpu_violation')&&state.activeText.includes('Suppressed')&&state.activeText.includes('88'),state.activeText);
     if(tab==='history')check(prefix+': incident and credit ledger retain source facts',[reference.policy_label,'Synthetic historical adjustment','-12','100','88'].every(s=>state.sourceText.includes(s)),state.activeText);
     check(prefix+': bounded page and modal width',state.documentOverflow<=1&&state.modalOverflow<=1,JSON.stringify({document:state.documentOverflow,modal:state.modalOverflow}));
     await page.screenshot({path:path.join(destination,tab+'.png'),fullPage:false});fs.writeFileSync(path.join(destination,tab+'.json'),JSON.stringify(state,null,2));captures.push({mode,width,tab,path:mode+'/'+width+'/'+tab+'.png'});
     if(tab!=='profile'&&width<=768){
      const pane=drawer.locator('.tab-pane.active');
      const geometry=await pane.evaluate(el=>({width:el.clientWidth,total:el.scrollWidth}));
      if(geometry.total>geometry.width+1){
       await pane.hover();await page.mouse.wheel(1200,0);await page.waitForTimeout(180);
       const pan=await pane.evaluate(el=>({left:el.scrollLeft,right:el.scrollWidth-el.clientWidth-el.scrollLeft}));
       check(prefix+': native horizontal pan reaches last columns',pan.left>0&&pan.right<=1,JSON.stringify(pan));
       await page.screenshot({path:path.join(destination,tab+'-last-columns.png'),fullPage:false});captures.push({mode,width,tab:tab+'-last-columns',path:mode+'/'+width+'/'+tab+'-last-columns.png'});
       await pane.evaluate(el=>{el.scrollLeft=0;});
      }
     }
    }
    const labels=await drawer.locator('.cops-usercard-actions button').allTextContents();
    check(mode+'/'+width+': permission-gated actions remain present',['Warning Email','Orientation','Sync Identity','Reset Credit'].every(s=>labels.some(l=>l.includes(s))),JSON.stringify(labels));
    // Closing the real modal is the only action; no preview/send/sync/reset.
    await page.keyboard.press('Escape');if(await page.locator('.modal.in').count())await page.locator('.modal.in [data-dismiss=modal]').first().click();await page.waitForSelector('#shiny-modal',{state:'detached'});
    await page.waitForFunction(()=>!document.documentElement.classList.contains('shiny-busy'));
    const dismissal=await page.evaluate(()=>Object.fromEntries(Object.entries(window.Shiny?.shinyapp?.$inputValues||{}).filter(([k])=>k.endsWith('userdir_dismissed'))));dismissals.push({mode,width,inputs:dismissal});
    check(mode+'/'+width+': real modal dismissal input emitted',Object.keys(dismissal).length===1);
   }
  }
 }catch(error){check('Canonical profile workflow completes',false,error.stack||String(error));}
 finally{
  if(context){await context.tracing.stop({path:path.join(OUT,'workflow.zip')});await context.close();}if(browser)await browser.close();
  check('Zero entire-context browser errors',errors.length===0,JSON.stringify(errors));
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,captures,dismissals,unexecuted:['Warning preview/send','Orientation notice','Sync Identity','Credit reset/adjustment','Incident review/confirm/appeal'],scope:'Real read-only profile navigation and same-user reopen; synthetic canonical records; one suppressed notice, no queue/delivery.'},null,2));
  console.log('Canonical user profile: '+results.filter(r=>r.ok).length+'/'+results.length);process.exitCode=results.every(r=>r.ok)?0:1;
 }
})();
