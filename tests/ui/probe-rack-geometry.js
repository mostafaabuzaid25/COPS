/* Temporary geometry probe — dumps computed layout for the rack canvas. */
const fs=require('fs'),path=require('path'),{chromium}=require('playwright');
const configureContext=require('./mission-control-browser-context');
const [BASE,TOKEN,RESULTS,WORK]=process.argv.slice(2);
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Guarded loopback fixture required');
const OUT=path.join(RESULTS,'probe-rack-geometry');fs.mkdirSync(OUT,{recursive:true});
(async()=>{
 const browser=await chromium.launch({executablePath:process.env.COPS_UI_BROWSER||'/usr/bin/chromium-browser',args:['--no-sandbox','--disable-dev-shm-usage']});
 for(const width of [1920,1440,846]){
  const context=await browser.newContext({viewport:{width,height:900}});
  await configureContext(context,[], 'probe',{token:TOKEN,appearance:'light'});
  const page=await context.newPage();
  await page.goto(BASE,{waitUntil:'domcontentloaded'});
  await page.waitForSelector('#rack_view .cops-rack-key-current',{timeout:90000});
  const data=await page.evaluate(()=>{
   const panel=document.querySelector('.cops-racks-panel-body'),wrap=document.querySelector('.cops-rack-view-wrap'),grid=document.querySelector('.cops-rack-grid'),first=document.querySelector('.cops-rack-grid>.cops-rack-wrap');
   const cs=el=>{const s=getComputedStyle(el),r=el.getBoundingClientRect();return{cls:el.className,left:r.left,right:r.right,width:r.width,scrollW:el.scrollWidth,scrollL:el.scrollLeft,display:s.display,justify:s.justifyContent,justifyItems:s.justifyItems,templateCols:s.gridTemplateColumns,margin:s.margin,padding:s.padding,transform:s.transform,position:s.position,float:s.float}};
   return {panel:cs(panel),wrap:cs(wrap),grid:cs(grid),first:cs(first),parent:cs(wrap.parentElement)};
  });
  console.log('WIDTH '+width+'\n'+JSON.stringify(data,null,1));
  await page.screenshot({path:path.join(OUT,'probe-'+width+'.png')});
  await context.close();
 }
 await browser.close();
})().catch(e=>{console.log('PROBE ERROR '+e.stack);process.exit(1);});
