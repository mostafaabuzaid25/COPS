// Bounded, read-only fixture verification of real admin navigation and
// Inventory search after the delegated navigation selector repair.
const fs = require('fs'), path = require('path');
const {chromium} = require('playwright');
const BASE = process.argv[2], TOKEN = process.argv[3], WORK = process.argv[5];
const OUT = path.join(process.argv[4], 'mission-control-admin-switch');
if (process.env.COPS_DEV_INSTANCE !== '1' || !WORK.startsWith('/tmp/cops-ui-verify.') || new URL(BASE).hostname !== '127.0.0.1') throw new Error('Isolated fixture required');
const results = [], errors = [], snapshots = [];
const check = (name,ok,detail='') => {results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));};
async function section(page,key) {
  await page.locator('.cops-admin-nav a[data-admin-section='+JSON.stringify(key)+']').click();
  const mounted = await page.waitForSelector('.cops-admin-section[data-admin-section='+JSON.stringify(key)+']',{timeout:20000}).then(()=>true).catch(()=>false);
  check(key+': real navigation mounts requested section',mounted);
  await page.waitForTimeout(500);
  return mounted;
}
async function capture(page,theme,name) {
  const directory=path.join(OUT,theme,'1440');fs.mkdirSync(directory,{recursive:true});
  const data=await page.evaluate(()=>{
    const root=document.querySelector('.cops-admin-section');
    const unique=values=>[...new Set(values)].sort();
    return {
      section:root?.dataset.adminSection,
      text:root?.innerText,
      controls:unique([...root.querySelectorAll('input,select,textarea,button,[data-cops-input]')].map(el=>el.id||el.dataset.copsInput).filter(Boolean)),
      headers:unique([...root.querySelectorAll('th')].map(el=>el.textContent.trim()).filter(Boolean)),
      outputs:unique([...root.querySelectorAll('.shiny-bound-output')].map(el=>el.id)),
      bodyOverflow:document.body.scrollWidth-document.body.clientWidth,
      documentOverflow:document.documentElement.scrollWidth-document.documentElement.clientWidth,
      search:document.getElementById('cfg_inv_search')?.value,
      rows:[...root.querySelectorAll('#cfg_inventory_api_table tr[data-host]')].map(el=>({host:el.dataset.host,text:el.innerText}))
    };
  });
  await page.screenshot({path:path.join(directory,name+'.png'),animations:'disabled'});
  fs.writeFileSync(path.join(directory,name+'.json'),JSON.stringify(data,null,2));
  snapshots.push({theme,name,...data});
  check(theme+'/'+name+': no page or body overflow',data.bodyOverflow<=1&&data.documentOverflow<=1,JSON.stringify({body:data.bodyOverflow,document:data.documentOverflow}));
  return data;
}
(async()=>{
  const browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  const page=await browser.newPage({viewport:{width:1440,height:900}});
  page.on('pageerror',error=>errors.push(error.message));
  page.on('console',message=>{if(message.type()==='error')errors.push(message.text());});
  await page.addInitScript(token=>localStorage.setItem('cops_session_token',token),TOKEN);
  try {
    await page.goto(BASE+'/?tab=Config&admin=assets',{waitUntil:'domcontentloaded'});
    await page.waitForSelector('.cops-refresh-badge',{timeout:90000});
    await page.waitForSelector('.cops-admin-root',{timeout:30000});
    await page.evaluate(()=>{
      window.__mcpAdminEvents=[];
      const original=Shiny.setInputValue;
      Shiny.setInputValue=function(id,value,options){
        if(id==='admin_section')window.__mcpAdminEvents.push(value);
        return original.call(this,id,value,options);
      };
    });
    let reference=null;
    for(const theme of ['light','dark']) {
      if(await page.getAttribute('html','data-theme')!==theme){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};
      if(!await section(page,'assets'))continue;
      await page.waitForSelector('#cfg_inventory_api_table tr[data-host]',{timeout:20000});
      await page.evaluate(()=>{
        window.__mcpAdminEvents=[];
        document.querySelector('.cops-admin-section').__mcpMarker='preserve-section';
        document.getElementById('cfg_inv_search').__mcpMarker='preserve-search';
      });
      const search=page.locator('#cfg_inv_search');
      await search.click();await search.fill('unr001');
      await page.waitForFunction(()=>{
        const rows=[...document.querySelectorAll('#cfg_inventory_api_table tr[data-host]')];
        return rows.length===1&&rows[0].dataset.host==='unr001';
      },null,{timeout:20000});
      await page.waitForTimeout(1200);
      const state=await page.evaluate(()=>({events:window.__mcpAdminEvents,section:document.querySelector('.cops-admin-section')?.__mcpMarker,input:document.getElementById('cfg_inv_search')?.__mcpMarker,value:document.getElementById('cfg_inv_search')?.value,rows:document.querySelectorAll('#cfg_inventory_api_table tr[data-host]').length}));
      check(theme+': clicking and typing inside Assets dispatches no admin navigation',state.events.length===0,JSON.stringify(state.events));
      check(theme+': source input and section survive without remount',state.section==='preserve-section'&&state.input==='preserve-search');
      check(theme+': actual debounced search remains one exact source row',state.value==='unr001'&&state.rows===1,JSON.stringify(state));
      const dom=await capture(page,theme,'Assets-search-persisted');
      const baselineFile=path.join(process.argv[4],'mission-control-baseline',theme,'1440','Config-assets.json');
      if(fs.existsSync(baselineFile)) {
        const before=JSON.parse(fs.readFileSync(baselineFile));
        check(theme+': original Inventory table headings retained',before.headings.every(value=>dom.headers.includes(value)),before.headings.filter(value=>!dom.headers.includes(value)).join(', '));
        const required=before.controls.filter(value=>/^cfg_inv/.test(value));
        check(theme+': original Inventory control IDs retained',required.every(value=>dom.controls.includes(value)),required.filter(value=>!dom.controls.includes(value)).join(', '));
      }
      if(reference)check('appearance switch retains the same Inventory headers and control IDs',JSON.stringify(reference.headers)===JSON.stringify(dom.headers)&&JSON.stringify(reference.controls)===JSON.stringify(dom.controls));
      reference=dom;
      await search.fill('');
      for(const key of ['collection','auth-status','users-capabilities','network-boundary','comms-deliveries','appearance-contrast','assets']) {
        await page.evaluate(()=>{window.__mcpAdminEvents=[];});
        if(await section(page,key)) {
          const events=await page.evaluate(()=>window.__mcpAdminEvents);
          check(theme+'/'+key+': navigation link reaches existing Shiny input',events.includes(key),JSON.stringify(events));
          await capture(page,theme,key);
        }
      }
    }
  } catch(error){check('admin switch probe completes',false,error.stack);}
  finally {
    check('zero admin probe console/page errors',errors.length===0,JSON.stringify(errors));
    fs.mkdirSync(OUT,{recursive:true});fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,snapshots,limits:['Read-only fixture navigation and search; no save, apply, enrollment or infrastructure action.']},null,2));
    await browser.close();const failed=results.filter(result=>!result.ok).length;console.log('Mission Control admin switch: '+(results.length-failed)+'/'+results.length+' passed');process.exitCode=failed?1:0;
  }
})();
