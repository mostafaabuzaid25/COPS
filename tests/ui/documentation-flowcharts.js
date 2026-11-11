// Native SVG geometry/paint plus actual authenticated/public documentation paths.
const fs=require('fs'),path=require('path');
const {execFileSync}=require('child_process');
const {chromium}=require('playwright');
const configure=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Private loopback fixture required');
const OUT=path.join(RESULTS,'documentation-flowcharts');fs.mkdirSync(OUT,{recursive:true});
const model=JSON.parse(fs.readFileSync('docs/infographics/regenerate/flowcharts.json','utf8'));
const catalog=JSON.parse(execFileSync('Rscript',['--vanilla','-e','source("R/docs_ui.R");cat(jsonlite::toJSON(cops_docs_catalog(),auto_unbox=TRUE))'],{encoding:'utf8'}));
const generated=new Set(model.graphs.flatMap(g=>[g.id+'.svg',g.id+'-dark.svg']));
const exported=fs.readdirSync('docs/infographics').filter(n=>n.endsWith('.svg')&&fs.readFileSync(path.join('docs/infographics',n),'utf8').includes('data-preset='));
const assets=[...generated,...exported],results=[],errors=[],requests=[];
function check(name,ok,detail=''){results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name);if(!ok)throw Error(name+' '+detail);}
async function shot(p,name){await p.screenshot({path:path.join(OUT,name+'.png'),animations:'disabled'});}
async function inspectImages(p,container,label){
 await p.waitForFunction(sel=>[...document.querySelectorAll(sel+' img')].every(i=>i.complete&&i.naturalWidth>0),container);
 const data=await p.locator(container).evaluate(el=>({client:el.clientWidth,scroll:el.scrollWidth,images:[...el.querySelectorAll('img')].map(i=>({src:i.getAttribute('src'),width:i.getBoundingClientRect().width,right:i.getBoundingClientRect().right})),right:el.getBoundingClientRect().right,viewport:innerWidth,svgLinks:[...el.querySelectorAll('a[href*="documentation-assets/"]')].map(a=>a.getAttribute('href'))}));
 check(label+' images load and article does not clip',data.client+1>=data.scroll&&data.right<=data.viewport+1,JSON.stringify(data));
 check(label+' images fit the reading area',data.images.every(i=>i.right<=data.viewport+1),JSON.stringify(data.images));
 check(label+' full-size links use published assets',data.svgLinks.every(h=>h.includes('documentation-assets/')),JSON.stringify(data.svgLinks));
 const versioned = value => /[?]v=[a-f0-9]{12}$/.test(value);
 check(label+' SVG images and full-size links carry content versions',
  data.images.every(i=>!i.src.includes('documentation-assets/')||versioned(i.src))&&data.svgLinks.every(versioned),JSON.stringify(data));
}
(async()=>{let browser,context,publicContext;
 try{
 browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER,args:['--no-sandbox','--disable-dev-shm-usage']});
 context=await browser.newContext({viewport:{width:1440,height:1000}});
 await configure(context,errors,'flowcharts',{token:TOKEN,appearance:'light'});
 context.on('request',r=>requests.push(r.url()));
 const svg=await context.newPage();
 for(const name of assets){
  await svg.goto(BASE+'/documentation-assets/'+name,{waitUntil:'load'});
  const facts=await svg.locator('svg').evaluate(el=>{
   const box=el.getBoundingClientRect(),theme=el.getAttribute('data-theme');
   const text=[...el.querySelectorAll('text')].filter(x=>x.getBoundingClientRect().width>0).map(x=>({text:x.textContent,box:x.getBoundingClientRect()}));
   const nodeBad=[...el.querySelectorAll('[data-flow-node]')].flatMap(n=>{const r=n.querySelector('rect').getBoundingClientRect();return[...n.querySelectorAll('text')].filter(t=>{const b=t.getBoundingClientRect();return b.left<r.left+3||b.right>r.right-3||b.top<r.top+2||b.bottom>r.bottom-2;}).map(t=>t.textContent);});
   return{theme,bounds:{width:box.width,height:box.height},nodeBad,bad:text.filter(x=>x.box.left<box.left-2||x.box.right>box.right+2||x.box.top<box.top-2||x.box.bottom>box.bottom+2).map(x=>x.text),grid:el.querySelector('.c-grid')?getComputedStyle(el.querySelector('.c-grid')).fill:null,security:el.querySelector('.c-security-group')?getComputedStyle(el.querySelector('.c-security-group')).fill:null,background:el.querySelector('[data-cops-background]')?.getAttribute('fill'),nodes:el.querySelectorAll('[data-flow-node]').length,edges:el.querySelectorAll('[data-flow-from]').length};
  });
  check(name+' has standalone theme',facts.theme===(name.includes('-dark.svg')?'dark':'light'));
  if(generated.has(name)){
   check(name+' all labels remain inside SVG',facts.bad.length===0,JSON.stringify(facts.bad));
   check(name+' labels fit their own nodes',facts.nodeBad.length===0,JSON.stringify(facts.nodeBad));
  }
  if(exported.includes(name)){
   check(name+' grid paths cannot paint black triangles',facts.grid==='none',JSON.stringify(facts));
   check(name+' explicit opaque background',!!facts.background,JSON.stringify(facts));
   if(facts.security)check(name+' security panel has a real theme fill',!['rgb(0, 0, 0)','none'].includes(facts.security),JSON.stringify(facts));
  }
  if(['architecture-browser-1.svg','architecture-acquisition.svg','architecture-acquisition-dark.svg','inventory-placement-lifecycle.svg','workload-monitoring-pipeline-dark.svg','ai-service-container-layout.svg'].includes(name))await shot(svg,'standalone-'+name.replace('.svg',''));
 }
 await svg.close();
 const page=await context.newPage();await page.goto(BASE+'/?tab=Documentation',{waitUntil:'domcontentloaded'});
 await page.waitForSelector('#docs_reader .cops-doc-reader',{timeout:90000});
 for(const theme of ['light','dark']){
  if(await page.getAttribute('html','data-theme')!==theme){await page.locator('#cops-account-menu').evaluate(el=>{el.open=true;});await page.locator('#cops-theme-toggle').click();}
  for(const doc of catalog){
   await page.locator('#docs_navigation [data-doc-id="'+doc.id+'"]').click();
   await page.waitForFunction(p=>document.querySelector('#docs_reader .cops-doc-reader')?.dataset.docPath===p,doc.path);
   await inspectImages(page,'#docs_reader .cops-doc-markdown',theme+'/'+doc.id);
  }
  for(const id of ['inventory-canonical','workload-monitoring','ai-service','architecture']){
   const doc=catalog.find(d=>d.id===id);await page.locator('#docs_navigation [data-doc-id="'+id+'"]').click();
   await page.waitForFunction(p=>document.querySelector('#docs_reader .cops-doc-reader')?.dataset.docPath===p,doc.path);
   for(const width of [1440,390]){await page.setViewportSize({width,height:1000});await inspectImages(page,'#docs_reader .cops-doc-markdown',theme+'/'+width+'/'+id);await shot(page,'app-'+theme+'-'+width+'-'+id);}
   await page.setViewportSize({width:1440,height:1000});
  }
 }
 publicContext=await browser.newContext({viewport:{width:1440,height:1000}});
 publicContext.on('weberror',e=>errors.push(e.error().message));publicContext.on('console',m=>{if(m.type()==='error')errors.push(m.text());});publicContext.on('request',r=>requests.push(r.url()));
 const pub=await publicContext.newPage();await pub.goto(BASE+'/documentation/?doc=inventory-canonical',{waitUntil:'domcontentloaded'});await pub.waitForSelector('#public-doc-article .cops-public-article');
 for(const theme of ['light','dark']){
  if(await pub.getAttribute('html','data-theme')!==theme)await pub.locator('#cops-theme-toggle').click();
  for(const id of ['inventory-canonical','workload-monitoring','ai-service','target-architecture','collectors','slurm','network-topology']){
   await pub.locator('#public-doc-nav [data-doc-id="'+id+'"]').click();
   await pub.waitForFunction(id=>new URL(location.href).searchParams.get('doc')===id&&!document.getElementById('public-doc-article').classList.contains('cops-public-docs-loading'),id);
   for(const width of [1440,390]){await pub.setViewportSize({width,height:1000});await inspectImages(pub,'#public-doc-article .cops-doc-markdown','public/'+theme+'/'+width+'/'+id);if(['inventory-canonical','ai-service'].includes(id))await shot(pub,'public-'+theme+'-'+width+'-'+id);}
   await pub.setViewportSize({width:1440,height:1000});
  }
  await pub.locator('#public-doc-nav [data-doc-id="inventory-canonical"]').click();
  await pub.waitForFunction(()=>new URL(location.href).searchParams.get('doc')==='inventory-canonical'&&!document.getElementById('public-doc-article').classList.contains('cops-public-docs-loading'));
  const link=pub.locator('#public-doc-article a[href*="inventory-placement-authority"]');
  const [popup]=await Promise.all([pub.waitForEvent('popup'),link.click()]);await popup.waitForLoadState('load');
  check(theme+' full-size public diagram opens actual SVG in selected theme',await popup.locator('svg[data-flowchart="inventory-placement-authority"][data-theme="'+theme+'"]').count()===1);await popup.close();
 }
 check('all browser HTTP requests stay in fixture',requests.every(u=>!/^https?:/.test(u)||new URL(u).hostname==='127.0.0.1'));
 }catch(e){results.push({name:'workflow completes',ok:false,detail:e.stack});console.error(e.stack);}
 finally{if(context)await context.close();if(publicContext)await publicContext.close();if(browser)await browser.close();results.push({name:'zero console/page errors',ok:errors.length===0,detail:errors});fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,assets,catalog:catalog.map(d=>d.id)},null,2));console.log('Documentation flowcharts: '+results.filter(r=>r.ok).length+'/'+results.length+' passed');process.exitCode=results.every(r=>r.ok)?0:1;}
})();
