// Fixture-only before/after UI contract and screenshot sweep. No live actions.
// COPS_MCP_PHASE=baseline|after COPS_MCP_BASELINE=<baseline artifact directory>
// bin/cops-ui-verify --driver mission-control-complete.js
const fs = require('fs');
const path = require('path');
const { chromium } = require('playwright');
const crypto = require('crypto');
const http = require('http');
const {spawnSync} = require('child_process');
const configureContext = require('./mission-control-browser-context');
const BASE = process.argv[2], TOKEN = process.argv[3], WORK=process.argv[5];
if(process.env.COPS_DEV_INSTANCE!=='1'||!/\/cops-ui-verify\.[^/]+$/.test(WORK||'')||new URL(BASE).hostname!=='127.0.0.1')throw Error('Guarded loopback fixture required');
for(const key of ['COPS_AUTH_DB','COPS_AUTH_RUNTIME_DB','COPS_AGENT_REGISTRY','COPS_RACKS','COPS_CONFIG_DIR'])if(!process.env[key]?.startsWith(WORK+'/'))throw Error('Private fixture path required: '+key);
const phase = process.env.COPS_MCP_PHASE || 'after';
const isBaseline = /baseline$/.test(phase);
const OUT = path.join(process.argv[4], 'mission-control-' + phase);
const baseline = process.env.COPS_MCP_BASELINE || path.join(process.argv[4], 'mission-control-baseline');
const pages = process.env.COPS_MCP_LOGIN_ONLY ? [] : process.env.COPS_MCP_SURFACES ? process.env.COPS_MCP_SURFACES.split('|') : ['Racks', 'VMs', 'Slurm', 'Workloads', 'Hardware Issues', 'Network Topology', 'Jobs', 'Documentation', 'Config'];
const widths = (process.env.COPS_MCP_WIDTHS||'1920,1440,768,390').split(',').map(Number);
const themes = ['light', 'dark'];
const modeOnly=process.env.COPS_MCP_MODE_ONLY==='1';
const rackModeHeadings={overview:'OVERVIEW',slurm:'SLURM STATE',health:'HEALTH',power_state:'POWER STATE',temperature:'TEMPERATURE',power:'POWER',cpu:'CPU',gpu:'GPU'};
const results = [], captures = [], errors = [];
const failedRequests = [];
const apiReads=[], pendingReads=[], computedCaptures=[], discoveredNested=[], fixtureRequests=[], selectizeProofs=[], childTableProofs=[];
let fixtureServer;
const vmList={vms:[{name:'vm-mcp01',state:'running',vcpus:4,memory_mb:8192,guest_agent:'connected',os:'Fixture Linux 9'},{name:'vm-mcp02',state:'shut off',vcpus:2,memory_mb:4096,guest_agent:'not installed',os:'Fixture Linux 8'},{name:'vm-no-agent',state:'paused',vcpus:1,memory_mb:2048,guest_agent:'unknown',os:'Unknown'}]};
const controlCoverage = new Map(), drivenControls = new Map();
// These are the only dynamic text normalizations. Operational numbers,
// units, profile/status words, column labels and ordinary paths stay exact.
const normalizations = [
  {name:'ISO timestamp', pattern:/\b\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?\b/g, replace:'<timestamp>'},
  {name:'display timestamp', pattern:/\b\d{4}-\d{2}-\d{2} \d{2}:\d{2}(?::\d{2})?(?:Z| UTC| EDT| EST)?\b/g, replace:'<timestamp>'},
  {name:'12h clock', pattern:/\b\d{1,2}:\d{2}:\d{2} [AP]M\b/g, replace:'<source-clock>'},
  // 'at HH:MM:SS' only — bare HH:MM:SS appears in real data (MAC octets,
  // slurm --time=HH:MM:SS examples) and must stay exact.
  {name:'embedded clock', pattern:/(?<=\bat )\d{2}:\d{2}:\d{2}\b/g, replace:'<source-clock>'},
  {name:'relative age', pattern:/\b\d+(?:\.\d+)? (?:sec|secs|second|seconds|min|mins|minute|minutes|h|hr|hrs|hour|hours|day|days) ago\b/gi, replace:'<age>'},
  {name:'days remaining', pattern:/\b\d+ days? (?:left|remaining)\b|\bexpires in \d+ days?\b/gi, replace:'<days-left>'},
  {name:'render timing', pattern:/rendered in \d+(?:\.\d+)? ?ms/gi, replace:'<render-ms>'},
  // Appbar wall date only — 'Updated <date>' doc stamps are static
  // article metadata whose value drift the suite must keep exact.
  {name:'appbar date', pattern:/(?<!Updated )\b(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{1,2}, \d{4}\b/g, replace:'<date>'},
  {name:'fixture sandbox', pattern:/\/tmp\/cops-ui-verify\.[A-Za-z0-9]+/g, replace:'<fixture>'}
];
function stableText(text) {
  for (const item of normalizations) text = text.replace(item.pattern,item.replace);
  return text.replace(/\s+/g,' ').trim();
}
function driven(key, evidence) { drivenControls.set(key,evidence); }
const slug = value => value.replace(/[^a-zA-Z0-9_-]+/g, '-');
function check(name, ok, detail = '') {
  results.push({name, ok: !!ok, detail});
  console.log((ok ? 'PASS ' : 'FAIL ') + name + (detail ? ' — ' + detail : ''));
}
async function ready(page) {
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 });
  await page.waitForTimeout(500);
}
async function nav(page, value) {
  const link = page.locator('#main_nav a[data-value=' + JSON.stringify(value) + ']').first();
  const menu = page.locator('.cops-nav-menu');
  if (await page.locator('.cops-nav-toggle').isVisible()) {
    if (!(await menu.getAttribute('open'))) await page.locator('.cops-nav-toggle').click();
    await page.locator('.cops-nav-menu-list [data-nav-value=' + JSON.stringify(value) + ']').click();
    driven('nav-menu:' + value,'real compact navigation click');
  } else {
    await link.scrollIntoViewIfNeeded();
    await link.click();
    driven('nav:' + value,'real tab link click');
  }
  await page.waitForFunction(value => document.querySelector('#main_nav li.active a')?.getAttribute('data-value') === value, value);
  const hydrated = await page.waitForFunction(() => {
    const root = document.querySelector('#cops-main .tab-content > .tab-pane.active');
    return root && ![...root.querySelectorAll('.cops-tab-loading')].some(el => el.getClientRects().length > 0);
  }, null, {timeout: 30000}).then(() => true).catch(() => false);
  check(value + ': lazy workspace hydrated', hydrated);
  await page.waitForTimeout(1100);
  await page.evaluate(() => window.scrollTo(0, 0));
}
async function theme(page, value) {
  if (await page.getAttribute('html', 'data-theme') !== value) {
    await page.locator('#cops-account-menu > summary').click().catch(()=>{});await page.locator('#cops-theme-toggle').click();
    driven('cops-theme-toggle','real appearance button click; html theme asserted');
  }
  await page.waitForFunction(value => document.documentElement.getAttribute('data-theme') === value, value);
  if (!isBaseline) {
    const expected = value === 'dark' ? ['#0b1017','#121923','#f4f7fb','#3b82f6'] : ['#f3f7fb','#ffffff','#172638','#2463d8'];
    const actual = await page.evaluate(() => {
      const style = getComputedStyle(document.documentElement);
      return ['--cops-bg','--cops-surface','--cops-text','--cops-accent'].map(key => style.getPropertyValue(key).trim().toLowerCase());
    });
    check(value + ': exact Mission Control computed appearance tokens', JSON.stringify(actual) === JSON.stringify(expected), actual.join(', '));
  }
}
async function proveSelectize(page, value, width) {
  const field=page.locator('#slurm_cluster_filter').locator('..').locator('.selectize-input');
  if(!await field.count()){check(value+': actual cluster Selectize control present',false);return;}
  await field.scrollIntoViewIfNeeded();
  async function measure(state){
    const data=await field.evaluate((el,state)=>{
      const style=getComputedStyle(el),arrow=getComputedStyle(el,'::after'),placeholder=getComputedStyle(el.querySelector('input'),'::placeholder');
      let surface=el;while(surface&&getComputedStyle(surface).backgroundColor==='rgba(0, 0, 0, 0)')surface=surface.parentElement;
      const background=surface?getComputedStyle(surface).backgroundColor:'rgb(255, 255, 255)';
      const color=state==='open'?arrow.borderBottomColor:arrow.borderTopColor;
      const luminance=value=>{const rgb=value.match(/[\d.]+/g).slice(0,3).map(Number).map(x=>{x/=255;return x<=.04045?x/12.92:((x+.055)/1.055)**2.4;});return .2126*rgb[0]+.7152*rgb[1]+.0722*rgb[2];};
      const a=luminance(color),b=luminance(background);
      return {state,color,background,ratio:(Math.max(a,b)+.05)/(Math.min(a,b)+.05),after:{content:arrow.content,display:arrow.display,borderTopColor:arrow.borderTopColor,borderBottomColor:arrow.borderBottomColor,borderTopWidth:arrow.borderTopWidth,borderBottomWidth:arrow.borderBottomWidth},placeholder:{color:placeholder.color,opacity:placeholder.opacity},field:{color:style.color,background:style.backgroundColor},className:el.className};
    },state);
    selectizeProofs.push({theme:value,width,...data});
    check(value+': real cluster Selectize '+state+' arrow visible at least3:1',data.after.display!=='none'&&data.ratio>=3,JSON.stringify(data));
  }
  await measure('closed');
  await field.click();
  const opened=await field.evaluate(el=>el.classList.contains('dropdown-active'));
  check(value+': native cluster selector click opens existing options',opened);
  if(opened){await measure('open');const dest=path.join(OUT,value,String(width),'Slurm-select-open.png');fs.mkdirSync(path.dirname(dest),{recursive:true});await page.screenshot({path:dest,animations:'disabled'});await page.keyboard.press('Escape');await field.waitFor({state:'visible'});await page.waitForFunction(()=>!document.querySelector('#slurm_cluster_filter')?.selectize?.isOpen);}
}
async function proveChildTable(page, value, width) {
  const region=page.locator('.cops-job-children-wrap');
  check(value+': Fleet child table has named keyboard scroll region',await region.count()===1&&await region.getAttribute('tabindex')==='0'&&await region.getAttribute('role')==='region'&&await region.getAttribute('aria-labelledby')==='cops_job_children_title');
  if(!await region.count())return;
  const before=await region.evaluate(el=>({headers:[...el.querySelectorAll('th')].map(x=>x.textContent.trim()),rows:[...el.querySelectorAll('tbody tr')].map(tr=>[...tr.cells].map(td=>td.textContent.trim()))}));
  check(value+': Fleet all nine original child columns retained',JSON.stringify(before.headers)===JSON.stringify(['Started','Finished / Updated','User','Type','Target','Command','Status','Progress','Message']));
  await region.focus();await page.keyboard.press('Tab');await page.keyboard.press('Shift+Tab');
  const nativeFocus=await region.evaluate(el=>document.activeElement===el);check(value+': native Tab/ShiftTab returns to child table region',nativeFocus);
  for(let i=0;i<60;i++){if(await region.evaluate(el=>el.scrollLeft>=el.scrollWidth-el.clientWidth-2))break;await page.keyboard.press('ArrowRight');await page.waitForTimeout(25);}
  await page.waitForTimeout(250);
  const result=await region.evaluate(el=>{const r=el.getBoundingClientRect(),cell=el.querySelector('tbody tr td:last-child'),c=cell?.getBoundingClientRect();return {scrollLeft:el.scrollLeft,scrollWidth:el.scrollWidth,clientWidth:el.clientWidth,region:{left:r.left,right:r.right},messageCell:c?{left:c.left,right:c.right,text:cell.textContent}:null,rows:[...el.querySelectorAll('tbody tr')].map(tr=>[...tr.cells].map(td=>td.textContent.trim()))};});
  check(value+': native ArrowRight exposes full last Message cell',result.scrollLeft>0&&result.messageCell&&result.messageCell.left>=result.region.left-1&&result.messageCell.right<=result.region.right+1,JSON.stringify(result));
  check(value+': child table scrolling preserves every source cell',JSON.stringify(before.rows)===JSON.stringify(result.rows));
  childTableProofs.push({theme:value,width,before,after:result});await region.screenshot({path:path.join(OUT,value,String(width),'Jobs-fleet-last-columns.png'),animations:'disabled'});
}
async function capture(page, value, width, name) {
  const filename = path.join(value, String(width), slug(name));
  const dest = path.join(OUT, filename);
  fs.mkdirSync(path.dirname(dest), {recursive: true});
  if (name === 'Racks') await page.evaluate(() => {
    document.querySelectorAll('.cops-rack-view-wrap').forEach(el => { el.scrollLeft = 0; });
  });
  await page.waitForTimeout(150);
  const settled = await page.waitForFunction(() => {
    const root = document.querySelector('.modal.in') || document.querySelector('#cops-main .tab-content > .tab-pane.active') || document.body;
    const visible = el => el.getClientRects().length &&
      getComputedStyle(el).visibility !== 'hidden' &&
      !el.closest('.tab-pane:not(.active)');
    if ([...root.querySelectorAll('.shiny-bound-output.recalculating')].some(visible)) return false;
    // Paged tables can be empty while their first API request is pending,
    // without rendering the literal "Loading..." string checked below.
    // _copsTable lands on the inner .cops-admin-table-mount (CopsAdminTable)
    // or the wrap itself (CopsPagedTable) — probe both, then rows.
    if ([...root.querySelectorAll('.cops-asset-table-wrap')].filter(visible).some(el => {
      const mount = el._copsTable ? el : (el.querySelector('.cops-admin-table-mount') || el);
      const ctl = mount._copsTable || el._copsTable;
      if (ctl && ctl.loading) return true;
      if (!ctl && !el.querySelector('tbody tr') &&
          !el.querySelector('.cops-paged-empty')) return true;
      return false;
    })) return false;
    // Legacy DataTables: first ajax draw can leave a genuinely empty tbody
    // (not even a dataTables_empty row) on the first-visited combo.
    if ([...root.querySelectorAll('.dataTables_wrapper')].filter(visible).some(el =>
      !el.querySelector('tbody tr'))) return false;
    return !root.innerText.split('\n').some(line => /^Loading(?:\s.*)?(?:…|\.\.\.)$/.test(line.trim()));
  }, null, {timeout:30000}).then(() => true).catch(() => false);
  check(filename + ': data settled before capture', settled);
  if(name==='drawer-Topology'){await page.waitForFunction(()=>[...document.querySelectorAll('#cops_topology_main svg g[data-type=chassis] > title')].some(el=>el.textContent.trim()==='Dell Server 1 U chassis'),null,{timeout:30000});}
  const dom = await page.evaluate(() => {
    const root = document.querySelector('.modal.in') || document.querySelector('#cops-main .tab-content > .tab-pane.active') || document.body;
    const unique = array => [...new Set(array)].sort();
    const shown = el => !!(el.getClientRects().length && getComputedStyle(el).visibility !== 'hidden');
    const active = el => !el.closest('.tab-pane:not(.active)');
    const nodes = selector => [...root.querySelectorAll(selector)].filter(active);
    return {
      theme: document.documentElement.dataset.theme,
      renderedRackMode:document.querySelector('#rack_view .cops-rack-key-current')?.textContent.trim().toUpperCase()||null,
      topologySceneTitles:[...document.querySelectorAll('#cops_topology_main svg g[data-type=chassis]>title')].map(el=>el.textContent.trim()),
      activeDrawerTab: document.querySelector('.modal.in .nav li.active > a[data-value]')?.dataset.value || null,
      appearanceTokens: Object.fromEntries(['--cops-bg','--cops-surface','--cops-text','--cops-accent'].map(key => [key,getComputedStyle(document.documentElement).getPropertyValue(key).trim()])),
      text: root.innerText,
      readerPath:root.querySelector('.cops-doc-reader')?.dataset.docPath||null,
      shinyRenderErrors:[...root.querySelectorAll('.shiny-output-error')].filter(el=>el.getClientRects().length).map(el=>({id:el.id,text:el.textContent})),
      ids: unique([...root.querySelectorAll('[id]')].map(el => el.id).filter(id => !/^(?:DataTables_Table_|datatable_|table[0-9]|tab-|node_lazy_)/.test(id))),
      controls: unique(nodes('input,select,textarea,button,a[data-cops-input],[data-cops-input]').map(el => el.id || el.dataset.copsInput || el.getAttribute('name')).filter(Boolean)),
      headings: unique(nodes('th').map(el => el.textContent.trim()).filter(Boolean)),
      outputIds: unique(nodes('.shiny-bound-output').map(el => el.id).filter(id => !/^node_lazy_/.test(id))),
      cells: nodes('td').map(el => el.innerText.trim()).filter(Boolean),
      rackMetadata: [...root.querySelectorAll('.cops-slot[data-cops-value]')].map(el => ({node:el.dataset.copsValue, title:el.getAttribute('title'), data:Object.fromEntries([...el.attributes].filter(a => a.name.startsWith('data-')).map(a => [a.name,a.value]))})).sort((a,b) => a.node.localeCompare(b.node)),
      discoveredControls: [...root.querySelectorAll('input,select,textarea,button,a[data-value],[data-cops-input],a[download],a.shiny-download-link')].map(el => ({id:el.id, delegated:el.dataset.copsInput || '', tab:el.dataset.value || '', tag:el.tagName, type:el.type || '', context:el.closest('tr')?.getAttribute('data-asset')||el.closest('tr')?.getAttribute('data-job-id')||el.closest('tr')?.textContent.trim().replace(/\s+/g,' ').slice(0,250)||'', label:(el.labels?.[0]?.textContent || el.getAttribute('aria-label') || el.getAttribute('title') || el.textContent || '').trim().replace(/\s+/g,' '), disabled:!!el.disabled, visible:shown(el)})),
      tabs: unique([...root.querySelectorAll('a[data-value]')].map(el => el.dataset.value)),
      visibleLabels: unique([...root.querySelectorAll('label')].filter(shown).map(el => el.textContent.trim())),
      documentOverflow: document.documentElement.scrollWidth - document.documentElement.clientWidth,
      bodyOverflow: document.body.scrollWidth - document.body.clientWidth,
      overflowing: [...root.querySelectorAll('*')].filter(el => {
        const r = el.getBoundingClientRect();
        if (!shown(el) || r.right <= innerWidth + 1) return false;
        for (let p = el.parentElement; p; p = p.parentElement) if (/auto|scroll|hidden/.test(getComputedStyle(p).overflowX)) return false;
        return true;
      }).slice(0, 8).map(el => ({tag: el.tagName, id: el.id, cls: String(el.className).slice(0,100)}))
    };
  });
  dom.selectizeStyles=await page.locator('.selectize-input').evaluateAll(elements=>elements.filter(el=>el.getClientRects().length).map(el=>{const a=getComputedStyle(el,'::after'),s=getComputedStyle(el),i=el.querySelector('input'),p=i?getComputedStyle(i,'::placeholder'):null;return {control:el.closest('.selectize-control')?.previousElementSibling?.id||'',className:el.className,color:s.color,background:s.backgroundColor,arrow:{borderTopColor:a.borderTopColor,borderBottomColor:a.borderBottomColor,display:a.display,borderTopWidth:a.borderTopWidth,borderBottomWidth:a.borderBottomWidth},placeholder:p?{color:p.color,opacity:p.opacity}:null};}));
  dom.stableLines = [...new Set(dom.text.split('\n').map(stableText).filter(Boolean))];
  dom.stableCells = [...new Set(dom.cells.map(stableText))];
  for(const item of dom.discoveredControls) {
    const key = item.id || (item.delegated ? 'delegated:' + item.delegated + ':' + item.context : item.tab ? 'tab:' + item.tab : ['anonymous',item.tag,item.type,item.label,item.context].join(':'));
    const existing = controlCoverage.get(key) || {...item, surfaces:[]};
    existing.surfaces.push(filename);
    controlCoverage.set(key,existing);
  }
  const rich=await page.evaluate(()=>{const root=document.querySelector('.modal.in')||document.querySelector('#cops-main .tab-content>.tab-pane.active')||document.body;const visible=el=>!!el.getClientRects().length&&getComputedStyle(el).visibility!=='hidden'&&!el.closest('.tab-pane:not(.active)');return {fields:[...root.querySelectorAll('label,dt,dd,[title],[aria-label],input,select,textarea')].filter(visible).map(el=>({tag:el.tagName,id:el.id,for:el.htmlFor||'',text:el.textContent.trim(),value:'value'in el?el.value:null,title:el.getAttribute('title'),aria:el.getAttribute('aria-label'),checked:'checked'in el?el.checked:null,options:el.tagName==='SELECT'?[...el.options].map(x=>({text:x.text,value:x.value,selected:x.selected})):null})),tables:[...root.querySelectorAll('table')].filter(visible).map(el=>({id:el.id,headers:[...el.querySelectorAll('thead th')].map(x=>x.textContent.trim()),rows:[...el.querySelectorAll('tbody tr')].map(tr=>[...tr.cells].map(td=>td.textContent.trim()))})),svg:[...root.querySelectorAll('svg')].filter(visible).map(el=>({viewBox:el.getAttribute('viewBox'),title:el.querySelector('title')?.textContent,labels:[...el.querySelectorAll('text,title')].map(x=>x.textContent),metadata:[...el.querySelectorAll('[data-component],[data-node],[data-value]')].map(x=>Object.fromEntries([...x.attributes].filter(a=>a.name.startsWith('data-')).map(a=>[a.name,a.value])))})),computed:[...root.querySelectorAll('h1,h2,h3,.cops-ds-card,.cops-ds-kpi,table,button,input,select,.cops-slot')].filter(visible).slice(0,100).map(el=>{const s=getComputedStyle(el),r=el.getBoundingClientRect();return {tag:el.tagName,id:el.id,class:el.className,text:el.textContent.trim().slice(0,200),color:s.color,background:s.backgroundColor,border:s.borderColor,fontSize:s.fontSize,fontFamily:s.fontFamily,radius:s.borderRadius,width:r.width,height:r.height};})};});Object.assign(dom,rich);computedCaptures.push({surface:filename,styles:rich.computed});
  fs.writeFileSync(dest + '.json', JSON.stringify(dom, null, 2));
  await page.screenshot({path: dest + '.png', animations: 'disabled', timeout: 30000});
  if(!isBaseline&&pages.includes(name)){const height=await page.evaluate(()=>Math.max(document.body.scrollHeight,document.documentElement.scrollHeight));if(height<=16000){await page.screenshot({path:dest+'-full.png',fullPage:true,animations:'disabled',timeout:30000});captures.push({name:name+'-full',theme:value,width,screenshot:filename+'-full.png',kind:'additional-full-page',documentHeight:height});}else{const prior=await page.evaluate(()=>({x:scrollX,y:scrollY}));await page.evaluate(()=>scrollTo(0,document.documentElement.scrollHeight));await page.screenshot({path:dest+'-bottom.png',animations:'disabled'});captures.push({name:name+'-bottom',theme:value,width,screenshot:filename+'-bottom.png',kind:'additional-bottom',documentHeight:height});await page.evaluate(p=>scrollTo(p.x,p.y),prior);}const table=page.locator('.cops-table-wrap,.dataTables_scrollBody').filter({has:page.locator('table')});for(const item of await table.all()){if(!await item.isVisible()||!await item.evaluate(el=>el.scrollWidth>el.clientWidth+1))continue;const old=await item.evaluate(el=>el.scrollLeft);await item.evaluate(el=>el.scrollLeft=el.scrollWidth);await item.screenshot({path:dest+'-last-columns.png',animations:'disabled'});await item.evaluate((el,x)=>el.scrollLeft=x,old);captures.push({name:name+'-last-columns',theme:value,width,screenshot:filename+'-last-columns.png',kind:'additional-internal-table-edge'});break;}}
  captures.push({name, theme: value, width, screenshot: filename + '.png', dom: filename + '.json'});
  check(filename+': no Shiny rendered errors',(dom.shinyRenderErrors||[]).length===0,JSON.stringify(dom.shinyRenderErrors));
  check(filename + ': populated workspace', dom.text.trim().length > 15, dom.text.length + ' characters');
  check(filename + ': no document overflow', dom.documentOverflow <= 1 && dom.bodyOverflow <= 1, JSON.stringify({document: dom.documentOverflow, body: dom.bodyOverflow, sources: dom.overflowing}));
  if (!isBaseline) {
    const previous = path.join(baseline, filename + '.json');
    for (let attempt=0; attempt<60 && !fs.existsSync(previous); attempt++) await page.waitForTimeout(500);
    if (fs.existsSync(previous)) {
      const before = JSON.parse(fs.readFileSync(previous));
      for (const key of ['controls', 'headings', 'outputIds', 'tabs', 'visibleLabels']) {
        const missing = before[key].filter(item => !dom[key].includes(item));
        check(filename + ': preserves ' + key, !missing.length, missing.join(', '));
      }
      for(const key of ['stableLines','stableCells']) {
        if (!before[key]) { check(filename + ': baseline has ' + key,false); continue; }
        // Baseline literals were captured under the normalization set of
        // THEIR run — re-normalize both sides with the CURRENT rules, same
        // as the fields/tables/svg path below, or stale-baseline raw text
        // can never re-match normalized tokens.
        const beforeN = before[key].map(stableText);
        const missing = beforeN.filter(item => !dom[key].includes(item));
        check(filename + ': preserves ' + key, !missing.length, JSON.stringify(missing));
      }
      const normalized=value=>typeof value==='string'?stableText(value):Array.isArray(value)?value.map(normalized):value&&typeof value==='object'?Object.fromEntries(Object.entries(value).map(([k,v])=>[k,normalized(v)])):value;
      for(const key of ['fields','tables','svg']){const beforeItems=(before[key]||[]).map(normalized),afterItems=(dom[key]||[]).map(normalized);const missing=beforeItems.filter(item=>!afterItems.some(other=>JSON.stringify(other)===JSON.stringify(item)));check(filename+': preserves exact '+key+' values/units/metadata',missing.length===0,JSON.stringify(missing));}
      const metadata = rows => (rows || []).map(row => ({...row,title:stableText(row.title || '')}));
      check(filename + ': exact rack slot metadata except collected timestamp', JSON.stringify(metadata(before.rackMetadata)) === JSON.stringify(metadata(dom.rackMetadata)));
    } else check(filename + ': baseline available', false, previous);
  }
}

