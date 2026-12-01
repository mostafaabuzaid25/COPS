// Real renderer + shared table chrome/delegation; bounded synthetic rows only.
const fs=require('fs'),path=require('path'),os=require('os');
const {execFileSync}=require('child_process');
const ROOT=path.resolve(__dirname,'..'),SOURCE=path.resolve(process.argv[2]||ROOT);
const phase=SOURCE===ROOT?'after':'baseline';
const OUT=path.join(ROOT,'tests/ui/results/mission-control-pro-inventory','row-menu-'+phase);
fs.mkdirSync(OUT,{recursive:true});
function browserModule(){for(const name of ['playwright','playwright-core'])try{return require(name).chromium;}catch(_){}const cache=path.join(os.homedir(),'.npm/_npx');for(const entry of fs.readdirSync(cache))try{return require(path.join(cache,entry,'node_modules/playwright')).chromium;}catch(_){}throw Error('Existing Playwright required');}
const results=[],errors=[];
const jquery=execFileSync('Rscript',['--vanilla','-e','cat(system.file("www/shared/jquery.min.js", package="shiny"))'],{encoding:'utf8'});
function check(name,ok,detail=''){results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));}
(async()=>{let browser;try{
  browser=await browserModule().launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',headless:true,args:['--no-sandbox']});
  for(const theme of ['light','dark'])for(const fallback of [false,true]){
    const prefix=theme+'/'+(fallback?'fallback':'popover');
    const page=await browser.newPage({viewport:{width:1440,height:900}});
    page.on('pageerror',error=>errors.push(error.message));page.on('console',msg=>{if(msg.type()==='error')errors.push(msg.text());});
    await page.route('https://cops-menu.invalid/**',route=>route.fulfill({contentType:'text/html',body:'<!doctype html><html data-theme="'+theme+'"><head><link rel="icon" href="data:,"></head><body><header style="position:fixed;inset:0 0 auto;height:110px;z-index:1000;background:gray">Sticky app navigation</header><button id="outside" style="position:fixed;left:0;bottom:0">Outside</button><main style="padding:160px 24px"><div id="fixture"></div></main></body></html>'}));
    await page.goto('https://cops-menu.invalid/');
    if(fallback)await page.evaluate(()=>{HTMLElement.prototype.showPopover=undefined;HTMLElement.prototype.hidePopover=undefined;});
    for(const css of ['design-system.css','styles.css','brand/cops-brand.css','theme.css','admin-center.css'])await page.addStyleTag({path:path.join(SOURCE,'www',css)});
    await page.addScriptTag({path:jquery});
    for(const js of ['cops-paged-table.js','cops-admin-table.js','rack-interactions.js'])await page.addScriptTag({path:path.join(SOURCE,'www',js)});
    await page.evaluate(()=>{
      window.messages=[];window.rows=Array.from({length:25},(_,i)=>({asset_id:'asset-'+i,hostname:'fixture'+i,profile:'cpu',cluster:'fixture',rack:'KH03',ru:String(i+1),height:'1',agent_id:'agent-'+i,agent_state:'healthy',agent_bmc_ip:'198.51.100.'+(i+1)}));
      window.CopsApi={encodeParams:()=>'',fetch:()=>Promise.resolve({data:rows,page:{has_more:false},meta:{}})};
      window.Shiny={setInputValue:(id,value,options)=>{messages.push({id,value,options,openMenus:document.querySelectorAll('.cops-row-menu[open]').length,popovers:document.querySelectorAll(':popover-open').length});if(id==='inv_edit_row'){const modal=document.createElement('div');modal.id='mock-modal';modal.textContent='Editor '+value;modal.style.cssText='position:fixed;inset:120px 200px;z-index:1050;background:gray';document.body.appendChild(modal);}}};
      window.ctl=CopsAdminTable.create(document.getElementById('fixture'),{key:'row-menu-regression',kind:'inventory',tableClass:'cops-inv-table',endpoint:'fixture',limit:25,detailInput:'node_click',detailAttr:'data-host',canBmcAssign:true,bmcAssignInput:'inv_bmc_assign',editInput:'inv_edit_row',delInput:'inv_del_row',columns:['check','host','location','profile','bmc_ip','bmc_user','bmc_check','cluster','actions'].map(key=>({key,label:key}))});
    });
    await page.waitForSelector('tr[data-host="fixture24"]');
    await page.addStyleTag({content:'.cops-paged-wrap {height:220px;overflow:auto !important;}'});
    for(const index of [0,12,24]){
      const row=page.locator('tr[data-host="fixture'+index+'"]'),summary=row.locator('summary'),edit=row.locator('[data-cops-input="inv_edit_row"]');
      await summary.click();
      const structure=await row.evaluate(element=>({buttons:[...element.querySelectorAll('.cops-row-menu-item')].map(button=>({input:button.dataset.copsInput,value:button.dataset.copsValue,text:button.textContent.trim()})),inside:!!element.querySelector('.cops-row-menu-list')}));
      check(prefix+'/'+index+' retains original row controls and identity',structure.inside&&structure.buttons.length===4&&structure.buttons.every(button=>button.value===(button.input==='inv_bmc_assign'?'asset-':'fixture')+index)&&structure.buttons.map(button=>button.input).join(',')==='node_click,inv_edit_row,inv_bmc_assign,inv_del_row',JSON.stringify(structure));
      if(index===12)await page.screenshot({path:path.join(OUT,theme+'-'+(fallback?'fallback':'popover')+'-open.png')});
      const clicked=await edit.click({timeout:1500}).then(()=>true,()=>false);
      check(prefix+'/'+index+' real pointer reaches Edit above adjacent cells/scroller',clicked);
      if(clicked){const last=await page.evaluate(()=>messages.at(-1));check(prefix+'/'+index+' delegates exactly once after closing menu before modal',last.id==='inv_edit_row'&&last.value==='fixture'+index&&last.options.priority==='event'&&last.openMenus===0&&last.popovers===0,JSON.stringify(last));await page.locator('#mock-modal').evaluate(modal=>modal.remove());}
      else {check(prefix+'/'+index+' delegates exactly once after closing menu before modal',false,'Pointer did not reach the action');await page.locator('#outside').click();}
    }
    await page.locator('tr[data-host="fixture0"] summary').click();
    await page.locator('tr[data-host="fixture1"] summary').focus();await page.keyboard.press('Enter');
    check(prefix+' opening another row closes the previous menu',await page.evaluate(()=>document.querySelectorAll('.cops-row-menu[open]').length===1&&document.querySelector('.cops-row-menu[open]').closest('tr').dataset.host==='fixture1'&&!document.querySelector('tr[data-host="fixture0"] details').open));
    await page.locator('#outside').click();
    const summary=page.locator('tr[data-host="fixture12"] summary');
    await summary.focus();await page.keyboard.press('ArrowUp');
    check(prefix+' ArrowUp from closed summary opens and focuses the last action',await page.evaluate(()=>document.querySelectorAll('.cops-row-menu[open]').length===1&&document.activeElement.dataset.copsInput==='inv_del_row'&&document.activeElement.dataset.copsValue==='fixture12'));
    await page.keyboard.press('Escape');await page.locator('#outside').click();
    await summary.click();await page.keyboard.press('ArrowDown');await page.keyboard.press('Escape');
    check(prefix+' Escape closes menu and returns focus to summary',await page.evaluate(()=>!document.querySelector('.cops-row-menu[open]')&&!document.querySelector(':popover-open')&&document.activeElement.matches('.cops-row-menu summary')));
    await summary.click();await page.keyboard.press('ArrowDown');await page.keyboard.press('ArrowDown');await page.keyboard.press('Enter');
    const keyboardAction=await page.evaluate(()=>messages.at(-1));
    check(prefix+' native keyboard Edit retains delegation and closes before modal',keyboardAction?.id==='inv_edit_row'&&keyboardAction.value==='fixture12'&&keyboardAction.openMenus===0&&keyboardAction.popovers===0,JSON.stringify(keyboardAction));
    await page.locator('#mock-modal').evaluateAll(modals=>modals.forEach(modal=>modal.remove()));
    await page.locator('#outside').click();
    await summary.click();await page.evaluate(()=>jQuery(document).trigger('show.bs.modal'));
    check(prefix+' programmatic Bootstrap modal event closes every menu',await page.evaluate(()=>!document.querySelector('.cops-row-menu[open]')&&!document.querySelector(':popover-open')));
    await page.locator('#outside').click();
    await summary.click();await page.locator('#outside').click();
    check(prefix+' click outside closes floating menu',await page.evaluate(()=>!document.querySelector('.cops-row-menu[open]')&&!document.querySelector(':popover-open')));
    await summary.click();
    await page.evaluate(()=>{document.querySelector('.cops-paged-wrap').scrollTop+=20;});await page.setViewportSize({width:1000,height:700});await page.waitForTimeout(60);
    check(prefix+' scroll and resize keep every menu item within viewport',await page.evaluate(()=>{const items=[...document.querySelectorAll('.cops-row-menu[open] .cops-row-menu-item')];return items.length===4&&items.every(item=>{const rect=item.getBoundingClientRect();return rect.left>=0&&rect.right<=innerWidth&&rect.top>=0&&rect.bottom<=innerHeight;});}));
    await page.locator('#outside').click();
    // A one-row scroller at the viewport bottom must neither clip the menu
    // nor leave a top-layer popup behind when Shiny replaces the rows.
    await page.evaluate(()=>{ctl.renderRows([rows[0]]);document.querySelector('main').style.paddingTop='430px';document.querySelector('.cops-paged-wrap').style.height='120px';});
    await page.locator('tr[data-host="fixture0"] summary').click();
    const bottomPointer=await page.locator('tr[data-host="fixture0"] [data-cops-input="inv_del_row"]').click({timeout:1500}).then(()=>true,()=>false);
    check(prefix+' one-row bottom scroller last action receives real pointer',bottomPointer);
    if(!bottomPointer)await page.locator('#outside').click();
    await page.locator('tr[data-host="fixture0"] summary').click();await page.evaluate(()=>ctl.renderRows(rows));
    check(prefix+' row remount leaves no floating or top-layer menu',await page.evaluate(()=>!document.querySelector('.cops-row-menu[open]')&&!document.querySelector(':popover-open')));
    await page.locator('tr[data-host="fixture0"] summary').click();await page.evaluate(()=>document.getElementById('fixture').replaceChildren());
    check(prefix+' section remount leaves no top-layer menu',await page.evaluate(()=>!document.querySelector('.cops-row-menu[open]')&&!document.querySelector(':popover-open')));
    await page.close();
  }
  check('row-menu browser console/page errors',errors.length===0,errors.join('; '));
}catch(error){check('row-menu browser execution',false,error.stack);}finally{if(browser)await browser.close();}
fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors},null,2));const passed=results.filter(result=>result.ok).length;console.log('Admin row-menu regression: '+passed+'/'+results.length+' passed');if(passed!==results.length)process.exitCode=1;
})();
