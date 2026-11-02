// Real source-backed Templates controls in the isolated COPS browser fixture.
// No mail is sent; only existing preview controls and navigation are driven.
const fs = require('fs'), path = require('path'), crypto = require('crypto');
const {chromium} = require('playwright');
const [BASE,TOKEN,RESULTS,WORK] = process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Guarded loopback fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY','COPS_RACKS'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Fixture path required: '+key);
const PHASE=process.env.COPS_TEMPLATE_PROOF_PHASE||'after';
if(!/^[a-z0-9-]+$/.test(PHASE))throw Error('Invalid evidence phase');
const OUT=path.join(RESULTS,'mission-control-templates',PHASE);
fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],evidence={};
const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
const root='.cops-admin-section[data-admin-section="comms-templates"]';
async function state(page){return page.evaluate(()=>window.__mcpTemplateProbe.sample('driver'));}
async function settleUi(page){await page.waitForFunction(()=>{
 const probe=window.__mcpTemplateProbe;
 return probe&&!probe.busy&&performance.now()-probe.lastMutation>250&&performance.now()-probe.lastOutput>250&&performance.now()-probe.lastChange>250;
},null,{timeout:15000});}
async function ready(page){
  await page.waitForSelector(root+' input[name="notify_template_choice"]',{timeout:45000});
  await page.waitForSelector(root+' #notify_template_zoom.shiny-bound-input',{timeout:30000});
  await page.waitForSelector(root+' iframe.cops-notify-template-frame',{timeout:30000});
}
(async()=>{
 let browser,context,page;
 try{
  const cache=path.join(__dirname,'results','mission-control-preview-assets');
  const asset=JSON.parse(fs.readFileSync(path.join(cache,'manifest.json'),'utf8'));
  const bytes=fs.readFileSync(path.join(cache,asset.file));
  if(crypto.createHash('sha256').update(bytes).digest('hex')!==asset.sha256)throw Error('Exact public asset checksum mismatch');
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-site-isolation-trials']});
  for(const theme of ['light','dark']){
   context=await browser.newContext({viewport:{width:1440,height:900}});
   // Observe the entire context, including initial opaque about:blank pages,
   // before newPage resolves. Page listeners installed afterward miss these.
   context.on('weberror',event=>errors.push({theme,type:'pageerror',text:event.error().message,url:event.page()?.url()||'',scope:'browser-context'}));
   context.on('console',message=>{if(message.type()==='error')errors.push({theme,type:'console',text:message.text(),url:message.location().url,scope:'browser-context'});});
   await context.route(asset.url,route=>route.fulfill({status:200,contentType:'image/png',body:bytes}));
   await context.tracing.start({screenshots:true,snapshots:false});
   await context.addInitScript(({token,theme})=>{
    if(window.top!==window)return;
    try{
     localStorage.setItem('cops_session_token',token);localStorage.setItem('cops-theme',theme);
    }catch(error){
     // Chromium's initial opaque document cannot use storage. Unexpected
     // failures on actual application pages must remain observable errors.
     if(location.href!=='about:blank'||error.name!=='SecurityError')throw error;
    }
    const ids=new WeakMap();let next=1;
    const id=el=>{if(!el)return null;if(!ids.has(el))ids.set(el,next++);return ids.get(el);};
    const events=[];
    const sample=reason=>{
     const sections=[...document.querySelectorAll('.cops-admin-section[data-admin-section="comms-templates"]')];
     const section=sections.find(element=>element.getClientRects().length&&element.querySelector('input[name="notify_template_choice"]:checked'))||sections.find(element=>element.getClientRects().length);
     const frame=section?.querySelector('iframe.cops-notify-template-frame');
     const value=name=>section?.querySelector('input[name="'+name+'"]:checked')?.value;
     return {reason,at:performance.now(),section:id(section),list:id(section?.querySelector('.cops-notify-template-list')),frame:id(frame),template:value('notify_template_choice'),width:value('notify_template_width'),zoom:section?.querySelector('#notify_template_zoom')?.value,mode:value('notify_template_mode'),frameWidth:frame?.style.width,transform:frame?.style.transform,theme:document.documentElement.dataset.theme};
    };
    const probe=window.__mcpTemplateProbe={events,sample,busy:false,lastMutation:0,lastOutput:0,lastChange:0};
    for(const capture of [true,false])document.addEventListener('change',event=>{
     if(/notify_template_/.test(event.target?.id||event.target?.name||'')){probe.lastChange=performance.now();events.push({...sample(capture?'native-capture':'native-bubble'),target:event.target.id||event.target.name,value:event.target.value});}
    },capture);
    document.addEventListener('DOMContentLoaded',()=>{
     new MutationObserver(changes=>{
      if(changes.some(change=>change.target.closest?.('#notify_templates_panel')||[...change.addedNodes].some(node=>node.nodeType===1&&node.matches?.('#notify_templates_panel,.cops-notify-template-detail')))){probe.lastMutation=performance.now();events.push(sample('mutation'));}
     }).observe(document.body,{childList:true,subtree:true,attributes:true,attributeFilter:['style']});
     const bind=()=>{if(!window.jQuery){setTimeout(bind,50);return;}jQuery(document).on('shiny:value.mcpTemplates',event=>{if(/^notify_template/.test(event.name||'')){probe.lastOutput=performance.now();events.push({...sample('shiny-value-before-dom'),output:event.name});}}).on('shiny:busy.mcpTemplates',()=>{probe.busy=true;events.push(sample('shiny-busy'));}).on('shiny:idle.mcpTemplates',()=>{probe.busy=false;events.push(sample('shiny-idle'));});};bind();
    });
   },{token:TOKEN,theme});
   page=await context.newPage();
   await page.goto(BASE+'/?tab=Racks',{waitUntil:'domcontentloaded'});
   await page.waitForSelector('.cops-refresh-badge',{timeout:90000});
   await page.waitForSelector('.cops-slot[data-cops-value="node340"]',{timeout:30000});
   await page.locator('#main_nav a[data-value="Config"]').click();
   await page.waitForSelector('.cops-admin-root',{timeout:30000});
   await page.locator('.cops-admin-nav a[data-admin-section="comms-templates"]').click();
   await ready(page);
   // Observe a settled initial mount. All subsequent edits use normal native
   // controls immediately after the requested preview first arrives.
   await settleUi(page);
   check(theme+' actual source preview controls mounted',await page.locator(root+' #notify_template_zoom option').allTextContents().then(values=>values.join(',')==='50%,75%,100%,125%,150%'));
   let lastTemplate=null;
   for(const [index,template] of ['workload_policy_alert','critical_alert','workload_policy_alert'].entries()){
    const before=await state(page);
    await page.locator(root+' input[name="notify_template_choice"][value="'+template+'"]').check();
    await page.waitForFunction(({selector,template,beforeFrame})=>{
     const section=document.querySelector(selector),frame=section?.querySelector('iframe.cops-notify-template-frame');
     const text=frame?.getAttribute('srcdoc')||'';
     return section?.querySelector('input[name="notify_template_choice"]:checked')?.value===template&&window.__mcpTemplateProbe.sample('preview-ready').frame!==beforeFrame&&text.length>1000&&(template!=='workload_policy_alert'||/login-node/i.test(text));
    },{selector:root,template,beforeFrame:before.frame},{timeout:30000});
    await page.locator(root+' input[name="notify_template_width"][value="360"]').check();
    const widthImmediate=await state(page);
    await page.locator(root+' #notify_template_zoom').selectOption('1.25');
    const zoomImmediate=await state(page);
    await settleUi(page);
    const settled=await state(page);
    const prefix=theme+'/'+index+'/'+template;
    check(prefix+' parent list survives child template selection',before.list===settled.list,JSON.stringify({before:before.list,after:settled.list}));
    check(prefix+' selected template remains exact',settled.template===template,JSON.stringify(settled));
    check(prefix+' Mobile360 width survives render completion',settled.width==='360'&&settled.frameWidth==='360px',JSON.stringify(settled));
    check(prefix+' native125% zoom survives render completion',settled.zoom==='1.25'&&settled.transform==='scale(1.25)',JSON.stringify({zoomImmediate,settled}));
    check(prefix+' app appearance unchanged',settled.theme===theme);
    const frame=page.locator(root+' iframe.cops-notify-template-frame');
    const sourceHtml=await frame.getAttribute('srcdoc');
    await page.locator(root+' input[name="notify_template_mode"][value="text"]').check();
    const plain=page.locator(root+' .cops-notify-template-text');
    await plain.waitFor({state:'visible'});
    check(prefix+' actual complete text view and HTML toggle remain usable',(await plain.innerText()).length>100&&!(await frame.isVisible()));
    await page.locator(root+' input[name="notify_template_mode"][value="html"]').check();
    await frame.waitFor({state:'visible'});
    check(prefix+' sandbox and original rendered HTML remain intact',await frame.getAttribute('sandbox')==='allow-same-origin'&&await frame.getAttribute('srcdoc')===sourceHtml);
    evidence[theme]??={iterations:[]};evidence[theme].iterations.push({template,before,widthImmediate,zoomImmediate,settled,htmlLength:sourceHtml.length,textLength:(await plain.textContent()).length});
    lastTemplate=template;
   }
   for(const width of [1920,1440,768,390]){
    await page.setViewportSize({width,height:900});
    await page.locator(root+' input[name="notify_template_width"][value="360"]').check();
    for(const zoom of ['1.25','1.5']){
     await page.locator(root+' #notify_template_zoom').selectOption(zoom);await settleUi(page);
     const geometry=await page.evaluate(selector=>{
      const frame=document.querySelector(selector+' iframe.cops-notify-template-frame');
      return {bodyOverflow:document.body.scrollWidth-document.body.clientWidth,documentOverflow:document.documentElement.scrollWidth-document.documentElement.clientWidth,iframeWidth:frame?.style.width,transform:frame?.style.transform,srcdocLength:frame?.getAttribute('srcdoc')?.length,viewport:innerWidth};
     },root);
     check(theme+'/'+width+'/'+zoom+' scaled preview remains internally contained with original HTML',geometry.bodyOverflow<=1&&geometry.documentOverflow<=1&&geometry.iframeWidth==='360px'&&geometry.transform==='scale('+zoom+')'&&geometry.srcdocLength>1000,JSON.stringify(geometry));
     evidence[theme].geometry??=[];evidence[theme].geometry.push({width,zoom,...geometry});
     const hasInternalOverflow=await page.locator(root+' .cops-notify-template-viewport').evaluate(element=>element.scrollWidth>element.clientWidth+1);
     if(hasInternalOverflow){
      const viewport=page.locator(root+' .cops-notify-template-viewport');
      const sourceBefore=await page.locator(root+' iframe.cops-notify-template-frame').getAttribute('srcdoc');
      await viewport.scrollIntoViewIfNeeded();await viewport.focus();
      for(let reset=0;reset<12&&await viewport.evaluate(element=>element.scrollLeft>0);reset++){
       const previous=await viewport.evaluate(element=>element.scrollLeft);
       await page.keyboard.press('ArrowLeft');
       await page.waitForFunction(({selector,previous})=>document.querySelector(selector+' .cops-notify-template-viewport').scrollLeft<previous,{selector:root,previous},{timeout:500}).catch(()=>{});
      }
      const initialLeft=await viewport.evaluate(element=>element.scrollLeft);
      await page.keyboard.press('ArrowRight');
      const panned=await page.waitForFunction(({selector,initialLeft})=>document.querySelector(selector+' .cops-notify-template-viewport')?.scrollLeft>initialLeft,{selector:root,initialLeft},{timeout:3000}).then(()=>true).catch(()=>false);
      const pan=await viewport.evaluate(element=>({scrollLeft:element.scrollLeft,clientWidth:element.clientWidth,scrollWidth:element.scrollWidth,tabindex:element.getAttribute('tabindex'),overflow:getComputedStyle(element).overflowX}));
      check(theme+'/'+width+'/'+zoom+' native keyboard pans full source preview internally',panned&&pan.scrollWidth>pan.clientWidth&&pan.overflow==='auto'&&pan.tabindex==='0'&&await page.locator(root+' iframe.cops-notify-template-frame').getAttribute('srcdoc')===sourceBefore,JSON.stringify(pan));
      evidence[theme].geometry[evidence[theme].geometry.length-1].pan=pan;
      await viewport.scrollIntoViewIfNeeded();const bounds=await viewport.boundingBox();
      await page.mouse.move(bounds.x+Math.min(bounds.width-2,20),bounds.y+bounds.height-4);
      let reachedEnd=false,gestures=0;
      for(;gestures<8&&!reachedEnd;gestures++){
       await page.mouse.wheel(10000,0);
       reachedEnd=await page.waitForFunction(selector=>{
        const element=document.querySelector(selector+' .cops-notify-template-viewport');
        return element&&Math.abs(element.scrollLeft-(element.scrollWidth-element.clientWidth))<=1;
       },root,{timeout:600}).then(()=>true).catch(()=>false);
       if(!reachedEnd)await page.keyboard.press('ArrowRight');
      }
      const edge=await viewport.evaluate(element=>{
       const region=element.getBoundingClientRect(),frame=element.querySelector('iframe').getBoundingClientRect();
       return {scrollLeft:element.scrollLeft,maximum:element.scrollWidth-element.clientWidth,transformedFrameRight:frame.right,viewportRight:region.left+element.clientLeft+element.clientWidth};
      });
      edge.gesturePairs=gestures;
      check(theme+'/'+width+'/'+zoom+' native horizontal gestures reach full preview right edge without content loss',reachedEnd&&edge.transformedFrameRight<=edge.viewportRight+1&&await page.locator(root+' iframe.cops-notify-template-frame').getAttribute('srcdoc')===sourceBefore,JSON.stringify(edge));
      evidence[theme].geometry[evidence[theme].geometry.length-1].rightEdge=edge;
     }
     await page.screenshot({path:path.join(OUT,theme+'-'+width+'-zoom-'+zoom+'.png'),fullPage:true});
    }
   }
   await page.screenshot({path:path.join(OUT,theme+'-preview.png'),fullPage:true});
   evidence[theme].events=await page.evaluate(()=>window.__mcpTemplateProbe.events);
   evidence[theme].final=await state(page);
   check(theme+' all requested templates exercised',lastTemplate==='workload_policy_alert');
   const warmStarted=Date.now();
   await page.goto(BASE+'/?tab=Config&admin=comms-templates',{waitUntil:'domcontentloaded'});
   const warmReady=selector=>[...document.querySelectorAll(selector)].some(section=>{
    const frame=section.querySelector('iframe.cops-notify-template-frame');
    return section.getClientRects().length>0&&section.querySelector('input[name="notify_template_choice"]:checked')&&section.querySelector('#notify_template_zoom.shiny-bound-input')&&frame?.getClientRects().length>0&&(frame.getAttribute('srcdoc')||'').length>1000;
   });
   let warmOk=await page.waitForFunction(warmReady,root,{timeout:20000}).then(()=>true).catch(()=>false);
   if(warmOk){await settleUi(page);warmOk=await page.evaluate(warmReady,root);}
   const warmState=await state(page);
   evidence[theme].warmDeepLink={ok:warmOk,elapsedMs:Date.now()-warmStarted,url:page.url(),state:warmState,preview:await page.evaluate(selector=>{
    const section=[...document.querySelectorAll(selector)].find(element=>element.getClientRects().length&&element.querySelector('input[name="notify_template_choice"]:checked'));
    const frame=section?.querySelector('iframe.cops-notify-template-frame');
    return {selected:section?.querySelector('input[name="notify_template_choice"]:checked')?.value,srcdocLength:frame?.getAttribute('srcdoc')?.length,sandbox:frame?.getAttribute('sandbox')};
   },root)};
   check(theme+' separate warm direct Templates URL restores real selected preview',warmOk&&warmState.list!==null&&warmState.frame!==null,JSON.stringify(evidence[theme].warmDeepLink));
   if(!warmOk)await page.screenshot({path:path.join(OUT,theme+'-warm-link-failure.png'),fullPage:true});
   await context.tracing.stop({path:path.join(OUT,theme+'.zip')});await context.close();context=null;
  }
  check('Templates whole-context console/page errors',errors.length===0,JSON.stringify(errors));
 }catch(error){check('Templates workflow completed',false,error.stack);if(page)await page.screenshot({path:path.join(OUT,'failure.png'),fullPage:true}).catch(()=>{});}
 finally{
  if(context){if(page)evidence.interruptedEvents=await page.evaluate(()=>window.__mcpTemplateProbe?.events).catch(()=>null);await context.tracing.stop({path:path.join(OUT,'incomplete.zip')}).catch(()=>{});}
  if(browser)await browser.close();
  const passed=results.filter(result=>result.ok).length;
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,evidence,scope:'Fixture preview only; no test-email send or operational write.'},null,2));
  console.log('Templates browser regression: '+passed+'/'+results.length+' passed');if(passed!==results.length)process.exitCode=1;
 }
})();
