/* Real-browser cascade/contrast regression, using the actual initial asset
 * order and all CSS from the deferred asset manifest. No COPS state is used. */
const fs = require('fs');
const path = require('path');
let chromium;
try { chromium = require('playwright').chromium; }
catch (_) { chromium = require('playwright-core').chromium; }
const root = path.resolve(__dirname, '..');
const out = path.join(root, 'tests/ui/results/mission-control-pro-theme');
fs.mkdirSync(out, { recursive: true });
const manifest = fs.readFileSync(path.join(root, 'R/cache.R'), 'utf8').split('cops_asset_manifest <- function()')[1].split('cops_snapshot_cache_key')[0];
const deferred = Array.from(manifest.matchAll(/"([^"\n]+\.css)"/g), m => m[1]);
const foundation = ['design-system.css', 'styles.css', 'brand/cops-brand.css', 'theme.css'];
const checks = [];
function check(name, ok, detail) {
  checks.push({ name, ok: !!ok, detail: detail || '' });
  console.log((ok ? 'PASS ' : 'FAIL ') + name + (detail ? ' — ' + detail : ''));
}
function contrast(a, b) {
  const lum = value => {
    const p = value.match(/[\d.]+/g).slice(0, 3).map(Number).map(v => {
      v /= 255; return v <= .04045 ? v / 12.92 : Math.pow((v + .055) / 1.055, 2.4);
    });
    return .2126 * p[0] + .7152 * p[1] + .0722 * p[2];
  };
  const x = lum(a), y = lum(b);
  return (Math.max(x, y) + .05) / (Math.min(x, y) + .05);
}
const html = '<main style="padding:24px">' +
  '<p id="primary-text" style="color:var(--cops-text);background:var(--cops-surface)">Primary facts</p>' +
  '<p id="muted-text" style="color:var(--cops-text-dim);background:var(--cops-elevated)">Timestamp and source</p>' +
  '<button id="primary-action" class="btn btn-primary">Primary action</button>' +
  '<span id="neutral" class="cops-ds-pill neutral">NOT COLLECTED</span>' +
  '<div id="empty" class="cops-slot cops-slot-empty">Empty RU</div>' +
  '<div id="nodata" class="cops-slot cops-slot-nodata">NO DATA</div>' +
  '<div id="profile" class="cops-slot cops-slot-server" style="border-left:4px solid #ad3291">Profile</div>' +
  '<span id="state" class="cops-slot-state" style="background:#6c25ad;color:#ffffff">DRAINED</span>' +
  '<span id="bright-state" class="cops-slot-state cops-slot-badge" style="background:#ffd43b;color:#14181f">DRAIN</span>' +
  '<div id="metric" class="cops-meter-fill" style="height:10px;width:40%;background-image:linear-gradient(90deg,#102234,#ad3291)"></div>' +
  '<div id="preview-dark" class="cops-admin-contrast-surface is-dark"><span id="tag-dark" class="cops-admin-contrast-tag">Dark</span></div>' +
  '<div id="preview-light" class="cops-admin-contrast-surface is-light"><span id="tag-light" class="cops-admin-contrast-tag">Light</span></div>' +
  '<section class="cops-admin-auth-status" style="max-width:240px"><div class="cops-ds-dl-row"><div class="cops-ds-dt">Recorded at</div><div id="audit-long-value" class="cops-ds-dd"><span>2026-10-25T12:34:56.123456789Z</span></div></div><div class="cops-ds-dl-row"><div class="cops-ds-dt">Session expiry</div><div id="session-long-value" class="cops-ds-dd"><span>2026-10-25T23:59:59.123456789Z</span></div></div></section>' +
  '<div class="cops-config-workspace-body"><div class="tabbable"><div class="tab-content"><div class="tab-pane active"><div class="cops-paged"><div id="dense-scroller" class="cops-paged-wrap"><table id="dense-table" class="table cops-paged-table"><thead><tr>' +
  Array.from({length:16},(_,i)=>'<th>Operational field '+i+'</th>').join('') +
  '</tr></thead><tbody>' + Array.from({length:2},(_,row)=>'<tr>'+Array.from({length:16},(_,col)=>'<td title="fixture-node-'+row+'-field-'+col+'-full-value.example.invalid">fixture-node-'+row+'-field-'+col+'-full-value.example.invalid</td>').join('')+'</tr>').join('') +
  '</tbody></table></div></div></div></div></div></div>' +
  '</main>';

