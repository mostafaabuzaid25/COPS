// Real R VM-list renderer and actual styles: all columns remain reachable.
const fs=require('fs'),path=require('path'),os=require('os'),{spawnSync}=require('child_process');
const ROOT=path.resolve(__dirname,'..'),SOURCE=path.resolve(process.argv[2]||ROOT);
const phase=SOURCE===ROOT?'after':'baseline',OUT=path.join(ROOT,'tests/ui/results/mission-control-vm-table',phase);fs.mkdirSync(OUT,{recursive:true});
function chromium(){for(const m of ['playwright','playwright-core'])try{return require(m).chromium;}catch{}
const cache=path.join(os.homedir(),'.npm/_npx');if(fs.existsSync(cache))for(const e of fs.readdirSync(cache))try{return require(path.join(cache,e,'node_modules/playwright')).chromium;}catch{}throw Error('Existing Playwright unavailable');}
// The renderer is pure, and it still receives private COPS paths before source.
const fixture=fs.mkdtempSync(path.join(os.tmpdir(),'cops-vm-renderer-')),rendererEnv={...process.env};
for(const key of Object.keys(rendererEnv))if(key.startsWith('COPS_'))delete rendererEnv[key];
Object.assign(rendererEnv,{COPS_DEV_INSTANCE:'1',COPS_CONFIG_DIR:path.join(fixture,'config'),
 COPS_CACHE_DIR:path.join(fixture,'cache'),COPS_LIB_DIR:path.join(fixture,'lib'),
 COPS_COLLECTION_DIR:path.join(fixture,'collection'),COPS_COLLECTION_FILE:path.join(fixture,'collection/all.json'),
 COPS_RACKS:path.join(fixture,'racks.csv'),COPS_AGENT_REGISTRY:path.join(fixture,'registry.sqlite'),
 COPS_AUTH_DB:path.join(fixture,'auth.sqlite'),COPS_AUTH_RUNTIME_DB:path.join(fixture,'runtime.sqlite'),
 COPS_AUTH_MODE_FILE:path.join(fixture,'auth_mode'),COPS_AUDIT_LOG:path.join(fixture,'audit.log')});
const expression='suppressPackageStartupMessages(library(shiny));source("R/site.R");source("R/utils.R");source("R/startup_guard.R");cops_fixture_guard();source("R/ui_components.R");source("R/agent_ui.R");cat(as.character(cops_vms_body(list(vms=list(list(name="vm-mcp01",state="running",vcpus=4,memory_mb=8192,guest_agent="connected",os="Fixture Linux 9"),list(name="vm-mcp02",state="shut off",vcpus=2,memory_mb=4096,guest_agent="not installed",os="Fixture Linux 8"),list(name="vm-no-agent",state="paused",vcpus=1,memory_mb=2048,guest_agent="unknown",os="Unknown"))))))';
const r=spawnSync('Rscript',['--vanilla','-e',expression],{cwd:ROOT,encoding:'utf8',env:rendererEnv});
fs.rmSync(fixture,{recursive:true,force:true});
if(r.status!==0)throw Error(r.stderr);
fs.writeFileSync(path.join(OUT,'actual-vm-renderer.html'),r.stdout);
const bootstrap=spawnSync('Rscript',['--vanilla','-e','cat(system.file("www/shared/bootstrap/css/bootstrap.min.css",package="shiny"))'],{encoding:'utf8'}).stdout.trim();
const results=[],errors=[],evidence=[];
const check=(name,ok,detail='')=>{results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
(async()=>{const browser=await chromium().launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox']});
try{for(const theme of ['light','dark'])for(const width of [1440,768,390]){
 const page=await browser.newPage({viewport:{width,height:900}});page.on('pageerror',e=>errors.push(e.message));page.on('console',m=>{if(m.type()==='error')errors.push(m.text());});
 await page.setContent('<!doctype html><html data-theme="'+theme+'"><body style="margin:0"><div style="overflow:hidden;max-width:100vw"><section class="cops-node-tab-pane" style="width:calc(100vw - 32px);margin:16px"><div id="node_vms_body">'+r.stdout+'</div></section></div></body></html>');
 for(const css of [bootstrap,...['theme.css','design-system.css','styles.css','node-drawer.css'].map(name=>path.join(SOURCE,'www',name))])await page.addStyleTag({path:css});
 const prefix=theme+'/'+width,wrap=page.locator('.cops-table-wrap');
 const dom=await page.evaluate(()=>({headers:[...document.querySelectorAll('th')].map(el=>el.textContent.trim()),rows:[...document.querySelectorAll('tbody tr')].map(el=>[...el.querySelectorAll('td')].map(td=>td.textContent.trim())),kpis:Object.fromEntries([...document.querySelectorAll('.cops-ds-kpi')].map(el=>[el.querySelector('.cops-ds-kpi-label').textContent.trim(),el.querySelector('.cops-ds-kpi-value').textContent.trim()]))}));
 check(prefix+' real renderer retains all six original columns in order',JSON.stringify(dom.headers)===JSON.stringify(['VM','State','vCPU','Memory','Guest agent','OS']));
 check(prefix+' all source row values and states retained',dom.rows.length===3&&dom.rows[0][0]==='vm-mcp01'&&dom.rows[0][2]==='4'&&dom.rows[0][3]==='8192'&&dom.rows[0][5]==='Fixture Linux 9'&&dom.rows[1][5]==='Fixture Linux 8'&&dom.rows[2][5]==='Unknown');
 check(prefix+' original VM status KPI distinctions retained',dom.kpis.VMs==='3'&&dom.kpis.Running==='1'&&dom.kpis.Stopped==='1'&&dom.kpis.Other==='1');
 await wrap.hover();await page.mouse.wheel(1500,0);await page.waitForTimeout(150);
 const geo=await wrap.evaluate(el=>{const rect=el.getBoundingClientRect(),last=el.querySelector('th:last-child').getBoundingClientRect();return {left:el.scrollLeft,width:el.clientWidth,scrollWidth:el.scrollWidth,lastRight:last.right,wrapRight:rect.right,pageOverflow:document.documentElement.scrollWidth-innerWidth,overflowX:getComputedStyle(el).overflowX};});
 check(prefix+' native horizontal wheel reaches the final OS column',geo.lastRight<=geo.wrapRight+1,JSON.stringify(geo));
 check(prefix+' intentional table scrolling stays inside the page',geo.pageOverflow<=1);
 await page.screenshot({path:path.join(OUT,theme+'-'+width+'.png'),animations:'disabled'});evidence.push({theme,width,...dom,geometry:geo});await page.close();
}
check('VM table browser console/page errors',errors.length===0,JSON.stringify(errors));
}catch(e){check('VM table browser workflow',false,e.stack);}finally{await browser.close();}
fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,evidence,limits:['Actual R VM-list renderer and repository styles; no backend or lifecycle action.']},null,2));
const pass=results.filter(r=>r.ok).length;console.log('VM table regression: '+pass+'/'+results.length+' passed');process.exitCode=pass===results.length?0:1;})();
