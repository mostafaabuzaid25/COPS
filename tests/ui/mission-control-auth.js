// Fixture-only auth-status overflow proof and both-appearance captures.
const fs = require('fs'), path = require('path');
const { chromium } = require('playwright');
const phase = process.env.COPS_MCP_PHASE || 'after';
const out = path.join(process.argv[4], 'mission-control-' + phase);
const results = [], errors = [];
(async () => {
  const browser = await chromium.launch({executablePath:process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser',args:['--no-sandbox']});
  const page = await browser.newPage({viewport:{width:1440,height:900}});
  page.on('console',message => { if(message.type()==='error') errors.push(message.text()); });
  page.on('pageerror',error => errors.push(error.message));
  await page.addInitScript(token => localStorage.setItem('cops_session_token',token),process.argv[3]);
  const probe = () => ({
    overflow:document.body.scrollWidth-document.body.clientWidth,
    values:[...document.querySelectorAll('.cops-admin-auth-status .cops-ds-dd')].map(el=>el.textContent),
    fresh:document.getElementById('admin_auth_audit_fresh')?.textContent,
    fields:[...document.querySelectorAll('.cops-admin-auth-status .cops-ds-dt')].map(el=>el.textContent)
  });
  try {
    await page.goto(process.argv[2]+'/?tab=Config&admin=auth-status',{waitUntil:'domcontentloaded'});
    await page.waitForSelector('.cops-admin-section[data-admin-section="auth-status"]',{timeout:90000});
    await page.waitForSelector('#admin_auth_audit_fresh',{timeout:30000});
    await page.waitForTimeout(1000);
    for(const theme of ['light','dark']) {
      if(await page.getAttribute('html','data-theme')!==theme) await page.locator('#cops-theme-toggle').click();
      const before=await page.evaluate(probe);
      const style=await page.addStyleTag({content:'.cops-admin-auth-status .cops-ds-dd { overflow-wrap:anywhere; }'});
      const after=await page.evaluate(probe);
      const preserved=JSON.stringify(before.values)===JSON.stringify(after.values) && JSON.stringify(before.fields)===JSON.stringify(after.fields);
      results.push({theme,before,after,preserved,ok:preserved && after.overflow<=1});
      console.log((preserved && after.overflow<=1 ? 'PASS ' : 'FAIL ')+theme+' auth status overflow '+before.overflow+'→'+after.overflow+'; '+after.values.length+' values preserved='+preserved);
      const dir=path.join(out,theme,'1440'); fs.mkdirSync(dir,{recursive:true});
      await page.screenshot({path:path.join(dir,'Config-auth-status-focused.png'),animations:'disabled'});
      await style.evaluate(el=>el.remove());
    }
  } catch(error) {
    results.push({ok:false,error:error.stack}); console.log('FAIL auth driver '+error.stack);
  } finally {
    results.push({name:'zero auth browser errors',ok:errors.length===0,errors});
    fs.mkdirSync(out,{recursive:true});fs.writeFileSync(path.join(out,'auth-probe-results.json'),JSON.stringify({results,errors},null,2));
    await browser.close();process.exitCode=results.some(result=>!result.ok)?1:0;
  }
})();
