// Guarded fixture mutation -> actual API -> real rail/drawer, both appearances.
const fs=require('fs'),path=require('path'),{execFileSync}=require('child_process');
const {chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const BASE=process.argv[2],TOKEN=process.argv[3],WORK=process.argv[5];
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Isolated localhost fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY','COPS_RACKS'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Fixture path required: '+key);
const OUT=path.join(process.argv[4],'mission-control-pdu-persistence');fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],evidence={};
function check(name,ok,detail=''){results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));}
async function api(context,route){const response=await context.request.get(BASE.replace(/\/$/,'')+'/api/v1/'+route,{headers:{'X-COPS-Session':TOKEN}});if(response.status()!==200)throw Error(route+' HTTP'+response.status());return response.json();}
(async()=>{let browser,context,page;try{
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',headless:true,args:['--no-sandbox']});context=await browser.newContext({viewport:{width:1440,height:900}});await context.tracing.start({screenshots:true,snapshots:true});
  await configureContext(context,errors,'pdu',{token:TOKEN,appearance:'light'});
  const before=(await api(context,'inventory?limit=100')).data;
  const beforeB=before.find(row=>row.hostname==='pdu-kh03-b');check('before mutation unknown PDU is canonical Not placed',beforeB?.profile==='pdu'&&!beforeB.rack&&!beforeB.ru);
  const output=execFileSync('Rscript',['--vanilla',path.join(__dirname,'mission-control-pdu-audit.R')],{encoding:'utf8',env:process.env});
  const line=output.split(/\r?\n/).find(value=>value.startsWith('AUDIT_JSON='));if(!line)throw Error('PDU audit did not emit evidence');
  evidence.audit=JSON.parse(line.slice('AUDIT_JSON='.length));for(const [name,ok] of Object.entries(evidence.audit.checks))check('canonical mutation: '+name,ok);
  const after=(await api(context,'inventory?limit=100')).data,eB=after.find(row=>row.hostname==='pdu-kh03-b'),eA=after.find(row=>row.hostname==='pdu-kh03-a'),placed=after.find(row=>row.hostname==='unr001');
  check('after mutation unknown PDU stays Not placed with identity preserved',eB?.profile==='pdu'&&!eB.rack&&!eB.ru&&eB.asset_id===beforeB.asset_id);
  check('configured zero-U PDU has no fabricated integer placement',eA?.profile==='pdu'&&!eA.rack&&!eA.ru);
  check('edited asset placement reaches actual HTTP API',placed?.rack==='KH03'&&Number(placed.ru)===evidence.audit.placement.ru&&Number(placed.height)===1);
  page=await context.newPage();
  await page.goto(BASE+'/?tab=Racks',{waitUntil:'domcontentloaded'});await page.waitForSelector('.cops-slot[data-cops-value="node340"]',{timeout:90000});
  for(const theme of ['light','dark']){
    if(await page.getAttribute('html','data-theme')!==theme){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};
    const rack=page.locator('.cops-rack-wrap').filter({has:page.locator('.cops-rack-name:text-is("KH03")')});
    const names=await rack.locator('.cops-vertical-pdu-name').allTextContents();
    check(theme+' configured A retains its rail after canonical mutation',names.includes('pdu-kh03-a'));
    check(theme+' unknown B never receives an invented rail',!names.includes('pdu-kh03-b'));
    const source=await rack.locator('[data-cops-input="rack_pdu_slot_click"][data-cops-value="KH03|1"]').getAttribute('title');
    check(theme+' rail retains explicit slot and electrical metadata',source.includes('pdu-kh03-a')&&source.includes('30A')&&source.includes('208V')&&source.includes('1PH'));
    await page.screenshot({path:path.join(OUT,theme+'-rail-after-edit.png'),fullPage:true});
    await rack.locator('[data-cops-input="rack_pdu_slot_click"][data-cops-value="KH03|1"]').click();await page.waitForSelector('.modal.in .cops-pdu-head',{timeout:20000});
    const drawer=page.locator('.modal.in .modal-content'),text=await drawer.innerText();
    evidence[theme]={railNames:names,drawerText:text};
    check(theme+' real rail opens PDU drawer with full identity/source',text.includes('pdu-kh03-a')&&/SNMP/.test(text)&&/vertiv_liebert/.test(text)&&/SN12345/.test(text));
    check(theme+' drawer retains normalized 1520 W',/1,520|1520/.test(text));
    const tabs=await drawer.locator('.nav-tabs a').allTextContents();check(theme+' drawer retains all six tabs',tabs.length===6&&['Overview','Phases & Banks','Outlets','Environment','Events','Source'].every(label=>tabs.some(value=>value.trim()===label)),JSON.stringify(tabs));
    await page.screenshot({path:path.join(OUT,theme+'-drawer-after-edit.png'),fullPage:true});
    await drawer.locator('.nav-tabs a').filter({hasText:'Environment'}).click();
    const environment=await drawer.innerText();evidence[theme].environmentText=environment;
    const humidity=await drawer.locator('.cops-pdu-metric').filter({has:page.locator('.cops-pdu-metric-label:text-is("Humidity")')}).evaluate(element=>({value:element.querySelector('.cops-pdu-metric-value').textContent,unavailable:element.classList.contains('cops-pdu-metric-bad')}));
    check(theme+' missing humidity remains unavailable rather than zero',humidity.value==='—'&&humidity.unavailable,JSON.stringify(humidity));
    await page.screenshot({path:path.join(OUT,theme+'-environment-after-edit.png'),fullPage:true});
    await page.keyboard.press('Escape');await page.waitForSelector('.modal.in',{state:'detached',timeout:10000});
  }
  check('PDU persistence browser console/page errors',errors.length===0,errors.join('; '));
}catch(error){check('PDU persistence workflow completes',false,error.stack);if(page)await page.screenshot({path:path.join(OUT,'failure.png'),fullPage:true}).catch(()=>{});}finally{
  if(context)await context.tracing.stop({path:path.join(OUT,'workflow.zip')}).catch(()=>{});if(browser)await browser.close();fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,evidence,limits:['Fixture-only canonical mutation; no SNMP poll or operational action dispatched. Unknown-bay notice compatibility is verified separately from canonical placement.']},null,2));const passed=results.filter(r=>r.ok).length;console.log('PDU post-placement regression: '+passed+'/'+results.length+' passed');if(passed!==results.length)process.exitCode=1;
}})();
