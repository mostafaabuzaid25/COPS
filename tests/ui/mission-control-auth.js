// Actual auth-status presentation in the guarded private browser fixture.
// No stylesheet injection, authentication policy change or real SSO exchange.
const fs=require('fs'),path=require('path');
const {chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||!WORK?.startsWith('/tmp/cops-ui-verify.')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Private loopback fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Private '+key+' required');
const OUT=path.join(RESULTS,'mission-control-auth');fs.mkdirSync(OUT,{recursive:true});
const results=[],errors=[],captures=[];
function check(name,ok,detail=''){results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));}
(async()=>{
 let browser,context;
 try{
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
  context=await browser.newContext({viewport:{width:1920,height:1080}});await configureContext(context,errors,'auth-status',{token:TOKEN,appearance:'light'});await context.tracing.start({screenshots:true,snapshots:false});
  const page=await context.newPage();page.setDefaultTimeout(25000);
  await page.goto(BASE.replace(/\/$/,'')+'/?tab=Config&admin=auth-status',{waitUntil:'domcontentloaded'});
  await page.waitForSelector('.cops-admin-section[data-admin-section="auth-status"]',{timeout:90000});
  await page.waitForSelector('#admin_auth_audit_fresh',{timeout:45000});
  let referenceFields;
  for(const mode of ['light','dark']){
   if(await page.getAttribute('html','data-theme')!==mode)await page.locator('#cops-theme-toggle').click();
   await page.waitForFunction(v=>document.documentElement.dataset.theme===v,mode);
   for(const width of [1920,1440,768,390]){
    await page.setViewportSize({width,height:width===1920?1080:width===1440?900:844});
    const state=await page.evaluate(()=>{
     const root=document.querySelector('.cops-admin-auth-status');
     return{theme:document.documentElement.dataset.theme,overflow:Math.max(document.documentElement.scrollWidth,document.body.scrollWidth)-innerWidth,fields:[...root.querySelectorAll('.cops-ds-dt')].map(el=>el.textContent),values:[...root.querySelectorAll('.cops-ds-dd')].map(el=>el.textContent),valueOverflow:[...root.querySelectorAll('.cops-ds-dd')].map(el=>({text:el.textContent,overflow:el.scrollWidth-el.clientWidth})),fresh:document.getElementById('admin_auth_audit_fresh')?.textContent,controls:[...root.querySelectorAll('input,button,select,a')].map(el=>({id:el.id,label:el.textContent.trim(),disabled:el.disabled}))};
    });
    if(!referenceFields)referenceFields=state.fields;
    const label=mode+'/'+width;
    check(label+': auth field labels preserved',state.fields.length>0&&JSON.stringify(state.fields)===JSON.stringify(referenceFields),JSON.stringify(state.fields));
    check(label+': actual complete values fit',state.values.length===referenceFields.length&&state.values.every(value=>value.trim())&&state.valueOverflow.every(value=>value.overflow<=1),JSON.stringify(state.valueOverflow));
    check(label+': actual page fits viewport',state.overflow<=1,JSON.stringify({overflow:state.overflow}));
    const dir=path.join(OUT,mode,String(width));fs.mkdirSync(dir,{recursive:true});await page.screenshot({path:path.join(dir,'auth-status.png'),fullPage:false});fs.writeFileSync(path.join(dir,'auth-status.json'),JSON.stringify(state,null,2));captures.push({mode,width,path:mode+'/'+width+'/auth-status.png'});
   }
  }
 }catch(error){check('Auth status workflow completes',false,error.stack||String(error));}
 finally{
  if(context){await context.tracing.stop({path:path.join(OUT,'workflow.zip')});await context.close();}if(browser)await browser.close();
  check('Zero entire-context browser errors',errors.length===0,JSON.stringify(errors));fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({results,errors,captures,scope:'Actual candidate CSS and auth-status values; read-only private fixture; no injected styles or real SSO exchange.'},null,2));console.log('Auth status: '+results.filter(result=>result.ok).length+'/'+results.length);process.exitCode=results.every(result=>result.ok)?0:1;
 }
})();
