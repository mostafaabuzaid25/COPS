// Focused correction of screenshot state labels and real Contrast preview AA.
// Operational reads and a synthetic fixture-only palette save; no collection.
const fs=require('fs'),path=require('path'),crypto=require('crypto'),{chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Guarded loopback fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY','COPS_RACKS','COPS_CONFIG_DIR'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Fixture path required: '+key);
const OUT=path.join(RESULTS,'mission-control-workspace-followup');fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],captures=[],requests=[],paletteProof=[],dialogs=[];
const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
async function nav(page,value){
 if(await page.locator('.cops-nav-toggle').isVisible()){
  if(await page.locator('.cops-nav-menu').getAttribute('open')===null)await page.locator('.cops-nav-toggle').click();
  await page.locator('.cops-nav-menu-list [data-nav-value='+JSON.stringify(value)+']').click();
 }else await page.locator('#main_nav a[data-value='+JSON.stringify(value)+']').click();
 await page.waitForFunction(value=>document.querySelector('#main_nav li.active a')?.dataset.value===value,value);
 if(value==='Racks')await page.waitForSelector('#cops-main .tab-content > .tab-pane.active .cops-slot');
}
async function admin(page,key){
 await nav(page,'Config');await page.waitForSelector('.cops-admin-root');
 const link=page.locator('.cops-admin-nav a[data-admin-section='+JSON.stringify(key)+']');
 if(await link.isVisible())await link.click();else{
  const drawer=page.locator('.cops-admin-nav-drawer');if(await drawer.getAttribute('open')===null)await page.locator('.cops-admin-nav-toggle').click();
  await drawer.locator('a[data-admin-section='+JSON.stringify(key)+']').click();
 }
 await page.waitForSelector('.cops-admin-section[data-admin-section='+JSON.stringify(key)+']');
}
async function appearance(page,theme){if(await page.getAttribute('html','data-theme')!==theme){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};await page.waitForFunction(theme=>document.documentElement.dataset.theme===theme,theme);}
async function capture(page,theme,width,name){
 const data=await page.evaluate(()=>({theme:document.documentElement.dataset.theme,viewport:innerWidth,bodyOverflow:document.body.scrollWidth-document.body.clientWidth,documentOverflow:document.documentElement.scrollWidth-innerWidth,activeDrawerTab:document.querySelector('.modal.in .nav li.active > a[data-value]')?.dataset.value||null,activeAdmin:document.querySelector('.cops-admin-section')?.dataset.adminSection||null,text:(document.querySelector('.modal.in')||document.querySelector('#cops-main .tab-content > .tab-pane.active')||document.body).innerText}));
 const file=path.join(theme,String(width),name);fs.mkdirSync(path.join(OUT,theme,String(width)),{recursive:true});
 await page.screenshot({path:path.join(OUT,file+'.png'),animations:'disabled'});fs.writeFileSync(path.join(OUT,file+'.json'),JSON.stringify(data,null,2));captures.push({file:file+'.png',name,theme,width,...data});
 check(file+' actual appearance/viewport',data.theme===theme&&data.viewport===width);
 check(file+' no document overflow',data.bodyOverflow<=1&&data.documentOverflow<=1,JSON.stringify({body:data.bodyOverflow,document:data.documentOverflow}));return data;
}
function luminance(value){const rgb=value.match(/[\d.]+/g).slice(0,3).map(Number).map(x=>x/255).map(x=>x<=.04045?x/12.92:((x+.055)/1.055)**2.4);return rgb[0]*.2126+rgb[1]*.7152+rgb[2]*.0722;}
function ratio(a,b){const x=luminance(a),y=luminance(b);return(Math.max(x,y)+.05)/(Math.min(x,y)+.05);}
async function chips(page){return page.evaluate(()=>[...document.querySelectorAll('#admin_contrast_preview .cops-admin-contrast-chip')].map(el=>({section:el.closest('.cops-admin-contrast-sec')?.querySelector('h4')?.textContent.split(' · ')[0],panel:el.closest('.cops-admin-contrast-surface')?.querySelector('.cops-admin-contrast-tag')?.textContent,label:el.textContent.trim(),key:el.querySelector('span')?.title,background:getComputedStyle(el).backgroundColor,foreground:getComputedStyle(el.querySelector('span')||el).color,fontSize:getComputedStyle(el.querySelector('span')||el).fontSize})));}
(async()=>{
 let browser,context;try{
  const cache=path.join(__dirname,'results','mission-control-preview-assets'),asset=JSON.parse(fs.readFileSync(path.join(cache,'manifest.json'))),bytes=fs.readFileSync(path.join(cache,asset.file));
  if(crypto.createHash('sha256').update(bytes).digest('hex')!==asset.sha256)throw Error('Source public PNG checksum mismatch');
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage','--disable-site-isolation-trials']});
  context=await browser.newContext();await configureContext(context,errors,'followup',{token:TOKEN,appearance:'light'});
  context.on('requestfailed',request=>requests.push({kind:'failed',url:request.url(),error:request.failure()?.errorText}));
  await context.route(asset.url,route=>{requests.push({kind:'exact-public-PNG-replay',url:route.request().url(),sha256:asset.sha256});return route.fulfill({status:200,contentType:'image/png',body:bytes});});
  await context.tracing.start({screenshots:true,snapshots:false});const page=await context.newPage();
  page.on('dialog',async dialog=>{dialogs.push(dialog.message());if(dialog.type()==='confirm'&&/unsaved staged change/.test(dialog.message()))await dialog.accept();else await dialog.dismiss();});
  await page.goto(BASE+'/?tab=Racks',{waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-refresh-badge',{timeout:90000});
  let rackSource;
  if(!process.env.COPS_MCP_FOLLOWUP_SKIP_CORE)for(const width of [1920,1440,768,390])for(const theme of ['light','dark']){
   await page.setViewportSize({width,height:width===1920?1080:width===1440?900:width===768?1024:844});await appearance(page,theme);await nav(page,'Racks');await page.waitForSelector('.cops-slot[data-cops-value="node341"]');
   await page.evaluate(()=>{scrollTo(0,0);document.querySelectorAll('.cops-rack-view-wrap').forEach(el=>el.scrollLeft=0);});
   const source=await page.locator('.cops-slot[data-cops-value]').evaluateAll(elements=>elements.map(el=>({node:el.dataset.copsValue,title:el.title,style:el.getAttribute('style')})).sort((a,b)=>a.node.localeCompare(b.node)));
   if(!rackSource)rackSource=source;check(theme+'/'+width+' exact rack values and semantic colors survive appearance/viewport',JSON.stringify(source)===JSON.stringify(rackSource),source.length+' slots');
   await capture(page,theme,width,'Racks');await page.locator('.cops-slot[data-cops-value="node341"]').click();await page.waitForSelector('.modal.in .nav a[data-value="Overview"]',{timeout:30000});
   await page.locator('.modal.in .nav a[data-value="Overview"]').click();await page.waitForSelector('.modal.in .nav li.active > a[data-value="Overview"]');
   const data=await capture(page,theme,width,'drawer-Overview');check(theme+'/'+width+' Overview capture has actual Overview selected and canonical node facts',data.activeDrawerTab==='Overview'&&['node341','KH03 / U5','CPU'].every(value=>data.text.includes(value)));
   await page.keyboard.press('Escape');if(await page.locator('.modal.in').count())await page.locator('.modal.in [data-dismiss="modal"]').first().click();
  }
  let defaultColors;
  for(const variant of ['default','custom']){
   await page.setViewportSize({width:1440,height:900});
   if(variant==='custom'){
    await admin(page,'appearance-profiles');await page.waitForSelector('#cfg_color_profiles_cpu_hex');await page.locator('#cfg_color_profiles_cpu_hex').fill('#777777');await page.locator('#cfg_color_profiles_cpu_hex').press('Tab');
    await page.waitForFunction(()=>document.getElementById('cfg_color_profiles_cpu')?.value.toUpperCase()==='#777777');await page.locator('#cfg_color_save').click();await page.waitForTimeout(800);await page.reload({waitUntil:'domcontentloaded'});await page.waitForSelector('#cfg_color_profiles_cpu',{timeout:90000});
    check('custom CPU palette persists through actual fixture save/reload',await page.locator('#cfg_color_profiles_cpu').inputValue()==='#777777');
   }
   for(const width of [1440,390])for(const theme of ['light','dark']){
    await page.setViewportSize({width,height:width===390?844:900});await appearance(page,theme);await admin(page,'appearance-contrast');await page.waitForSelector('#admin_contrast_preview .cops-admin-contrast-chip');await page.waitForFunction(()=>{const items=[...document.querySelectorAll('#admin_contrast_preview .cops-admin-contrast-chip')];return items.length>0&&items.every(el=>/^rgba?\(/.test(getComputedStyle(el).backgroundColor)&&/^rgba?\(/.test(getComputedStyle(el.querySelector('span')||el).color));});
    const data=await chips(page),bad=data.filter(item=>ratio(item.foreground,item.background)<4.5),colors=data.map(({section,panel,label,key,background})=>({section,panel,label,key,background}));
    paletteProof.push({variant,theme,width,items:data.map(item=>({...item,contrast:ratio(item.foreground,item.background)}))});check(variant+'/'+theme+'/'+width+' all actual small-text palette chips meet AA',data.length>0&&bad.length===0,JSON.stringify(bad));
    if(variant==='default'){if(!defaultColors)defaultColors=colors;check(theme+'/'+width+' appearance preserves every default semantic color/label',JSON.stringify(colors)===JSON.stringify(defaultColors));}
    else{const expected=defaultColors.map(item=>item.section==='Profiles'&&item.key==='cpu'?{...item,background:'rgb(119, 119, 119)'}:item);check(theme+'/'+width+' custom CPU color and all other semantic values remain exact',JSON.stringify(colors)===JSON.stringify(expected));}
    await page.evaluate(()=>scrollTo(0,0));await capture(page,theme,width,'Contrast-'+variant);
   }
  }
  await page.setViewportSize({width:1440,height:900});for(const theme of ['light','dark']){await appearance(page,theme);await admin(page,'comms-templates');await page.waitForSelector('iframe.cops-notify-template-frame');await page.waitForTimeout(1200);await capture(page,theme,1440,'Templates-exact-public-asset');}
  for(const width of [1440,390])for(const theme of ['light','dark']){await page.setViewportSize({width,height:width===390?844:900});await appearance(page,theme);await admin(page,'comms-routing');await page.waitForSelector('#cfg_notify_enabled',{timeout:45000});check(theme+'/'+width+' Routing mounts actual existing controls',await page.locator('#cfg_notify_enabled').count()===1);await page.evaluate(()=>scrollTo(0,0));await capture(page,theme,width,'Routing-hydrated');}
  check('unchanged public template PNG requests are actually replayed',requests.some(item=>item.kind==='exact-public-PNG-replay'),JSON.stringify(requests));
 }catch(error){check('focused workspace workflow completes',false,error.stack);}
 finally{
  if(context){await context.tracing.stop({path:path.join(OUT,'workflow.zip')}).catch(()=>{});await context.close();}if(browser)await browser.close();check('zero entire-context console/page errors',errors.length===0,JSON.stringify(errors));check('zero failed resource requests with source-backed asset replay',requests.every(item=>item.kind!=='failed'),JSON.stringify(requests.filter(item=>item.kind==='failed')));
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,captures,requests,paletteProof,dialogs,coreRequested:!process.env.COPS_MCP_FOLLOWUP_SKIP_CORE,limits:['Synthetic fixture palette save only; no operational collection. Exact public PNG replay disables site isolation only in this sealed fixture; production/default isolation remains separately unverified.']},null,2));const passed=results.filter(row=>row.ok).length;console.log('Workspace/contrast follow-up: '+passed+'/'+results.length+' passed');process.exitCode=passed===results.length?0:1;
 }
})();
