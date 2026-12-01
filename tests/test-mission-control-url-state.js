// Real-browser regression for delegated Administration navigation. The only
// server substitute records Shiny messages and models its section remount;
// all routing, pending-change guards and event delegation are actual source.
const fs=require('fs'),path=require('path'),os=require('os');
const ROOT=path.resolve(__dirname,'..'),SOURCE=path.resolve(process.argv[2]||ROOT);
const phase=SOURCE===ROOT?'after':'baseline';
const OUT=path.join(ROOT,'tests/ui/results/mission-control-pro-theme','url-state-'+phase);
fs.mkdirSync(OUT,{recursive:true});
function chromium(){
  for(const module of ['playwright','playwright-core'])try{return require(module).chromium;}catch(_){}
  const cache=path.join(os.homedir(),'.npm/_npx');
  if(fs.existsSync(cache))for(const entry of fs.readdirSync(cache))try{return require(path.join(cache,entry,'node_modules/playwright')).chromium;}catch(_){}
  throw new Error('UI NOT VERIFIED: existing Playwright unavailable');
}
const results=[],errors=[],evidence={};
function check(name,ok,detail=''){results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));}
async function accordionRegression(browser,theme){
  const page=await browser.newPage({viewport:{width:1200,height:800}});
  page.on('pageerror',error=>errors.push(error.message));
  page.on('console',message=>{if(message.type()==='error')errors.push(message.text());});
  const groups=scope=>['assets','appearance-status'].map(key=>`<li class="cops-admin-nav-group"><details open class="cops-admin-nav-group-details" data-group="${key}"><summary>${key==='assets'?'Infrastructure':'Appearance'}</summary><a href="?tab=Config&admin=${key}" data-admin-section="${key}">${scope} ${key}</a></details></li>`).join('');
  await page.route('https://cops-accordion-fixture.invalid/**',route=>route.fulfill({contentType:'text/html',body:`<!doctype html><html data-theme="${theme}"><head><link rel="icon" href="data:,"><style>
    .cops-admin-nav-drawer{display:none}@media(max-width:700px){.cops-admin-nav{display:none}.cops-admin-nav-drawer{display:block}}
    </style></head><body><div id="main_nav"><ul><li class="active"><a data-value="Config" href="#Config">Config</a></li></ul></div>
    <div class="cops-admin-root"><nav class="cops-admin-nav"><ul>${groups('Desktop')}</ul></nav>
    <details class="cops-admin-nav-drawer"><summary>Administration menu</summary><div class="cops-admin-nav-drawer-list"><ul>${groups('Mobile')}</ul></div></details>
    <div id="body"><section class="cops-admin-section" data-admin-section="assets"></section></div></div></body></html>`}));
  await page.goto('https://cops-accordion-fixture.invalid/?tab=Config&admin=assets&keep=fixture');
  await page.evaluate(()=>{
    window.messages=[];
    window.Shiny={shinyapp:{isConnected:()=>true},setInputValue:(id,value)=>{
      messages.push({id,value});
      if(id==='admin_section')document.getElementById('body').innerHTML='<section class="cops-admin-section" data-admin-section="'+value+'"></section>';
    }};
  });
  await page.addScriptTag({path:path.join(SOURCE,'www/cops-url-state.js')});
  await page.addScriptTag({path:path.join(SOURCE,'www/cops-shell.js')});
  await page.waitForTimeout(550);
  const state=key=>page.evaluate(active=>{
    const scopes=[document.querySelector('.cops-admin-nav'),document.querySelector('.cops-admin-nav-drawer-list')];
    return scopes.every(scope=>{
      const links=[...scope.querySelectorAll('a[data-admin-section]')];
      return links.filter(link=>link.getAttribute('aria-current')==='page').length===1&&
        links.every(link=>(link.getAttribute('aria-current')==='page')===(link.dataset.adminSection===active))&&
        [...scope.querySelectorAll('details.cops-admin-nav-group-details')].every(group=>group.open===(group.dataset.group===active));
    });
  },key);
  check(theme+' URL restore keeps both responsive current groups open and other groups closed',await state('assets'));
  await page.locator('.cops-admin-nav [data-group="appearance-status"] > summary').click();
  await page.locator('.cops-admin-nav a[data-admin-section="appearance-status"]').click();
  check(theme+' desktop section switch updates each navigation accordion independently',await state('appearance-status'));
  await page.setViewportSize({width:390,height:800});
  await page.locator('.cops-admin-nav-drawer > summary').click();
  await page.locator('.cops-admin-nav-drawer-list [data-group="assets"] > summary').click();
  await page.locator('.cops-admin-nav-drawer-list a[data-admin-section="assets"]').click();
  check(theme+' visible mobile section switch preserves both current groups and aria markers',await state('assets'));
  check(theme+' mobile section selection closes drawer and restores focus',await page.evaluate(()=>{
    const drawer=document.querySelector('.cops-admin-nav-drawer');
    return !drawer.open&&document.activeElement===drawer.querySelector('summary');
  }));
  await page.locator('.cops-admin-nav-drawer > summary').click();
  await page.keyboard.press('Escape');
  check(theme+' mobile administration Escape closes drawer',await page.locator('.cops-admin-nav-drawer').getAttribute('open')===null);
  await page.goBack();
  await page.waitForFunction(()=>document.querySelector('.cops-admin-section')?.dataset.adminSection==='appearance-status');
  check(theme+' browser Back restores both current groups without closing the desktop group',await state('appearance-status'));
  await page.close();
}
(async()=>{
  let browser;
  try{
    browser=await chromium().launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',headless:true,args:['--no-sandbox']});
    for(const theme of ['light','dark']){
      const page=await browser.newPage();
      page.on('pageerror',error=>errors.push(error.message));
      page.on('console',message=>{if(message.type()==='error')errors.push(message.text());});
      await page.route('https://cops-url-fixture.invalid/**',route=>route.fulfill({contentType:'text/html',body:`<!doctype html><html data-theme="${theme}"><head><link rel="icon" href="data:,"></head><body>
        <div id="main_nav"><ul class="nav-tabs"><li class="active"><a data-toggle="tab" data-value="Config" href="#Config">Config</a></li><li><a data-toggle="tab" data-value="Racks" href="#Racks">Racks</a></li></ul></div>
        <div class="cops-admin-root"><nav class="cops-admin-nav">
          <a href="?tab=Config&admin=assets" data-admin-section="assets" data-admin-legacy="Infrastructure"><span id="assets-nav-label">Assets</span></a>
          <details open><summary>Appearance</summary><a href="?tab=Config&admin=appearance-status" data-admin-section="appearance-status" data-admin-legacy="Color Scheme"><span id="appearance-nav-label">Status colors</span></a></details>
        </nav><div id="body"></div></div></body></html>`}));
      await page.goto('https://cops-url-fixture.invalid/?tab=Config&admin=assets&keep=fixture');
      await page.evaluate(()=>{
        window.messages=[];window.remounts=0;window.buttonClicks=0;window.innerClicks=0;
        window.renderSection=key=>{document.getElementById('body').innerHTML='<section class="cops-admin-section" data-admin-section="'+key+'"><label for="operator-value">Find asset</label><input id="operator-value" value=""><button id="ordinary-action">Refresh</button><div id="inner-tabs"><a href="#second" data-value="Second">Retired assets</a></div><button data-cops-pending="apply">Apply</button><button data-cops-pending="discard">Discard</button><details open><summary>More</summary><button data-admin-overflow>Refresh administration</button></details></section>';};
        renderSection('assets');
        window.Shiny={shinyapp:{isConnected:()=>true},setInputValue:(id,value,options)=>{
          messages.push({id,value,options:options||null});
          if(id==='admin_section'){remounts++;renderSection(value);}
        }};
        document.addEventListener('click',event=>{
          if(event.target.closest('#ordinary-action'))buttonClicks++;
          if(event.target.closest('#inner-tabs a')){event.preventDefault();innerClicks++;}
        });
      });
      await page.addScriptTag({path:path.join(SOURCE,'www/cops-url-state.js')});
      // Settle the actual idempotent URL bootstrap before testing user input.
      await page.waitForTimeout(550);
      check(theme+' bootstrap marks only the actual current navigation anchor',await page.evaluate(()=>document.querySelectorAll('a[data-admin-section][aria-current="page"]').length===1&&!document.querySelector('.cops-admin-section').hasAttribute('aria-current')&&!document.querySelector('.cops-admin-section').classList.contains('is-active')));
      await page.evaluate(()=>{messages.length=0;remounts=0;window.originalSection=document.querySelector('.cops-admin-section');});
      await page.locator('#operator-value').fill('unr001');await page.locator('#operator-value').click();
      check(theme+' input click preserves its value and section without navigation/remount',await page.evaluate(()=>!messages.some(value=>value.id==='admin_section')&&remounts===0&&originalSection===document.querySelector('.cops-admin-section')&&document.getElementById('operator-value').value==='unr001'));
      await page.evaluate(()=>{messages.length=0;remounts=0;});await page.locator('#ordinary-action').click();
      check(theme+' ordinary button retains its action without a navigation event',await page.evaluate(()=>buttonClicks===1&&remounts===0&&!messages.some(value=>value.id==='admin_section')));
      await page.evaluate(()=>{messages.length=0;remounts=0;});await page.locator('#inner-tabs a').click();
      check(theme+' inner tab click preserves section and operator value',await page.evaluate(()=>innerClicks===1&&remounts===0&&!messages.some(value=>value.id==='admin_section')&&document.getElementById('operator-value').value==='unr001'));
      await page.evaluate(()=>{messages.length=0;remounts=0;});await page.locator('[data-cops-pending="apply"]').click();
      check(theme+' pending Apply reaches existing input without section navigation',await page.evaluate(()=>messages.length===1&&messages[0].id==='cops_pending_apply'&&messages[0].options?.priority==='event'&&remounts===0));
      await page.evaluate(()=>{messages.length=0;remounts=0;});await page.locator('[data-cops-pending="discard"]').click();
      check(theme+' pending Discard reaches both existing inputs without remount',await page.evaluate(()=>messages.length===2&&messages[0].id==='cops_pending_discard'&&messages[0].options?.priority==='event'&&messages[1].id==='cops_pending_count'&&messages[1].value===0&&remounts===0));
      await page.evaluate(()=>{messages.length=0;remounts=0;});await page.locator('[data-admin-overflow]').click();
      check(theme+' overflow action reaches existing refresh input without remount',await page.evaluate(()=>messages.length===1&&messages[0].id==='admin_overflow_refresh'&&messages[0].options?.priority==='event'&&remounts===0));
      await page.evaluate(()=>{messages.length=0;remounts=0;});await page.locator('#appearance-nav-label').click();
      check(theme+' nested navigation label dispatches exactly once with legacy mirror',await page.evaluate(()=>remounts===1&&messages.filter(value=>value.id==='admin_section').length===1&&messages.find(value=>value.id==='admin_section').value==='appearance-status'&&messages.find(value=>value.id==='admin_section').options?.priority==='event'&&messages.find(value=>value.id==='config_tabs')?.value==='Color Scheme'));
      check(theme+' navigation URL, current anchor and dropdown remain correct',await page.evaluate(()=>new URL(location.href).searchParams.get('admin')==='appearance-status'&&new URL(location.href).searchParams.get('tab')==='Config'&&new URL(location.href).searchParams.get('keep')==='fixture'&&document.querySelectorAll('a[data-admin-section][aria-current="page"]').length===1&&document.querySelector('a[data-admin-section="appearance-status"]').classList.contains('is-active')&&!document.querySelector('.cops-admin-section').hasAttribute('aria-current')&&!document.querySelector('.cops-admin-nav details').open));
      await page.evaluate(()=>{CopsPending.set(3);messages.length=0;remounts=0;});
      let cancelMessage='';page.once('dialog',async dialog=>{cancelMessage=dialog.message();await dialog.dismiss();});await page.locator('#assets-nav-label').click();
      check(theme+' unsaved-change cancellation preserves section, URL and draft count',cancelMessage.includes('3 unsaved staged change(s)')&&await page.evaluate(()=>CopsPending.count()===3&&remounts===0&&messages.length===0&&document.querySelector('.cops-admin-section').dataset.adminSection==='appearance-status'&&new URL(location.href).searchParams.get('admin')==='appearance-status'));
      let acceptMessage='';page.once('dialog',async dialog=>{acceptMessage=dialog.message();await dialog.accept();});await page.locator('#assets-nav-label').click();
      check(theme+' unsaved-change acceptance discards through server and navigates once',acceptMessage===cancelMessage&&await page.evaluate(()=>CopsPending.count()===0&&remounts===1&&messages.filter(value=>value.id==='cops_pending_discard').length===1&&messages.find(value=>value.id==='cops_pending_discard').options?.priority==='event'&&messages.filter(value=>value.id==='admin_section').length===1&&document.querySelector('.cops-admin-section').dataset.adminSection==='assets'&&new URL(location.href).searchParams.get('admin')==='assets'));
      // A normal keyboard activation must still follow the real anchor path.
      await page.evaluate(()=>{messages.length=0;remounts=0;document.querySelector('.cops-admin-nav details').open=true;});
      await page.locator('a[data-admin-section="appearance-status"]').focus();await page.keyboard.press('Enter');
      check(theme+' native Enter activates navigation exactly once',await page.evaluate(()=>remounts===1&&messages.filter(value=>value.id==='admin_section').length===1&&new URL(location.href).searchParams.get('admin')==='appearance-status'));
      await page.evaluate(()=>{messages.length=0;remounts=0;});await page.goBack();
      check(theme+' browser Back restores section once and preserves URL extras',await page.evaluate(()=>remounts===1&&messages.filter(value=>value.id==='admin_section').length===1&&document.querySelector('.cops-admin-section').dataset.adminSection==='assets'&&new URL(location.href).searchParams.get('admin')==='assets'&&new URL(location.href).searchParams.get('keep')==='fixture'));
      evidence[theme]=await page.evaluate(()=>({messages,remounts,url:location.href,section:document.querySelector('.cops-admin-section').dataset.adminSection}));
      await page.close();
      await accordionRegression(browser,theme);
    }
    check('Administration URL-state browser console/page errors',errors.length===0,errors.join('; '));
  }catch(error){check('URL-state browser execution',false,error.stack);}
  finally{if(browser)await browser.close();}
  fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,evidence,limits:['Actual frontend script with a recording/remounting Shiny adapter; no authentication or operational backend invoked.']},null,2));
  const passed=results.filter(value=>value.ok).length;console.log('Mission Control URL-state browser regression: '+passed+'/'+results.length+' passed');if(passed!==results.length)process.exitCode=1;
})();
