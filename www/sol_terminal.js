/* =============================================================================
 * sol_terminal.js — Detached SOL terminal pop-up window (Proxmox-style)
 *
 * Opens a separate browser window for the SOL console, outside the main Shiny
 * dashboard.  The parent Shiny session remains the owner of the tmux session
 * and polls captures; the pop-up is a display + input surface that
 * communicates with the parent via window.opener.
 *
 * Flow:
 *   1. User clicks "Open Terminal Window" in the Maintenance tab
 *   2. Shiny sends "open_sol_window" custom message with the node name
 *   3. This JS opens a pop-up window with a terminal UI
 *   4. Shiny sends "sol_update" custom messages with tmux capture text
 *   5. This JS writes the text into the pop-up's terminal element
 *   6. User types in the pop-up → JS sets Shiny input values on the opener
 *   7. Shiny observes those inputs and calls ksl_sol_send / ksl_sol_stop
 * ============================================================================= */

(function () {
  "use strict";

  var kslSolWindow = null;

  // Build the HTML document for the pop-up terminal window.
  function buildSolHtml(node) {
    return [
      '<!DOCTYPE html>',
      '<html lang="en"><head>',
      '<meta charset="utf-8">',
      '<meta name="viewport" content="width=device-width, initial-scale=1">',
      '<title>SOL Terminal — ' + escapeHtml(node) + '</title>',
      '<style>',
      '  * { box-sizing: border-box; margin: 0; padding: 0; }',
      '  body { background: #0d1117; color: #c9d1d9; font-family: "SF Mono", "Fira Code", "DejaVu Sans Mono", monospace; font-size: 13px; display: flex; flex-direction: column; height: 100vh; overflow: hidden; }',
      '  .sol-header { background: #161b22; border-bottom: 1px solid #30363d; padding: 6px 12px; display: flex; align-items: center; gap: 8px; flex-shrink: 0; }',
      '  .sol-header-title { font-weight: 600; color: #58a6ff; }',
      '  .sol-header-status { font-size: 11px; color: #8b949e; margin-left: auto; }',
      '  .sol-status-dot { display: inline-block; width: 8px; height: 8px; border-radius: 50%; background: #3fb950; margin-right: 4px; }',
      '  .sol-status-dot.disconnected { background: #f85149; }',
      '  .sol-terminal-wrap { flex: 1; overflow: hidden; padding: 4px; }',
      '  .sol-terminal { width: 100%; height: 100%; overflow-y: auto; white-space: pre-wrap; word-break: break-all; padding: 8px; background: #010409; border: 1px solid #21262d; border-radius: 4px; font-size: 13px; line-height: 1.4; }',
      '  .sol-input-bar { background: #161b22; border-top: 1px solid #30363d; padding: 6px 12px; display: flex; gap: 6px; flex-shrink: 0; }',
      '  .sol-input { flex: 1; background: #0d1117; border: 1px solid #30363d; border-radius: 4px; color: #c9d1d9; padding: 4px 8px; font-family: inherit; font-size: 13px; }',
      '  .sol-input:focus { outline: none; border-color: #58a6ff; }',
      '  .sol-btn { background: #21262d; border: 1px solid #30363d; border-radius: 4px; color: #c9d1d9; padding: 4px 10px; font-size: 12px; cursor: pointer; font-family: inherit; }',
      '  .sol-btn:hover { background: #30363d; }',
      '  .sol-btn-danger { color: #f85149; border-color: #f8514933; }',
      '  .sol-btn-danger:hover { background: #f8514922; }',
      '  .sol-btn-primary { color: #58a6ff; border-color: #58a6ff33; }',
      '  .sol-btn-primary:hover { background: #58a6ff22; }',
      '</style>',
      '</head><body>',
      '<div class="sol-header">',
      '  <span class="sol-header-title">SOL Terminal — ' + escapeHtml(node) + '</span>',
      '  <span class="sol-header-status"><span class="sol-status-dot" id="sol-dot"></span><span id="sol-status-text">Connected</span></span>',
      '</div>',
      '<div class="sol-terminal-wrap"><pre class="sol-terminal" id="sol-term"></pre></div>',
      '<div class="sol-input-bar">',
      '  <input type="text" class="sol-input" id="sol-input" placeholder="Type and press Enter to send..." autocomplete="off">',
      '  <button class="sol-btn sol-btn-primary" onclick="solSend()">Send</button>',
      '  <button class="sol-btn" onclick="solKey(\'Enter\')">Enter</button>',
      '  <button class="sol-btn" onclick="solKey(\'C-c\')">Ctrl+C</button>',
      '  <button class="sol-btn" onclick="solKey(\'Escape\')">Esc</button>',
      '  <button class="sol-btn sol-btn-danger" onclick="solDisconnect()">Disconnect</button>',
      '</div>',
      '<script>',
      '  var term = document.getElementById("sol-term");',
      '  var input = document.getElementById("sol-input");',
      '  input.addEventListener("keydown", function(e) {',
      '    if (e.key === "Enter") { e.preventDefault(); solSend(); }',
      '  });',
      '  function solSend() {',
      '    var v = input.value;',
      '    if (!v) return;',
      '    try { window.opener.Shiny.setInputValue("sol_popup_send", v); } catch(e) {}',
      '    input.value = "";',
      '  }',
      '  function solKey(k) {',
      '    try { window.opener.Shiny.setInputValue("sol_popup_key", k); } catch(e) {}',
      '  }',
      '  function solDisconnect() {',
      '    try { window.opener.Shiny.setInputValue("sol_popup_disconnect", Date.now()); } catch(e) {}',
      '    document.getElementById("sol-dot").className = "sol-status-dot disconnected";',
      '    document.getElementById("sol-status-text").textContent = "Disconnected";',
      '    setTimeout(function() { window.close(); }, 300);',
      '  }',
      '  // Auto-scroll to bottom on update',
      '  var observer = new MutationObserver(function() {',
      '    term.scrollTop = term.scrollHeight;',
      '  });',
      '  observer.observe(term, { childList: true, characterData: true, subtree: true });',
      '  // Focus input on load',
      '  input.focus();',
      '</script>',
      '</body></html>'
    ].join('\n');
  }

  function escapeHtml(s) {
    return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }

  // Custom message handler: open the pop-up window
  Shiny.addCustomMessageHandler("open_sol_window", function(node) {
    if (kslSolWindow && !kslSolWindow.closed) {
      kslSolWindow.focus();
      return;
    }
    kslSolWindow = window.open("", "ksl-sol-" + node,
      "width=820,height=620,resizable=yes,scrollbars=yes," +
      "menubar=no,toolbar=no,location=no,status=no");
    if (!kslSolWindow) {
      alert("Pop-up blocked. Please allow pop-ups for this site to open the SOL terminal window.");
      return;
    }
    kslSolWindow.document.open();
    kslSolWindow.document.write(buildSolHtml(node));
    kslSolWindow.document.close();
  });

  // Custom message handler: update terminal text in the pop-up
  Shiny.addCustomMessageHandler("sol_update", function(text) {
    if (kslSolWindow && !kslSolWindow.closed) {
      var term = kslSolWindow.document.getElementById("sol-term");
      if (term) {
        term.textContent = text || "";
        term.scrollTop = term.scrollHeight;
      }
    }
  });

  // Custom message handler: close the pop-up (e.g. on disconnect from main UI)
  Shiny.addCustomMessageHandler("sol_close_window", function(msg) {
    if (kslSolWindow && !kslSolWindow.closed) {
      try { kslSolWindow.close(); } catch (e) {}
    }
    kslSolWindow = null;
  });

  // Clean up when the main page unloads
  window.addEventListener("beforeunload", function() {
    if (kslSolWindow && !kslSolWindow.closed) {
      try { kslSolWindow.close(); } catch (e) {}
    }
  });
})();
