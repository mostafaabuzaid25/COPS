// Uses actual cops_render_slot markup and the current complete stylesheet cascade.
const fs=require('fs'),path=require('path');
let chromium;try{chromium=require('playwright').chromium;}catch(_){chromium=require('playwright-core').chromium;}
const cases=JSON.parse(fs.readFileSync(process.argv[2],'utf8')),OUT=process.argv[3];
const root=path.resolve(__dirname,'../..'),results=[],errors=[],evidence=[];
function check(name,ok,detail=''){results.push({name,ok:!!ok,detail});console.log((ok?'PASS ':'FAIL ')+name+(detail?' — '+detail:''));}
const rgb=hex=>'rgb('+hex.slice(1).match(/../g).map(s=>parseInt(s,16)).join(', ')+')';
(async()=>{
 let browser;
 try{
  browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',headless:true,args:['--no-sandbox']});
  for(const theme of ['light','dark'])for(const width of [1440,390]){
   const context=await browser.newContext({viewport:{width,height:900}});
   context.on('weberror',e=>errors.push(e.error().message));
   context.on('console',m=>{if(m.type()==='error')errors.push(m.text());});
   const page=await context.newPage();
   await page.setContent('<!doctype html><html data-theme="'+theme+'"><body><main class="cops-racks-workspace"><div class="cops-racks-panel"><div class="cops-racks-panel-body"><div class="cops-rack-grid">'+cases.map(c=>'<section class="cops-rack-wrap" data-case="'+c.name+'">'+c.html+'</section>').join('')+'</div></div></div></main></body></html>');
   const manifest=fs.readFileSync(path.join(root,'R/cache.R'),'utf8').split('cops_asset_manifest <- function()')[1].split('cops_snapshot_cache_key')[0];
   const css=[...new Set(['design-system.css','styles.css','brand/cops-brand.css','theme.css',...Array.from(manifest.matchAll(/"([^"\n]+\.css)"/g),m=>m[1])])];
   for(const file of css)await page.addStyleTag({path:path.join(root,'www',file)});
   const actual=await page.evaluate(()=>{
    const lum=value=>value.match(/[\d.]+/g).slice(0,3).map(Number).map(n=>{const v=n/255;return v<=.04045?v/12.92:((v+.055)/1.055)**2.4;}).reduce((a,v,i)=>a+v*[.2126,.7152,.0722][i],0);
    const label=el=>{const s=getComputedStyle(el),f=lum(s.color),b=lum(s.backgroundColor);return{text:el.textContent,background:s.backgroundColor,foreground:s.color,ratio:(Math.max(f,b)+.05)/(Math.min(f,b)+.05)};};
    return {overflow:document.documentElement.scrollWidth-innerWidth,cases:[...document.querySelectorAll('[data-case]')].map(el=>{
     const slot=el.querySelector('.cops-slot-server');return{name:el.dataset.case,title:slot.title,aria:slot.getAttribute('aria-label'),input:slot.dataset.copsInput,value:slot.dataset.copsValue,height:slot.getBoundingClientRect().height,profileBorder:getComputedStyle(slot).borderLeftColor,ru:[...el.querySelectorAll('.cops-ru-label span')].map(n=>n.textContent),profile:label(el.querySelector('.cops-slot-hostname')),state:label(el.querySelector('.cops-slot-state'))};
    })};
   });
   const name=theme+'/'+width;
   check(name+' every configured RGB and state label survives actual renderer and late CSS',actual.cases.length===cases.length&&actual.cases.every((a,i)=>a.profile.background===rgb(cases[i].color)&&a.state.background===rgb(cases[i].color)&&a.profileBorder===rgb(cases[i].color)&&a.profile.text===cases[i].name&&a.state.text==='DWN'));
   check(name+' every actual small profile/state label reaches AA',actual.cases.every(a=>a.profile.ratio>=4.5&&a.state.ratio>=4.5),JSON.stringify(actual.cases.filter(a=>a.profile.ratio<4.5||a.state.ratio<4.5)));
   check(name+' geometry, both RU labels, source tooltip/aria and delegated target survive',actual.cases.every((a,i)=>a.height===cases[i].height&&JSON.stringify(a.ru)===JSON.stringify(['U42','U41'])&&a.title===a.aria&&a.title.includes(cases[i].name)&&a.input==='node_click'&&a.value===cases[i].name));
   check(name+' dense rack data stays inside its native canvas',actual.overflow<=0,String(actual.overflow));
   evidence.push({theme,width,...actual});
   await page.screenshot({path:path.join(OUT,theme+'-'+width+'.png')});
   await context.close();
  }
  check('entire-context browser errors',errors.length===0,errors.join(';'));
 }catch(e){check('browser execution',false,e.stack);}finally{if(browser)await browser.close();}
 fs.writeFileSync(path.join(OUT,'browser-results.json'),JSON.stringify({results,errors,evidence},null,2));
 console.log('Rack foreground browser regression: '+results.filter(x=>x.ok).length+'/'+results.length+' passed');
 if(results.some(x=>!x.ok))process.exitCode=1;
})();