(async () => {
  const errors = [];
  let browser;
  try {
    browser = await chromium.launch({ executablePath: process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser', args: ['--no-sandbox'], headless: true });
    for (const theme of ['dark', 'light']) {
      const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
      page.on('pageerror', err => errors.push(String(err)));
      page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()); });
      await page.setContent('<!doctype html><html data-theme="' + theme + '"><head></head><body>' + html + '</body></html>');
      for (const asset of foundation) await page.addStyleTag({ path: path.join(root, 'www', asset) });
      const probe = () => {
        const style = getComputedStyle(document.documentElement);
        const tokens = {};
        ['bg', 'surface', 'elevated', 'border', 'text', 'text-dim', 'accent', 'active', 'good', 'warn', 'bad', 'info', 'unit-px', 'net-invert'].forEach(key => { tokens[key] = style.getPropertyValue('--cops-' + key).trim().toLowerCase(); });
        const colors = {};
        ['primary-text', 'muted-text', 'primary-action', 'neutral', 'empty', 'nodata', 'profile', 'state', 'bright-state', 'metric', 'preview-dark', 'preview-light', 'tag-dark', 'tag-light'].forEach(id => {
          const s = getComputedStyle(document.getElementById(id));
          colors[id] = { color: s.color, background: s.backgroundColor, image: s.backgroundImage, border: s.borderLeftColor };
        });
        return { tokens, colors };
      };
      const before = await page.evaluate(probe);
      for (const asset of deferred) await page.addStyleTag({ path: path.join(root, 'www', asset) });
      const after = await page.evaluate(probe);
      check(theme + ' deferred feature CSS preserves canonical tokens', JSON.stringify(before.tokens) === JSON.stringify(after.tokens), deferred.join(', '));
      const expected = theme === 'dark' ? { bg:'#0b1017', surface:'#121923', elevated:'#192330', border:'#2b394a', text:'#f4f7fb', 'text-dim':'#9aa9bc', accent:'#3b82f6' } : { bg:'#f3f7fb', surface:'#ffffff', elevated:'#f9fbfe', border:'#d9e3ef', text:'#172638', 'text-dim':'#61768d', accent:'#2463d8' };
      for (const key of Object.keys(expected)) check(theme + ' Mission Control token ' + key, after.tokens[key] === expected[key], after.tokens[key]);
      check(theme + ' active alias resolves without cycle', after.tokens.active === after.tokens.accent, after.tokens.active);
      const semantic = theme === 'dark' ? { good:'#2fb344', warn:'#ffb020', bad:'#f03e3e', info:'#58a6ff' } : { good:'#1a7f37', warn:'#9a6700', bad:'#cf222e', info:'#0969da' };
      for (const key of Object.keys(semantic)) check(theme + ' existing semantic token ' + key, after.tokens[key] === semantic[key], after.tokens[key]);
      check(theme + ' physical RU unit preserved', after.tokens['unit-px'] === '17px');
      check(theme + ' custom profile color preserved', after.colors.profile.border === 'rgb(173, 50, 145)');
      check(theme + ' custom state color preserved', after.colors.state.background === 'rgb(108, 37, 173)');
      check(theme + ' dark state renderer foreground preserved', after.colors.state.color === 'rgb(255, 255, 255)');
      check(theme + ' bright state renderer foreground preserved', after.colors['bright-state'].color === 'rgb(20, 24, 31)' && after.colors['bright-state'].background === 'rgb(255, 212, 59)');
      check(theme + ' custom metric gradient preserved', after.colors.metric.image === before.colors.metric.image && after.colors.metric.image.includes('173, 50, 145'));
      check(theme + ' Appearance preview remains dark', after.colors['preview-dark'].background === 'rgb(11, 16, 23)' && after.colors['tag-dark'].color === 'rgb(154, 169, 188)');
      check(theme + ' Appearance preview remains light', after.colors['preview-light'].background === 'rgb(243, 247, 251)' && after.colors['tag-light'].color === 'rgb(97, 118, 141)');
      for (const id of ['primary-text', 'muted-text', 'primary-action', 'neutral']) {
        const ratio = contrast(after.colors[id].color, after.colors[id].background);
        check(theme + ' AA contrast ' + id, ratio >= 4.5, ratio.toFixed(2) + ':1');
      }
      for (const id of ['empty', 'nodata']) {
        const backgrounds = after.colors[id].image.match(/rgb\([^)]*\)/g) || [];
        const ratios = backgrounds.map(bg => contrast(after.colors[id].color, bg));
        check(theme + ' AA contrast ' + id + ' hatching', ratios.length > 0 && Math.min(...ratios) >= 4.5, ratios.map(r => r.toFixed(2)).join(', ') + ':1');
      }
      await page.screenshot({ path: path.join(out, 'css-cascade-' + theme + '.png') });
      fs.writeFileSync(path.join(out, 'css-cascade-' + theme + '.json'), JSON.stringify({ foundation, deferred, before, after }, null, 2));
      for (const width of [1440,768,390]) {
        await page.setViewportSize({width,height:900});
        const dense = await page.evaluate(() => {
          const scroller=document.getElementById('dense-scroller');
          const table=document.getElementById('dense-table');
          const last=table.querySelector('tbody tr:last-child td:last-child');
          return {pageOverflow:document.documentElement.scrollWidth-document.documentElement.clientWidth,
            scrollWidth:scroller.scrollWidth,clientWidth:scroller.clientWidth,
            headings:table.querySelectorAll('th').length,cells:table.querySelectorAll('td').length,
            lastValue:last.textContent,lastTitle:last.title};
        });
        check(theme+'/'+width+' nested admin tabset contains dense table inside page',dense.pageOverflow<=1,String(dense.pageOverflow));
        check(theme+'/'+width+' dense operational table scrolls internally',dense.scrollWidth>dense.clientWidth, dense.scrollWidth+'/'+dense.clientWidth);
        check(theme+'/'+width+' every operational column and full cell remains inspectable',dense.headings===16&&dense.cells===32&&dense.lastValue==='fixture-node-1-field-15-full-value.example.invalid'&&dense.lastTitle===dense.lastValue);
        const auth=await page.evaluate(()=>['audit-long-value','session-long-value'].map(id=>{
          const el=document.getElementById(id),span=el.querySelector('span');
          return{text:span.textContent,spill:span.getBoundingClientRect().right-el.getBoundingClientRect().right};
        }));
        check(theme+'/'+width+' full audit timestamp and session expiry preserved',auth[0].text==='2026-10-25T12:34:56.123456789Z'&&auth[1].text==='2026-10-25T23:59:59.123456789Z');
        check(theme+'/'+width+' long auth values wrap within description cells',auth.every(value=>value.spill<=1),auth.map(value=>value.spill).join(','));
      }
      await page.close();
    }
    check('CSS browser page and console errors', errors.length === 0, errors.join('; '));
  } catch (err) { check('CSS browser execution', false, err.stack); }
  finally { if (browser) await browser.close(); }
  fs.writeFileSync(path.join(out, 'css-results.json'), JSON.stringify(checks, null, 2));
  const failed = checks.filter(c => !c.ok).length;
  console.log('Mission Control CSS regression: ' + (checks.length - failed) + '/' + checks.length + ' passed');
  if (failed) process.exitCode = 1;
})();
