// Additional real controls inside the existing sealed Auth browser fixture.
// No browser launch or external action. Retry queues a new fixture-only row;
// the original terminal job is immutable and this fixture has no worker.
const fs=require('fs'),path=require('path');
module.exports=async function({page,context,BASE,TOKEN,WORK,OUT,check,captures}){
 if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Private loopback fixture required');
 for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Private '+key+' required');
 const folder=path.join(OUT,'cluster-jobs');fs.mkdirSync(folder,{recursive:true});const proof=[];
 const api=async id=>{const response=await context.request.get(BASE.replace(/\/$/,'')+'/api/v1/jobs/'+encodeURIComponent(id),{headers:{'X-COPS-Session':TOKEN}});if(response.status()!==200)throw Error('Job detail HTTP'+response.status());const body=await response.json();if(body.ok!==true)throw Error('Job detail failed');return body.data;};
 const nav=async value=>{
  if(await page.locator('.cops-nav-toggle').isVisible()){
   if(await page.locator('.cops-nav-menu').getAttribute('open')===null)await page.locator('.cops-nav-toggle').click();
   await page.locator('.cops-nav-menu-list [data-nav-value='+JSON.stringify(value)+']').click();
  }else await page.locator('#main_nav a[data-value='+JSON.stringify(value)+']').click();
  await page.waitForFunction(v=>document.querySelector('#main_nav li.active a')?.dataset.value===v,value);
 };
 const choose=async(id,value)=>{
  const changed=await page.locator('#'+id).inputValue()!==value;await page.evaluate(()=>window.__clusterJobPreviousTable=document.querySelector('#slurm_table table:has(tbody)'));const root=page.locator('#'+id+' + .selectize-control');await root.locator('.selectize-input').click();
  const option=root.locator('.selectize-dropdown [data-value='+JSON.stringify(value)+']');await option.waitFor({state:'visible'});await option.scrollIntoViewIfNeeded();await option.click();
  await page.waitForFunction(({id,value})=>Shiny.shinyapp.$inputValues[id]===value,{id,value});if(changed)await page.waitForFunction(()=>{const e=document.querySelector('#slurm_table table:has(tbody)');return e&&e!==window.__clusterJobPreviousTable&&jQuery.fn.dataTable.isDataTable(e)&&!document.getElementById('slurm_table').classList.contains('recalculating');});
 };
 const readTable=async()=>{
  await page.waitForFunction(()=>{const el=document.querySelector('#slurm_table table:has(tbody)');if(!el||!window.jQuery?.fn.dataTable.isDataTable(el)||document.getElementById('slurm_table').classList.contains('recalculating'))return false;const api=jQuery(el).DataTable();return api.page.info().recordsDisplay>0&&!api.settings()[0].bDrawing;});
  const all=[];let headers=[];
  for(let step=0;step<30;step++){
   const data=await page.locator('#slurm_table table:has(tbody)').evaluate(el=>{const api=jQuery(el).DataTable(),clean=v=>{const d=document.createElement('span');d.innerHTML=String(v??'');return d.textContent.trim();};return{page:api.page.info().page,pages:api.page.info().pages,headers:api.settings()[0].aoColumns.map(x=>clean(x.sTitle)),rows:api.rows({page:'current'}).data().toArray().map(row=>row.map(clean))};});
   if(!headers.length)headers=data.headers;all.push(...data.rows);
   if(data.page+1>=data.pages)break;
   const next=page.locator('#slurm_table .paginate_button.next:not(.disabled)');await next.click();
   await page.waitForFunction(n=>{const el=document.querySelector('#slurm_table table:has(tbody)');return jQuery(el).DataTable().page.info().page===n&&document.querySelector('#slurm_table .paginate_button.current')?.textContent.trim()===String(n+1);},data.page+1);
  }
  return{headers,rows:all};
 };
 const stable=rows=>rows.map(r=>JSON.stringify(r)).sort();
 try{
  await page.setViewportSize({width:1440,height:900});
  for(const mode of ['light','dark']){
   if(await page.getAttribute('html','data-theme')!==mode){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};await page.waitForFunction(v=>document.documentElement.dataset.theme===v,mode);
   await nav('Slurm');await page.waitForSelector('#slurm_cluster_filter + .selectize-control');
   await page.waitForFunction(()=>Object.keys(document.getElementById('slurm_cluster_filter')?.selectize?.options||{}).length>=3);
   await choose('slurm_cluster_filter','all');await choose('slurm_state_filter','all');
   const initial=await readTable(),ci=initial.headers.indexOf('Cluster'),si=initial.headers.indexOf('Slurm');
   const choices=await page.locator('#slurm_cluster_filter').evaluate(el=>{const w=el.selectize;return Object.values(w.options).map(x=>({value:String(x[w.settings.valueField]),text:String(x[w.settings.labelField])})).filter(x=>x.value!=='all');});
   fs.writeFileSync(path.join(folder,mode+'-initial-source.json'),JSON.stringify({initial,ci,si,choices},null,2));
   check(mode+': genuine Clusters input retains both configured choices on navigation/re-entry',ci>=0&&si>=0&&initial.rows.length>0&&choices.length===2,JSON.stringify({headers:initial.headers,rows:initial.rows.length,choices,selected:await page.locator('#slurm_cluster_filter').inputValue()}));
   if(ci<0||si<0||!initial.rows.length||choices.length<2)throw Error('Populated two-cluster fixture required: '+JSON.stringify({headers:initial.headers,rows:initial.rows.length,choices}));
   const selected=choices.find(x=>initial.rows.some(r=>r[ci]===x.value&&/idle/i.test(r[si]))&&initial.rows.some(r=>r[ci]===x.value&&!/idle/i.test(r[si]))),other=choices.find(x=>x.value!==selected?.value&&initial.rows.some(r=>r[ci]===x.value));
   if(!selected||!other)throw Error('Both canonical configured clusters must have real rows');
   await choose('slurm_cluster_filter',selected.value);
   await page.waitForFunction(value=>[...document.querySelectorAll('#slurm_table tbody tr')].some(tr=>tr.textContent.includes(value)),selected.value);
   const scoped=await readTable(),expected=initial.rows.filter(r=>r[ci]===selected.value);
   check(mode+': native Cluster selector filters exact source rows/cells',JSON.stringify(stable(scoped.rows))===JSON.stringify(stable(expected)),JSON.stringify({selected,expected:expected.length,actual:scoped.rows.length}));
   await choose('slurm_state_filter','idle');
   await page.waitForFunction(()=>!document.getElementById('slurm_table')?.classList.contains('recalculating'));
   const idle=await readTable();check(mode+': native Idle state filter changes scope without dropping cell metadata',idle.rows.length>0&&idle.rows.length<scoped.rows.length&&idle.rows.every(row=>/idle/i.test(row[si])&&scoped.rows.some(x=>JSON.stringify(x)===JSON.stringify(row))),JSON.stringify({all:scoped.rows.length,idle:idle.rows.length}));
   await choose('slurm_state_filter','all');
   await page.evaluate(()=>window.__clusterJobPreviousTable=document.querySelector('#slurm_table table:has(tbody)'));const card=page.locator('#clusters_cards .cops-cluster-card').filter({has:page.locator('strong',{hasText:other.value})}).first();await card.click();
   await page.waitForFunction(value=>Shiny.shinyapp.$inputValues.clusters_card_select===value&&Shiny.shinyapp.$inputValues.slurm_cluster_filter===value,other.value);
   await page.waitForFunction(()=>document.querySelector('#slurm_table table:has(tbody)')!==window.__clusterJobPreviousTable);const cardRows=await readTable();check(mode+': native Cluster card updates selector and exact table scope',JSON.stringify(stable(cardRows.rows))===JSON.stringify(stable(initial.rows.filter(r=>r[ci]===other.value)))&&await card.evaluate(el=>el.classList.contains('is-selected')),JSON.stringify({other,rows:cardRows.rows.length}));
   await choose('slurm_cluster_filter','all');const restored=await readTable();check(mode+': Cluster filter restore retains every original row/value',JSON.stringify(stable(restored.rows))===JSON.stringify(stable(initial.rows)));
   const file=path.join(folder,mode+'-clusters-restored.png');await page.screenshot({path:file,animations:'disabled'});captures.push({mode,width:1440,path:path.relative(OUT,file)});
   const original=await api('job-eng-failed');
   const workerCommands=fs.readdirSync('/proc').filter(x=>/^\d+$/.test(x)).flatMap(pid=>{try{return[fs.readFileSync('/proc/'+pid+'/cmdline','utf8').replace(/\0/g,' ')];}catch{return[];}}).filter(x=>/\b(?:cops-job-worker|cops-worker|jobs-worker)\b/.test(x));
   const safe=original.id==='job-eng-failed'&&original.job_type==='profile.batch'&&String(original.state).toLowerCase()==='failed'&&workerCommands.length===0&&Object.keys(JSON.parse(original.payload_json||'{}')).length===0;
   check(mode+': Retry target is exact terminal synthetic row and no worker is running',safe,JSON.stringify({id:original.id,type:original.job_type,state:original.state,workers:workerCommands}));if(!safe)throw Error('Unsafe fixture Retry target refused');
   await nav('Jobs');await page.waitForSelector('#jobs_search');await page.locator('#jobs_search').fill('job-eng-failed');await page.locator('#jobs_search').press('Tab');await page.keyboard.press('Escape');
   const row=page.locator('tr[data-job-id="job-eng-failed"]');await row.waitFor();await row.click();await page.waitForSelector('#job_engine_retry');
   await page.locator('#job_engine_retry').click();await page.waitForSelector('.cops-confirm-overlay #confirm_action');
   check(mode+': Retry uses existing shared confirmation overlay',await page.locator('.cops-confirm-overlay').innerText().then(x=>/retry/i.test(x)));
   await page.locator('.cops-confirm-overlay #confirm_action').click();
   await page.waitForFunction(()=>{const id=document.querySelector('#jobs_detail_panel .cops-ds-card-header')?.textContent.trim().replace(/^Job /,'');return id&&id!=='job-eng-failed'&&document.getElementById('cops-job-detail-state')?.textContent.trim()==='QUEUED';},null,{timeout:20000});
   const newId=await page.locator('#jobs_detail_panel .cops-ds-card-header').first().innerText().then(x=>x.trim().replace(/^Job /,''));
   const retried=await api(newId),originalAfter=await api('job-eng-failed');
   check(mode+': confirmed Retry queues a distinct linked new attempt via actual observer',newId!=='job-eng-failed'&&retried.retry_of_job_id==='job-eng-failed'&&retried.state==='queued'&&retried.job_type===original.job_type&&retried.actor==='root',JSON.stringify({newId,retryOf:retried.retry_of_job_id,state:retried.state,type:retried.job_type}));
   check(mode+': original failed job and evidence remain byte-identical',JSON.stringify(originalAfter)===JSON.stringify(original));
   const jf=path.join(folder,mode+'-new-retry-attempt.png');await page.screenshot({path:jf,animations:'disabled'});captures.push({mode,width:1440,path:path.relative(OUT,jf)});
   proof.push({mode,initial,scoped,idle,cardRows,restored,original,retried,originalAfter});fs.writeFileSync(path.join(folder,'actual-control-proof.json'),JSON.stringify(proof,null,2));
  }
 }catch(error){
  const actual=await page.evaluate(()=>{const el=document.getElementById('slurm_cluster_filter'),w=el?.selectize;return{mode:document.documentElement.dataset.theme,activeNav:document.querySelector('#main_nav li.active a')?.dataset.value,currentShinyValue:window.Shiny?.shinyapp?.$inputValues?.slurm_cluster_filter,element:el?.outerHTML,widgetOptions:w?Object.values(w.options):null,bodyText:document.getElementById('slurm_body')?.innerText};}).catch(e=>({diagnosticError:String(e)}));
  await page.screenshot({path:path.join(folder,'failure.png'),animations:'disabled'}).catch(()=>{});
  check('Cluster/Jobs native controls complete',false,error.stack||String(error));fs.writeFileSync(path.join(folder,'failure.json'),JSON.stringify({error:error.stack||String(error),actual,proof},null,2));
 }
};
