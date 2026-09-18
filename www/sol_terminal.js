/* =============================================================================
 * sol_terminal.js — Detached SOL console pop-up window (Proxmox-style)
 *
 * Opens a separate browser window for the SOL console, outside the main Shiny
 * dashboard.  The parent Shiny session owns the tmux session and streams
 * captures; the pop-up is a display + input surface.
 *
 * Input model:
 *   - Type text and press Enter → text is sent to tmux as literal keystrokes
 *   - Ctrl+C → sends C-c to tmux
 *   - Esc    → sends Escape to tmux
 *   - Enter button → sends Enter key to tmux (for login prompts etc.)
 *   - No "Send" button — Enter IS the send action
 *
 * Every input to Shiny carries {priority: "event"} plus a unique sequence
 * suffix so repeated identical keystrokes are all delivered (Shiny otherwise
 * deduplicates identical input values).
 * ============================================================================= */

(function () {
  "use strict";

  var copsSolWindow = null;

  function buildSolHtml(node) {
    return [
      '<!DOCTYPE html>',
      '<html lang="en"><head>',
      '<meta charset="utf-8">',
      '<meta name="viewport" content="width=device-width, initial-scale=1">',
      '<title>SOL Console — ' + escapeHtml(node) + '</title>',
      '<style>',
      '  * { box-sizing: border-box; margin: 0; padding: 0; }',
      '  html, body { height: 100%; }',
      '  body { background: #0d1117; color: #c9d1d9; font-family: "SF Mono","Fira Code","DejaVu Sans Mono",monospace; font-size: 13px; display: flex; flex-direction: column; overflow: hidden; }',
      '  .sol-header { background: #161b22; border-bottom: 1px solid #30363d; padding: 6px 12px; display: flex; align-items: center; gap: 8px; flex-shrink: 0; }',
      '  .sol-header-title { font-weight: 600; color: #58a6ff; }',
      '  .sol-header-power { display: flex; gap: 6px; align-items: center; }',
      '  .sol-header-status { font-size: 11px; color: #8b949e; margin-left: auto; }',
      '  .sol-status-dot { display: inline-block; width: 8px; height: 8px; border-radius: 50%; background: #3fb950; margin-right: 4px; }',
      '  .sol-status-dot.disconnected { background: #f85149; }',
      '  .sol-term-wrap { flex: 1; overflow: hidden; padding: 4px; min-height: 0; }',
      '  .sol-term { width: 100%; height: 100%; overflow-y: auto; white-space: pre-wrap; word-break: break-all; padding: 8px; background: #010409; border: 1px solid #21262d; border-radius: 4px; font-size: 13px; line-height: 1.4; }',
      '  .sol-bar { background: #161b22; border-top: 1px solid #30363d; padding: 6px 12px; display: flex; gap: 6px; align-items: center; flex-shrink: 0; }',
      '  .sol-input { flex: 1; background: #0d1117; border: 1px solid #30363d; border-radius: 4px; color: #c9d1d9; padding: 5px 8px; font-family: inherit; font-size: 13px; }',
      '  .sol-input:focus { outline: none; border-color: #58a6ff; }',
      '  .sol-btn { background: #21262d; border: 1px solid #30363d; border-radius: 4px; color: #c9d1d9; padding: 5px 10px; font-size: 12px; cursor: pointer; font-family: inherit; white-space: nowrap; }',
      '  .sol-btn:hover { background: #30363d; }',
      '  .sol-btn:active { background: #1f242b; transform: scale(0.97); }',
      '  .sol-btn-danger { color: #f85149; border-color: #f8514933; }',
      '  .sol-btn-danger:hover { background: #f8514922; }',
      '  .sol-hint { font-size: 10px; color: #6e7681; margin-left: 6px; white-space: nowrap; }',
      '</style>',
      '</head><body>',
      '<div class="sol-header">',
      '  <span class="sol-header-title">SOL Console — ' + escapeHtml(node) + '</span>',
      '  <span class="sol-header-power">',
      '    <button class="sol-btn sol-btn-success" onclick="solPower(\'on\')">Power ON</button>',
      '    <button class="sol-btn sol-btn-danger" onclick="solPower(\'off\')">Power OFF</button>',
      '    <button class="sol-btn sol-btn-warning" onclick="solPower(\'reset\')">Reset</button>',
      '  </span>',
      '  <span class="sol-header-status"><span class="sol-status-dot" id="sol-dot"></span><span id="sol-st">Connected</span></span>',
      '</div>',
      '<div class="sol-term-wrap"><pre class="sol-term" id="sol-term"></pre></div>',
      '<div class="sol-bar">',
      '  <input type="text" class="sol-input" id="sol-input" placeholder="Type and press Enter to send..." autocomplete="off" autofocus>',
      '  <button class="sol-btn" onclick="solKey(\'Enter\')">Enter</button>',
      '  <button class="sol-btn" onclick="solKey(\'C-c\')">Ctrl+C</button>',
      '  <button class="sol-btn" onclick="solKey(\'Escape\')">Esc</button>',
      '  <button class="sol-btn sol-btn-danger" onclick="solDisconnect()">Disconnect</button>',
      '  <span class="sol-hint">Enter: execute · Ctrl+C · Esc</span>',
      '</div>',
      '<script>',
      '  var term = document.getElementById("sol-term");',
      '  var input = document.getElementById("sol-input");',
      '  var seq = 0;',
      '',
      '  // Send typed text to parent Shiny, then send Enter to execute it.',
      '  // No separate "Send" button — Enter IS send.',
      '  function solSendText() {',
      '    var v = input.value;',
      '    if (!v) { solKey("Enter"); return; }  // empty + Enter → send Enter key',
      '    seq++;',
      '    try { window.opener.Shiny.setInputValue("sol_popup_send", v + "|" + seq, {priority: "event"}); } catch(e) {}',
      '    input.value = "";',
      '    input.focus();',
      '    solKey("Enter");',
      '  }',
      '',
      '  // Request power control from the parent Shiny session. Confirm in the',
      '  // console pop-up before sending; the parent executes without a second',
      '  // in-dashboard confirmation box.',
      '  function solPower(cmd) {',
      '    var node = document.title.replace(/^SOL Console — /, "");',
      '    var label = (cmd === "on") ? "Power ON" : (cmd === "off") ? "Power OFF" : "Reset";',
      '    var msg = "Are you sure you want to " + label + " " + node + "?";',
      '    if (!window.confirm(msg)) return;',
      '    seq++;',
      '    try { window.opener.Shiny.setInputValue("sol_popup_power", cmd + "|" + seq, {priority: "event"}); } catch(e) {}',
      '  }',
      '',
      '  // Send a special tmux key name (Enter, C-c, Escape, ~.).',
      '  // The |seq suffix ensures Shiny fires on every repeated press.',
      '  function solKey(k) {',
      '    seq++;',
      '    try { window.opener.Shiny.setInputValue("sol_popup_key", k + "|" + seq, {priority: "event"}); } catch(e) {}',
      '    input.focus();',
      '  }',
      '',
      '  function solDisconnect() {',
      '    try { window.opener.Shiny.setInputValue("sol_popup_disconnect", Date.now(), {priority: "event"}); } catch(e) {}',
      '    document.getElementById("sol-dot").className = "sol-status-dot disconnected";',
      '    document.getElementById("sol-st").textContent = "Disconnected";',
      '    setTimeout(function() { window.close(); }, 300);',
      '  }',
      '',
      '  // Enter in the input field → send typed text (or Enter key if empty)',
      '  input.addEventListener("keydown", function(e) {',
      '    if (e.key === "Enter") { e.preventDefault(); solSendText(); }',
      '  });',
      '',
      '  // Global keyboard shortcuts (work anywhere in the pop-up):',
      '  //   Ctrl+C → C-c to tmux',
      '  //   Esc    → Escape to tmux',
      '  document.addEventListener("keydown", function(e) {',
      '    if (e.ctrlKey && (e.key === "c" || e.key === "C")) { e.preventDefault(); solKey("C-c"); return; }',
      '    if (e.key === "Escape") { e.preventDefault(); solKey("Escape"); return; }',
      '  });',
      '',
      '  // Auto-scroll to bottom on new terminal output',
      '  var observer = new MutationObserver(function() {',
      '    term.scrollTop = term.scrollHeight;',
      '  });',
      '  observer.observe(term, { childList: true, characterData: true, subtree: true });',
      '  input.focus();',
      '</script>',
      '</body></html>'
    ].join('\n');
  }

  function escapeHtml(s) {
    return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }

  var popupFeatures = "width=820,height=620,resizable=yes,scrollbars=yes," +
    "menubar=no,toolbar=no,location=no,status=no";

  Shiny.addCustomMessageHandler("open_sol_window", function(node) {
    if (!copsSolWindow || copsSolWindow.closed) copsSolWindow = window.open("", "cops-sol-" + node, popupFeatures);
    if (!copsSolWindow) {
      alert("Pop-up blocked. Please allow pop-ups for this site to open the SOL console.");
      return;
    }
    copsSolWindow.name = "cops-sol-" + node;
    copsSolWindow.document.open();
    copsSolWindow.document.write(buildSolHtml(node));
    copsSolWindow.document.close();
    copsSolWindow.focus();
  });

  Shiny.addCustomMessageHandler("sol_update", function(text) {
    if (copsSolWindow && !copsSolWindow.closed) {
      var term = copsSolWindow.document.getElementById("sol-term");
      if (term) {
        term.textContent = text || "";
        term.scrollTop = term.scrollHeight;
      }
    }
  });

  // All interactive consoles (SSH terminal, SOL, BMC Web, VNC) present
  // through the same COPS-managed noVNC popup — no unmanaged external tabs.

  Shiny.addCustomMessageHandler("sol_close_window", function(msg) {
    if (copsSolWindow && !copsSolWindow.closed) {
      try { copsSolWindow.close(); } catch (e) {}
    }
    copsSolWindow = null;
  });

  // ===========================================================================
  // SSH Terminal pop-up (same detachable pattern as SOL)
  // ===========================================================================

  var copsSshWindow = null;

  function buildSshHtml(node) {
    return [
      '<!DOCTYPE html>',
      '<html lang="en"><head>',
      '<meta charset="utf-8">',
      '<meta name="viewport" content="width=device-width, initial-scale=1">',
      '<title>SSH Terminal — ' + escapeHtml(node) + '</title>',
      '<style>',
      '  * { box-sizing: border-box; margin: 0; padding: 0; }',
      '  html, body { height: 100%; }',
      '  body { background: #0d1117; color: #c9d1d9; font-family: "SF Mono","Fira Code","DejaVu Sans Mono",monospace; font-size: 13px; display: flex; flex-direction: column; overflow: hidden; }',
      '  .sol-header { background: #161b22; border-bottom: 1px solid #30363d; padding: 6px 12px; display: flex; align-items: center; gap: 8px; flex-shrink: 0; }',
      '  .sol-header-title { font-weight: 600; color: #3fb950; }',
      '  .sol-header-status { font-size: 11px; color: #8b949e; margin-left: auto; }',
      '  .sol-status-dot { display: inline-block; width: 8px; height: 8px; border-radius: 50%; background: #3fb950; margin-right: 4px; }',
      '  .sol-status-dot.disconnected { background: #f85149; }',
      '  .sol-term-wrap { flex: 1; overflow: hidden; padding: 4px; min-height: 0; }',
      '  .sol-term { width: 100%; height: 100%; overflow-y: auto; white-space: pre-wrap; word-break: break-all; padding: 8px; background: #010409; border: 1px solid #21262d; border-radius: 4px; font-size: 13px; line-height: 1.4; }',
      '  .sol-bar { background: #161b22; border-top: 1px solid #30363d; padding: 6px 12px; display: flex; gap: 6px; align-items: center; flex-shrink: 0; }',
      '  .sol-input { flex: 1; background: #0d1117; border: 1px solid #30363d; border-radius: 4px; color: #c9d1d9; padding: 5px 8px; font-family: inherit; font-size: 13px; }',
      '  .sol-input:focus { outline: none; border-color: #3fb950; }',
      '  .sol-btn { background: #21262d; border: 1px solid #30363d; border-radius: 4px; color: #c9d1d9; padding: 5px 10px; font-size: 12px; cursor: pointer; font-family: inherit; white-space: nowrap; }',
      '  .sol-btn:hover { background: #30363d; }',
      '  .sol-btn:active { background: #1f242b; transform: scale(0.97); }',
      '  .sol-btn-danger { color: #f85149; border-color: #f8514933; }',
      '  .sol-btn-danger:hover { background: #f8514922; }',
      '  .sol-hint { font-size: 10px; color: #6e7681; margin-left: 6px; white-space: nowrap; }',
      '</style>',
      '</head><body>',
      '<div class="sol-header">',
      '  <span class="sol-header-title">SSH Terminal — ' + escapeHtml(node) + '</span>',
      '  <span class="sol-header-status"><span class="sol-status-dot" id="sol-dot"></span><span id="sol-st">Connected</span></span>',
      '</div>',
      '<div class="sol-term-wrap"><pre class="sol-term" id="sol-term"></pre></div>',
      '<div class="sol-bar">',
      '  <input type="text" class="sol-input" id="sol-input" placeholder="Type and press Enter to send..." autocomplete="off" autofocus>',
      '  <button class="sol-btn" onclick="solKey(\'Enter\')">Enter</button>',
      '  <button class="sol-btn" onclick="solKey(\'C-c\')">Ctrl+C</button>',
      '  <button class="sol-btn" onclick="solKey(\'Escape\')">Esc</button>',
      '  <button class="sol-btn sol-btn-danger" onclick="solDisconnect()">Disconnect</button>',
      '  <span class="sol-hint">Enter: execute · Ctrl+C · Esc</span>',
      '</div>',
      '<script>',
      '  var term = document.getElementById("sol-term");',
      '  var input = document.getElementById("sol-input");',
      '  var seq = 0;',
      '  function solSendText() {',
      '    var v = input.value;',
      '    if (!v) { solKey("Enter"); return; }',
      '    seq++;',
      '    try { window.opener.Shiny.setInputValue("ssh_popup_send", v + "|" + seq, {priority: "event"}); } catch(e) {}',
      '    input.value = "";',
      '    input.focus();',
      '    solKey("Enter");',
      '  }',
      '  function solKey(k) {',
      '    seq++;',
      '    try { window.opener.Shiny.setInputValue("ssh_popup_key", k + "|" + seq, {priority: "event"}); } catch(e) {}',
      '    input.focus();',
      '  }',
      '  function solDisconnect() {',
      '    try { window.opener.Shiny.setInputValue("ssh_popup_disconnect", Date.now(), {priority: "event"}); } catch(e) {}',
      '    document.getElementById("sol-dot").className = "sol-status-dot disconnected";',
      '    document.getElementById("sol-st").textContent = "Disconnected";',
      '    setTimeout(function() { window.close(); }, 300);',
      '  }',
      '  input.addEventListener("keydown", function(e) {',
      '    if (e.key === "Enter") { e.preventDefault(); solSendText(); }',
      '  });',
      '  document.addEventListener("keydown", function(e) {',
      '    if (e.ctrlKey && (e.key === "c" || e.key === "C")) { e.preventDefault(); solKey("C-c"); return; }',
      '    if (e.key === "Escape") { e.preventDefault(); solKey("Escape"); return; }',
      '  });',
      '  var observer = new MutationObserver(function() { term.scrollTop = term.scrollHeight; });',
      '  observer.observe(term, { childList: true, characterData: true, subtree: true });',
      '  input.focus();',
      '</script>',
      '</body></html>'
    ].join('\n');
  }

  Shiny.addCustomMessageHandler("open_ssh_window", function(node) {
    if (!copsSshWindow || copsSshWindow.closed) copsSshWindow = window.open("", "cops-ssh-" + node, popupFeatures);
    if (!copsSshWindow) {
      alert("Pop-up blocked. Please allow pop-ups for this site to open the SSH terminal.");
      return;
    }
    copsSshWindow.name = "cops-ssh-" + node;
    copsSshWindow.document.open();
    copsSshWindow.document.write(buildSshHtml(node));
    copsSshWindow.document.close();
    copsSshWindow.focus();
  });

  Shiny.addCustomMessageHandler("ssh_update", function(text) {
    if (copsSshWindow && !copsSshWindow.closed) {
      var term = copsSshWindow.document.getElementById("sol-term");
      if (term) {
        term.textContent = text || "";
        term.scrollTop = term.scrollHeight;
      }
    }
  });

  Shiny.addCustomMessageHandler("ssh_close_window", function(msg) {
    if (copsSshWindow && !copsSshWindow.closed) {
      try { copsSshWindow.close(); } catch (e) {}
    }
    copsSshWindow = null;
  });

  // Display labels per canonical console type — the popup toolbar and title
  // say "BMC Web"/"VNC Console"/"Serial Console"/"SSH Terminal".  "kvm" is
  // a deprecated compatibility alias for the real VNC console.  The server
  // may also send console_label.
  var CONSOLE_LABELS = {
    bmc_web: "BMC Web", bmc: "BMC Web", idrac: "BMC Web",
    vnc: "VNC Console", kvm: "VNC Console",
    sol: "Serial Console",
    ssh: "SSH Terminal"
  };
  function consoleLabel(msg) {
    if (msg && msg.console_label) return msg.console_label;
    var t = (msg && msg.console_type) || "";
    return CONSOLE_LABELS[t] || (t ? t.toUpperCase() : "Console");
  }

  function buildConsoleHtml(msg) {
    var ctype = consoleLabel(msg);
    var node = escapeHtml(msg.node || "node");
    var url = escapeHtml(msg.url || "");
    var ct = escapeHtml(msg.console_type || "console");
    var sid = escapeHtml(msg.session_id || "");
    var isVnc = (msg.console_type || "").toLowerCase() === "vnc";
    // VNC-only paste surface: Shift+Insert reads the operator clipboard and
    // sends the text to the authenticated paste path; PASTE TEXT opens a
    // manual dialog for browsers where Clipboard API access is denied.
    // The pasted text is keyboard data only — never the VNC password.
    var pasteToolbar = isVnc ? [
      '    <button class="cops-console-btn" id="cops-paste-btn" onclick="copsPasteDialog()">PASTE TEXT</button>',
      '    <span class="cops-paste-status" id="cops-paste-status"></span>'
    ] : [];
    var pasteDialog = isVnc ? [
      '  <div class="cops-paste-overlay" id="cops-paste-overlay" style="display:none;">',
      '    <div class="cops-paste-dialog">',
      '      <div class="cops-paste-title">Paste text into console</div>',
      '      <div class="cops-paste-hint">Text is typed into the remote console as keystrokes. Multiline paste is supported.</div>',
      '      <textarea id="cops-paste-text" rows="7" spellcheck="false" autocomplete="off"></textarea>',
      '      <div class="cops-paste-actions">',
      '        <button class="cops-console-btn" onclick="copsPasteCancel()">Cancel</button>',
      '        <button class="cops-console-btn success" onclick="copsPasteSend()">Send</button>',
      '      </div>',
      '    </div>',
      '  </div>'
    ] : [];
    var pasteScript = isVnc ? [
      '    function copsPasteStatus(m) {',
      '      var el = document.getElementById("cops-paste-status");',
      '      if (el) { el.textContent = m || ""; }',
      '    }',
      '    window.copsPasteResult = copsPasteStatus;',
      '    function copsPasteSendText(t) {',
      '      if (typeof t !== "string" || !t.length) { copsPasteStatus("Clipboard is empty"); return; }',
      '      seq++;',
      '      try {',
      '        window.opener.Shiny.setInputValue("console_vnc_paste",',
      '          { session_id: "' + sid + '", text: t, seq: seq }, {priority: "event"});',
      '        copsPasteStatus("Pasting\u2026");',
      '      } catch (e) { copsPasteStatus("Paste unavailable — connection lost"); }',
      '    }',
      '    function copsPasteClipboard() {',
      '      if (navigator.clipboard && navigator.clipboard.readText) {',
      '        navigator.clipboard.readText().then(function (t) {',
      '          copsPasteSendText(t);',
      '        }).catch(function () {',
      '          copsPasteStatus("Clipboard permission denied — use Paste Text");',
      '          copsPasteDialog();',
      '        });',
      '      } else { copsPasteDialog(); }',
      '    }',
      '    function copsPasteDialog() {',
      '      var ov = document.getElementById("cops-paste-overlay");',
      '      if (!ov) return;',
      '      ov.style.display = "flex";',
      '      var ta = document.getElementById("cops-paste-text");',
      '      ta.value = "";',
      '      ta.focus();',
      '    }',
      '    function copsPasteCancel() {',
      '      var ov = document.getElementById("cops-paste-overlay");',
      '      if (ov) ov.style.display = "none";',
      '    }',
      '    function copsPasteSend() {',
      '      var ta = document.getElementById("cops-paste-text");',
      '      var t = ta ? ta.value : "";',
      '      copsPasteCancel();',
      '      if (t && t.length) copsPasteSendText(t);',
      '    }',
      '    // Shift+Insert anywhere in the VNC window → paste.  Scoped to this',
      '    // console window only — no global interception outside it.',
      '    document.addEventListener("keydown", function (e) {',
      '      if (e.shiftKey && (e.key === "Insert" || e.keyCode === 45)) {',
      '        e.preventDefault();',
      '        copsPasteClipboard();',
      '      }',
      '      if (e.key === "Escape") copsPasteCancel();',
      '    });'
    ] : [];
    return [
      '<!DOCTYPE html>',
      '<html lang="en"><head>',
      '<meta charset="utf-8">',
      '<title>' + ctype + ' &mdash; ' + node + '</title>',
      '<style>',
      '  * { box-sizing: border-box; margin: 0; padding: 0; }',
      '  html, body { height: 100%; overflow: hidden; }',
      '  body { display: flex; flex-direction: column; background: #0d1117; color: #c9d1d9; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; }',
      '  .cops-console-toolbar { background: #161b22; border-bottom: 1px solid #30363d; padding: 6px 12px; display: flex; align-items: center; gap: 10px; flex-shrink: 0; }',
      '  .cops-console-title { font-size: 14px; font-weight: 600; margin-right: auto; }',
      '  .cops-console-btn { background: #21262d; border: 1px solid #30363d; border-radius: 4px; color: #c9d1d9; padding: 5px 10px; font-size: 12px; cursor: pointer; }',
      '  .cops-console-btn:hover { background: #30363d; }',
      '  .cops-console-btn.success { color: #3fb950; }',
      '  .cops-console-btn.warning { color: #f0883e; }',
      '  .cops-console-btn.danger { color: #f85149; }',
      '  .cops-paste-status { font-size: 11px; color: #8b949e; }',
      '  .cops-console-view { flex: 1; overflow: hidden; }',
      '  .cops-console-view iframe { width: 100%; height: 100%; border: none; }',
      '  .cops-paste-overlay { position: fixed; inset: 0; background: rgba(1,4,9,.6); display: flex; align-items: center; justify-content: center; z-index: 10; }',
      '  .cops-paste-dialog { background: #161b22; border: 1px solid #30363d; border-radius: 6px; padding: 14px; width: 440px; max-width: 90vw; }',
      '  .cops-paste-title { font-size: 13px; font-weight: 600; margin-bottom: 4px; }',
      '  .cops-paste-hint { font-size: 11px; color: #8b949e; margin-bottom: 8px; }',
      '  .cops-paste-dialog textarea { width: 100%; background: #0d1117; color: #c9d1d9; border: 1px solid #30363d; border-radius: 4px; padding: 6px; font-family: "SF Mono","Fira Code","DejaVu Sans Mono",monospace; font-size: 12px; resize: vertical; }',
      '  .cops-paste-actions { margin-top: 10px; display: flex; gap: 8px; justify-content: flex-end; }',
      '</style>',
      '</head><body>',
      '  <div class="cops-console-toolbar">',
      '    <div class="cops-console-title">' + ctype + ' &mdash; ' + node + '</div>',
    ].concat(pasteToolbar, [
      '    <button class="cops-console-btn success" onclick="copsPower(\'on\')">Power ON</button>',
      '    <button class="cops-console-btn danger" onclick="copsPower(\'off\')">Power OFF</button>',
      '    <button class="cops-console-btn warning" onclick="copsPower(\'reset\')">Reset</button>',
      '    <button class="cops-console-btn danger" onclick="copsDisconnect()">Disconnect</button>',
      '  </div>',
      '  <div class="cops-console-view"><iframe src="' + url + '"></iframe></div>'
    ], pasteDialog, [
      '  <script>',
      '    var seq = 0;',
      '    function copsPower(cmd) {',
      '      var label = (cmd === "on") ? "Power ON" : (cmd === "off") ? "Power OFF" : "Reset";',
      '      var msg = "Are you sure you want to " + label + " ' + node + '?";',
      '      if (!window.confirm(msg)) return;',
      '      seq++;',
      '      try { window.opener.Shiny.setInputValue("console_popup_power", "' + node + '|" + cmd + "|' + ct + '|" + seq, {priority: "event"}); } catch(e) {}',
      '    }',
      '    function copsDisconnect() {',
      '      seq++;',
      '      try { window.opener.Shiny.setInputValue("console_popup_disconnect", "' + node + '|' + ct + '|" + seq, {priority: "event"}); } catch(e) {}',
      '      setTimeout(function() { window.close(); }, 300);',
      '    }'
    ], pasteScript, [
      '  </script>',
      '</body></html>'
    ]).join('\n');
  }

  // Console popup windows by session id — the paste result handler writes
  // status back into the correct window's toolbar.
  var copsConsoleSessions = {};

  Shiny.addCustomMessageHandler("open_console_window", function(msg) {
    var ctype = consoleLabel(msg);
    var sessType = (msg.console_type || "console").toLowerCase();
    var name = "cops-" + sessType + "-" + (msg.node || "node");
    var w = window.open("", name,
      "width=1280,height=800,resizable=yes,scrollbars=yes,menubar=no,toolbar=no,location=no,status=no,popup");
    if (!w) {
      alert("Pop-up blocked. Please allow pop-ups for this site to open the console.");
    } else {
      // Resolve the noVNC iframe URL against the COPS page URL so it works
      // through reverse proxies such as Open OnDemand without hard-coding
      // a hostname or base path.
      var base = window.location.href.split('#')[0].split('?')[0];
      if (!base.match(/\/$/)) base += '/';
      var viewer = msg.url || 'kvm/vnc.html';
      var fullUrl;
      if (/^https?:\/\//i.test(viewer)) {
        fullUrl = viewer;
      } else {
        fullUrl = new URL(viewer, base).toString();
      }
      var proxyPath = window.location.pathname.replace(/^\/+/, '').replace(/\/+$/, '');
      if (proxyPath) proxyPath += '/';
      var wsPath = proxyPath + 'kvm/websockify?token=' + encodeURIComponent(msg.session_id || '');
      var sep = fullUrl.indexOf('?') === -1 ? '?' : '&';
      var encrypt = window.location.protocol === 'https:' ? '1' : '0';
      fullUrl += sep + 'path=' + encodeURIComponent(wsPath) + '&encrypt=' + encrypt + '&autoconnect=1&resize=scale&reconnect=1&logging=warn';
      msg.url = fullUrl;
      w.document.open();
      w.document.write(buildConsoleHtml(msg));
      w.document.close();
      w.document.title = ctype + " — " + (msg.node || "node");
      if (msg.session_id) copsConsoleSessions[msg.session_id] = w;
      w.focus();
    }
  });

  // Paste result feedback: the popup's copsPasteResult hook receives only
  // a status string — the pasted text is never echoed back.
  Shiny.addCustomMessageHandler("console_paste_result", function(msg) {
    var w = msg && msg.session_id ? copsConsoleSessions[msg.session_id] : null;
    if (w && !w.closed && typeof w.copsPasteResult === "function") {
      w.copsPasteResult(msg.message || "");
    }
  });

  window.addEventListener("beforeunload", function() {
    if (copsSolWindow && !copsSolWindow.closed) {
      try { copsSolWindow.close(); } catch (e) {}
    }
    if (copsSshWindow && !copsSshWindow.closed) {
      try { copsSshWindow.close(); } catch (e) {}
    }
    for (var k in copsConsoleSessions) {
      var cw = copsConsoleSessions[k];
      if (cw && !cw.closed) {
        try { cw.close(); } catch (e) {}
      }
    }
  });
})();
