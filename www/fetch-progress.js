(function() {
  "use strict";

  var model = null;
  var failedFingerprint = "";
  var splashRunId = "";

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
      empty.textContent = "No active workers";
      holder.appendChild(empty);
      return;
    }
    active.slice(0, 18).forEach(function(item) {
      var node = (typeof item === "string" ? item : (item && item.node)) || "Unknown worker";
      var state = (item && item.state) || "active";
      var message = (item && item.message) || "";
      var row = document.createElement("div");
      row.className = "cops-fetch-active-row";
      var dot = document.createElement("span");
      dot.className = "cops-fetch-active-dot";
      dot.setAttribute("aria-hidden", "true");
      var host = document.createElement("strong");
      host.className = "cops-fetch-active-host";
      host.textContent = node;
      var stateSpan = document.createElement("span");
      stateSpan.className = "cops-fetch-active-state";
      stateSpan.textContent = String(state).toUpperCase();
      var messageSpan = document.createElement("span");
      messageSpan.className = "cops-fetch-active-message";
      messageSpan.textContent = message || "Worker running";
      row.append(dot, host, stateSpan, messageSpan);
      holder.appendChild(row);
    });
    if (active.length > 18) {
      var more = document.createElement("div");
      more.className = "cops-fetch-empty";
      more.textContent = "+" + (active.length - 18) + " more";
      holder.appendChild(more);
    }
  }

  function failureFallback(events) {
    var byNode = {};
    (Array.isArray(events) ? events : []).forEach(function(event) {
      var node = event && event.node;
      if (!node || node === "Pipeline") return;
      if (["failed", "timeout", "unreachable"].indexOf(event.state) >= 0) {
        byNode[node] = event;
      } else if (event.state === "completed") {
        delete byNode[node];
      }
    });
    return Object.keys(byNode).sort().map(function(node) { return byNode[node]; });
  }

  function renderFailures(failures) {
    var holder = byId("cops_fetch_failed_nodes");
    if (!holder) return;
    failures = Array.isArray(failures) ? failures.filter(Boolean) : [];
    var fingerprint = failures.map(function(failure) {
      return [failure.node, failure.state, failure.message].join("|");
    }).join("\n");
    if (fingerprint === failedFingerprint) return;
    failedFingerprint = fingerprint;
    holder.replaceChildren();
    if (!failures.length) {
      var empty = document.createElement("div");
      empty.className = "cops-fetch-empty";
      empty.textContent = "No failed workers";
      holder.appendChild(empty);
      return;
    }
    failures.forEach(function(failure) {
      var row = document.createElement("div");
      row.className = "cops-fetch-failed-row";
      var dot = document.createElement("span");
      dot.className = "cops-fetch-failed-dot";
      dot.setAttribute("aria-hidden", "true");
      var host = document.createElement("strong");
      host.className = "cops-fetch-failed-host";
      host.textContent = failure.node || "Unknown worker";
      var state = document.createElement("span");
      state.className = "cops-fetch-failed-state";
      state.textContent = String(failure.state || "failed").toUpperCase();
      var message = document.createElement("span");
      message.className = "cops-fetch-failed-message";
      message.textContent = failure.message || "Worker did not complete";
      row.append(dot, host, state, message);
      holder.appendChild(row);
    });
  }

  function render() {
    var panel = byId("cops_fetch_stream");
    if (!panel || !model) return;
    panel.hidden = false;

    var state = model.state || "running";
    panel.classList.remove("is-idle", "is-running", "is-waiting", "is-done", "is-failed");
    panel.classList.add("is-" + state);
    panel.dataset.runId = model.run_id || "";

    var runId = model.run_id || "";
    var splash = byId("cops_fetch_splash_mark");
    if (splash && runId && runId !== splashRunId) {
      var baseSrc = splash.dataset.baseSrc || splash.getAttribute("src").replace(/([?&])run=[^&]*/g, "");
      splash.dataset.baseSrc = baseSrc;
      splash.setAttribute("src", baseSrc + (baseSrc.indexOf("?") >= 0 ? "&" : "?") + "run=" + encodeURIComponent(runId));
      splashRunId = runId;
    }

    var total = Math.max(0, number(model.total, 0));
    var finished = Math.min(total, Math.max(0, number(model.finished, 0)));
    var counts = model.counts || {};
    var active = Array.isArray(model.active) ? model.active : [];
    var failedWorkers = Array.isArray(model.failed_workers) ? model.failed_workers : failureFallback(model.events);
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
    if (bar) {
      bar.style.width = percent.toFixed(2) + "%";
      bar.style.backgroundImage = "linear-gradient(90deg,#0B5D1E 0%,#B77900 58%,#C62828 100%)";
      bar.style.backgroundSize = (percent > 0 ? (10000 / percent) : 10000).toFixed(2) + "% 100%";
      bar.style.backgroundPosition = "left center";
    }
    if (track) track.setAttribute("aria-valuenow", percent.toFixed(1));

    text("cops_fetch_complete", finished.toLocaleString());
    text("cops_fetch_active", active.length.toLocaleString());
    text("cops_fetch_remaining", remaining.toLocaleString());
    text("cops_fetch_issues", issues.toLocaleString());
    var rate = number(model.rate_per_second, 0);
    text("cops_fetch_rate", rate <= 0 ? "—" : rate >= 1 ? rate.toFixed(1) + "/s" : (rate * 60).toFixed(1) + "/min");
    text("cops_fetch_eta", model.eta_seconds === null || typeof model.eta_seconds === "undefined" ? "Calculating" : duration(model.eta_seconds));
    text("cops_fetch_elapsed", duration(number(model.elapsed_seconds, 0)));
    text("cops_fetch_active_count", active.length.toLocaleString());
    text("cops_fetch_failed_count", failedWorkers.length.toLocaleString());

    var phaseIndex = Math.max(1, Math.min(5, number(model.phase_index, 1)));
    renderPhases(phaseIndex, state);
    renderActive(active);
    renderFailures(failedWorkers);

    var latest = model.latest || {};
    var latestText = model.message || (latest.node ? latest.node + " · " + (latest.message || latest.state || "updated") : "Collector ready");
    text("cops_fetch_latest", latestText);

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
})();
