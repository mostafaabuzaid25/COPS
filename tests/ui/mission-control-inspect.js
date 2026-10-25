// Read-only fixture diagnostics for administration reachability and overflow.
const {chromium}=require('playwright'),fs=require('fs'),path=require('path');
(async()=>{
 const browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox']});
 const page=await browser.newPage({viewport:{width:1440,height:900}});
 await page.addInitScript(t=>localStorage.setItem('cops_session_token',t),process.argv[3]);
 page.on('dialog',dialog=>dialog.dismiss());
 try{
  await page.goto(process.argv[2]+'/?tab=Config&admin=agents-fleet',{waitUntil:'domcontentloaded'});
  await page.waitForSelector('.cops-admin-root',{timeout:90000});await page.waitForTimeout(2500);
  for(const key of (process.env.COPS_MCP_INSPECT_FLEET_ONLY ? ['agents-fleet'] : ['agents-fleet','collection','auth-status','users-capabilities','network-boundary'])){
   await page.locator('.cops-admin-nav [data-admin-section='+JSON.stringify(key)+']').click();await page.waitForTimeout(1800);
   await page.waitForSelector('#agent_mgmt-fleet_api_table tbody tr',{timeout:15000}).catch(()=>null);
   console.log(JSON.stringify(await page.evaluate(key=>({requested:key,section:document.querySelector('.cops-admin-section')?.dataset.adminSection,input:window.Shiny?.shinyapp?.$inputValues?.admin_section,config:window.Shiny?.shinyapp?.$inputValues?.config_tabs,pending:window.CopsPending?.count(),shinyErrors:[...document.querySelectorAll('.shiny-output-error')].map(el=>el.textContent),overflow:[...document.querySelectorAll('#cops-admin-main *')].filter(el=>{const r=el.getBoundingClientRect();return r.width>0&&r.right>innerWidth+1;}).slice(0,40).map(el=>({id:el.id,cls:String(el.className),width:el.getBoundingClientRect().width,right:el.getBoundingClientRect().right,display:getComputedStyle(el).display,minWidth:getComputedStyle(el).minWidth,overflowX:getComputedStyle(el).overflowX})),ancestors:(()=>{const out=[];for(let el=document.getElementById('agent_mgmt-fleet_health');el;el=el.parentElement){const r=el.getBoundingClientRect(),s=getComputedStyle(el);out.push({id:el.id,cls:String(el.className),width:r.width,right:r.right,scrollWidth:el.scrollWidth,display:s.display,minWidth:s.minWidth,columns:s.gridTemplateColumns,flex:s.flex,overflowX:s.overflowX});}return out;})()}),key)));
  }
  if(process.env.COPS_MCP_PROBE_FIX) {
   const probe=()=>{const root=document.getElementById('agent_mgmt-fleet_api_table');return {bodyOverflow:document.body.scrollWidth-document.body.clientWidth,headers:[...root.querySelectorAll('th')].map(el=>el.textContent),cells:[...root.querySelectorAll('td')].map(el=>el.textContent),tableScrollWidth:root.scrollWidth,tableWidth:root.clientWidth};};
   const before=await page.evaluate(probe);
   await page.addStyleTag({content:'.cops-config-workspace-body > .tabbable { min-width:0; }'});
   const after=await page.evaluate(probe);
   console.log(JSON.stringify({fleetFixProbe:{before,after,headersPreserved:JSON.stringify(before.headers)===JSON.stringify(after.headers),cellsPreserved:JSON.stringify(before.cells)===JSON.stringify(after.cells)}}));
  }
 }finally{await browser.close();}
})();
