// Public documentation is a shared consumer of the real Docs/design assets.
const fs=require('fs'),path=require('path'),crypto=require('crypto');
const {chromium}=require('playwright');
const {execFileSync}=require('child_process');
const sourceIds=JSON.parse(execFileSync('Rscript',['--vanilla','-e','source("R/docs_ui.R"); cat(jsonlite::toJSON(vapply(cops_docs_catalog(), function(d) d$id, character(1))))'],{cwd:process.env.COPS_APP_DIR,encoding:'utf8'}));
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Private loopback fixture required');
const baseline=/baseline$/.test(process.env.COPS_MCP_PHASE||'');
const OUT=path.join(RESULTS,'mission-control-public-docs');fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],captures=[];
const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
const cache=path.join(__dirname,'results','mission-control-preview-assets');
const asset=JSON.parse(fs.readFileSync(path.join(cache,'manifest.json'),'utf8')),bytes=fs.readFileSync(path.join(cache,asset.file));
if(crypto.createHash('sha256').update(bytes).digest('hex')!==asset.sha256)throw Error('Source asset checksum mismatch');
(async()=>{
 let browser,context;
 try{
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  context=await browser.newContext({viewport:{width:1440,height:900}});
  if(!baseline)await context.grantPermissions(['clipboard-read','clipboard-write'],{origin:new URL(BASE).origin});
  context.on('weberror',e=>errors.push(e.error().message));context.on('console',m=>{if(m.type()==='error')errors.push(m.text());});
  await context.route(asset.url,r=>r.fulfill({status:200,contentType:'image/png',body:bytes}));
  const page=await context.newPage();await page.goto(BASE+'/documentation/?doc=user-guide',{waitUntil:'domcontentloaded'});
  await page.waitForSelector('#public-doc-article .cops-public-article',{timeout:90000});
  check('public documentation loads without authentication token',await page.evaluate(()=>!localStorage.getItem('cops_session_token')));
  const catalog=await page.locator('#cops-public-doc-catalog').textContent().then(JSON.parse);
  check('public library exposes full source catalog',JSON.stringify(catalog.map(d=>d.id))===JSON.stringify(sourceIds),catalog.length);
  for(const theme of ['light','dark']){
   if(await page.getAttribute('html','data-theme')!==theme){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};
   for(const width of [1920,1440,768,390]){
    await page.setViewportSize({width,height:width===1920?1080:width===768?1024:width===390?844:900});
    for(const id of ['user-guide','slurm-job-guide','data-acquisition']){
     const button=page.locator('#public-doc-nav [data-doc-id='+JSON.stringify(id)+']');await button.scrollIntoViewIfNeeded();await button.click();
     await page.waitForFunction(id=>new URL(location.href).searchParams.get('doc')===id&&!document.getElementById('public-doc-article').classList.contains('cops-public-docs-loading'),id);
     await page.waitForTimeout(650);
     const data=await page.evaluate(()=>({theme:document.documentElement.dataset.theme,article:new URL(location.href).searchParams.get('doc'),text:document.getElementById('public-doc-article').innerText,title:document.getElementById('public-doc-active').textContent,navCount:document.querySelectorAll('#public-doc-nav [data-doc-id]').length,bodyOverflow:document.body.scrollWidth-innerWidth,documentOverflow:document.documentElement.scrollWidth-innerWidth,toc:{count:document.querySelectorAll('#public-doc-toc a').length,visible:!!document.getElementById('public-doc-toc').getClientRects().length},brandLabelVisible:!!document.querySelector('.cops-public-brand small').getClientRects().length}));
     const dir=path.join(OUT,theme,String(width));fs.mkdirSync(dir,{recursive:true});await page.screenshot({path:path.join(dir,id+'.png'),animations:'disabled'});fs.writeFileSync(path.join(dir,id+'.json'),JSON.stringify(data,null,2));captures.push({width,id,...data});
     check(theme+'/'+width+'/'+id+' exact selected article and complete library',data.article===id&&data.text.length>100&&data.navCount===catalog.length&&data.title===catalog.find(d=>d.id===id).title);
     check(theme+'/'+width+'/'+id+' no document overflow',data.bodyOverflow<=1&&data.documentOverflow<=1,JSON.stringify({body:data.bodyOverflow,document:data.documentOverflow}));
     if(!baseline){
      check(theme+'/'+width+'/'+id+' contents navigation remains accessible',data.toc.count>0&&data.toc.visible);
      check(theme+'/'+width+'/'+id+' public brand metadata visible',data.brandLabelVisible);
      if(process.env.COPS_MCP_BASELINE){
       const prior=JSON.parse(fs.readFileSync(path.join(process.env.COPS_MCP_BASELINE,theme,String(width),id+'.json'),'utf8'));
       const plain=x=>x.replace(/\s+/g,' ').trim();
       check(theme+'/'+width+'/'+id+' exact complete baseline article text',plain(data.text)===plain(prior.text));
      }
      const link=page.locator('#public-doc-toc a').first();
      if(await link.count()){
       const href=await link.getAttribute('href');await link.click();await page.waitForTimeout(650);
       const reached=await page.evaluate(h=>{const a=document.getElementById(h.slice(1)),bar=document.querySelector('.cops-docs-reader-toolbar');return {hash:location.hash,top:a?.getBoundingClientRect().top,barBottom:bar.getBoundingClientRect().bottom};},href);
       check(theme+'/'+width+'/'+id+' native contents click reaches visible source anchor',reached.hash===href&&reached.top>=reached.barBottom-2&&reached.top<page.viewportSize().height,JSON.stringify(reached));
      }
      await page.evaluate(()=>scrollTo(0,0));await page.waitForTimeout(200);
      await page.screenshot({path:path.join(dir,id+'-workspace.png'),animations:'disabled'});
     }
    }
   }
   await page.locator('#public-doc-search').fill('agent');await page.waitForFunction(total=>document.querySelectorAll('#public-doc-nav [data-doc-id]').length<total,catalog.length);check(theme+' public search filters actual library',await page.locator('#public-doc-nav [data-doc-id]').count()>0);await page.locator('#public-doc-clear').click();await page.waitForFunction(total=>document.querySelectorAll('#public-doc-nav [data-doc-id]').length===total,catalog.length);
   await page.reload({waitUntil:'domcontentloaded'});await page.waitForSelector('#public-doc-article .cops-public-article');check(theme+' public theme preference survives reload',await page.getAttribute('html','data-theme')===theme);
  }
  if(!baseline){
   await page.setViewportSize({width:1440,height:900});
   for(const doc of catalog){
    await page.locator('#public-doc-nav [data-doc-id='+JSON.stringify(doc.id)+']').click();
    await page.waitForFunction(id=>new URL(location.href).searchParams.get('doc')===id&&!document.getElementById('public-doc-article').classList.contains('cops-public-docs-loading'),doc.id);
    const evidence=await page.evaluate(()=>{const headings=[...document.querySelectorAll('#public-doc-article h2,#public-doc-article h3')],links=[...document.querySelectorAll('#public-doc-toc a')];return {headings:headings.map(x=>x.textContent.trim()),links:links.map(x=>x.textContent.trim()),validTargets:links.every(x=>document.getElementById(x.getAttribute('href').slice(1))?.classList.contains('cops-doc-anchor'))};});
    check(doc.id+' every source heading has its existing anchor in contents',JSON.stringify(evidence.headings)===JSON.stringify(evidence.links)&&evidence.validTargets,JSON.stringify(evidence));
   }
   await page.locator('#public-doc-nav [data-doc-id="user-guide"]').click();
   await page.waitForFunction(()=>new URL(location.href).searchParams.get('doc')==='user-guide'&&!document.getElementById('public-doc-article').classList.contains('cops-public-docs-loading'));
   const section=page.locator('#public-doc-toc a').first(),fragment=await section.getAttribute('href');
   await section.click();await page.waitForFunction(h=>location.hash===h,fragment);await page.waitForTimeout(650);
   const shareUrl=page.url();await page.locator('#public-doc-share').click();
   await page.waitForFunction(()=>document.getElementById('public-doc-share').textContent==='Link copied');
   check('public Copy link writes the exact current article URL',await page.evaluate(()=>navigator.clipboard.readText())===shareUrl);
   await page.reload({waitUntil:'domcontentloaded'});
   await page.waitForSelector('#public-doc-article .cops-public-article');await page.waitForTimeout(700);
   const restored=await page.evaluate(h=>({hash:location.hash,top:document.getElementById(h.slice(1))?.getBoundingClientRect().top}),fragment);
   check('public section deep link survives reload and reaches the article',restored.hash===fragment&&restored.top>=58&&restored.top<900,JSON.stringify(restored));
   await page.evaluate(()=>{window.__publicPrint=0;addEventListener('beforeprint',()=>window.__publicPrint++);});
   await page.locator('#public-doc-print').click();
   check('public Print dispatches native beforeprint',await page.evaluate(()=>window.__publicPrint>0));
   await page.emulateMedia({media:'print'});
   check('public print keeps the complete article visible',await page.locator('.cops-doc-markdown').evaluate(el=>getComputedStyle(el).visibility==='visible'&&[...el.querySelectorAll('h1,h2,h3,p,table,pre')].every(x=>getComputedStyle(x).visibility==='visible')));
   check('public dark-theme print headings use readable print text',await page.locator('.cops-doc-markdown h1').evaluate(el=>getComputedStyle(el).color==='rgb(17, 17, 17)'));
   await page.screenshot({path:path.join(OUT,'public-print.png'),animations:'disabled'});
   await page.emulateMedia({media:'screen'});
  }
 }catch(e){check('public documentation workflow completes',false,e.stack);}
 finally{if(context)await context.close();if(browser)await browser.close();check('zero whole-context errors',errors.length===0,JSON.stringify(errors));fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,captures,baseline},null,2));console.log('Public docs: '+results.filter(x=>x.ok).length+'/'+results.length+' passed');process.exitCode=results.every(x=>x.ok)?0:1;}
})();
