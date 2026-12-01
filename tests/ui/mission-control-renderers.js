// Supporting real-browser checks for tests/test-mission-control-renderers.R.
const fs = require('fs'), path = require('path'), os = require('os');
function browserModule() {
  for (const name of ['playwright', 'playwright-core']) {
    try { return require(name).chromium; } catch (_) {}
  }
  const cache = path.join(os.homedir(), '.npm', '_npx');
  if (fs.existsSync(cache)) for (const entry of fs.readdirSync(cache)) {
    try { return require(path.join(cache, entry, 'node_modules', 'playwright')).chromium; } catch (_) {}
  }
  throw new Error('UI NOT VERIFIED: existing Playwright installation unavailable');
}
const html = fs.readFileSync(process.argv[2], 'utf8');
const expected = JSON.parse(fs.readFileSync(process.argv[3], 'utf8'));
const OUT = process.argv[4], source = process.argv[5];
const results = [], errors = [];
// Frozen source contracts: every form/output/action ID and all operator text
// from the pre-migration helpers. Password values are never submitted.
const username={id:'cops_login_username',type:'text',label:'Username',placeholder:'root',value:'root'};
const password={id:'cops_login_password',type:'password',label:'Password',placeholder:'COPS password',value:''};
const authContracts={
  unavailable:{ids:[],fields:[],text:['COPS temporarily unavailable','Authentication could not initialize. No login or password action was accepted.','Ask an administrator to check the COPS service and authentication database.','Open public documentation'],docs:'Open public documentation'},
  cas:{ids:['cops_cas_login_btn','cops_login_error','cops_login_username','cops_login_password','cops_login_btn','cops_login_error'],fields:[username,password],text:['COPS','Sign in with your CWRU network ID','Sign In with CWRU CAS','Public documentation','Emergency root recovery','Local password sign-in is restricted to the COPS root principal.','Username','Password','Sign In'],docs:'Public documentation'},
  local:{ids:['cops_login_username','cops_login_password','cops_login_btn','cops_login_error'],fields:[username,password],text:['COPS','Local recovery mode — root sign-in only','Ordinary user accounts are preserved but cannot sign in while local mode is active.','Username','Password','Sign In','Public documentation'],docs:'Public documentation'},
  first_time:{ids:['cops_enroll_username','cops_enroll_request','cops_enroll_status','cops_back_to_login'],fields:[{id:'cops_enroll_username',type:'text',label:'Username',placeholder:'Linux username',value:''}],text:['First-time password setup','Enter your Linux username. Approved users receive a temporary password by institutional email; new requests are sent for administrator review.','Username','Email Temporary Password','Back to sign in']},
  reset:{ids:['cops_reset_username','cops_reset_request','cops_reset_status','cops_back_to_login3'],fields:[{id:'cops_reset_username',type:'text',label:'Username',placeholder:'Linux username',value:''}],text:['Reset password','Request a temporary password sent to your institutional email.','Username','Email Temporary Password','Back to sign in']},
  password_change:{ids:['cops_password_new','cops_password_confirm','cops_password_confirm_msg','cops_password_change_submit','cops_password_change_status','cops_password_change_cancel'],fields:[{id:'cops_password_new',type:'password',label:'New Password',placeholder:'At least 15 characters',value:''},{id:'cops_password_confirm',type:'password',label:'Confirm New Password',placeholder:'Re-enter new password',value:''}],text:['Create a new password','Temporary password accepted for fixture-user. Choose at least 15 characters. A session starts only after this change.','New Password','Confirm New Password','Save Password and Sign In','Cancel and return to sign in']}
};
const normalize=value=>value.replace(/\s+/g,' ').trim();
function check(name, ok, detail = '') {
  results.push({name, ok:!!ok, detail});
  console.log((ok ? 'PASS ' : 'FAIL ') + name + (detail ? ' — ' + detail : ''));
}
(async () => {
  let browser;
  try {
    browser = await browserModule().launch({executablePath:process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser',headless:true,args:['--no-sandbox']});
    for (const appearance of ['light','dark']) {
      const page = await browser.newPage({viewport:{width:1440,height:900}});
      page.on('console',msg=>{if(msg.type()==='error')errors.push(msg.text());});
      page.on('pageerror',err=>errors.push(err.message));
      await page.setContent(html);
      await page.evaluate(mode=>document.documentElement.dataset.theme=mode,appearance);
      for (const stylesheet of ['design-system.css','styles.css','brand/cops-brand.css','theme.css','admin-center.css','topology.css']) {
        await page.addStyleTag({path:path.join(source,'www',stylesheet)});
      }
      const actual = await page.evaluate(() => ({
        blocks:[...document.querySelectorAll('.cops-admin-contrast-sec')].map(block=>({
          heading:block.querySelector('h4').textContent,
          surfaces:[...block.querySelectorAll('.cops-admin-contrast-surface')].map(surface=>({
            mode:surface.classList.contains('is-dark')?'dark':'light',
            background:getComputedStyle(surface).backgroundColor,
            chips:[...surface.querySelectorAll('.cops-admin-contrast-chip')].map(chip=>({
              label:chip.textContent.trim(), color:chip.style.backgroundColor,
              title:chip.querySelector('span').getAttribute('title')
            }))
          }))
        })),
        svg:(()=>{const svg=document.querySelector('#generated-topology svg');return {
          viewBox:[svg.viewBox.baseVal.width,svg.viewBox.baseVal.height],width:svg.getAttribute('width'),height:svg.getAttribute('height'),
          cssHeight:svg.style.height, renderedWidth:svg.getBoundingClientRect().width,renderedHeight:svg.getBoundingClientRect().height,
          components:[...svg.querySelectorAll(':scope > g.cops-topo-component')].map(group=>({
            id:group.dataset.id,type:group.dataset.type,index:group.dataset.idx,label:group.dataset.label,
            tooltip:group.querySelector(':scope > title')?.textContent || null
          }))
        };})()
      }));
      check(appearance+' all three real preview sections render',actual.blocks.length===expected.palettes.length);
      expected.palettes.forEach((palette,index)=>{
        const block=actual.blocks[index];
        check(appearance+'/'+palette.section+' both comparison surfaces render',!!block&&block.surfaces.length===2);
        for(const mode of ['dark','light']) {
          const surface=block?.surfaces.find(value=>value.mode===mode);
          const cssColor=hex=>'rgb('+hex.replace('#','').match(/../g).map(value=>parseInt(value,16)).join(', ')+')';
          check(appearance+'/'+palette.section+'/'+mode+' full labels, source keys and exact custom colors',
            !!surface&&surface.chips.length===palette.chips.length&&palette.chips.every((chip,i)=>surface.chips[i].label===chip.label&&surface.chips[i].color===cssColor(chip.color)&&(chip.label===chip.key||surface.chips[i].title===chip.key)),
            surface?surface.chips.length+' chips':'missing');
        }
      });
      check(appearance+' SVG valid fluid sizing and viewBox retained',actual.svg.width==='100%'&&actual.svg.height===null&&actual.svg.cssHeight==='auto'&&actual.svg.viewBox[0]===expected.svg.width&&actual.svg.viewBox[1]===expected.svg.height&&actual.svg.renderedWidth>0&&actual.svg.renderedHeight>0);
      check(appearance+' all generated SVG component labels/indices/tooltips retained',JSON.stringify(actual.svg.components)===JSON.stringify(expected.svg.components),actual.svg.components.length+' components');
      await page.screenshot({path:path.join(OUT,appearance+'.png'),fullPage:true});
      fs.writeFileSync(path.join(OUT,appearance+'.json'),JSON.stringify(actual,null,2));
      await page.close();
    }
    // Real output markup and late-loaded production CSS: all shipped presets
    // plus exact custom boundaries, with every chip value and source key retained.
    const contrastEvidence=[];
    for(const fixture of expected.contrast_cases)for(const appearance of ['light','dark'])for(const width of [1440,390]) {
      const page=await browser.newPage({viewport:{width,height:900}});
      page.on('console',msg=>{if(msg.type()==='error')errors.push(msg.text());});
      page.on('pageerror',err=>errors.push(err.message));
      await page.setContent('<!doctype html><html data-theme="'+appearance+'"><head><meta charset="utf-8"></head><body>'+fixture.html+'</body></html>');
      await page.addStyleTag({path:expected.bootstrap});
      for(const stylesheet of ['design-system.css','styles.css','brand/cops-brand.css','theme.css','admin-center.css'])
        await page.addStyleTag({path:path.join(source,'www',stylesheet)});
      const actual=await page.evaluate(()=>{
        const luminance=color=>color.match(/[\d.]+/g).slice(0,3).map(Number).map(n=>{const v=n/255;return v<=.04045?v/12.92:((v+.055)/1.055)**2.4;}).reduce((sum,v,i)=>sum+v*[.2126,.7152,.0722][i],0);
        return {overflow:document.documentElement.scrollWidth-innerWidth,blocks:[...document.querySelectorAll('.cops-admin-contrast-sec')].map(block=>({
          surfaces:[...block.querySelectorAll('.cops-admin-contrast-surface')].map(surface=>({
            mode:surface.classList.contains('is-dark')?'dark':'light',background:getComputedStyle(surface).backgroundColor,
            chips:[...surface.querySelectorAll('.cops-admin-contrast-chip')].map(chip=>{
              const style=getComputedStyle(chip),fg=luminance(style.color),bg=luminance(style.backgroundColor);
              return {label:chip.textContent.trim(),title:chip.querySelector('span').getAttribute('title'),background:style.backgroundColor,foreground:style.color,ratio:(Math.max(fg,bg)+.05)/(Math.min(fg,bg)+.05)};
            })
          }))
        }))};
      });
      const name='contrast/'+fixture.name+'/'+appearance+'/'+width;
      const rgb=hex=>'rgb('+hex.replace('#','').match(/../g).map(v=>parseInt(v,16)).join(', ')+')';
      check(name+' all palette RGBs, full labels and source keys preserved on both surfaces',
        actual.blocks.length===fixture.palettes.length&&fixture.palettes.every((palette,i)=>{
          const surfaces=actual.blocks[i].surfaces;
          return surfaces.length===2&&['dark','light'].every(mode=>{
            const surface=surfaces.find(s=>s.mode===mode);
            return surface&&surface.background===(mode==='dark'?'rgb(11, 16, 23)':'rgb(243, 247, 251)')&&surface.chips.length===palette.chips.length&&palette.chips.every((chip,j)=>surface.chips[j].label===chip.label&&surface.chips[j].background===rgb(chip.color)&&(chip.label===chip.key||surface.chips[j].title===chip.key));
          });
        }));
      const chips=actual.blocks.flatMap(block=>block.surfaces.flatMap(surface=>surface.chips));
      check(name+' actual normal-size chip text passes AA without changing palette hues',
        chips.length>0&&chips.every(chip=>chip.ratio>=4.5),JSON.stringify(chips.filter(chip=>chip.ratio<4.5)));
      check(name+' every comparison surface fits the viewport',actual.overflow<=0,String(actual.overflow));
      contrastEvidence.push({name,...actual});
      if(['cops_default','custom-aa-boundaries'].includes(fixture.name))await page.screenshot({path:path.join(OUT,fixture.name+'-'+appearance+'-'+width+'.png'),fullPage:true});
      await page.close();
    }
    fs.writeFileSync(path.join(OUT,'contrast-computed.json'),JSON.stringify(contrastEvidence,null,2));
    for(const screen of expected.auth) for(const appearance of ['light','dark']) for(const width of [1440,390]) {
      const name='auth/'+screen.name+'/'+appearance+'/'+width;
      const page=await browser.newPage({viewport:{width,height:900}});
      page.on('console',msg=>{if(msg.type()==='error')errors.push(msg.text());});
      page.on('pageerror',err=>errors.push(err.message));
      // Serve only the real logo from the source tree; no external network or
      // authentication endpoint is involved in this UI-only renderer fixture.
      await page.route('https://cops-renderer.invalid/**',async route=>{
        const url=new URL(route.request().url());
        if(url.pathname==='/brand/logos/svg/cops-mark-light.svg')return route.fulfill({contentType:'image/svg+xml',body:fs.readFileSync(path.join(source,'www',url.pathname.slice(1)))});
        return route.abort();
      });
      await page.setContent('<!doctype html><html data-theme="'+appearance+'"><head><meta charset="utf-8"><base href="https://cops-renderer.invalid/"></head><body>'+screen.html+'</body></html>');
      await page.addStyleTag({path:expected.bootstrap});
      for(const stylesheet of ['design-system.css','styles.css','brand/cops-brand.css','theme.css'])await page.addStyleTag({path:path.join(source,'www',stylesheet)});
      // Open the existing emergency root form so its preserved controls and
      // explanatory text are also checked for visibility and contrast.
      await page.locator('details').evaluateAll(details=>details.forEach(detail=>detail.open=true));
      const actual=await page.evaluate(()=>{
        const card=document.querySelector('.cops-login-card'),overlay=document.querySelector('.cops-login-overlay');
        const color=value=>{const rgb=value.match(/[\d.]+/g).map(Number);return rgb.slice(0,3);};
        const luminance=rgb=>rgb.map(n=>{const value=n/255;return value<=.04045?value/12.92:((value+.055)/1.055)**2.4;}).reduce((sum,value,index)=>sum+value*[.2126,.7152,.0722][index],0);
        const background=element=>{for(let node=element;node;node=node.parentElement){const value=getComputedStyle(node).backgroundColor;if(value!=='transparent'&&value!=='rgba(0, 0, 0, 0)')return color(value);}return [255,255,255];};
        const contrast=[...card.querySelectorAll('.cops-login-title,.cops-login-sub,.cops-login-error,label,p,summary,a,button')].filter(element=>element.textContent.trim()&&element.getClientRects().length).map(element=>{
          const foreground=luminance(color(getComputedStyle(element).color)),back=luminance(background(element));
          return {text:element.textContent.trim(),selector:element.id||element.className||element.tagName,ratio:(Math.max(foreground,back)+.05)/(Math.min(foreground,back)+.05)};
        });
        return {ids:[...card.querySelectorAll('[id]:not(label)')].map(element=>element.id),text:card.textContent,
          fields:[...card.querySelectorAll('input')].map(input=>({id:input.id,type:input.type,label:card.querySelector('label[for="'+input.id+'"]')?.textContent.trim(),placeholder:input.placeholder,value:input.value})),
          docs:[...card.querySelectorAll('a.cops-login-public-docs')].map(anchor=>({text:anchor.textContent,href:anchor.getAttribute('href'),target:anchor.target,rel:anchor.rel})),
          canvas:getComputedStyle(overlay).backgroundColor,surface:getComputedStyle(card).backgroundColor,contrast,
          logo:card.querySelector('img')?{alt:card.querySelector('img').alt,src:card.querySelector('img').getAttribute('src'),loaded:card.querySelector('img').naturalWidth>0}:null,
          overflow:document.documentElement.scrollWidth-innerWidth,
          clipped:[...card.querySelectorAll('input,button,a,label,.cops-login-title,.cops-login-sub,p,summary')].filter(element=>element.getClientRects().length).filter(element=>{const box=element.getBoundingClientRect();return box.left<0||box.right>innerWidth||box.top<0||box.bottom>innerHeight;}).map(element=>element.id||element.textContent)
        };
      });
      const contract=authContracts[screen.name];
      check(name+' preserves all IDs, full text, field labels/types/placeholders and docs links',JSON.stringify(actual.ids)===JSON.stringify(contract.ids)&&normalize(actual.text)===normalize(contract.text.join(' '))&&JSON.stringify(actual.fields)===JSON.stringify(contract.fields)&&actual.docs.length===(contract.docs?1:0)&&(!contract.docs||(actual.docs[0].text===contract.docs&&actual.docs[0].href==='/documentation/'&&actual.docs[0].target==='_blank'&&actual.docs[0].rel==='noopener noreferrer')),
        JSON.stringify({ids:actual.ids,text:normalize(actual.text),fields:actual.fields}));
      check(name+' real canvas and card follow appearance',actual.canvas===(appearance==='dark'?'rgb(11, 16, 23)':'rgb(243, 247, 251)')&&actual.surface===(appearance==='dark'?'rgb(18, 25, 35)':'rgb(255, 255, 255)'),actual.canvas+' / '+actual.surface);
      check(name+' every visible auth text/control passes AA contrast',actual.contrast.every(item=>item.ratio>=4.5),actual.contrast.filter(item=>item.ratio<4.5).map(item=>item.selector+' '+item.ratio.toFixed(2)+': '+item.text).join('; '));
      check(name+' full form remains onscreen and real logo retained',actual.overflow<=0&&actual.clipped.length===0&&(!['unavailable','cas','local'].includes(screen.name)||(actual.logo?.alt==='COPS'&&actual.logo.src.startsWith('brand/logos/svg/cops-mark-light.svg?v=')&&actual.logo.loaded)),JSON.stringify(actual.clipped));
      const artifact='auth-'+screen.name+'-'+appearance+'-'+width;
      await page.screenshot({path:path.join(OUT,artifact+'.png'),fullPage:true});
      fs.writeFileSync(path.join(OUT,artifact+'.json'),JSON.stringify(actual,null,2));
      await page.close();
    }
    for(const appearance of ['light','dark'])for(const width of [1440,390]) {
      const page=await browser.newPage({viewport:{width,height:900}});
      page.on('console',msg=>{if(msg.type()==='error')errors.push(msg.text());});
      page.on('pageerror',err=>errors.push(err.message));
      await page.setContent('<!doctype html><html data-theme="'+appearance+'"><body><section class="cops-rack-view-wrap" style="max-width:100%;overflow:auto">'+expected.pdu_compat.html+'</section></body></html>');
      for(const stylesheet of ['design-system.css','styles.css','brand/cops-brand.css','theme.css','racks.css'])await page.addStyleTag({path:path.join(source,'www',stylesheet)});
      const actual=await page.evaluate(()=>({notice:document.querySelector('.cops-pdu-bay-required')?.innerText,noticeParts:[...document.querySelectorAll('.cops-pdu-bay-required > span')].map(element=>({text:element.textContent,width:element.getBoundingClientRect().width,height:element.getBoundingClientRect().height,clipped:element.scrollWidth>element.clientWidth+1||element.scrollHeight>element.clientHeight+1})),names:[...document.querySelectorAll('.cops-vertical-pdu-name')].map(element=>element.textContent),units:[...document.querySelectorAll('.cops-ru-label span')].map(element=>element.textContent),bindings:[...document.querySelectorAll('[data-cops-input="rack_pdu_slot_click"]')].map(element=>element.dataset.copsValue),overflow:document.documentElement.scrollWidth-innerWidth}));
      const name='noncanonical PDU compatibility/'+appearance+'/'+width;
      check(name+' full unknown-bay warning remains visible',actual.notice?.includes('PDU BAY REQUIRED')&&actual.notice.includes(expected.pdu_compat.unknown)&&actual.notice.includes('unverified placement'));
      check(name+' complete warning, device name and assignment guidance have unclipped visible boxes',actual.noticeParts.length===3&&actual.noticeParts.every(part=>part.width>0&&part.height>0&&!part.clipped)&&actual.noticeParts[1].text===expected.pdu_compat.unknown&&actual.noticeParts[2].text==='unverified placement — assign bay 1.1-1.4',JSON.stringify(actual.noticeParts));
      check(name+' unknown PDU never claims a rail; verified sibling retains explicit slot',actual.names.includes(expected.pdu_compat.verified)&&!actual.names.includes(expected.pdu_compat.unknown)&&actual.bindings.join(',')==='KH03|1,KH03|2,KH03|3,KH03|4');
      check(name+' all physical unit labels retained',actual.units.length===expected.pdu_compat.units&&actual.units.includes('U42')&&actual.units.includes('U01'),actual.units.length+' labels');
      check(name+' no document overflow',actual.overflow<=0,String(actual.overflow));
      const artifact='pdu-compat-'+appearance+'-'+width;await page.screenshot({path:path.join(OUT,artifact+'.png'),fullPage:true});fs.writeFileSync(path.join(OUT,artifact+'.json'),JSON.stringify(actual,null,2));await page.close();
    }
    check('renderer browser console/page errors',errors.length===0,errors.join('; '));
  } catch(error) {check('renderer browser execution',false,error.stack);}
  finally {if(browser)await browser.close();}
  fs.writeFileSync(path.join(OUT,'browser-results.json'),JSON.stringify({results,errors},null,2));
  const failed=results.filter(row=>!row.ok).length;
  console.log('Mission Control renderer browser regression: '+(results.length-failed)+'/'+results.length+' passed');
  if(failed)process.exitCode=1;
})();
