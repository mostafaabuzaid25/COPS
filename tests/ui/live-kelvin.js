// live-kelvin.js — READ-ONLY Mr. Kelvin smoke against a running instance.
//   COPS_UI_LIVE_TOKEN=... COPS_UI_IGNORE_CERT=1 node tests/ui/live-kelvin.js <url>
// Navigates, opens the assistant panel, sends one fleet question, verifies a
// streamed assistant reply + source footer.  No state-changing clicks.
const { chromium } = require('playwright');
const BASE = process.argv[2];
const BROWSER = process.env.COPS_UI_BROWSER || '/usr/bin/chromium-browser';
const TOKEN = process.env.COPS_UI_LIVE_TOKEN || '';
const results = [];
const check = (n, ok, x) => { results.push({ n, ok: !!ok });
  console.log((ok ? '  PASS ' : '  FAIL ') + n + (x ? ' — ' + x : '')); };

(async () => {
  const args = ['--no-sandbox'];
  if (process.env.COPS_UI_IGNORE_CERT) args.push('--ignore-certificate-errors');
  const browser = await chromium.launch({ executablePath: BROWSER, args });
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  if (TOKEN) await page.addInitScript(t =>
    localStorage.setItem('cops_session_token', t), TOKEN);
  await page.goto(BASE, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cops-refresh-badge', { timeout: 90000 });

  const fab = await page.waitForSelector('#ai_fab', { timeout: 15000 }).catch(() => null);
  check('Mr. Kelvin launcher visible (ai:use held)', fab !== null);
  if (!fab) { console.log('RESULT: FAIL 0/1'); await browser.close(); process.exit(1); }

  await page.click('#ai_fab');
  await page.waitForSelector('.cops-ai-panel', { timeout: 10000 });
  check('panel opens with Mr. Kelvin header',
        await page.$eval('.cops-ai-title', el => el.innerText.includes('Kelvin')));
  check('status badge present',
        await page.$('.cops-ai-status') !== null);
  check('no fast/deep selector anywhere',
        (await page.$$('#ai_test_mode, [data-value="deep"], .cops-ai-model select')).length === 0);
  const welcome = await page.$('.cops-ai-empty');
  check('welcome message + quick actions render',
        welcome !== null &&
        (await page.$$('.cops-ai-chip')).length >= 4);

  await page.fill('#ai_chat_input', 'How many nodes are powered on?');
  // textAreaInput debounces — let the value flush before clicking send.
  await page.waitForTimeout(800);
  await page.click('#ai_send');
  // Streaming: the live bubble or thinking indicator appears while pending.
  const pending_seen = await page.waitForSelector(
    '.cops-ai-typing, .is-streaming, .cops-ai-stop', { timeout: 15000 })
    .then(() => true).catch(() => false);
  check('pending state (thinking/stream/stop) shows', pending_seen);

  // Wait for a finished assistant message (model may take >60s cold on P100).
  const got = await page.waitForSelector(
    '.cops-ai-msg.is-assistant .cops-ai-msg-meta, .cops-ai-msg.is-refusal .cops-ai-msg-meta',
    { timeout: 180000 }).then(() => true).catch(() => false);
  if (!got) {
    const dump = await page.evaluate(() =>
      [...document.querySelectorAll('.cops-ai-msg')]
        .map(m => m.innerText.slice(0, 120)).join(' || '));
    console.log('no reply/refusal rendered — bubbles: ' + (dump || '(none)'));
    check('assistant reply or refusal rendered', false);
    await page.screenshot({ path: 'tests/ui/results/live-kelvin-stall.png' });
    await browser.close(); process.exit(1);
  }
  const meta = await page.$eval(
    '.cops-ai-msg.is-assistant:last-of-type .cops-ai-msg-meta',
    el => el.innerText).catch(() => '');
  const text = await page.$eval(
    '.cops-ai-msg.is-assistant:last-of-type .cops-ai-msg-body',
    el => el.innerText).catch(() => '');
  check('assistant reply completed with model meta',
        /qwen3:4b|ms/.test(meta), meta.trim());
  check('reply is grounded (contains a number or node language)',
        /\d+|node|power/i.test(text), text.slice(0, 60));
  const src = await page.$('.cops-ai-msg-sources');
  check('source footer rendered', src !== null,
        src ? (await src.innerText()).slice(0, 80) : 'none');
  await page.screenshot({ path: 'tests/ui/results/live-kelvin.png' });
  console.log('RESULT: ' +
    (results.every(r => r.ok) ? 'PASS' : 'FAIL') +
    ` (${results.filter(r => r.ok).length}/${results.length})`);
  await browser.close();
  process.exit(results.every(r => r.ok) ? 0 : 1);
})();
