// Additional fixture-only rack modes / representative drawer evidence.
const fs = require('fs'), path = require('path');
const {chromium} = require('playwright');
const phase = process.env.COPS_MCP_PHASE || 'after';
const OUT = path.join(process.argv[4], 'mission-control-' + phase);
const results = [], errors = [];
const check = (name,ok,detail='') => { results.push({name,ok:!!ok,detail}); console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:'')); };
(async () => {
  const browser = await chromium.launch({executablePath:process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  const page = await browser.newPage({viewport:{width:1440,height:900}});
  page.on('pageerror',e => errors.push(e.message));
  page.on('console',m => {if(m.type()==='error')errors.push(m.text());});
  await page.addInitScript(t => localStorage.setItem('cops_session_token',t),process.argv[3]);
  async function shot(theme,name) {
    const out = path.join(OUT,theme,'1440',name);fs.mkdirSync(path.dirname(out),{recursive:true});
    await page.screenshot({path:out+'.png',animations:'disabled'});
    const data=await page.evaluate(() => {const root=document.querySelector('.modal.in') || document.getElementById('rack_view');return {text:root.innerText,slots:[...root.querySelectorAll('.cops-slot')].map(el=>({node:el.dataset.copsValue,title:el.title,style:el.getAttribute('style')})),overflow:document.documentElement.scrollWidth-document.documentElement.clientWidth};});
    fs.writeFileSync(out+'.json',JSON.stringify(data,null,2));check(theme+'/'+name+': visible data',data.text.length>30);check(theme+'/'+name+': no document overflow',data.overflow<=1,String(data.overflow));
  }
  try {
    await page.goto(process.argv[2]+'/?tab=Racks',{waitUntil:'domcontentloaded'});
    await page.waitForSelector('.cops-slot[data-cops-value="node340"]',{timeout:90000});
    for(const theme of ['light','dark']) {
      if(await page.getAttribute('html','data-theme')!==theme){await page.locator('#cops-account-menu').evaluate(d=>{if(!d.open)d.querySelector('summary').click()}).catch(()=>{});await page.locator('#cops-theme-toggle').click();};
      for(const mode of ['overview','slurm','health','power_state','temperature','power','cpu','gpu']) {
        await page.locator('#mode_'+mode).click();await page.waitForTimeout(500);await shot(theme,'Racks-mode-'+mode);
      }
      await page.locator('#mode_overview').click();await page.waitForTimeout(300);
      for(const node of ['node340','node342','gpu001','pdu-kh03-a','hpcc-pdu-KH07']) {
        const slot=page.locator('.cops-slot[data-cops-value='+JSON.stringify(node)+']').first();
        if(!await slot.count()){check(theme+'/'+node+': source-backed rack slot',false);continue;}
        await slot.click();await page.waitForSelector('.modal.in',{timeout:20000});await page.waitForTimeout(650);await shot(theme,'drawer-node-'+node);
        await page.keyboard.press('Escape');if(await page.locator('.modal.in').count())await page.locator('.modal.in [data-dismiss="modal"]').first().click();
      }
    }
  } catch(error){check('details driver completes',false,error.stack);}
  finally{check('zero detail browser errors',errors.length===0,JSON.stringify(errors));fs.writeFileSync(path.join(OUT,'details-results.json'),JSON.stringify({phase,results,errors},null,2));await browser.close();const fail=results.filter(r=>!r.ok).length;console.log('Mission Control details '+phase+': '+(results.length-fail)+'/'+results.length+' passed');process.exitCode=fail?1:0;}
})();
