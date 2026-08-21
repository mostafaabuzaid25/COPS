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

  var kslSolWindow = null;
  var kslKvmWindow = null;

  var kvmPopupFeatures = "width=1280,height=800,resizable=yes,scrollbars=yes," +
    "menubar=no,toolbar=no,location=no,status=no";

  function buildKvmHtml(node, ip) {
    return [
      '<!DOCTYPE html>',
      '<html lang="en"><head>',
      '<meta charset="utf-8">',
      '<meta name="viewport" content="width=device-width, initial-scale=1">',
      '<title>KVM — ' + escapeHtml(node) + '</title>',
      '<style>',
      '  * { box-sizing: border-box; margin: 0; padding: 0; }',
      '  html, body { height: 100%; background: #0d1117; color: #c9d1d9; }',
      '  .kvm-header { background: #161b22; border-bottom: 1px solid #30363d; padding: 8px 12px; flex-shrink: 0; }',
      '  .kvm-header-title { font-weight: 600; color: #58a6ff; }',
      '  .kvm-frame { width: 100%; height: calc(100% - 40px); border: 0; }',
      '</style>',
      '</head><body>',
      '  <div class="kvm-header"><span class="kvm-header-title">KVM — ' + escapeHtml(node) + '</span></div>',
      '  <iframe class="kvm-frame" src="https://' + escapeHtml(ip) + '" sandbox="allow-same-origin allow-scripts allow-forms allow-popups allow-top-navigation"></iframe>',
      '</body></html>'
    ].join('\n');
  }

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
      '  // Request power control from the parent Shiny session.',
      '  function solPower(cmd) {',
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

  function openPendingPopup(kind) {
    var current = kind === "sol" ? kslSolWindow : kslSshWindow;
    if (current && !current.closed) { current.focus(); return current; }
    var popup = window.open("", "ksl-" + kind + "-pending", popupFeatures);
    if (popup) {
      popup.document.open();
      popup.document.write("<!doctype html><title>Opening console</title>" +
        "<body style='background:#0d1117;color:#c9d1d9;font:14px monospace;padding:20px'>" +
        "Connecting&hellip;</body>");
      popup.document.close();
    }
    if (kind === "sol") kslSolWindow = popup; else kslSshWindow = popup;
    return popup;
  }

  document.addEventListener("click", function(e) {
    var button = e.target.closest ? e.target.closest("#sol_open_window,#sol_open_ssh") : null;
    if (!button) return;
    openPendingPopup(button.id === "sol_open_window" ? "sol" : "ssh");
  }, true);

  Shiny.addCustomMessageHandler("open_sol_window", function(node) {
    if (!kslSolWindow || kslSolWindow.closed) kslSolWindow = window.open("", "ksl-sol-" + node, popupFeatures);
    if (!kslSolWindow) {
      alert("Pop-up blocked. Please allow pop-ups for this site to open the SOL console.");
      return;
    }
    kslSolWindow.name = "ksl-sol-" + node;
    kslSolWindow.document.open();
    kslSolWindow.document.write(buildSolHtml(node));
    kslSolWindow.document.close();
    kslSolWindow.focus();
  });

  Shiny.addCustomMessageHandler("sol_update", function(text) {
    if (kslSolWindow && !kslSolWindow.closed) {
      var term = kslSolWindow.document.getElementById("sol-term");
      if (term) {
        term.textContent = text || "";
        term.scrollTop = term.scrollHeight;
      }
    }
  });

  Shiny.addCustomMessageHandler("sol_close_window", function(msg) {
    if (kslSolWindow && !kslSolWindow.closed) {
      try { kslSolWindow.close(); } catch (e) {}
    }
    kslSolWindow = null;
  });

  // ===========================================================================
  // SSH Terminal pop-up (same detachable pattern as SOL)
  // ===========================================================================

  var kslSshWindow = null;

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
    if (!kslSshWindow || kslSshWindow.closed) kslSshWindow = window.open("", "ksl-ssh-" + node, popupFeatures);
    if (!kslSshWindow) {
      alert("Pop-up blocked. Please allow pop-ups for this site to open the SSH terminal.");
      return;
    }
    kslSshWindow.name = "ksl-ssh-" + node;
    kslSshWindow.document.open();
    kslSshWindow.document.write(buildSshHtml(node));
    kslSshWindow.document.close();
    kslSshWindow.focus();
  });

  Shiny.addCustomMessageHandler("ssh_update", function(text) {
    if (kslSshWindow && !kslSshWindow.closed) {
      var term = kslSshWindow.document.getElementById("sol-term");
      if (term) {
        term.textContent = text || "";
        term.scrollTop = term.scrollHeight;
      }
    }
  });

  Shiny.addCustomMessageHandler("ssh_close_window", function(msg) {
    if (kslSshWindow && !kslSshWindow.closed) {
      try { kslSshWindow.close(); } catch (e) {}
    }
    kslSshWindow = null;
  });

  Shiny.addCustomMessageHandler("open_kvm_window", function(msg) {
    if (kslKvmWindow && !kslKvmWindow.closed) { kslKvmWindow.focus(); return; }
    kslKvmWindow = window.open("", "ksl-kvm-" + msg.node, kvmPopupFeatures);
    if (!kslKvmWindow) {
      alert("Pop-up blocked. Please allow pop-ups for this site to open the KVM web UI.");
      return;
    }
    kslKvmWindow.document.open();
    kslKvmWindow.document.write(buildKvmHtml(msg.node, msg.bmc_ip));
    kslKvmWindow.document.close();
    kslKvmWindow.focus();
  });

  window.addEventListener("beforeunload", function() {
    if (kslSolWindow && !kslSolWindow.closed) {
      try { kslSolWindow.close(); } catch (e) {}
    }
    if (kslSshWindow && !kslSshWindow.closed) {
      try { kslSshWindow.close(); } catch (e) {}
    }
    if (kslKvmWindow && !kslKvmWindow.closed) {
      try { kslKvmWindow.close(); } catch (e) {}
    }
  });
})();
