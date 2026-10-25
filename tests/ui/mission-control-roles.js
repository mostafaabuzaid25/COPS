// Run only through bin/cops-ui-verify --driver mission-control-roles.js.
// Uses real COPS session/capability checks with isolated fixture CAS sessions;
// no live SSO exchange, infrastructure change, or operational write is tested.
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const { chromium } = require('playwright');
const BASE = process.argv[2], WORK = process.argv[5];
const OUT = path.join(process.argv[4], 'mission-control-roles');
if (!WORK || !WORK.startsWith('/tmp/cops-ui-verify.') || process.env.COPS_DEV_INSTANCE !== '1') throw new Error('Roles driver requires isolated fixture harness');
fs.mkdirSync(OUT, { recursive: true });
const seed = spawnSync('Rscript', ['--vanilla', 'tests/ui/mission-control-role-seed.R', WORK], { encoding: 'utf8', timeout: 60000 });
const sessionLine = (seed.stdout || '').split('\n').find(line => line.startsWith('ROLE_SESSIONS='));
if (seed.status !== 0 || !sessionLine) throw new Error('Role fixture setup failed: ' + seed.stderr);
const sessions = JSON.parse(sessionLine.slice('ROLE_SESSIONS='.length));
const results = [], errors = [], captures = [], legacyResults = [], workloadEvidence = [];
function check(name, ok, detail = '') {
  results.push({ name, ok: !!ok, detail });
  console.log((ok ? 'PASS ' : 'FAIL ') + name + (detail ? ' — ' + detail : ''));
}
async function nav(page, name) {
  const link = page.locator('#main_nav a[data-value=' + JSON.stringify(name) + ']').first();
  if (await page.locator('.cops-nav-toggle').isVisible()) {
    const menu = page.locator('.cops-nav-menu');
    if (!(await menu.getAttribute('open'))) await page.locator('.cops-nav-toggle').click();
    await page.locator('.cops-nav-menu-list [data-nav-value=' + JSON.stringify(name) + ']').click();
  } else {
    await link.scrollIntoViewIfNeeded();
    await link.click();
  }
  await page.waitForFunction(value => document.querySelector('#main_nav li.active a')?.dataset.value === value, name);
  await page.waitForTimeout(1500);
}
async function capture(page, role, appearance, width, screen) {
  const filename = [role, appearance, width, screen].join('-');
  const dom = await page.evaluate(() => {
    const pane = document.querySelector('#cops-main .tab-pane.active') || document.body;
    return { text: pane.innerText, fields: [...pane.querySelectorAll('th')].map(el => el.textContent.trim()),
      controls: [...pane.querySelectorAll('button,input,select')].map(el => ({ id:el.id, disabled:el.disabled })),
      overflow: document.documentElement.scrollWidth - document.documentElement.clientWidth,
      theme: document.documentElement.dataset.theme };
  });
  fs.writeFileSync(path.join(OUT, filename + '.json'), JSON.stringify(dom, null, 2));
  await page.screenshot({ path:path.join(OUT, filename + '.png'), animations:'disabled' });
  captures.push(filename);
  check(filename + ' no page overflow', dom.overflow <= 1, String(dom.overflow));
  return dom;
}
async function verifyWorkloads(page, context, principal, appearance) {
  const prefix = 'workload '+principal.role+'/'+appearance;
  const allowed = principal.role !== 'viewer', revealed = principal.role === 'root';
  const headers = {'X-COPS-Session':principal.token};
  const api = {};
  for (const endpoint of ['overview','users?limit=25','processes?limit=25']) {
    const response = await context.request.get(new URL('api/v1/workloads/'+endpoint,BASE.endsWith('/')?BASE:BASE+'/').href,{headers});
    const body = await response.json();api[endpoint.split('?')[0]]=body;
    check(prefix+' GET '+endpoint+' existing permission',response.status()===(allowed?200:403),'HTTP '+response.status());
    if(!allowed)check(prefix+' GET '+endpoint+' denies identity payload',body.ok===false&&!body.data);
    else check(prefix+' GET '+endpoint+' reveal flag follows existing grant',body.ok===true&&body.data.reveal===revealed);
  }
  await nav(page,'Workloads');
  if(!allowed) {
    const denied=await page.locator('#workload_body').innerText();
    check(prefix+' default viewer sees honest denied workspace',denied.includes('You do not have permission to view the Users & Workloads workspace.')&&await page.locator('#workloads-workload_proc_table').count()===0,denied);
    check(prefix+' denied DOM contains no seeded identities',!/\b(alice|bob|carol)\b/i.test(denied));
    await capture(page,principal.role,appearance,1440,'workload-denied');
    await page.setViewportSize({width:390,height:844});await capture(page,principal.role,appearance,390,'workload-denied');
    workloadEvidence.push({role:principal.role,appearance,allowed,revealed,api,denied});
    return;
  }
  const expectedUsers=revealed?['alice','bob','carol']:['uid:1005','uid:1006','uid:1007'];
  const expectedProcesses=revealed?['alice','bob','carol','root']:['uid:0','uid:1005','uid:1006','uid:1007'];
  const users=api.users.data.users,processes=api.processes.data.processes;
  check(prefix+' API Active Users identity contract',JSON.stringify(users.map(row=>row.user).sort())===JSON.stringify(expectedUsers.slice().sort()),JSON.stringify(users.map(row=>row.user)));
  check(prefix+' API Processes identity contract',JSON.stringify(processes.map(row=>row.user).sort())===JSON.stringify(expectedProcesses.slice().sort()),JSON.stringify(processes.map(row=>row.user)));
  check(prefix+' API source PID/CPU/RSS/command survive identity policy',processes.some(row=>row.pid===4242&&row.comm==='ollama'&&row.cpu_pct===250&&row.rss_bytes===8589934592&&row.uid===1005));
  if(!revealed)check(prefix+' restricted API bodies contain no source usernames',!/\b(alice|bob|carol)\b/i.test(JSON.stringify(api)));
  await page.locator('.cops-workload a[data-value="users"]').click();
  await page.waitForFunction(()=>document.querySelectorAll('#workloads-workload_users_table tbody tr td:first-child').length===3,null,{timeout:30000});
  const userCells=await page.locator('#workloads-workload_users_table tbody tr td:first-child').allTextContents();
  check(prefix+' Active Users DOM exactly matches authorized API identities',JSON.stringify(userCells.map(x=>x.trim()).sort())===JSON.stringify(expectedUsers.slice().sort()),JSON.stringify(userCells));
  const lock=await page.locator('#workloads-workload_users_body .cops-workload-lock').count();
  check(prefix+' username masking notice follows reveal permission',lock===(revealed?0:1));
  await capture(page,principal.role,appearance,1440,'workload-users');
  await page.locator('.cops-workload a[data-value="processes"]').click();
  await page.waitForFunction(()=>document.querySelectorAll('#workloads-workload_proc_table tbody tr td:first-child').length===4,null,{timeout:30000});
  const processRows=await page.locator('#workloads-workload_proc_table tbody tr').evaluateAll(rows=>rows.map(row=>[...row.querySelectorAll('td')].map(cell=>cell.textContent.trim())));
  const fields=await page.locator('#workloads-workload_proc_table th').allTextContents();
  check(prefix+' process DOM preserves all existing source columns',['User','Node','PID','Command','CPU %','RSS','Runtime','Class','Workload','Policy'].every(name=>fields.map(x=>x.trim()).includes(name)),fields.join(' | '));
  check(prefix+' Processes DOM exactly matches authorized API identities',JSON.stringify(processRows.map(row=>row[0]).sort())===JSON.stringify(expectedProcesses.slice().sort()),JSON.stringify(processRows.map(row=>row[0])));
  check(prefix+' process row source values remain unchanged',processRows.some(row=>row[1]==='login01'&&row[2]==='4242'&&row[3]==='ollama'&&row[4]==='250%'&&row[5]==='8.0 GiB'&&row[7].includes('Possible AI workload')));
  if(!revealed)check(prefix+' process DOM contains no source usernames',!/\b(alice|bob|carol)\b/i.test(await page.locator('#workloads-workload_proc_table').evaluate(el=>el.outerHTML)));
  await page.locator('#workloads-workload_proc_table button[data-cops-value="login01:4242"]').click();
  await page.waitForFunction(()=>document.getElementById('workloads-workload_proc_detail')?.textContent.includes('Process 4242 on login01'),null,{timeout:15000});
  const detail=await page.locator('#workloads-workload_proc_detail').textContent();
  check(prefix+' read-only process detail follows the same identity grant',detail.includes((revealed?'alice':'uid:1005')+' (uid 1005)')&&detail.includes('250 % CPU, 8.0 GiB RSS'),detail.trim());
  if(!revealed)check(prefix+' detail contains no source usernames',!/\b(alice|bob|carol)\b/i.test(detail));
  await capture(page,principal.role,appearance,1440,'workload-processes');
  await page.setViewportSize({width:390,height:844});await capture(page,principal.role,appearance,390,'workload-processes');
  workloadEvidence.push({role:principal.role,appearance,allowed,revealed,api,userCells,processRows,detail});
}
(async () => {
  let browser;
  try {
    browser = await chromium.launch({ executablePath:process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser', headless:true, args:['--no-sandbox'] });
    for (const principal of sessions.filter(principal => principal.role !== "root")) {
      for (const appearance of ['light', 'dark']) {
        const legacyStart = results.length;
        const prefix = principal.role + '/' + appearance;
        const context = await browser.newContext({ viewport:{width:1440,height:900} });
        await context.tracing.start({ screenshots:true, snapshots:true });
        await context.addInitScript(({token,appearance}) => {
          localStorage.setItem('cops_session_token', token); localStorage.setItem('cops-theme', appearance);
        }, { token:principal.token, appearance });
        const page = await context.newPage();
        page.on('pageerror', err => errors.push(prefix + ': ' + String(err)));
        page.on('console', msg => { if (msg.type() === 'error') errors.push(prefix + ': ' + msg.text()); });
        await page.goto(BASE, { waitUntil:'domcontentloaded' });
        await page.waitForSelector('.cops-refresh-badge', {timeout:90000});
        await page.waitForSelector('.cops-slot-server', {timeout:30000});
        check(prefix + ' authenticated shell', await page.locator('#logout_btn').count() === 1);
        check(prefix + ' saved appearance restored', await page.getAttribute('html','data-theme') === appearance);
        check(prefix + ' canonical rack/node facts visible', await page.locator('.cops-slot-server').count() > 0 && (await page.locator('body').innerText()).includes('KH03'));
        const headers = {'X-COPS-Session':principal.token};
        for (const endpoint of ['inventory?limit=2','racks','jobs?limit=2','assets?limit=2','metrics']) {
          const response = await context.request.get(new URL('api/v1/' + endpoint, BASE.endsWith('/') ? BASE : BASE+'/').href, {headers});
          const expected = endpoint.startsWith('jobs') ? (principal.role === 'operator' ? 200 : 403) : endpoint.startsWith('assets') || endpoint === 'metrics' ? 403 : 200;
          check(prefix + ' GET ' + endpoint + ' permission', response.status() === expected, 'HTTP '+response.status());
          if (response.status() === 403) {
            const data = await response.json();
            check(prefix + ' GET ' + endpoint + ' denied envelope', data.ok === false && !data.data);
          }
        }
        await capture(page, principal.role, appearance, 1440, 'racks');
        await nav(page, 'Jobs');
        const jobs = await page.locator('#jobs_view').innerText();
        if (principal.role === 'viewer') check(prefix + ' Jobs UI explains restricted access', jobs.includes('Not permitted: jobs:view') && await page.locator('#jobs_search').count() === 0);
        else {
          check(prefix + ' Jobs UI retains authorized filters', await page.locator('#jobs_search').count() === 1 && await page.locator('#jobs_status').count() === 1);
          const fields = await page.locator('.cops-jobs-table th').allTextContents();
          check(prefix + ' Jobs UI retains source-backed fields', ['Started','Finished / Updated','User','Type','Target','Command','Status','Progress','Message'].every(value => fields.some(f=>f.trim()===value)), fields.join(' | '));
        }
        await capture(page, principal.role, appearance, 1440, 'jobs');
        await page.setViewportSize({width:390,height:844});
        await capture(page, principal.role, appearance, 390, 'jobs');
        await nav(page, 'Racks');
        await capture(page, principal.role, appearance, 390, 'racks');
        legacyResults.push(...results.slice(legacyStart));
        await page.setViewportSize({width:1440,height:900});
        await verifyWorkloads(page, context, principal, appearance);
        await context.tracing.stop({path:path.join(OUT, principal.role+'-'+appearance+'.zip')});
        await context.close();
      }
    }
    const root = sessions.find(principal => principal.role === 'root');
    for (const appearance of ['light','dark']) {
      const context = await browser.newContext({viewport:{width:1440,height:900}});
      await context.tracing.start({screenshots:true,snapshots:true});
      await context.addInitScript(({token,appearance}) => {localStorage.setItem('cops_session_token',token);localStorage.setItem('cops-theme',appearance);},{token:root.token,appearance});
      const page = await context.newPage();
      page.on('pageerror',err=>errors.push('root/'+appearance+': '+String(err)));
      page.on('console',msg=>{if(msg.type()==='error')errors.push('root/'+appearance+': '+msg.text());});
      await page.goto(BASE,{waitUntil:'domcontentloaded'});
      await page.waitForSelector('.cops-refresh-badge',{timeout:90000});
      await verifyWorkloads(page,context,root,appearance);
      await context.tracing.stop({path:path.join(OUT,'root-'+appearance+'.zip')});
      await context.close();
    }
    check('role browser console/page errors', errors.length === 0, errors.join('; '));
    legacyResults.push(results[results.length-1]);
  } catch (err) { check('role browser execution', false, err.stack); }
  finally { if (browser) await browser.close(); }
  fs.writeFileSync(path.join(OUT,'results.json'), JSON.stringify({results, errors, captures, legacy_assertions:{passed:legacyResults.filter(row=>row.ok).length,total:legacyResults.length}, workloadEvidence, principals:sessions.map(({token,...rest})=>rest), limitations:['Fixture CAS sessions only; live CAS exchange is not verified.','No destructive or operational write action was dispatched.']},null,2));
  const failed = results.filter(row=>!row.ok).length;
  console.log('Restricted role browser regression: '+(results.length-failed)+'/'+results.length+' passed');
  if (failed) process.exitCode = 1;
})();
