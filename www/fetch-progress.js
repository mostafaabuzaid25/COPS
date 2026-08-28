(function() {
  "use strict";

  var model = null;
  var feedFingerprint = "";

  function byId(id) { return document.getElementById(id); }
  function number(value, fallback) {
    var parsed = Number(value);
    return Number.isFinite(parsed) ? parsed : (fallback || 0);
  }
  function text(id, value) {
    var node = byId(id);
    if (node) node.textContent = value;
  }
  function duration(seconds) {
    seconds = Math.max(0, Math.round(number(seconds, 0)));
    var hours = Math.floor(seconds / 3600);
    var minutes = Math.floor((seconds % 3600) / 60);
    var secs = seconds % 60;
    if (hours > 0) return hours + "h " + String(minutes).padStart(2, "0") + "m";
    return String(minutes).padStart(2, "0") + ":" + String(secs).padStart(2, "0");
  }
  function eventTime(value) {
    if (!value) return "--:--:--";
    var parsed = new Date(value);
    if (!Number.isNaN(parsed.getTime())) {
      return parsed.toLocaleTimeString([], {hour: "2-digit", minute: "2-digit", second: "2-digit"});
    }
    var match = String(value).match(/T(\d\d:\d\d:\d\d)/);
    return match ? match[1] : "--:--:--";
  }
  function stateIcon(state) {
    if (state === "completed") return "✓";
    if (state === "failed") return "×";
    if (state === "timeout" || state === "unreachable") return "!";
    if (state === "phase") return "→";
    if (state === "connecting" || state === "collecting") return "•";
    return "○";
  }
  function stateClass(state) {
    if (state === "completed") return "is-good";
    if (state === "failed") return "is-bad";
    if (state === "timeout" || state === "unreachable") return "is-warn";
    if (state === "phase") return "is-phase";
    if (state === "connecting" || state === "collecting") return "is-active";
    return "is-muted";
  }
  function terminal(state) { return state === "done" || state === "failed"; }

  function renderPhases(phaseIndex, state) {
    var phases = document.querySelectorAll("#cops_fetch_stream .cops-fetch-phase");
    Array.prototype.forEach.call(phases, function(phase) {
      var index = number(phase.dataset.index, 1);
      phase.classList.toggle("is-complete", index < phaseIndex || (state === "done" && index <= phaseIndex));
      phase.classList.toggle("is-current", index === phaseIndex && state !== "done");
      phase.classList.toggle("is-failed", state === "failed" && index === phaseIndex);
    });
  }

  function renderActive(active) {
    var holder = byId("cops_fetch_active_nodes");
    if (!holder) return;
    active = Array.isArray(active) ? active.filter(Boolean) : [];
    holder.replaceChildren();
    if (!active.length) {
      var empty = document.createElement("span");
      empty.className = "cops-fetch-empty";
      empty.textContent = terminal(model.state) ? "No workers running" : "Scheduling workers…";
      holder.appendChild(empty);
      return;
    }
    active.slice(0, 18).forEach(function(host, index) {
      var chip = document.createElement("span");
      chip.className = "cops-fetch-worker";
      chip.style.setProperty("--worker-delay", (index % 8) * 70 + "ms");
      var pulse = document.createElement("span");
      pulse.className = "cops-fetch-worker-pulse";
      chip.appendChild(pulse);
      chip.appendChild(document.createTextNode(host));
      holder.appendChild(chip);
    });
    if (active.length > 18) {
      var more = document.createElement("span");
      more.className = "cops-fetch-worker cops-fetch-worker-more";
      more.textContent = "+" + (active.length - 18) + " more";
      holder.appendChild(more);
    }
  }

  function renderFeed(events) {
    var holder = byId("cops_fetch_feed");
    if (!holder) return;
    events = Array.isArray(events) ? events : [];
    var fingerprint = events.map(function(event) {
      return [event.ts, event.node, event.state, event.message].join("|");
    }).join("\n");
    if (fingerprint === feedFingerprint) return;
    feedFingerprint = fingerprint;
    holder.replaceChildren();
    if (!events.length) {
      var empty = document.createElement("div");
      empty.className = "cops-fetch-empty";
      empty.textContent = "Events will appear here";
      holder.appendChild(empty);
      return;
    }
    events.slice().reverse().forEach(function(event) {
      var row = document.createElement("div");
      row.className = "cops-fetch-feed-row " + stateClass(event.state || "");
      var time = document.createElement("time");
      time.className = "cops-fetch-time";
      time.textContent = eventTime(event.ts);
      var icon = document.createElement("span");
      icon.className = "cops-fetch-event-icon";
      icon.textContent = stateIcon(event.state || "");
      var host = document.createElement("strong");
      host.className = "cops-fetch-node";
      host.textContent = event.node || "Pipeline";
      var message = document.createElement("span");
      message.className = "cops-fetch-msg";
      message.textContent = event.message || event.state || "Update";
      row.append(time, icon, host, message);
      holder.appendChild(row);
    });
  }

  function updateClock() {
    if (!model) return;
    var elapsed = number(model.elapsed_seconds, 0);
    if (model.state === "running" || model.state === "waiting") {
      var started = Date.parse(model.started_at || "");
      if (!Number.isNaN(started)) elapsed = Math.max(elapsed, (Date.now() - started) / 1000);
    }
    text("cops_fetch_elapsed", duration(elapsed));
    var updated = Date.parse(model.updated_at || "");
    var age = Number.isNaN(updated) ? 0 : Math.max(0, Math.floor((Date.now() - updated) / 1000));
    text("cops_fetch_freshness", terminal(model.state) ? "Final update " + (age < 2 ? "just now" : age + "s ago") :
      "Streaming · " + (age < 2 ? "live" : age + "s ago"));
  }

  function render() {
    var panel = byId("cops_fetch_stream");
    if (!panel || !model) return;
    panel.hidden = false;

    var state = model.state || "running";
    panel.classList.remove("is-idle", "is-running", "is-waiting", "is-done", "is-failed");
    panel.classList.add("is-" + state);
    panel.dataset.runId = model.run_id || "";

    var total = Math.max(0, number(model.total, 0));
    var finished = Math.min(total, Math.max(0, number(model.finished, 0)));
    var counts = model.counts || {};
    var active = Array.isArray(model.active) ? model.active : [];
    var remaining = Math.max(0, number(model.pending, total - finished - active.length));
    var issues = number(counts.failed, 0) + number(counts.timeout, 0) + number(counts.unreachable, 0);
    var percent = total > 0 ? Math.min(100, finished / total * 100) : 0;
    if (state === "done") percent = 100;

    var title = state === "done" ? "Collection complete" :
      state === "failed" ? "Collection stopped" :
      state === "waiting" ? "Waiting for collector lock" : "Collecting data-center telemetry";
    text("cops_fetch_title", title);
    text("cops_fetch_phase", model.phase || model.message || "Collector activity");
    text("cops_fetch_state", state === "done" ? "Complete" : state.charAt(0).toUpperCase() + state.slice(1));
    text("cops_fetch_progress_label", finished + " / " + total + " · " + percent.toFixed(1) + "%");

    var bar = byId("cops_fetch_progress_bar");
    var track = byId("cops_fetch_progress_track");
    if (bar) bar.style.width = percent.toFixed(2) + "%";
    if (track) track.setAttribute("aria-valuenow", percent.toFixed(1));

    text("cops_fetch_complete", finished.toLocaleString());
    text("cops_fetch_active", active.length.toLocaleString());
    text("cops_fetch_remaining", remaining.toLocaleString());
    text("cops_fetch_issues", issues.toLocaleString());
    var rate = number(model.rate_per_second, 0);
    text("cops_fetch_rate", rate <= 0 ? "—" : rate >= 1 ? rate.toFixed(1) + "/s" : (rate * 60).toFixed(1) + "/min");
    text("cops_fetch_eta", model.eta_seconds === null || typeof model.eta_seconds === "undefined" ? "Calculating" : duration(model.eta_seconds));
    text("cops_fetch_active_count", active.length.toLocaleString());

    var phaseIndex = Math.max(1, Math.min(5, number(model.phase_index, 1)));
    renderPhases(phaseIndex, state);
    renderActive(active);
    renderFeed(model.events || []);

    var latest = model.latest || {};
    var latestText = model.message || (latest.node ? latest.node + " · " + (latest.message || latest.state || "updated") : "Collector ready");
    text("cops_fetch_latest", latestText);
    updateClock();

    var button = byId("cfg_initiate");
    if (button) {
      var running = state === "running" || state === "waiting";
      button.disabled = running;
      button.classList.toggle("cops-fetch-button-running", running);
      button.title = running ? "A collection is already running" : "Fetch fresh data";
    }
  }

  if (typeof Shiny !== "undefined" && Shiny.addCustomMessageHandler) {
    Shiny.addCustomMessageHandler("cops:fetch-progress", function(message) {
      model = message || null;
      render();
    });
  }

  $(document).on("shiny:value", function(event) {
    if (event && event.name === "cfg_fetch_progress") requestAnimationFrame(render);
  });
  window.setInterval(updateClock, 1000);
})();
