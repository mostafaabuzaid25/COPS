// Real confirmation script in Chromium; only Shiny transport is recorded.
const fs = require('fs'), path = require('path');
const {chromium} = require('playwright');
const ROOT = path.resolve(__dirname, '..');
const OUT = process.env.COPS_CONFIRM_RESULTS || path.join(ROOT, 'tests/ui/results/confirm-modal-focus');
fs.mkdirSync(OUT, {recursive: true});
const results = [], errors = [];
function check(name, ok, detail) {results.push({name, ok:!!ok, detail}); console.log((ok?'PASS ':'FAIL ')+name);}
(async () => {
 const browser = await chromium.launch({executablePath:process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser', args:['--no-sandbox']});
 try {
  for (const width of [1280,390]) {
   const page = await browser.newPage({viewport:{width,height:800}});
   page.on('pageerror',error=>errors.push(error.message));
   await page.setContent('<button id="opener">Open</button><button id="outside">Background action</button>');
   await page.evaluate(()=>{
    window.handlers={};window.messages=[];
    window.Shiny={addCustomMessageHandler:(id,fn)=>handlers[id]=fn,setInputValue:(id,payload,options)=>messages.push({id,payload,options})};
    window.openConfirm=()=>handlers.cops_confirm({severity:'warning',title:'Fixture confirm',request_id:'a'.repeat(64),confirm_id:'confirm_fixture',cancel_id:'cancel_fixture',capture:['reason'],body:'<label>Reason <input id="reason" value="fixture"></label><button disabled>Disabled</button><button hidden>Hidden</button>'});
   });
   await page.addScriptTag({path:path.join(ROOT,'www/confirm-modal.js')});
   const prefix=width+': ';
   const open=async()=>{await page.locator('#opener').focus();await page.evaluate(()=>openConfirm());};
   await open();
   check(prefix+'initial focus is in the dialog',await page.locator('#confirm_fixture').evaluate(el=>el===document.activeElement));
   await page.keyboard.press('Tab');
   check(prefix+'Tab wraps from last to first control',await page.locator('.cops-confirm-x').evaluate(el=>el===document.activeElement));
   await page.locator('.cops-confirm-x').focus();
   await page.keyboard.press('Shift+Tab');
   check(prefix+'Shift+Tab wraps from first to last control',await page.locator('#confirm_fixture').evaluate(el=>el===document.activeElement));
   await page.locator('#reason').fill('operator reason');
   await page.locator('#confirm_fixture').click();
   check(prefix+'confirm preserves nonce, values and event priority',await page.evaluate(()=>messages.length===1&&messages[0].id==='confirm_fixture'&&messages[0].payload.nonce==='a'.repeat(64)&&messages[0].payload.values.reason==='operator reason'&&messages[0].options.priority==='event'));
   check(prefix+'busy footer remains disabled',await page.locator('.cops-confirm-foot button').evaluateAll(es=>es.every(e=>e.disabled)));
   await page.keyboard.press('Tab');
   check(prefix+'busy dialog keeps keyboard focus inside',await page.evaluate(()=>!!document.activeElement.closest('.cops-confirm-modal')));
   await page.evaluate(()=>handlers.cops_confirm_reenable({}));
   check(prefix+'server validation rejection enables retry',await page.locator('.cops-confirm-foot button').evaluateAll(es=>es.every(e=>!e.disabled)));
   await page.locator('#reason').focus();await page.evaluate(()=>handlers.cops_confirm_dismiss({}));
   check(prefix+'server dismissal restores opener focus',await page.locator('#opener').evaluate(el=>el===document.activeElement));
   await open();await page.keyboard.press('Escape');
   check(prefix+'Escape cancels once with nonce and restores opener',await page.evaluate(()=>messages.filter(m=>m.id==='cancel_fixture').length===1&&messages.at(-1).payload.nonce==='a'.repeat(64)&&document.activeElement.id==='opener'&&!document.querySelector('.cops-confirm-overlay')));
   await open();
   await page.evaluate(()=>document.querySelectorAll('.cops-confirm-overlay button, .cops-confirm-overlay input').forEach(e=>e.disabled=true));
   await page.keyboard.press('Tab');
   check(prefix+'all-disabled dialog has a focusable fallback',await page.evaluate(()=>document.activeElement.classList.contains('cops-confirm-modal')));
   await page.evaluate(()=>handlers.cops_confirm_dismiss({}));
   await open();
   await page.evaluate(()=>{const d=document.createElement('div');d.id='replacement';d.setAttribute('role','dialog');d.setAttribute('aria-modal','true');d.innerHTML='<button id="replacement-action">New dialog</button>';document.body.appendChild(d);document.getElementById('replacement-action').focus();handlers.cops_confirm_dismiss({});});
   check(prefix+'dismiss does not steal focus from a replacement dialog',await page.locator('#replacement-action').evaluate(el=>el===document.activeElement));
   await page.locator('#replacement').evaluate(el=>el.remove());
   // The originating control can itself live in the still-open node drawer.
   await page.evaluate(()=>{const d=document.createElement('div');d.className='modal';d.setAttribute('role','dialog');d.setAttribute('aria-modal','true');document.body.appendChild(d);d.appendChild(document.getElementById('opener'));});
   await open();await page.evaluate(()=>handlers.cops_confirm_dismiss({}));
   check(prefix+'dismiss restores the opener inside an underlying node drawer',await page.locator('#opener').evaluate(el=>el===document.activeElement));
   await open();await page.evaluate(()=>{document.getElementById('opener').remove();handlers.cops_confirm_dismiss({});});
   check(prefix+'removed opener dismisses safely',await page.locator('.cops-confirm-overlay').count()===0);
   await page.close();
  }
  // Real styling: long review details must scroll without hiding actions on
  // short/mobile viewports. Real busy staging disables and restores opener.
  for (const viewport of [{width:390,height:480},{width:1200,height:400}]) {
   const page=await browser.newPage({viewport});page.on('pageerror',error=>errors.push(error.message));
   await page.setContent('<button id="opener" data-cops-busy="action">Stage action</button>');
   await page.addStyleTag({path:path.join(ROOT,'www/styles.css')});
   await page.evaluate(()=>{window.handlers={};window.messages=[];window.Shiny={addCustomMessageHandler:(id,fn)=>handlers[id]=fn,setInputValue:(id,payload)=>messages.push({id,payload})};});
   await page.addScriptTag({path:path.join(ROOT,'www/action-busy.js')});
   await page.addScriptTag({path:path.join(ROOT,'www/confirm-modal.js')});
   await page.locator('#opener').click();await page.waitForFunction(()=>document.getElementById('opener').disabled);
   await page.evaluate(()=>handlers.cops_confirm({severity:'warning',title:'Review fixture action',request_id:'b'.repeat(64),confirm_id:'yes',cancel_id:'no',details:Object.fromEntries(Array.from({length:16},(_,i)=>['Field '+i,'Value requiring review'])),body:'<label>Reason<textarea rows="4"></textarea></label>'}));
   const facts=await page.evaluate(()=>{const foot=document.querySelector('.cops-confirm-foot').getBoundingClientRect();const dialog=document.querySelector('.cops-confirm-modal').getBoundingClientRect();const body=document.querySelector('.cops-confirm-body');return {footer:{top:foot.top,bottom:foot.bottom},dialog:{top:dialog.top,bottom:dialog.bottom,left:dialog.left,right:dialog.right},scrollable:body.scrollHeight>body.clientHeight&&['auto','scroll'].includes(getComputedStyle(body).overflowY)};});
   const prefix=viewport.width+'x'+viewport.height+': ';
   check(prefix+'long confirmation and footer fit viewport',facts.dialog.top>=0&&facts.dialog.bottom<=viewport.height+1&&facts.dialog.left>=0&&facts.dialog.right<=viewport.width+1&&facts.footer.bottom<=viewport.height+1,facts);
   check(prefix+'long details have a native body scrollbar',facts.scrollable,facts);
   await page.locator('.cops-confirm-body').evaluate(body=>{body.scrollTop=body.scrollHeight});
   check(prefix+'details can scroll to the end',await page.locator('.cops-confirm-body').evaluate(body=>body.scrollTop+body.clientHeight>=body.scrollHeight-1));
   await page.keyboard.press('Tab');check(prefix+'styled dialog keeps focus inside',await page.evaluate(()=>!!document.activeElement.closest('.cops-confirm-modal')));
   await page.keyboard.press('Escape');
   check(prefix+'busy staging cancel restores focus and enables opener',await page.locator('#opener').evaluate(el=>el===document.activeElement&&!el.disabled));
   // Chromium makes a scrolling details-only body a native Tab stop even
   // without tabindex. Walk complete cycles to catch a trap that mistakes
   // that focused body for an element outside its focusable-control list.
   await page.locator('#opener').focus();
   await page.evaluate(()=>handlers.cops_confirm({severity:'warning',title:'Details only',request_id:'c'.repeat(64),confirm_id:'yes',cancel_id:'no',details:Object.fromEntries(Array.from({length:16},(_,i)=>['Field '+i,'Value requiring review']))}));
   const focusName=()=>page.evaluate(()=>{const e=document.activeElement;return e.classList.contains('cops-confirm-x')?'close':e.classList.contains('cops-confirm-body')?'body':e.id||e.tagName;});
   const forward=[];
   for(let i=0;i<4;i++){await page.keyboard.press('Tab');forward.push(await focusName());}
   check(prefix+'long details-only forward cycle reaches both footer actions',forward.join(',')==='close,body,no,yes',forward);
   await page.locator('#yes').focus();
   const reverse=[];
   for(let i=0;i<4;i++){await page.keyboard.press('Shift+Tab');reverse.push(await focusName());}
   check(prefix+'long details-only reverse cycle includes native scroll body',reverse.join(',')==='no,body,close,yes',reverse);
   await page.keyboard.press('Escape');
   await page.close();
  }
 } finally {await browser.close();}
 check('no browser errors',errors.length===0,errors);
 fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors},null,2));
 console.log(results.filter(r=>r.ok).length+'/'+results.length+' passed');
 process.exitCode=results.every(r=>r.ok)?0:1;
})().catch(error=>{console.error(error);process.exitCode=1});
