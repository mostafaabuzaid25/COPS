// Public documentation is a shared consumer of the real Docs/design assets.
const fs=require('fs'),path=require('path'),crypto=require('crypto');
const {chromium}=require('playwright');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||!WORK?.startsWith('/tmp/cops-ui-verify.')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Private loopback fixture required');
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
  context.on('weberror',e=>errors.push(e.error().message));context.on('console',m=>{if(m.type()==='error')errors.push(m.text());});
  await context.route(asset.url,r=>r.fulfill({status:200,contentType:'image/png',body:bytes}));
  const page=await context.newPage();await page.goto(BASE+'/documentation/?doc=user-guide',{waitUntil:'domcontentloaded'});
  await page.waitForSelector('#public-doc-article .cops-public-article',{timeout:90000});
  check('public documentation loads without authentication token',await page.evaluate(()=>!localStorage.getItem('cops_session_token')));
  const catalog=await page.locator('#cops-public-doc-catalog').textContent().then(JSON.parse);
  check('public library exposes full source catalog',catalog.length===32,catalog.length);
  for(const theme of ['light','dark']){
   if(await page.getAttribute('html','data-theme')!==theme)await page.locator('#cops-theme-toggle').click();
   for(const width of [1920,1440,768,390]){
    await page.setViewportSize({width,height:width===1920?1080:width===768?1024:width===390?844:900});
    for(const id of ['user-guide','slurm-job-guide','data-acquisition']){
     const button=page.locator('#public-doc-nav [data-doc-id='+JSON.stringify(id)+']');await button.scrollIntoViewIfNeeded();await button.click();
     await page.waitForFunction(id=>new URL(location.href).searchParams.get('doc')===id&&!document.getElementById('public-doc-article').classList.contains('cops-public-docs-loading'),id);
     await page.waitForTimeout(120);
     const data=await page.evaluate(()=>({theme:document.documentElement.dataset.theme,article:new URL(location.href).searchParams.get('doc'),text:document.getElementById('public-doc-article').innerText,title:document.getElementById('public-doc-active').textContent,navCount:document.querySelectorAll('#public-doc-nav [data-doc-id]').length,bodyOverflow:document.body.scrollWidth-innerWidth,documentOverflow:document.documentElement.scrollWidth-innerWidth,toc:{count:document.querySelectorAll('#public-doc-toc a').length,visible:!!document.getElementById('public-doc-toc').getClientRects().length},brandLabelVisible:!!document.querySelector('.cops-public-brand small').getClientRects().length}));
     const dir=path.join(OUT,theme,String(width));fs.mkdirSync(dir,{recursive:true});await page.screenshot({path:path.join(dir,id+'.png'),animations:'disabled'});fs.writeFileSync(path.join(dir,id+'.json'),JSON.stringify(data,null,2));captures.push({width,id,...data});
     check(theme+'/'+width+'/'+id+' exact selected article and complete library',data.article===id&&data.text.length>100&&data.navCount===catalog.length&&data.title===catalog.find(d=>d.id===id).title);
     check(theme+'/'+width+'/'+id+' no document overflow',data.bodyOverflow<=1&&data.documentOverflow<=1,JSON.stringify({body:data.bodyOverflow,document:data.documentOverflow}));
     if(!baseline){check(theme+'/'+width+'/'+id+' contents navigation remains accessible',data.toc.count>0&&data.toc.visible);check(theme+'/'+width+'/'+id+' public brand metadata visible',data.brandLabelVisible);}
    }
   }
   await page.locator('#public-doc-search').fill('agent');await page.waitForFunction(total=>document.querySelectorAll('#public-doc-nav [data-doc-id]').length<total,catalog.length);check(theme+' public search filters actual library',await page.locator('#public-doc-nav [data-doc-id]').count()>0);await page.locator('#public-doc-clear').click();await page.waitForFunction(total=>document.querySelectorAll('#public-doc-nav [data-doc-id]').length===total,catalog.length);
   await page.reload({waitUntil:'domcontentloaded'});await page.waitForSelector('#public-doc-article .cops-public-article');check(theme+' public theme preference survives reload',await page.getAttribute('html','data-theme')===theme);
  }
 }catch(e){check('public documentation workflow completes',false,e.stack);}
 finally{if(context)await context.close();if(browser)await browser.close();check('zero whole-context errors',errors.length===0,JSON.stringify(errors));fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,captures,baseline},null,2));console.log('Public docs: '+results.filter(x=>x.ok).length+'/'+results.length+' passed');process.exitCode=results.every(x=>x.ok)?0:1;}
})();
