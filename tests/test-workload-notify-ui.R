#!/usr/bin/env Rscript
# Wiring regression: the violations table "Notify user" action must stay
# permission-gated and must route through the incident/warning pipeline —
# a bare UI button with no service path is the orphan this guards against.

repo <- local({
  d <- getwd()
  while (!file.exists(file.path(d, "R", "workload_ui.R")) &&
         dirname(d) != d) d <- dirname(d)
  d
})
fail <- 0L
expect <- function(ok, msg) {
  if (isTRUE(ok)) cat("[ok]", msg, "\n") else { cat("[FAIL]", msg, "\n"); fail <<- fail + 1L }
}

ui_txt <- paste(readLines(file.path(repo, "R", "workload_ui.R"),
                          warn = FALSE), collapse = "\n")
js_txt <- paste(readLines(file.path(repo, "www", "cops-paged-table.js"),
                          warn = FALSE), collapse = "\n")
uu_txt <- paste(readLines(file.path(repo, "R", "user_ui.R"),
                          warn = FALSE), collapse = "\n")
svc_txt <- paste(readLines(file.path(repo, "R", "services", "user_service.R"),
                           warn = FALSE), collapse = "\n")

# --- violations table config wires the row input ------------------------------
expect(grepl("notifyInput = ns\\(\"workload_finding_notify\"\\)", ui_txt),
       "findings table config declares notifyInput")
expect(grepl("canNotify = can_notify\\(\\)", ui_txt),
       "findings table config passes the canNotify gate")
expect(grepl("workload_finding_notify", ui_txt) &&
       grepl("input\\$workload_finding_notify", ui_txt),
       "server observes input$workload_finding_notify")
expect(grepl("session_capability_cached\\(\"reputation:incident:review\"\\) \\|\\|",
             ui_txt) && grepl("\"user:warning:send\"", ui_txt),
       "can_notify requires review or send capability")

# --- observer drives the incident pipeline, not a bare mail -------------------
expect(grepl("cops_svc_incidents_from_finding\\(who\\(\\), fid\\)", ui_txt),
       "notify observer calls incidents_from_finding service")
expect(grepl("userdir_open\\(cuid\\)", ui_txt),
       "notify observer pushes canonical user id to userdir focus")
expect(grepl("nonce = runif\\(1L\\)", ui_txt),
       "repeat focus of the same user re-fires (nonce-carried event)")
expect(!grepl('value = "userdir"', ui_txt),
       "standalone User Directory tab is gone")
expect(grepl("cops_user_dir_ui\\(ns\\(\"userdir\"\\)\\)", ui_txt),
       "profile card output is embedded in the violations body")
expect(!grepl("cops_notify_queue|sendmail|cops_svc_warn_send\\(who\\(\\), fid",
              ui_txt),
       "notify observer never queues or sends mail directly")

# --- JS row renderer emits the button only when gated + attributable ----------
expect(grepl("ctl\\.cfg\\.canNotify", js_txt),
       "JS renders Notify button only when canNotify")
expect(grepl("notifyInput", js_txt),
       "JS uses cfg.notifyInput for the Notify button")
expect(grepl("s\\(r\\.user, ''\\)", js_txt) &&
       grepl("'pending' \\|\\| st === 'firing' \\|\\| st === 'recovering'",
             js_txt),
       "JS Notify requires an attributed user and an active state")
expect(grepl("data-cops-input", js_txt) && grepl("data-cops-value", js_txt),
       "JS Notify button uses the standard data-cops-input/value contract")

# --- user directory accepts the cross-module focus ----------------------------
expect(grepl("focus = NULL", uu_txt) &&
       grepl("observeEvent\\(focus\\(\\)", uu_txt) &&
       grepl("selected\\(cuid\\)", uu_txt),
       "userdir server accepts focus and selects the profile")

# --- service layer keeps the safeguards ---------------------------------------
expect(grepl("reputation\\.incident\\.review", svc_txt),
       "incidents_from_finding gates on incident-review permission")
expect(!grepl("asset = NULL", svc_txt),
       "incidents_from_finding never falls back to local NSS")
expect(grepl("suppressed/dry-run findings cannot become incidents", svc_txt),
       "suppressed/dry-run findings are rejected")
expect(grepl("finding has no attributed user", svc_txt),
       "unattributed findings are rejected")

# --- profile-open path: clicking a subject opens the card ---------------------
expect(grepl("profileInput = ns\\(\"workload_finding_profile\"\\)", ui_txt),
       "findings table config declares profileInput")
expect(grepl("input\\$workload_finding_profile", ui_txt) &&
       grepl("cops_svc_users_focus\\(who\\(\\), uname", ui_txt),
       "profile observer resolves via users_focus service")
expect(grepl("canProfile = session_capability_cached\\(\"user:profile:view\"\\)",
             ui_txt),
       "profile link gated on user:profile:view")
expect(grepl("ctl\\.cfg\\.canProfile && ctl\\.cfg\\.profileInput", js_txt),
       "JS renders the profile link only when viewable")
expect(grepl("cops_svc_users_focus <- function", svc_txt) &&
       grepl("user\\.profile\\.view", svc_txt),
       "users_focus service gates on profile view")
expect(grepl("agent_required", paste(readLines(file.path(
           repo, "R", "user_identity.R"), warn = FALSE), collapse = "\n")),
       "local NSS is opt-in only — agent path is the default")

# --- capability registry declares the control ---------------------------------
source(file.path(repo, "R", "capability_registry.R"))
reg <- cops_capability_registry()
ent <- Filter(function(x) identical(x$control, "workload_finding_notify"), reg)
expect(length(ent) == 1L, "registry has exactly one notify control entry")
if (length(ent)) {
  expect(identical(ent[[1]]$permission, "reputation.incident.review"),
         "notify control maps to the incident-review permission")
  expect(isTRUE(ent[[1]]$user_facing), "notify control is user facing")
}

if (fail > 0L) stop(sprintf("%d notify-button wiring checks failed", fail))
cat("workload notify-button wiring tests: OK\n")