async function closeModal(page){await page.keyboard.press('Escape');if(await page.locator('.modal.in').count())await page.locator('.modal.in [data-dismiss="modal"]').first().click();await page.waitForSelector('.modal.in',{state:'detached',timeout:12000});}
async function selectAdmin(page,key){
  const direct=page.locator('.cops-admin-nav a[data-admin-section='+JSON.stringify(key)+']');
  if(await direct.isVisible())await direct.click();else{const panel=page.locator('.cops-admin-nav-drawer');if(await panel.getAttribute('open')===null)await page.locator('.cops-admin-nav-toggle').click();await panel.locator('a[data-admin-section='+JSON.stringify(key)+']').click();}
}
async function nestedVisible(page,theme,width,name,ancestors=new Set(),depth=0){
 if(depth>3)return;
 const groups=await page.locator('#cops-main .tab-content>.tab-pane.active .nav[id]').evaluateAll(els=>els.filter(el=>el.getClientRects().length&&!el.closest('.tab-pane:not(.active)')).map(el=>({id:el.id,values:[...el.querySelectorAll(':scope>li>a[data-value]')].filter(a=>a.getClientRects().length).map(a=>a.dataset.value)})));
 for(const group of groups){
  if(ancestors.has(group.id))continue;
  // Admin routes already drive the mirrored legacy Agent/Notification
  // navigation. Traverse genuine child views within the intended section,
  // not cross-section legacy routes that can remount their parent.
  if(name.startsWith('Config-')&&!['cfg_inventory_asset_tabs','rule_section'].includes(group.id))continue;
  for(const value of group.values){
   const selector='#'+group.id.replace(/([.:])/g,'\\$1');const link=page.locator(selector+'>li>a[data-value='+JSON.stringify(value)+']');
   if(!await link.isVisible())continue;
   await link.scrollIntoViewIfNeeded();await link.click();await page.waitForFunction(({id,value})=>[...document.getElementById(id).querySelectorAll(':scope>li.active>a[data-value]')].some(el=>el.dataset.value===value),{id:group.id,value});
   await page.waitForTimeout(500);const state=name+'-'+group.id+'-'+value;discoveredNested.push({theme,width,root:name,group:group.id,value});driven('tab:'+group.id+':'+value,'native nested tab click');await capture(page,theme,width,state);
   await nestedVisible(page,theme,width,state,new Set([...ancestors,group.id]),depth+1);
  }
 }
}
async function additionalScreens(page,theme,width){
 if(pages.includes('Racks')){
  await nav(page,'Racks');for(const mode of ['overview','slurm','health','power_state','temperature','power','cpu','gpu']){await page.locator('#mode_'+mode).click();await page.waitForFunction(expected=>document.querySelector('#rack_view .cops-rack-key-current')?.textContent.trim().toUpperCase()===expected&&!document.getElementById('rack_view')?.classList.contains('recalculating'),rackModeHeadings[mode],{timeout:30000});await capture(page,theme,width,'Racks-mode-'+mode);}await page.locator('#mode_overview').click();
  if(modeOnly)return;
  const rail=page.locator('[data-cops-input="rack_pdu_slot_click"][data-cops-value="KH03|1"]').first();if(await rail.count()){await rail.click();await page.waitForSelector('.modal.in .cops-pdu-head');const tabs=await page.locator('.modal.in .nav a[data-value]').evaluateAll(els=>els.map(el=>el.dataset.value));for(const tab of tabs){await page.locator('.modal.in .nav a[data-value='+JSON.stringify(tab)+']').click();await page.waitForTimeout(300);await capture(page,theme,width,'PDU-'+tab);}await closeModal(page);}
 }
 if(pages.includes('Documentation')){
  await nav(page,'Documentation');await page.waitForSelector('[data-doc-id]');const articles=await page.locator('#docs_navigation [data-doc-id]').evaluateAll(els=>[...new Set(els.map(el=>el.dataset.docId))]);
  for(const article of articles){const link=page.locator('#docs_navigation [data-doc-id='+JSON.stringify(article)+']');await link.scrollIntoViewIfNeeded();await link.click();const source=fs.readFileSync(path.join(process.env.COPS_APP_DIR,'R/docs_ui.R'),'utf8');const map=new Map([...source.matchAll(/list\(id\s*=\s*"([^"]+)"[\s\S]*?path\s*=\s*"([^"]+)"/g)].map(match=>[match[1],match[2]]));const expected=map.get(article);if(!expected)throw Error('No canonical path for '+article);await page.waitForFunction(expected=>document.querySelector('#docs_reader .cops-doc-reader')?.dataset.docPath===expected,expected,{timeout:90000});await capture(page,theme,width,'Documentation-'+article);}
  await page.locator('#docs_search').fill('agent');await page.locator('#docs_search').press('Tab');await page.waitForFunction(total=>{const n=document.querySelectorAll('#docs_navigation [data-doc-id]').length;return n>0&&n<total;},articles.length);await capture(page,theme,width,'Documentation-search-agent');await page.locator('.cops-doc-search-clear').click();await page.waitForFunction(total=>document.querySelectorAll('#docs_navigation [data-doc-id]').length===total,articles.length);
 }
 if(pages.includes('Jobs')){
  await nav(page,'Jobs');await page.waitForSelector('tr[data-job-id]');for(const id of ['job-sel-1','job-fleet-1','job-fetch-1']){await page.locator('#jobs_search').fill(id);await page.locator('#jobs_search').press('Tab');await page.keyboard.press('Escape');const row=page.locator('tr[data-job-id='+JSON.stringify(id)+']');await row.waitFor({timeout:12000}).catch(()=>{});if(!await row.count()){check(theme+'/'+width+' Jobs representative '+id+' present',false);continue;}await row.click();await page.waitForTimeout(450);await capture(page,theme,width,'Jobs-detail-'+id);if(!isBaseline&&width===390&&id==='job-fleet-1')await proveChildTable(page,theme,width);}await page.locator('#jobs_search').fill('');await page.locator('#jobs_search').press('Tab');await page.keyboard.press('Escape');
 }
 if(pages.includes('VMs')){
  await nav(page,'VMs');await page.waitForSelector('.cops-vm-card');check(theme+'/'+width+' populated VM host and standalone evidence',(await page.locator('.cops-vm-kanban').innerText()).includes('Standalone'));
  await page.locator('.cops-vm-card').filter({hasText:'vm-mcp01'}).click();await page.waitForSelector('.modal.in #node_tabs');await page.locator('#node_tabs a[data-value="Agent"]').click();await page.waitForTimeout(450);await capture(page,theme,width,'VM-guest-Agent');await closeModal(page);
  await nav(page,'Network Topology');await page.locator('#network_tabs a[data-value="Topology"]').click();await page.waitForSelector('#cops-net-flow-frame');
  const subnet=page.locator('.cops-net-flow-subnet[data-cidr="198.18.10.0/24"]');if(await subnet.count()){const toggle=subnet.locator('.cops-net-flow-toggle');if(await toggle.getAttribute('aria-expanded')!=='true')await toggle.click();const group=subnet.locator('.cops-net-flow-hardware-group[data-hardware="MANAGEMENT"]').first();await group.waitFor();if(!await group.evaluate(el=>el.open))await group.locator(':scope>summary').click();for(const details of await group.locator('details').all())if(!await details.evaluate(el=>el.open))await details.locator(':scope>summary').click();const host=group.locator('.cops-net-flow-node').filter({hasText:'hv-mcp01'});await host.click();await page.waitForSelector('.modal.in #node_tabs');await page.locator('#node_tabs a[data-value="Virtual Machines"]').click();await page.waitForSelector('#node_vms_body');if(await page.locator('#vms_load').isVisible())await page.locator('#vms_load').click();await page.waitForFunction(()=>document.getElementById('node_vms_body')?.innerText.includes('vm-no-agent'));await capture(page,theme,width,'VM-host-Virtual-Machines');await closeModal(page);}
 }
}

async function nested(page, value, width) {
  for (const surface of ['Workloads', 'Network Topology'].filter(surface => pages.includes(surface))) {
    await nav(page, surface);
    const tabs = await page.locator('#cops-main .tab-content > .tab-pane.active .nav a[data-value]').evaluateAll(els => els.map(el => el.dataset.value));
    for (const tab of [...new Set(tabs)]) {
      await page.locator('#cops-main .tab-content > .tab-pane.active .nav a[data-value=' + JSON.stringify(tab) + ']').first().click();
      await page.waitForFunction(tab => [...document.querySelectorAll('#cops-main .tab-content > .tab-pane.active .nav li.active > a[data-value]')].some(el => el.dataset.value === tab),tab);
      driven('tab:' + tab,'real nested tab click: ' + surface);
      await page.waitForTimeout(500);
      await capture(page, value, width, surface + '-' + tab);
      const parentGroup=await page.locator('#cops-main .tab-content > .tab-pane.active .nav a[data-value='+JSON.stringify(tab)+']').first().evaluate(el=>el.closest('ul').id);await nestedVisible(page,value,width,surface+'-'+tab,new Set([parentGroup]));
    }
  }
  if (!pages.includes('Config')) return;
  await nav(page, 'Config');
  const sections = await page.locator('.cops-admin-nav [data-admin-section]').evaluateAll(els => els.map(el => el.dataset.adminSection));
  for (const section of sections) {
    // Lazy existing panels can stage defaults as draft edits. Clear only
    // the fixture's unsaved client draft before moving; no config is saved.
    const count = await page.evaluate(() => window.CopsPending ? window.CopsPending.count() : 0);
    if (count) {
      console.log('INFO fixture draft reset before ' + section + ': ' + count);
      await page.evaluate(() => window.CopsPending.clear());
    }
    await selectAdmin(page,section);
    driven('admin:' + section,'real admin section click; mount checked separately');
    const mounted = await page.waitForSelector('.cops-admin-section[data-admin-section=' + JSON.stringify(section) + ']', {timeout: 20000}).then(() => true).catch(() => false);
    check('Config-' + section + ': admin section mounts', mounted);
    if (!mounted) continue;
    if(['appearance-status','appearance-profiles','appearance-metrics'].includes(section))await page.waitForSelector('#cfg_color_scheme input[id^=cfg_color_]',{timeout:30000});
    await page.waitForTimeout(400);
    await capture(page, value, width, 'Config-' + section);
    await nestedVisible(page,value,width,'Config-'+section);
    if(section==='comms-rules'&&await page.locator('#rule_create').isVisible()){await page.locator('#rule_create').click();await page.waitForSelector('.modal.in');await capture(page,value,width,'modal-rule-editor');await closeModal(page);}
  }
}
(async () => {
  fs.mkdirSync(OUT, {recursive:true});
  const cache = path.join(__dirname,'results','mission-control-preview-assets');
  const asset = JSON.parse(fs.readFileSync(path.join(cache,'manifest.json'),'utf8'));
  const assetBytes = fs.readFileSync(path.join(cache,asset.file));
  if(crypto.createHash('sha256').update(assetBytes).digest('hex')!==asset.sha256)throw Error('Source public preview asset checksum mismatch');
  const fixturePort=Number(process.env.COPS_AGENT_PORT);if(!fixturePort||fixturePort===3835)throw Error('Dedicated ephemeral agent port required');
  fixtureServer=http.createServer((req,res)=>{fixtureRequests.push({method:req.method,url:req.url});res.setHeader('Content-Type','application/json');if(req.method!=='GET'){res.writeHead(405);res.end(JSON.stringify({ok:false,error:'read-only fixture'}));return;}res.end(JSON.stringify(req.url==='/api/v1/vms'?{ok:true,data:vmList}:{ok:true,node:'hv-mcp01',collected_at:new Date().toISOString(),cpu:{utilization_pct:12},memory:{used_pct:25}}));});
  await new Promise(resolve=>fixtureServer.listen(fixturePort,'127.0.0.1',resolve));
  const seeded=spawnSync('Rscript',['--vanilla','tests/ui/mission-control-virtualization-seed.R',WORK],{encoding:'utf8',env:process.env});console.log(seeded.stdout);if(seeded.status!==0)throw Error('Fixture enrichment failed: '+seeded.stderr);
  const browser = await chromium.launch({executablePath: process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser', args:['--no-sandbox', '--disable-dev-shm-usage', '--disable-site-isolation-trials']});
  async function observedContext(options={}) {
    const context=await browser.newContext(options);

    context.on('requestfailed',request=>failedRequests.push({url:request.url(),error:request.failure()?.errorText}));
    await context.route(asset.url,route=>route.fulfill({status:200,contentType:'image/png',body:assetBytes}));
    context.on('response',response=>{if(response.request().method()==='GET'&&response.url().includes('/api/v1/'))pendingReads.push(response.text().then(body=>{apiReads.push({url:response.url().replace(BASE,'<fixture-origin>'),status:response.status(),body});}).catch(error=>apiReads.push({url:response.url(),error:error.message})));});
    return context;
  }
  const mainContext=await observedContext();
  await configureContext(mainContext,errors,'complete-baseline',{token:TOKEN,appearance:'light'});
  await mainContext.tracing.start({screenshots:true,snapshots:false});
  const page = await mainContext.newPage();
  page.setDefaultTimeout(20000);
  page.on('dialog',async dialog=>{if(dialog.type()==='confirm'&&/unsaved staged change/i.test(dialog.message()))await dialog.accept();else await dialog.dismiss();});
  try {
    await page.goto(BASE, {waitUntil:'domcontentloaded'});
    await ready(page);
    for (const width of widths) {
      await page.setViewportSize({width, height: width === 1920 ? 1080 : width === 390 ? 844 : width === 768 ? 1024 : 900});
      let lightDataColors = null;
      for (const value of themes) {
        await theme(page, value);
        for (const surface of pages) {
          await nav(page, surface);
          if(!modeOnly)await capture(page, value, width, surface);
          if(!isBaseline&&surface==='Slurm'&&width===widths[0])await proveSelectize(page,value,width);
          if (surface === 'Racks'&&!modeOnly) {
            const dataColors = await page.locator('.cops-slot[data-cops-value]').evaluateAll(elements => elements.map(el => ({node:el.dataset.copsValue, style:el.getAttribute('style')})).sort((a,b) => a.node.localeCompare(b.node)));
            if (value === 'light') lightDataColors = dataColors;
            else check(width + ': appearance toggle preserves R-generated rack data colors', dataColors.length > 0 && JSON.stringify(dataColors) === JSON.stringify(lightDataColors), dataColors.length + ' slots');
          }
        }
        try{await nested(page, value, width);}catch(error){check(value+'/'+width+' nested traversal completes',false,error.stack);if(await page.locator('.modal.in').count())await closeModal(page);}
        try{await additionalScreens(page,value,width);}catch(error){check(value+'/'+width+' additional captures complete',false,error.stack);if(await page.locator('.modal.in').count())await closeModal(page);}
        if (!pages.includes('Racks')||modeOnly) continue;
        await nav(page, 'Racks');
        const slot = page.locator('.cops-slot[data-cops-value="node341"]').first();
        if (await slot.count()) {
          await slot.click();
          driven('delegated:node_click','real rack node341 slot click; drawer mounted');
          await page.waitForSelector('.modal.in .cops-node-hero, .modal.in .cops-drawer-head, .modal.in .cops-ds-drawer-head', {timeout:30000});
          await page.locator('.modal.in .nav a[data-value="Overview"]').first().click();
          await page.waitForSelector('.modal.in .nav li.active > a[data-value="Overview"]');
          driven('tab:Overview','explicit real Overview tab click before each Overview-named capture');
          await capture(page, value, width, 'drawer-Overview');
          {
            const tabs = await page.locator('.modal.in .nav a[data-value]').evaluateAll(els => els.map(el => el.dataset.value));
            // Overview was explicitly selected and captured above. Avoid
            // overwriting that evidence path on the all-tab traversal.
            for (const tab of tabs.filter(value => value !== 'Overview')) {
              await page.locator('.modal.in .nav a[data-value=' + JSON.stringify(tab) + ']').first().click();
              driven('tab:' + tab,'real node drawer tab click');
              await page.waitForTimeout(450);
              await capture(page, value, width, 'drawer-' + tab);
            }
          }
          await page.keyboard.press('Escape');
          if (await page.locator('.modal.in').count()) await page.locator('.modal.in [data-dismiss="modal"]').first().click();
          check(value + '/' + width + ': drawer dismisses', !(await page.locator('.modal.in').count()));
        } else check(value + '/' + width + ': node drawer trigger exists', false);
      }
    }
    if ((!process.env.COPS_MCP_SURFACES || pages.includes('Jobs')) && !process.env.COPS_MCP_LOGIN_ONLY) {
    await page.setViewportSize({width:1440,height:900});
    await theme(page,'dark');
    await page.reload({waitUntil:'domcontentloaded'});
    await ready(page);
    check('dark preference restored after reload', await page.getAttribute('html','data-theme') === 'dark');
    await page.goto(BASE + '/?tab=Jobs', {waitUntil:'domcontentloaded'});
    await ready(page);
    await page.waitForTimeout(700);
    check('Jobs deep link restores selection', await page.locator('#main_nav li.active a').getAttribute('data-value') === 'Jobs');
    await page.keyboard.press('Tab');
    check('keyboard focus reaches interactive control', await page.evaluate(() => document.activeElement !== document.body));
    await page.evaluate(() => document.documentElement.style.zoom = '1.25');
    await capture(page, await page.getAttribute('html','data-theme'), 1440, 'Jobs-zoom125');
    }
    // Unauthenticated login is a separate context; never logout the fixture token.
    for (const value of modeOnly?[]:themes) {
      const loginContext = await observedContext({viewport:{width:1440,height:900}});
      await configureContext(loginContext,errors,'login/'+value,{token:'',appearance:value});
      const login = await loginContext.newPage();
      await login.goto(BASE, {waitUntil:'domcontentloaded'});
      await login.waitForSelector('#cops_login_username, .cops-login-overlay', {timeout:45000});
      check(value + ': actual unauthenticated login form rendered', await login.locator('#cops_login_username').count() > 0);
      if (!isBaseline) check(value + ': login respects saved appearance', await login.getAttribute('html','data-theme') === value);
      if (!isBaseline) {
        const background = await login.locator('.cops-login-overlay').evaluate(el => getComputedStyle(el).backgroundColor);
        check(value + ': actual login canvas uses Mission Control background', background === (value === 'dark' ? 'rgb(11, 16, 23)' : 'rgb(243, 247, 251)'), background);
      }
      for (const width of widths) {
        await login.setViewportSize({width,height:width===1920?1080:width===390?844:width===768?1024:900});
        await capture(login,value,width,'Login');
      }
      await loginContext.close();
    }
  } catch(error) {
    check('driver completes', false, error.stack);
  } finally {
    check('zero browser console/page errors', errors.length === 0, JSON.stringify(errors));
    check('zero failed resource requests',failedRequests.length===0,JSON.stringify(failedRequests));
    fs.writeFileSync(path.join(OUT,'results.json'),JSON.stringify({phase, results, captures, errors, failedRequests, assetReplay:{url:asset.url,sha256:asset.sha256,siteIsolation:'Disabled only in sealed fixture for exact opaque-frame public PNG replay; production/default browser isolation not verified.'}, unverified:['production/live workflows','exhaustive role combinations','fixture-absent conditional data states','all action semantics: see existing full fixture driver']},null,2));
    fs.writeFileSync(path.join(OUT,'control-coverage.json'),JSON.stringify({normalizations:normalizations.map(item => ({name:item.name,regex:String(item.pattern),replacement:item.replace})), drivenControls:Object.fromEntries(drivenControls), controls:[...controlCoverage].map(([key,item]) => ({key,...item,surfaces:[...new Set(item.surfaces)],driven:drivenControls.has(key),evidence:drivenControls.get(key) || 'NOT VERIFIED: discovered in DOM; semantics not exercised by screenshot sweep'}))},null,2));
    await Promise.allSettled(pendingReads);
    fs.writeFileSync(path.join(OUT,'api-reads.json'),JSON.stringify(apiReads,null,2));
    fs.writeFileSync(path.join(OUT,'computed-styles.json'),JSON.stringify(computedCaptures,null,2));
    fs.writeFileSync(path.join(OUT,'selectize-proof.json'),JSON.stringify(selectizeProofs,null,2));
    fs.writeFileSync(path.join(OUT,'child-table-proof.json'),JSON.stringify(childTableProofs,null,2));
    fs.writeFileSync(path.join(OUT,'nested-discovery.json'),JSON.stringify(discoveredNested,null,2));
    await mainContext.tracing.stop({path:path.join(OUT,'workflow.zip')}).catch(()=>{});
    await browser.close();
    if(fixtureServer)await new Promise(resolve=>fixtureServer.close(resolve));
    const failed = results.filter(result => !result.ok).length;
    console.log('Mission Control ' + phase + ': ' + (results.length-failed) + '/' + results.length + ' passed; ' + captures.length + ' captures; ' + errors.length + ' browser errors');
    process.exitCode = failed ? 1 : 0;
  }
})();
