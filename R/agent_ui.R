# R/agent_ui.R — "Agent Management" admin page + node-drawer agent rendering.
#
# The COPS Target Agent (pip package cops-agent) is the managed endpoint on
# every node.  This module renders its fleet, enrollment, update, identity
# and certificate surfaces inside the existing COPS design system — no
# separate visual language.  All operations go through the service layer
# (cops_svc_*) with the session actor — Shiny never runs dnf/systemctl/ssh.

# ---------------------------------------------------------------------------
# Shared helpers (used by the Agent Management page AND the node drawer)
# ---------------------------------------------------------------------------

#' Canonical profiles live in R/profile_registry.R — COPS_AGENT_PROFILES
#' (agent=TRUE entries plus the `auto` policy token) is the one selector
#' vocabulary, mirroring PROFILES in agent/cops_agent/config.py.
#' "compute" is intentionally absent — CPU is the operator-facing name and
#' the registry normalizes legacy tokens (compute -> cpu,
#' login -> cluster-login, headnode -> cluster-head) at every boundary.
#' "auto" lets the agent re-resolve its own profile on restart (a policy,
#' never a resolved asset profile).

#' Map a fleet state label to a cops_ds_* kind.
cops_agent_state_kind <- function(label) {
  s <- tolower(cops_or_dash(label, ""))
  if (s %in% c("healthy", "ok")) return("good")
  if (s %in% c("warning", "stale", "certificate expiring",
               "update available", "updating")) return("warn")
  if (s %in% c("offline", "update failed", "identity conflict",
               "incompatible", "expired", "revoked")) return("bad")
  if (s %in% c("enrollment pending", "not enrolled", "unplaced",
               "uncommissioned")) return("neutral")
  if (s %in% c("retired / inventory present")) return("warn")
  "muted"
}

#' Compact agent-health pill for node cards / drawer header.
cops_agent_pill <- function(label, prefix = "AGENT") {
  txt <- cops_or_dash(label, "")
  if (!nzchar(txt)) return(NULL)
  short <- switch(tolower(txt),
    "healthy" = "OK", "stale" = "STALE", "offline" = "OFFLINE",
    "update available" = "UPDATE", "updating" = "UPDATING",
    "update failed" = "UPD FAIL",
    "certificate expiring" = "CERT", "enrollment pending" = "PENDING",
    "incompatible" = "INCOMPAT", toupper(txt))
  cops_ds_pill(paste(prefix, short), cops_agent_state_kind(txt))
}

#' Profile display label.
#' Operator-facing label for a profile key — delegates to the canonical
#' registry labels (cops-profile-contract rule 8).
cops_agent_profile_label <- function(profile) {
  cops_profile_label(profile)
}

#' Per-row profile <select> HTML.  The wrapping container carries
#' data-profile-input="<namespaced input id>"; agent-fleet.js delegates the
#' change event and reports list(asset, profile) to Shiny.  Changing the
#' value calls cops_svc_agent_set_profile -> agent actions/set-profile ->
#' cops-agent setup <profile> + restart (re-install on change).
cops_agent_profile_select <- function(asset_id, current = "") {
  # One canonical normalization — compute/vm_guest/rack-pdu aliases all
  # resolve through the registry (cops-profile-contract).
  cur <- cops_profile_normalize(current)
  opts <- COPS_AGENT_PROFILES
  if (nzchar(cur) && !(cur %in% opts)) opts <- c(opts, cur)
  options_html <- character(0)
  if (!nzchar(cur)) {
    options_html <- c(options_html,
      '<option value="" selected disabled>Assign profile…</option>')
  }
  for (p in opts) {
    sel <- if (identical(p, cur)) " selected" else ""
    options_html <- c(options_html, sprintf(
      '<option value="%s"%s>%s</option>',
      htmltools::htmlEscape(p, attribute = TRUE), sel,
      htmltools::htmlEscape(cops_agent_profile_label(p))))
  }
  sprintf(paste0('<select class="cops-profile-select" ',
                 'data-agent-profile="%s" ',
                 'title="Assign agent profile — installs on the node">%s</select>'),
          htmltools::htmlEscape(asset_id, attribute = TRUE),
          paste(options_html, collapse = ""))
}

#' Certificate state (label + kind + days remaining).
cops_agent_cert_state <- function(asset) {
  exp <- cops_or_dash(asset$certificate_expiry, "")
  serial <- cops_or_dash(asset$certificate_serial, "")
  if (!nzchar(exp) && !nzchar(serial)) {
    return(list(label = "Not Enrolled", kind = "muted", days = NA_real_))
  }
  t <- suppressWarnings(cops_registry_time(exp))
  if (is.na(t)) return(list(label = "Unknown", kind = "muted",
                          days = NA_real_))
  days <- as.numeric(difftime(t, Sys.time(), units = "days"))
  if (days < 0) return(list(label = "Expired", kind = "bad", days = days))
  if (days < 30) return(list(label = sprintf("Expires in %d days",
                                            ceiling(days)),
                           kind = "warn", days = days))
  list(label = sprintf("Valid — %d days left", ceiling(days)),
       kind = "good", days = days)
}

#' Last-seen age as a short human string.
cops_agent_seen_age <- function(ts) {
  t <- suppressWarnings(cops_registry_time(ts))
  if (is.na(t)) return("never")
  s <- as.numeric(difftime(Sys.time(), t, units = "secs"))
  if (s < 60) return(sprintf("%d sec ago", max(0, round(s))))
  if (s < 3600) return(sprintf("%d min ago", round(s / 60)))
  if (s < 86400) return(sprintf("%.1f h ago", s / 3600))
  sprintf("%.1f d ago", s / 86400)
}

#' Provenance badge: where an identity fact came from.
#'
#' confidence tiers: locked/manual → "Configured", authoritative →
#' "Authoritative", validated → "Verified", discovered → "Discovered",
#' heuristic/legacy → "Fallback".  Rendered as a small muted pill with a
#' tooltip naming the source.
cops_agent_prov_badge <- function(source = "", confidence = "") {
  conf <- tolower(cops_or_dash(confidence, "discovered"))
  lab <- switch(conf,
    "locked" = "Configured", "manual" = "Configured",
    "authoritative" = "Authoritative",
    "validated" = "Verified", "verified" = "Verified",
    "discovered" = "Discovered",
    "heuristic" = "Fallback", "legacy" = "Fallback",
    "Discovered")
  kind <- switch(conf,
    "locked" = "info", "manual" = "info",
    "authoritative" = "good", "validated" = "good", "verified" = "good",
    "heuristic" = "warn", "legacy" = "warn",
    "neutral")
  src <- cops_or_dash(source, "")
  span(class = "cops-agent-prov",
       title = if (nzchar(src)) sprintf("Source: %s", src) else NULL,
       cops_ds_pill(lab, kind))
}

#' Identity field row: label, value, provenance badge.
#'
#' @param prov  optional list(source=, confidence=) for the field.
cops_agent_identity_kv <- function(label, value, prov = NULL) {
  v <- cops_or_dash(value, "")
  cops_ds_kv(label, tagList(
    if (nzchar(v)) span(class = "cops-ds-value-mono", v)
    else span(class = "cops-ds-na", "—"),
    if (!is.null(prov) && nzchar(v)) cops_agent_prov_badge(
      prov$source, prov$confidence) else NULL))
}

#' Look up provenance for one field from the provenance rows.
cops_agent_field_prov <- function(provenance, field) {
  if (is.null(provenance) || !is.data.frame(provenance) ||
      !nrow(provenance)) return(NULL)
  hit <- provenance[tolower(as.character(provenance$field)) ==
                    tolower(field), , drop = FALSE]
  if (!nrow(hit)) return(NULL)
  list(source = cops_or_dash(hit$source[1], ""),
       confidence = cops_or_dash(hit$confidence[1], ""))
}

#' Resolve a node name to its registry detail bundle for drawer rendering.
#'
#' One SQLite read — cheap, and safe to call on every drawer open.  Returns
#' NULL when the node has no registry asset (unenrolled / pre-migration).
cops_agent_for_node <- function(node_name, con = NULL) {
  res <- tryCatch(cops_resolve_asset(node_name, con = con),
                  error = function(e) NULL)
  if (is.null(res) || is.null(res$asset)) return(NULL)
  own <- is.null(con)
  if (own) {
    con <- tryCatch(cops_registry_db(), error = function(e) NULL)
    if (is.null(con)) return(NULL)
    tryCatch(cops_registry_init(con), error = function(e) NULL)
    on.exit(cops_registry_close(con))
  }
  asset <- res$asset
  list(
    asset = asset,
    canonical_name = res$canonical_name,
    resolve_source = res$source,
    aliases = tryCatch(cops_registry_aliases_for(asset$asset_id, con),
                       error = function(e) NULL),
    provenance = tryCatch(
      cops_registry_provenance_get(asset$asset_id, con = con),
      error = function(e) NULL),
    history = tryCatch(
      if (exists("cops_asset_history"))
        cops_asset_history(asset$asset_id, con = con) else NULL,
      error = function(e) NULL),
    update_jobs = tryCatch(cops_agent_update_jobs(asset$asset_id, con = con),
                           error = function(e) NULL))
}

#' Capability groups from the asset's capabilities_json for profile display.
#'
#' The agent reports a flat JSON array of dotted names
#' (["agent.update","vm.read","slurm.control",...]).  fromJSON() turns that
#' into an atomic character vector — normalize it into a named logical list
#' so consumers can do caps$agent_update / caps[[k]] safely.  An object form
#' ({"key": true}) is also accepted and used verbatim.
cops_agent_capabilities <- function(asset) {
  raw <- tryCatch(
    jsonlite::fromJSON(cops_or_dash(asset$capabilities_json, "[]")),
    error = function(e) NULL)
  if (is.null(raw) || !length(raw)) return(NULL)
  if (is.list(raw) && !is.null(names(raw)) && any(nzchar(names(raw)))) {
    return(raw)
  }
  keys <- gsub("[^a-z0-9]+", "_", tolower(as.character(raw)))
  keys <- gsub("^_+|_+$", "", keys)
  keys <- keys[nzchar(keys)]
  if (!length(keys)) return(NULL)
  caps <- as.list(stats::setNames(rep(TRUE, length(keys)), keys))
  has <- function(p) any(grepl(p, keys))
  # Roll reported names up into the groups the UI clusters on.
  if (has("^slurm")) caps$slurm <- TRUE
  if (has("^identity")) caps$identity <- TRUE
  if (has("^telemetry") || has("^agent_")) caps$system <- TRUE
  if (has("^user_activity")) caps$user_activity <- TRUE
  if (has("^sel_")) caps$bmc <- TRUE
  if (has("^vm_")) { caps$virt <- TRUE; caps$vm <- TRUE }
  if (has("^guest")) caps$virt <- TRUE
  if (has("^host_reboot")) caps$reboot <- TRUE
  if (has("^host_shutdown")) caps$shutdown <- TRUE
  if (has("uninstall")) caps$uninstall <- TRUE
  caps
}

#' Update lifecycle progress checklist from an update-job row.
#'
#' Lifecycle: QUEUED → DISPATCHED → ACCEPTED → DOWNLOADING → INSTALLING →
#' RESTARTING → VERIFYING → HEALTHY|FAILED|UNCONFIRMED.  Renders the real
#' backend states — an agent that vanishes mid-update reads
#' "Update Unconfirmed", never "successful".  `job` may carry the job row
#' fields (job_id, desired_version, channel, created_at, dispatched_at,
#' finished_at) for a header line and timestamps footer.
cops_agent_update_steps <- function(job_state, message = "", job = NULL) {
  # The staged updater state machine (cops_updater/stager.py G2, Part J)
  # — stage names are persisted verbatim in the job record.  REPAIRING is
  # the corrupt-install branch of INSTALLING and ALREADY_CURRENT the
  # healthy-same-version branch: both occupy the install slot with their
  # own labels rather than separate linear steps.
  states <- c("QUEUED", "ROUTE_PROBING", "DISPATCHED", "STAGING",
              "PACKAGE_VALIDATING", "EXISTING_INSTALL_CHECK",
              "CLEAN_REMOVING", "INSTALLING", "IMPORT_VERIFYING",
              "DISTINFO_RECONCILING", "PROFILE_APPLYING",
              "RESTARTING", "SERVICE_VERIFYING", "PROFILE_STATE_RESET",
              "PROFILE_RECONCILING",
              "HEARTBEAT_WAITING", "COMPLETED")
  labels <- c("Request queued", "Route probed", "Dispatched to node",
              "Wheel staged (exact version)", "Wheel integrity validated",
              "Existing install checked", "Package + state removed",
              "Package installed",
              "Import + file verification", "Old dist-info reconciled",
              "Profile applied (setup)",
              "Agent restarted", "Service verified",
              "Profile state reset", "Profile detected",
              "Profile reconciled", "Post-update heartbeat",
              "Health verified")
  st <- toupper(cops_or_dash(job_state, ""))
  # Legacy heartbeat stage name folds onto the Part J wait stage.
  if (identical(st, "HEARTBEAT")) st <- "HEARTBEAT_WAITING"
  repairing <- identical(st, "REPAIRING")
  current_ok <- identical(st, "ALREADY_CURRENT")
  if (repairing || current_ok) st <- "INSTALLING"
  # Terminal-complete lights every stage (COMPLETED is canonical;
  # SUCCESS/HEALTHY are the legacy equivalents).
  cur <- if (st %in% c("COMPLETED", "SUCCESS", "HEALTHY")) length(states) else
    match(st, states)
  if (repairing && !is.na(cur)) labels[cur] <-
    "Repairing corrupt package install"
  if (current_ok && !is.na(cur)) labels[cur] <-
    "Already current — package skipped (healthy same-version)"
  failed <- st %in% c("FAILED", "UNCONFIRMED", "ROLLED_BACK")
  items <- lapply(seq_along(states), function(i) {
    cls <- "cops-agent-step"
    mark <- "\u25cb"
    if (!is.na(cur) && !failed) {
      if (i < cur || (i == cur && cur == length(states))) {
        cls <- paste(cls, "done"); mark <- "\u2713"
      } else if (i == cur) {
        cls <- paste(cls, "active")
        mark <- shiny::icon("sync", class = "fa-spin")
      }
    }
    if (failed && !is.na(cur) && i == cur) { cls <- paste(cls, "failed")
      mark <- "\u2717" }
    div(class = cls, span(class = "cops-agent-step-mark", mark), labels[i])
  })
  # A detail that merely repeats the job id adds nothing — suppress it.
  if (!is.null(job) && nzchar(message) &&
      identical(cops_registry_str(job$job_id %||% ""), message))
    message <- ""
  header <- NULL
  footer <- NULL
  if (!is.null(job)) {
    ver <- cops_registry_str(job$desired_version %||% "")
    chan <- cops_registry_str(job$channel %||% "")
    header <- div(class = "cops-agent-step-header",
      span(class = "cops-ds-value-mono",
           cops_or_dash(job$job_id, "")),
      if (nzchar(ver) && !identical(ver, "latest"))
        cops_ds_pill(sprintf("-> %s", ver), "info") else NULL,
      if (nzchar(chan)) cops_ds_pill(chan, "neutral") else NULL)
    ts_line <- function(lbl, v) {
      v <- cops_registry_str(v %||% "")
      if (!nzchar(v) || identical(toupper(v), "NA")) return(NULL)
      span(class = "cops-agent-step-ts",
           sprintf("%s %s", lbl, sub("T", " ", sub("\\..*$", "", v))))
    }
    footer <- div(class = "cops-agent-step-footer cops-muted",
      ts_line("queued", job$created_at),
      ts_line("dispatched", job$dispatched_at),
      ts_line("finished", job$finished_at))
  }
  tagList(
    header,
    div(class = "cops-agent-steps", items),
    if (failed) cops_ds_alert(
      sprintf("Update %s%s", tolower(cops_or_dash(job_state, "failed")),
              if (nzchar(message)) paste0(": ", message) else ""),
      kind = "bad") else if (nzchar(message)) div(
        class = "cops-agent-step-detail text-muted", message),
    footer)
}

# ---------------------------------------------------------------------------
# Agent Management — Shiny UI
# ---------------------------------------------------------------------------

#' Manual install/migrate commands shown in Agent Management — the
#' canonical verified-TLS bootstrap from agent_store.R.  Placeholders
#' only, never real secrets.
cops_agent_install_snippet <- function() {
  cops_agent_bootstrap_lines()
}

#' Shiny UI for the Agent Management page.
cops_agent_ui <- function(id) {
  ns <- shiny::NS(id)
  shiny::tagList(
    cops_config_workspace(
      "Agent Management",
      "The COPS Target Agent (pip package cops-agent) is the managed endpoint on every node — reports telemetry, identity and health over its API, heartbeats to COPS, and runs fixed privileged operations only.",
      eyebrow = "Managed node agents",
      class = "cops-config-agents",
      compact = TRUE,
      shiny::tabsetPanel(
        id = ns("agent_tabs"),
        shiny::tabPanel(
          "Fleet",
          cops_config_panel(
            "Agent fleet",
            subtitle = "Registered Target Agents. Search matches every known identity — hostname, FQDN, SSH host, Slurm name, agent and asset ID.",
            icon_name = "server",
            actions = cops_action_button(
              ns("refresh_fleet"), "Refresh",
              icon = shiny::icon("sync"),
              class = "btn btn-sm btn-default"),
            # Admin Center: compact health strip — each count is a
            # clickable filter chip that drives the Status select's
            # existing bound filter (flag OFF renders NULL).
            # Primary action first: the search field is the 80% path
            # (find an agent).  Health chips are the quick status filter;
            # the three selects live behind progressive disclosure — the
            # Status select stays mounted (chips write to it) but hidden
            # until the operator asks for advanced filters.
            shiny::div(class = "cops-agent-fleet-filters",
              shiny::div(class = "cops-agent-fleet-search",
                shiny::textInput(ns("fleet_search"), "Search fleet",
                  placeholder = "Hostname, alias, BMC IP, Slurm name, asset ID…")),
              shiny::tags$details(class = "cops-agent-filters-adv",
                shiny::tags$summary("Filters"),
                shiny::div(class = "cops-agent-filters-fields",
                  shiny::div(class = "cops-agent-fleet-filter",
                    shiny::selectInput(
                      ns("fleet_state"), "Status",
                      choices = c("All", "Healthy", "Offline", "Stale",
                                  "Update Available", "Updating",
                                  "Update Failed", "Certificate Expiring",
                                  "Enrollment Pending"))),
                  shiny::div(class = "cops-agent-fleet-filter",
                    shiny::selectInput(
                      ns("fleet_profile"), "Profile",
                      # Values are the raw profile keys the API filters on;
                      # labels stay human-facing.
                      choices = stats::setNames(
                        c("", COPS_AGENT_PROFILES),
                        c("All", vapply(COPS_AGENT_PROFILES,
                                        cops_agent_profile_label,
                                        character(1)))))),
                  shiny::div(class = "cops-agent-fleet-filter",
                    shiny::selectInput(
                      ns("fleet_cluster"), "Cluster", choices = "All"))))),
            shiny::uiOutput(ns("fleet_health")),
            shiny::uiOutput(ns("fleet_summary")),
            shiny::tags$details(class = "cops-ga-assign",
              shiny::tags$summary("Assign agents to a group"),
              cops_group_assign_ui(ns("ga_fleet"), "Agents")),
            shiny::div(`data-update-input` = ns("row_update"),
                       `data-profile-input` = ns("profile_set"),
                       shiny::uiOutput(ns("fleet_table_ui"))),
            shiny::uiOutput(ns("row_update_out")),
            shiny::br(),
            shiny::uiOutput(ns("fleet_detail")))),
        shiny::tabPanel(
          "Enrollment",
          if (cops_admin_center_enabled()) {
            # Numbered-step rebuild (Phase C): the SAME inputs/outputs
            # inside a guided 1-2-3-4-5 flow; legacy administration lives
            # in the collapsed "Advanced administration" below.
            div(class = "cops-admin-steps",
              cops_admin_step("1", "Prerequisites",
                hint = "What you need before installing.",
                tags$ul(class = "cops-admin-step-list",
                  tags$li("A node that can reach the management edge listener over the management network"),
                  tags$li("The node's real hostname — the agent reports it; it is never inferred"),
                  tags$li("An account with the enroll capability for pre-registration (optional)"))),
              cops_admin_step("2", "Select / pre-register node",
                hint = "Optional — attributes the install job to you; the node claims it on bootstrap.",
                tagList(
                  div(class = "cops-agent-fleet-filters",
                    div(class = "cops-agent-fleet-search",
                      shiny::textInput(ns("pre_host"), "Node hostname",
                        placeholder = "the node's real hostname")),
                    div(class = "cops-agent-fleet-filter",
                      shiny::br(),
                      cops_action_button(ns("pre_register"),
                        "Register install", icon = shiny::icon("clipboard-check"),
                        class = "btn btn-sm btn-default"))),
                  shiny::uiOutput(ns("pre_register_out")))),
              cops_admin_step("3", "Install command",
                hint = "Paste the command on the node — copying does not run the command.",
                div(class = "cops-sensitive",
                  shiny::uiOutput(ns("install_out")))),
              cops_admin_step("4", "Monitor",
                hint = "Progress appears in Jobs as the node reports each bootstrap stage. Assets below have called in but not completed enrollment.",
                cops_config_panel(
                  "Pending enrollment",
                  icon_name = "hourglass-half",
                  DT::dataTableOutput(ns("pending_table")))),
              cops_admin_step("5", "Verify",
                hint = "The node is enrolled when it heartbeats in — it appears in Fleet with a health state.",
                shiny::uiOutput(ns("enroll_verify"))))
          } else {
          cops_config_panel(
            "Install COPS Agent",
            subtitle = "Install the Target Agent on a new node — paste the command on the node, then watch progress in Jobs. No credential rides the command; the node opens its own bootstrap session.",
            icon_name = "rocket",
            shiny::uiOutput(ns("install_out")),
            shiny::tags$details(
              class = "cops-advanced",
              shiny::tags$summary(
                "Pre-register a node (optional — attributes the install job to you)"),
              shiny::div(class = "cops-agent-fleet-filters",
                shiny::div(class = "cops-agent-fleet-search",
                  shiny::textInput(ns("pre_host"), "Node hostname",
                    placeholder = "the node's real hostname")),
                shiny::div(class = "cops-agent-fleet-filter",
                  shiny::br(),
                  cops_action_button(ns("pre_register"),
                    "Register install", icon = shiny::icon("clipboard-check"),
                    class = "btn btn-sm btn-default"))),
              shiny::uiOutput(ns("pre_register_out"))))
          },
          if (!cops_admin_center_enabled())
            cops_config_panel(
              "Pending enrollment",
              subtitle = "Assets that heartbeated or were imported but have not completed enrollment.",
              icon_name = "hourglass-half",
              DT::dataTableOutput(ns("pending_table"))),
          shiny::tags$details(
            class = "cops-advanced",
            shiny::tags$summary(
              "Advanced administration — repository keys & legacy migration"),
            cops_config_panel(
              "Repository keys",
              subtitle = "A repo key unlocks the pip package index only — it is not enrollment authority. The one-command install above mints short-lived credentials automatically; manual keys are for advanced flows only.",
              icon_name = "key",
              shiny::fluidRow(
                shiny::column(3, shiny::textInput(
                  ns("rk_note"), "Note", placeholder = "e.g. prod fleet")),
                shiny::column(3, shiny::br(), cops_action_button(
                  ns("gen_repokey"), "Generate Repo Key",
                  icon = shiny::icon("key"),
                  class = "btn btn-sm btn-default"))),
              shiny::uiOutput(ns("repokey_out")),
              shiny::br(),
              DT::dataTableOutput(ns("repokey_table"))),
            cops_config_panel(
              "Manual bootstrap & legacy migration",
              subtitle = "Two-credential manual install (repo key + enrollment token) and the RPM-era --migrate path — kept for advanced/disaster-recovery use. Fresh nodes should use the install command above.",
              icon_name = "terminal",
              div(class = "cops-ds-code-block", shiny::tags$pre(
                cops_agent_install_snippet())),
              shiny::tags$button(
                class = "btn btn-default btn-xs",
                onclick = sprintf(
                  "navigator.clipboard&&navigator.clipboard.writeText(%s)",
                  jsonlite::toJSON(cops_agent_install_snippet(),
                                   auto_unbox = TRUE)),
                shiny::icon("copy"), " Copy commands")))),
        shiny::tabPanel(
          "Updates",
          if (cops_admin_center_enabled()) {
            # Four-step planner (Phase C): release -> scope -> eligibility
            # dry-run on an explicit click -> review & dispatch.  The
            # Update button lives in step 4 and stays disabled until the
            # dry-run ran — nothing dispatches before review.
            div(class = "cops-admin-steps",
              cops_admin_step("1", "Choose release",
                hint = "Pick a published release, or let 'latest' resolve to the newest production release.",
                shiny::uiOutput(ns("upd_release_ui"))),
              cops_admin_step("2", "Choose scope",
                hint = "Target a single agent or the whole fleet.",
                tagList(
                  shiny::selectInput(
                    ns("upd_mode"), "Target",
                    choices = c("Single agent" = "single",
                                "Fleet (Update All)" = "fleet")),
                  shiny::uiOutput(ns("upd_asset_ui")))),
              cops_admin_step("3", "Check eligibility",
                hint = "Dry-run of the same fleet planner dispatch uses — see exactly who will update before anything is sent.",
                tagList(
                  cops_action_button(ns("upd_check"), "Check eligibility",
                    icon = shiny::icon("search"),
                    class = "btn btn-sm btn-default"),
                  shiny::uiOutput(ns("upd_preview")))),
              cops_admin_step("4", "Review & dispatch",
                hint = "Review the scope summary, then dispatch — the shared confirmation overlays the final send.",
                tagList(
                  shiny::uiOutput(ns("upd_review")),
                  shiny::uiOutput(ns("upd_go_ui")),
                  shiny::uiOutput(ns("upd_out")),
                  shiny::uiOutput(ns("upd_all_out")))))
          } else {
          # Guided two-column rollout flow: plan in the left rail, review
          # & dispatch on the right — plan → verify → send, left to right.
          shiny::div(class = "cops-agent-upd-grid",
            shiny::div(class = "cops-agent-upd-plan",
              cops_config_panel(
                "Plan update",
                subtitle = "Pick a published release or let 'latest' resolve to the newest production release, then target a single agent or the fleet.",
                icon_name = "arrow-up",
                shiny::uiOutput(ns("upd_release_ui")),
                shiny::selectInput(
                  ns("upd_mode"), "Target",
                  choices = c("Single agent" = "single",
                              "Fleet (Update All)" = "fleet")),
                shiny::uiOutput(ns("upd_asset_ui")),
                shiny::div(class = "cops-agent-upd-go",
                  shiny::uiOutput(ns("upd_go_ui"))))),
            shiny::div(class = "cops-agent-upd-review",
              cops_config_panel(
                "Review & dispatch",
                subtitle = "Eligibility dry-run of the same fleet planner dispatch uses — see exactly who will update before anything is sent.",
                icon_name = "search",
                shiny::uiOutput(ns("upd_preview")),
                shiny::uiOutput(ns("upd_out")),
                shiny::uiOutput(ns("upd_all_out")))))
          },
          cops_config_panel(
            "Release adoption",
            subtitle = "Fleet coverage for the newest registered release — read-only; updates dispatch only from an explicit operator action.",
            icon_name = "layer-group",
            shiny::uiOutput(ns("rollout_progress"))),
          cops_config_panel(
            "Update jobs",
            subtitle = "Per-asset update jobs, newest first. Select a failed job to retry.",
            icon_name = "list",
            actions = cops_action_button(
              ns("job_retry"), "Retry selected job",
              icon = shiny::icon("redo"),
              class = "btn btn-sm btn-warning"),
            shiny::uiOutput(ns("job_retry_out")),
            DT::dataTableOutput(ns("jobs_table"))))))
  )
}

# ---------------------------------------------------------------------------
# Agent Management — Shiny server
# ---------------------------------------------------------------------------

#' Display-ready fleet table data frame (HTML pills pre-rendered).
cops_agent_fleet_display <- function(agents, aliases_map = NULL) {
  if (is.null(agents) || !is.data.frame(agents) || !nrow(agents)) {
    return(data.frame())
  }
  node_names <- cops_or_dash_vec(agents$inventory_name)
  # Prefer real hostnames over asset_ids — an agent-minted asset still
  # has a usable identity even when it never joined the inventory.
  for (fb in c("os_hostname", "fqdn", "ssh_host")) {
    miss <- node_names == "—"
    node_names[miss] <- cops_or_dash_vec(agents[[fb]])[miss]
  }
  node_names[node_names == "—"] <- cops_or_dash_vec(agents$asset_id)[
    node_names == "—"]
  # Missing-column safe accessor — remote API rows may omit newer fields.
  colv <- function(nm) {
    if (nm %in% names(agents)) agents[[nm]] else rep("", nrow(agents))
  }
  # One read-only registry pass classifies every asset's migration posture
  # (interrupted-rollout detection).  Empty map when unavailable.
  migration_map <- if (exists("cops_migration_class_map", mode = "function"))
    tryCatch(cops_migration_class_map(), error = function(e) list()) else list()
  out <- data.frame(
    Node = node_names,
    Profile = vapply(seq_len(nrow(agents)), function(i) {
      # Enrolled agents get a profile dropdown — changing it dispatches
      # set-profile (agent re-installs with the new profile).  Pending /
      # route-less rows keep the plain label.
      st <- as.character(colv("status")[i] %||% "")
      aid_agent <- cops_registry_str(colv("agent_id")[i] %||% NA)
      if (!is.na(aid_agent) && nzchar(aid_agent) &&
          !identical(st, "enrollment_pending")) {
        return(cops_agent_profile_select(agents$asset_id[i],
                                         colv("profile")[i]))
      }
      cops_agent_profile_label(colv("profile")[i])
    }, character(1)),
    Location = vapply(seq_len(nrow(agents)), function(i) {
      rk <- cops_registry_str(colv("rack")[i] %||% NA)
      ru <- cops_registry_str(colv("ru")[i] %||% NA)
      if (!is.na(rk) && nzchar(rk) && !is.na(ru) && nzchar(ru))
        sprintf("%s / U%s", rk, ru) else "Unracked"
    }, character(1)),
    State = vapply(seq_len(nrow(agents)), function(i) {
      as.character(cops_ds_pill(colv("state_label")[i],
                                cops_agent_state_kind(colv("state_label")[i])))
    }, character(1)),
    `Agent` = cops_or_dash_vec(colv("agent_version")),
    Installed = cops_or_dash_vec(colv("installed_version")),
    Release = vapply(colv("desired_version"), function(v) {
      if (identical(cops_registry_str(v %||% ""), "latest"))
        cops_or_dash(cops_agent_latest_published(), "latest")
      else cops_or_dash(v)
    }, character(1)),
    `Last Seen` = vapply(seq_len(nrow(agents)), function(i)
      cops_agent_seen_age(agents$last_seen[i]), character(1)),
    Migration = vapply(seq_len(nrow(agents)), function(i) {
      cls <- migration_map[[agents$asset_id[i]]]
      if (is.null(cls)) return('<span class="cops-muted">—</span>')
      lab <- cops_humanize_id(cls$class)
      as.character(span(title = cls$recommendation,
        cops_ds_pill(lab, cops_migration_class_kind(cls$class))))
    }, character(1)),
    Cluster = cops_or_dash_vec(agents$cluster),
    `Slurm Name` = cops_or_dash_vec(agents$slurm_name),
    `SSH Host` = cops_or_dash_vec(agents$ssh_host),
    Certificate = vapply(seq_len(nrow(agents)), function(i) {
      cs <- cops_agent_cert_state(as.list(agents[i, , drop = FALSE]))
      as.character(cops_ds_pill(cs$label, cs$kind))
    }, character(1)),
    Update = vapply(seq_len(nrow(agents)), function(i) {
      st <- as.character(colv("status")[i] %||% "")
      aid_agent <- cops_registry_str(colv("agent_id")[i] %||% NA)
      has_route <- !is.na(aid_agent) && nzchar(aid_agent)
      if (!has_route || identical(st, "enrollment_pending"))
        return('<span class="cops-muted">—</span>')
      sprintf(paste0('<button type="button" ',
                     'class="btn btn-xs btn-primary" ',
                     'data-agent-update="%s">Update</button>'),
              htmltools::htmlEscape(agents$asset_id[i]))
    }, character(1)),
    check.names = FALSE, stringsAsFactors = FALSE)
  # Every alias for the asset lands in a searchable identities column.
  out$Identities <- vapply(seq_len(nrow(agents)), function(i) {
    als <- if (!is.null(aliases_map)) aliases_map[[agents$asset_id[i]]] else NULL
    blob <- unique(na.omit(c(agents$inventory_name[i], agents$os_hostname[i],
                           agents$fqdn[i], agents$ssh_host[i],
                           agents$slurm_name[i], agents$agent_id[i],
                           agents$asset_id[i], als)))
    paste(blob, collapse = " ")
  }, character(1))
  out
}

#' NA-safe vector → display character ("—" for empty).
cops_or_dash_vec <- function(x) {
  x <- as.character(x %||% character(0))
  x[is.na(x) | !nzchar(x)] <- "—"
  x
}

#' Fleet state map: every known name/alias → state_label.
#'
#' One SQLite read — used by the rack view to paint a single compact agent
#' dot per node without per-slot lookups.  Empty map when the registry is
#' unavailable.
cops_agent_state_map <- function() {
  tryCatch({
    fleet <- cops_agent_fleet()
    if (is.null(fleet) || !nrow(fleet)) return(list())
    con <- cops_registry_db(); cops_registry_init(con)
    on.exit(cops_registry_close(con))
    als <- cops_registry_query(con, "SELECT asset_id, alias FROM aliases")
    amap <- split(as.character(als$alias), as.character(als$asset_id))
    m <- list()
    for (i in seq_len(nrow(fleet))) {
      lab <- as.character(fleet$state_label[i])
      names_i <- unique(na.omit(c(
        as.character(fleet$inventory_name[i]),
        as.character(fleet$os_hostname[i]),
        as.character(fleet$fqdn[i]),
        as.character(fleet$ssh_host[i]),
        as.character(fleet$slurm_name[i]),
        amap[[fleet$asset_id[i]]])))
      for (nm in names_i) if (nzchar(nm)) m[[nm]] <- lab
    }
    m
  }, error = function(e) list())
}

#' Discovered-identity map: inventory name → discovered fields.
#'
#' Used by the inventory table to show agent-discovered values underneath
#' empty configured cells (SSH host, OS hostname, FQDN, Slurm name,
#' cluster).  Configured values always win; this map only fills gaps.
cops_agent_discovery_map <- function() {
  tryCatch({
    con <- cops_registry_db(); cops_registry_init(con)
    on.exit(cops_registry_close(con))
    assets <- cops_registry_list_assets(con = con)
    if (!nrow(assets)) return(list())
    als <- cops_registry_query(con, "SELECT asset_id, alias FROM aliases")
    amap <- split(as.character(als$alias), as.character(als$asset_id))
    m <- list()
    for (i in seq_len(nrow(assets))) {
      a <- as.list(assets[i, , drop = FALSE])
      rec <- list(
        ssh_host = cops_or_dash(a$ssh_host, ""),
        os_hostname = cops_or_dash(a$os_hostname, ""),
        fqdn = cops_or_dash(a$fqdn, ""),
        slurm_name = cops_or_dash(a$slurm_name, ""),
        cluster = cops_or_dash(a$cluster, ""))
      keys <- unique(na.omit(c(as.character(a$inventory_name),
                               amap[[a$asset_id]])))
      for (k in keys) if (nzchar(k)) m[[k]] <- rec
    }
    m
  }, error = function(e) list())
}

#' Compact agent dot for a rack node name (NULL when no agent is known).
cops_agent_rack_dot <- function(node_name, state_map) {
  lab <- state_map[[node_name]]
  if (is.null(lab) || !nzchar(lab)) return(NULL)
  span(class = paste("cops-rack-agent-dot",
                     cops_agent_state_kind(lab)),
       title = sprintf("Agent: %s", lab))
}

#' Agent read path: in-process services on the management host, or the
#' read-only command whitelist on the agent-edge listener when the local
#' registry is empty/absent (remote UI instances — e.g. OnDemand apps on
#' other hosts — whose local registry is empty).  COPS_AGENT_API forces
#' the mode explicitly: a URL for remote, "" for in-process.
cops_registry_local_ready <- function() {
  p <- tryCatch(cops_registry_path(), error = function(e) "")
  if (!nzchar(p) || !file.exists(p)) return(FALSE)
  tryCatch({
    con <- DBI::dbConnect(RSQLite::SQLite(), p)
    on.exit(DBI::dbDisconnect(con))
    n <- tryCatch(
      DBI::dbGetQuery(con, "SELECT COUNT(*) n FROM assets")$n[1],
      error = function(e) 0L)
    isTRUE(n > 0)
  }, error = function(e) FALSE)
}

cops_agent_api_base <- function() {
  env <- Sys.getenv("COPS_AGENT_API", NA)
  if (!is.na(env)) return(trimws(env))
  if (cops_registry_local_ready()) return("")
  cops_mgmt_edge()
}

cops_agent_api <- function(local, command, args = character(0),
                           actor = "") {
  base <- cops_agent_api_base()
  if (nzchar(base)) {
    return(cops_call(command, args = args, actor = actor, base = base))
  }
  local()
}

#' Convert a simplifyVector=FALSE list-of-rows payload back to a
#' data.frame (remote-mode responses arrive as JSON row lists).
cops_rows_to_df <- function(rows) {
  if (is.data.frame(rows)) return(rows)
  if (!is.list(rows) || !length(rows)) return(data.frame())
  nms <- unique(unlist(lapply(rows, names), use.names = FALSE))
  if (!length(nms)) return(data.frame())
  mat <- lapply(rows, function(r) {
    lapply(nms, function(n) {
      v <- r[[n]]
      if (is.null(v) || !length(v)) return(NA)
      if (is.list(v)) v <- as.character(jsonlite::toJSON(v, auto_unbox = TRUE))
      v[[1]]
    })
  })
  df <- as.data.frame(do.call(rbind, mat), stringsAsFactors = FALSE,
                      check.names = FALSE)
  names(df) <- nms
  df
}

#' Aliases grouped per asset_id for fleet search.
cops_agent_alias_map <- function() {
  tryCatch({
    con <- cops_registry_db(); cops_registry_init(con)
    on.exit(cops_registry_close(con))
    df <- cops_registry_query(con, "SELECT asset_id, alias FROM aliases")
    if (!nrow(df)) return(list())
    split(as.character(df$alias), as.character(df$asset_id))
  }, error = function(e) list())
}

#' Shiny server logic for the Agent Management page.
#'
#' @param actor  reactive returning the authenticated session username.
cops_agent_server <- function(id, actor) {
  shiny::moduleServer(id, function(input, output, session) {
    who <- function() cops_or_dash(if (is.reactive(actor)) actor() else actor,
                                   "admin")

    # The fleet table is API-backed: the browser pages /api/v1/assets and
    # renders visible rows only.  Nothing on the server keeps a fleet
    # dataframe for the table — KPIs are SQL aggregates, pickers are
    # bounded queries, and row actions/keyset navigation are keyed by
    # asset_id.
    fleet_error <- shiny::reactiveVal(NULL)
    fleet_refresh <- shiny::reactiveVal(0L)

    remote <- function() nzchar(cops_agent_api_base())
    refresh_all <- function() {
      fleet_refresh(fleet_refresh() + 1L)
      refresh_repokeys()
      cops_paged_refresh(session, session$ns("fleet_api_table"))
    }
    shiny::observeEvent(input$refresh_fleet, refresh_all(), ignoreInit = FALSE)

    shiny::observe({
      shiny::updateSelectInput(session, "fleet_cluster",
        choices = c("All", cops_asset_clusters()))
    })

    # --- group patch-assign (ga_fleet_*) ------------------------------------
    # Bulk-assign agent-registered assets to a group.  Same write path as
    # the layout modal and the chassis-groups panel — the registry's
    # derived `cluster` cell (collectors only fill empty cells).
    shiny::observe({
      shiny::updateSelectizeInput(session, "ga_fleet_members",
        server = TRUE,
        choices = tryCatch(cops_agent_member_choices(),
                           error = function(e) character(0)))
      shiny::updateSelectInput(session, "ga_fleet_group",
        choices = c("(unassign)" = "",
                    tryCatch(cops_group_choices(),
                             error = function(e) character(0)),
                    "Custom…" = "custom"))
    })

    output$ga_fleet_custom_ui <- shiny::renderUI({
      if (identical(input$ga_fleet_group, "custom"))
        shiny::textInput(session$ns("ga_fleet_custom"), "Custom group",
                         placeholder = "e.g. baremetal", width = "160px")
      else NULL
    })

    output$ga_fleet_result <- shiny::renderUI(NULL)

    shiny::observeEvent(input$ga_fleet_apply, {
      grp <- cops_or_dash(input$ga_fleet_group, "")
      if (identical(grp, "custom"))
        grp <- trimws(cops_or_dash(input$ga_fleet_custom, ""))
      res <- cops_group_assign_apply(input$ga_fleet_members, grp,
                                     actor = who())
      if (!isTRUE(res$ok) && !isTRUE(res$assigned > 0)) {
        output$ga_fleet_result <- shiny::renderUI(
          div(class = "cops-commission-error",
              cops_or_dash(res$error, paste(res$errors, collapse = "; "))))
        return()
      }
      output$ga_fleet_result <- shiny::renderUI(
        if (isTRUE(res$failed > 0)) div(class = "cops-commission-error",
          sprintf("%d assigned; %d failed: %s", res$assigned, res$failed,
                  paste(res$errors, collapse = "; ")))
        else NULL)
      shiny::showNotification(sprintf("Group %s: %d agent(s) assigned",
        if (nzchar(grp)) grp else "(unassigned)", res$assigned),
        type = "message", duration = 3)
      refresh_all()
    }, ignoreInit = TRUE)

    # The Updates tab binds lazily, so its pickers take their
    # choices at render time — init-time updateSelectInput messages are
    # dropped for inputs that are not yet bound.
    output$upd_release_ui <- shiny::renderUI({
      shiny::selectInput(session$ns("upd_release"), "Release",
        choices = tryCatch(cops_agent_release_choices(),
                           error = function(e)
                             c("Latest release" = "latest")))
    })
    output$upd_asset_ui <- shiny::renderUI({
      if (!identical(input$upd_mode, "single")) return(NULL)
      shiny::selectInput(session$ns("upd_asset"), "Asset",
        choices = tryCatch(cops_asset_picker_choices(),
                           error = function(e) ""))
    })
    output$fleet_summary <- shiny::renderUI({
      fleet_refresh()  # refresh button re-aggregates
      fc <- tryCatch(cops_fleet_label_counts(), error = function(e) NULL)
      if (is.null(fc)) {
        return(cops_ds_alert("fleet summary unavailable", "warn"))
      }
      if (!isTRUE(fc$total > 0)) {
        return(shiny::p(class = "cops-muted",
          "No registered agents yet. Inventory rows appear once identity ",
          "refresh runs; enrolled agents heartbeat into the fleet."))
      }
      cnt <- function(...) sum(unlist(fc$counts[c(...)] %||% list(0L)))
      tagList(
        div(class = "cops-ds-kpi-grid",
          cops_ds_kpi("Fleet", fc$total, kind = "neutral"),
          cops_ds_kpi("Healthy", cnt("Healthy"), kind = "good"),
          cops_ds_kpi("Attention",
                      cnt("Offline", "Update Failed"),
                      kind = if (cnt("Offline", "Update Failed") > 0)
                        "bad" else "good"),
          cops_ds_kpi("Updates", cnt("Update Available"), kind = "info"),
          cops_ds_kpi("Pending", cnt("Enrollment Pending"),
                      kind = "neutral")))
    })

    # Admin Center: compact health strip — each count is a clickable
    # filter chip (data-fleet-chip -> the bound Status select).  Flag OFF
    # returns NULL so the legacy fleet tab is unchanged.
    output$fleet_health <- shiny::renderUI({
      if (!isTRUE(cops_admin_center_enabled())) return(NULL)
      fleet_refresh()
      fc <- tryCatch(cops_fleet_label_counts(), error = function(e) NULL)
      if (is.null(fc)) {
        return(cops_state_error("Fleet health",
          "Fleet counts are unavailable right now."))
      }
      if (!isTRUE(fc$total > 0)) return(NULL)
      cnt <- function(...) sum(unlist(fc$counts[c(...)] %||% list(0L)))
      sel <- paste0("#", session$ns("fleet_state"))
      chip <- function(label, value, n) {
        shiny::tags$button(type = "button",
          class = "cops-admin-chip is-quiet",
          `data-fleet-chip` = value, `data-target` = sel,
          `aria-pressed` = "false",
          label, shiny::span(class = "cops-admin-chip-count", n))
      }
      # Zero-count chips spend attention to say nothing — only states
      # that actually exist in the fleet render as filters ("All" always
      # stays so the reset affordance is never lost).
      chips <- Filter(Negate(is.null), list(
        chip("All", "All", fc$total),
        if (cnt("Healthy") > 0) chip("Healthy", "Healthy", cnt("Healthy")),
        if (cnt("Stale") > 0) chip("Stale", "Stale", cnt("Stale")),
        if (cnt("Offline") > 0)
          chip("Unreachable", "Offline", cnt("Offline")),
        if (cnt("Certificate Expiring") > 0)
          chip("Cert expiring", "Certificate Expiring",
               cnt("Certificate Expiring"))))
      div(class = "cops-admin-strip cops-admin-strip-flat cops-admin-chip-row",
          role = "group", `aria-label` = "Fleet health filters",
          chips)
    })

    # Server-paginated fleet table — JS fetches /api/v1/assets with the
    # filter inputs bound client-side; cursor stack lives in the browser.
    output$fleet_table_ui <- shiny::renderUI({
      ns <- session$ns
      admin <- isTRUE(cops_admin_center_enabled())
      cfg <- list(
        kind = "agents",
        endpoint = "api/v1/assets",
        limit = 25L,
        pageSizes = c(25L, 50L, 100L),
        sort = "hostname", direction = "asc",
        detailInput = ns("fleet_view"),
        canProfile = TRUE,
        profiles = as.list(COPS_AGENT_PROFILES),
        profileLabels = as.list(cops_profile_label_map()),
        emptyText = "No Agents match this filter.",
        emptyHint = "Try clearing a filter or widening the search.",
        columns = list(
          list(key = "node", label = "Node", sort = "hostname"),
          list(key = "profile", label = "Profile", sort = "profile"),
          list(key = "location", label = "Location"),
          list(key = "state", label = "State", sort = "state"),
          # One Version cell (installed → release); running agent
          # version + Slurm/SSH identity live in the row detail —
          # they stay searchable through the Identities blob.
          list(key = "version", label = "Version"),
          list(key = "seen", label = "Last Seen", sort = "last_seen"),
          list(key = "cluster", label = "Cluster"),
          list(key = "cert", label = "Certificate"),
          list(key = "actions", label = "")),
        bindFilters = list(
          list(param = "q", sel = paste0("#", ns("fleet_search")),
               debounce = 280L),
          list(param = "state", sel = paste0("#", ns("fleet_state"))),
          list(param = "profile", sel = paste0("#", ns("fleet_profile"))),
          list(param = "cluster", sel = paste0("#", ns("fleet_cluster")))))
      if (admin) {
        cfg$key <- "admin-agents"
        cfg$caption <- "Agent fleet"
        cfg$description <- "Registered Target Agents — health, version, and last-seen at a glance."
        cfg$rowMenuMin <- 2L   # Update + View collapse into the row menu
      }
      tagList(
        shiny::div(id = ns("fleet_api_table"),
                   class = "cops-asset-table-wrap"),
        shiny::tags$script(shiny::HTML(sprintf(
          paste0("(function(){var el=document.getElementById(%s);",
                 "if(!el)return;",
                 "var mk=(%s&&window.CopsAdminTable)?window.CopsAdminTable.create:window.CopsPagedTable?window.CopsPagedTable.create:null;",
                 "if(!mk)return;",
                 "var ctl=mk.call(%s?window.CopsAdminTable:window.CopsPagedTable,el,%s);",
                 "if(%s&&ctl){ctl.cfg.card=function(r){",
                 "var nm=r.inventory_name||r.canonical_hostname||r.os_hostname||r.fqdn||r.ssh_host||r.asset_id;",
                 "return{title:nm||'—',status:r.state_label||r.status||'',",
                 "freshness:(r.last_seen?('seen '+r.last_seen):''),",
                 "fields:[",
                 "{label:'Agent',value:(r.agent_version||'')},",
                 "{label:'Installed',value:(r.installed_version||'')},",
                 "{label:'Profile',value:(r.desired_profile||r.profile||'auto')},",
                 "{label:'Cluster',value:(r.cluster||'')}],",
                 "primaryAction:{label:'View details'}};};}",
                 "})();"),
          jsonlite::toJSON(ns("fleet_api_table"), auto_unbox = TRUE),
          if (admin) "true" else "false",
          if (admin) "true" else "false",
          jsonlite::toJSON(cfg, auto_unbox = TRUE),
          if (admin) "true" else "false"))))
    })

    # Lazy detail — the View button carries asset_id through the delegated
    # data-cops-input channel; the lookup is a single registry read.
    fleet_view_id <- shiny::reactiveVal(NULL)
    shiny::observeEvent(input$fleet_view, {
      fleet_view_id(cops_registry_str(input$fleet_view))
    }, ignoreInit = TRUE)

    output$fleet_detail <- shiny::renderUI({
      asset_id <- fleet_view_id()
      if (is.null(asset_id) || !nzchar(asset_id)) return(NULL)
      res <- cops_agent_api(function() cops_svc_agent_get(asset_id, who()),
                            "agent-get", args = asset_id, actor = who())
      if (!isTRUE(res$ok)) {
        return(cops_ds_alert(res$error$message %||% "lookup failed", "warn"))
      }
      cops_agent_detail_ui(res$data, show_actions = FALSE)
    })

    # --- Enrollment --------------------------------------------------------
    # The install commands carry no credential — the node creates its
    # own bootstrap session via POST /api/v1/bootstrap/begin after the
    # script starts; the Job appears when the node calls in.
    output$install_out <- shiny::renderUI({
      cmds <- tryCatch(cops_agent_install_commands(),
                       error = function(e) NULL)
      if (is.null(cmds)) {
        return(cops_ds_alert("install commands unavailable", "warn"))
      }
      copy_btn <- function(cmd) shiny::tags$button(
        class = "btn btn-default btn-xs",
        onclick = sprintf(
          "navigator.clipboard&&navigator.clipboard.writeText(%s)",
          jsonlite::toJSON(cmd, auto_unbox = TRUE)),
        shiny::icon("copy"), " Copy")
      tagList(
        div(class = "cops-agent-install-hint",
          "Agent profile: Auto detect — the agent identifies its role from real machine facts (hardware, virtualization, storage, Slurm), never hostname patterns."),
        shiny::tags$p(class = "cops-muted",
          shiny::tags$strong("Install command (works with or without DNS):")),
        div(class = "cops-ds-code-block",
          shiny::tags$pre(class = "cops-agent-bootstrap",
                          cmds$hostname)),
        copy_btn(cmds$hostname),
        shiny::tags$p(class = "cops-muted", style = "margin-top:10px",
          "On a node with no DNS the installer pins a tagged /etc/hosts record to the proven edge address so the management name resolves."),
        shiny::tags$details(class = "cops-advanced", shiny::tags$summary(
          "How the first bootstrap is secured"),
          shiny::tags$ul(class = "cops-agent-adv",
            shiny::tags$li("Install mode: first-time HTTP bootstrap → HTTPS/mTLS — HTTP is the installer fetch + bootstrap-begin only, never an agent transport"),
            shiny::tags$li("Management network: edge listener binding (upstream owns network policy)"),
            shiny::tags$li(sprintf("HTTPS edge: %s", cops_or_dash(cmds$edge_https))),
            shiny::tags$li(sprintf("Version: %s", cops_or_dash(cmds$version, "latest"))),
            shiny::tags$li("The command carries no credential — the node opens its own session and is fingerprint/CA-verified before any install credential is issued"))),
        shiny::p(class = "cops-muted", style = "margin-top:8px",
          "Progress appears in Jobs as the node reports each stage ",
          "(network selection, profile detection, enrollment, verify)."))
    })

    # Pre-registration is the only installer-attribution channel: a
    # WAITING_FOR_NODE job journaled for this hostname carries the
    # operator as actor; the node's bootstrap-begin claims it — nothing
    # rides the rendered command.
    pre_state <- shiny::reactiveVal(NULL)
    shiny::observeEvent(input$pre_register, {
      hn <- trimws(cops_or_dash(input$pre_host, ""))
      if (!nzchar(hn)) {
        pre_state(list(ok = FALSE,
                       error = list(message = "hostname required")))
        return()
      }
      pre_state(cops_agent_install_begin(
        hostname = hn, actor = who()))
    })
    output$pre_register_out <- shiny::renderUI({
      res <- pre_state()
      if (is.null(res)) return(NULL)
      if (!isTRUE(res$ok)) {
        return(cops_ds_alert(cops_or_dash(
          res$error$message %||% res$message, "registration failed"),
          "bad"))
      }
      cops_ds_alert(sprintf(
        "Install job %s is waiting for %s — run the install command on the node; it claims this job (install attributed to you).",
        cops_or_dash(res$data$job_id),
        cops_or_dash(input$pre_host)), "good")
    })

    repokeys <- shiny::reactiveVal(data.frame())
    repokey_state <- shiny::reactiveVal(NULL)
    refresh_repokeys <- function() {
      res <- cops_svc_repo_key_list(actor = who())
      if (isTRUE(res$ok)) repokeys(res$data$keys %||% data.frame())
    }
    shiny::observeEvent(input$gen_repokey, {
      res <- cops_svc_repo_key_create(note = input$rk_note, actor = who())
      repokey_state(res)
      refresh_repokeys()
    })
    output$repokey_out <- shiny::renderUI({
      res <- repokey_state()
      if (is.null(res)) return(NULL)
      if (!isTRUE(res$ok)) {
        return(cops_ds_alert(res$error$message %||%
                               "repo key generation failed", "bad"))
      }
      d <- res$data
      tagList(
        cops_ds_card(title = "Repository key (shown once)", compact = TRUE,
          cops_ds_dl(
            cops_ds_kv("Key", span(class = "cops-ds-value-mono", d$key)),
            cops_ds_kv("Note", cops_or_dash(d$note)),
            cops_ds_kv("Expires", cops_or_dash(d$expires_at, "never")),
            cops_ds_kv("CA fingerprint",
                       cops_or_dash(d$ca_fingerprint))),
          shiny::p(class = "cops-muted",
            "Repository key — package download access only. Enrollment ",
            "requires a separate enrollment token (enr-*)."),
          shiny::tags$pre(class = "cops-agent-bootstrap", d$bootstrap)))
    })
    output$repokey_table <- DT::renderDataTable({
      df <- repokeys()
      if (!is.data.frame(df) || !nrow(df)) return(data.frame(Note = character(0)))
      data.frame(Key = cops_or_dash_vec(df$key_prefix),
                 Note = cops_or_dash_vec(df$note),
                 `Created By` = cops_or_dash_vec(df$created_by),
                 Created = cops_or_dash_vec(df$created_at),
                 Expires = cops_or_dash_vec(df$expires_at),
                 Status = ifelse(df$revoked == 1, "revoked", "active"),
                 check.names = FALSE, stringsAsFactors = FALSE)
    }, options = list(pageLength = 10, dom = "tip"), rownames = FALSE)

    output$pending_table <- DT::renderDataTable({
      df <- tryCatch(cops_pending_assets(), error = function(e) NULL)
      if (is.null(df) || !nrow(df)) return(data.frame(Note = character(0)))
      host <- cops_or_dash_vec(df$inventory_name)
      miss <- host == "—"
      host[miss] <- cops_or_dash_vec(df$canonical_hostname)[miss]
      host[miss] <- cops_or_dash_vec(df$os_hostname)[miss]
      data.frame(Asset = host,
                 `Asset ID` = cops_or_dash_vec(df$asset_id),
                 Cluster = cops_or_dash_vec(df$cluster),
                 `First Seen` = cops_or_dash_vec(df$created_at),
                 check.names = FALSE, stringsAsFactors = FALSE)
    }, options = list(pageLength = 10, dom = "tip"), rownames = FALSE)

    # Admin Center step 5 — recently enrolled agents as the verify
    # signal (read-only registry read, newest heartbeats first).
    output$enroll_verify <- shiny::renderUI({
      fleet_refresh()
      res <- cops_agent_api(
        function() cops_svc_agent_list(who()),
        "agent-list", actor = who())
      if (!isTRUE(res$ok)) {
        return(cops_state_error("Enrollment verify",
          cops_or_dash(res$error$message %||% res$message,
                       "fleet lookup failed")))
      }
      df <- cops_rows_to_df(res$data$agents %||% res$data)
      if (!is.data.frame(df) || !nrow(df) || !("agent_id" %in% names(df))) {
        return(cops_state_empty("Enrollment verify",
          "No enrolled agents yet — run the install command on a node."))
      }
      enrolled <- df[cops_or_dash_vec(df$agent_id) != "—", , drop = FALSE]
      # Fall back to status when agent_id presence is inconsistent.
      if (!nrow(enrolled) && "status" %in% names(df)) {
        enrolled <- df[df$status != "enrollment_pending", , drop = FALSE]
      }
      if (!nrow(enrolled)) {
        return(cops_state_empty("Enrollment verify",
          "No enrolled agents yet — run the install command on a node."))
      }
      last_seen <- if ("last_seen" %in% names(enrolled))
        enrolled$last_seen else rep(NA, nrow(enrolled))
      ord <- order(suppressWarnings(
        as.POSIXct(last_seen, tz = "UTC")),
        decreasing = TRUE, na.last = TRUE)
      show <- enrolled[utils::head(ord, 5L), , drop = FALSE]
      colv <- function(nm) if (nm %in% names(show)) show[[nm]] else
        rep(NA, nrow(show))
      nm <- function(i) cops_or_dash(
        colv("inventory_name")[i],
        cops_or_dash(colv("os_hostname")[i],
                     cops_or_dash(colv("asset_id")[i], "—")))
      tagList(
        div(class = "cops-muted",
            sprintf("%d enrolled agent%s — newest heartbeats first.",
                    nrow(enrolled),
                    if (nrow(enrolled) == 1L) "" else "s")),
        tags$ul(class = "cops-admin-step-list",
          lapply(seq_len(nrow(show)), function(i) {
            tags$li(
              span(class = "cops-ds-value-mono", nm(i)), " ",
              cops_agent_pill(cops_or_dash(colv("state_label")[i])),
              " ", span(class = "cops-muted",
                cops_agent_seen_age(colv("last_seen")[i])))
          })))
    })

    # --- Updates -----------------------------------------------------------
    output$rollout_progress <- shiny::renderUI({
      fleet_refresh()
      # Rollout pause is a visible control + status, never a hidden
      # gate — the flag halts FUTURE dispatch; in-flight jobs continue.
      paused <- tryCatch(cops_agent_rollout_paused(),
                         error = function(e) list(paused = FALSE))
      pause_ctl <- tagList(
        if (isTRUE(paused$paused))
          cops_ds_alert(sprintf(
            "Rollout PAUSED%s — no new update jobs dispatch; in-flight updates keep running.",
            if (nzchar(cops_or_dash(paused$paused_by)))
              sprintf(" by %s", cops_or_dash(paused$paused_by)) else ""),
            "warn") else NULL,
        if (isTRUE(tryCatch(
          cops_is_permitted(who(), COPS_PERMISSIONS$agent.update),
          error = function(e) FALSE)))
          cops_action_button(session$ns("rollout_pause_toggle"),
            if (isTRUE(paused$paused)) "Resume rollout" else "Pause rollout",
            icon = shiny::icon(if (isTRUE(paused$paused)) "play" else "pause"),
            class = if (isTRUE(paused$paused))
              "btn btn-sm btn-success" else "btn btn-sm btn-warning")
        else NULL)
      targets <- tryCatch(cops_agent_rollout_targets(),
                          error = function(e) data.frame())
      if (!is.data.frame(targets) || !nrow(targets)) {
        return(tagList(pause_ctl, shiny::p(class = "cops-muted",
          "No registered AVAILABLE releases.")))
      }
      tagList(pause_ctl, lapply(seq_len(nrow(targets)), function(i) {
        ver <- cops_or_dash(targets$version[i], "")
        st <- tryCatch(cops_agent_rollout_status(ver),
                       error = function(e) list())
        cops_ds_card(
          title = sprintf("Release %s", ver),
          compact = TRUE,
          div(class = "cops-ds-kpi-grid",
            cops_ds_kpi("FLEET",
              sprintf("%d/%d current", st$done %||% 0L, st$total %||% 0L),
              note = sprintf("%d in flight · %d failed",
                             st$in_flight %||% 0L, st$failed %||% 0L),
              kind = if (isTRUE(st$failed > 0)) "warn" else "info")))
      }))
    })

    # Pause/resume writes the durable flag through the same service the
    # API route uses (audited, agent.update-capability-gated).
    shiny::observeEvent(input$rollout_pause_toggle, {
      cur <- tryCatch(cops_agent_rollout_paused(),
                      error = function(e) list(paused = FALSE))
      tryCatch(cops_svc_agent_rollout_pause(!isTRUE(cur$paused),
                                            actor = who()),
               error = function(e) NULL)
      refresh_all()
    }, ignoreInit = TRUE)

    # Shared update request — debounced so preview + dispatch always see
    # the same release/mode/asset tuple.
    upd_inputs <- shiny::reactive({
      list(version = cops_or_dash(input$upd_release, "latest"),
           mode = if (identical(input$upd_mode, "fleet")) "fleet"
                  else "manual",
           asset_id = cops_or_dash(input$upd_asset, ""))
    })
    upd_inputs_d <- shiny::debounce(upd_inputs, 300)

    # Admin Center: the eligibility dry-run runs on an explicit click
    # ("Check eligibility"), not on every picker change — the Update
    # button stays inert until a dry-run result exists for review.
    upd_checked <- shiny::reactiveVal(0L)
    shiny::observeEvent(input$upd_check, {
      upd_checked(shiny::isolate(upd_checked()) + 1L)
    }, ignoreInit = TRUE)
    upd_can_review <- function() {
      !isTRUE(cops_admin_center_enabled()) || upd_checked() > 0L
    }

    upd_preview_res <- shiny::reactive({
      p <- upd_inputs_d()
      cops_route_agents_update_preview(
        list(version = p$version, mode = p$mode), who())
    })

    output$upd_preview <- shiny::renderUI({
      if (!upd_can_review()) {
        return(cops_state_empty("Eligibility check",
          "Run Check eligibility to dry-run the plan — nothing is dispatched."))
      }
      upd_checked()   # re-render on every explicit dry-run click
      res <- upd_preview_res()
      if (!isTRUE(res$ok)) {
        return(cops_ds_alert(cops_or_dash(
          res$error$message %||% res$message, "preview failed"), "bad"))
      }
      plan <- res$data
      ver <- cops_or_dash(plan$version, "")
      avail <- tryCatch(cops_agent_release_available(ver),
                        error = function(e)
                          list(ok = FALSE, reason = e$message))
      all_rows <- rbind(plan$eligible, plan$excluded)
      cur <- upd_inputs_d()
      fleet_mode <- identical(cur$mode, "fleet")
      # One derived target set — the scope box, affected table, dispatch
      # caption and confirmation all read from it so they can never
      # describe different sets.
      scope <- cops_agent_update_scope(plan, mode = cur$mode,
        asset_id = cur$asset_id,
        asset_name = asset_display_name(cur$asset_id))
      scope_sub <- if (fleet_mode) {
        total <- nrow(all_rows)
        sprintf("Release %s \u00b7 %d of %d fleet agents eligible%s", ver,
                scope$count, total,
                if (scope$excluded > 0L)
                  sprintf(" \u00b7 %d excluded", scope$excluded) else "")
      } else if (!scope$dispatchable) {
        sprintf("Release %s \u00b7 %s", ver, scope$reason)
      } else {
        at_target <- nrow(scope$rows) &&
          nzchar(cops_or_dash(scope$rows$installed_version[1L], "")) &&
          isTRUE(cops_agent_version_eq(scope$rows$installed_version[1L], ver))
        sprintf("Release %s \u00b7 %s", ver,
                if (at_target)
                  "already current — dispatch runs a clean reprovision"
                else "eligible for update")
      }
      # Informational already-at-target count — under operator semantics
      # these dispatch for a clean reprovision, never an exclusion.
      already <- plan$counts$current %||% 0L
      counts_block <- div(class = "cops-ds-kpi-grid",
        cops_ds_kpi("Eligible",
          as.character(plan$counts$eligible %||% 0L), kind = "good"),
        cops_ds_kpi("Excluded",
          as.character(plan$counts$excluded %||% 0L),
          kind = if (isTRUE(plan$counts$excluded > 0)) "warn" else "muted"),
        cops_ds_kpi("Already current", as.character(already),
                    kind = "muted"))
      reason_rows <- NULL
      if (length(plan$counts$by_reason)) {
        reason_rows <- shiny::tags$details(
          shiny::tags$summary("Excluded by reason"),
          shiny::tags$ul(lapply(names(plan$counts$by_reason), function(r) {
            shiny::tags$li(sprintf("%s — %d", gsub("_", " ", r),
                                   plan$counts$by_reason[[r]]))
          })))
      }
      affected <- function(rows, caption = "Affected assets") {
        if (!is.data.frame(rows) || !nrow(rows)) return(NULL)
        show <- utils::head(rows, 50)
        tagList(
          div(class = "cops-muted cops-preview-caption", caption),
          shiny::tags$table(
          class = "table table-condensed cops-preview-table",
          shiny::tags$thead(shiny::tags$tr(lapply(
            c("Asset", "Profile",
              "Installed \u2192 Target", "Reason"),
            shiny::tags$th))),
          shiny::tags$tbody(lapply(seq_len(nrow(show)), function(i) {
            shiny::tags$tr(
              shiny::tags$td(cops_or_dash(show$hostname[i])),
              shiny::tags$td(cops_or_dash(show$profile[i])),
              shiny::tags$td(sprintf("%s \u2192 %s",
                cops_or_dash(show$installed_version[i]), ver)),
              shiny::tags$td(cops_or_dash(show$reason[i])))
          }))))
      }
      tagList(
        div(class = "cops-upd-scope",
          div(class = "cops-upd-scope-title", scope$title),
          div(class = "cops-upd-scope-sub", scope_sub)),
        shiny::fluidRow(
          shiny::column(6, cops_ds_dl(
            cops_ds_kv("Resolved version", cops_ds_pill(ver, "info")),
            cops_ds_kv("Package",
              if (isTRUE(avail$ok)) "wheel available"
              else cops_or_dash(avail$reason, "unavailable")))),
          shiny::column(6, if (fleet_mode) counts_block else NULL)),
        if (!isTRUE(avail$ok))
          cops_ds_alert(cops_or_dash(avail$reason,
            "release package unavailable"), "bad") else NULL,
        if (fleet_mode) tagList(
          counts_block,
          reason_rows,
          affected(all_rows))
        else tagList(
          affected(scope$rows, caption = "Selected target"),
          # Fleet-wide numbers stay reachable but are labelled as context
          # — a single dispatch never expands beyond the selected asset.
          cops_disclosure("Fleet context",
            tagList(
              div(class = "cops-muted", style = "margin-bottom:8px;",
                  paste0("Whole-fleet dry-run for this release — ",
                         "a single-agent dispatch targets only the ",
                         "selected asset.")),
              counts_block,
              reason_rows))))
    })

    # Step 4 scope summary — the N-nodes/release/risks sentence the
    # operator reads before dispatch (Admin Center only).  Built from the
    # same cops_agent_update_scope() derivation as the preview and the
    # confirmation so every surface describes one target set.
    output$upd_review <- shiny::renderUI({
      if (!isTRUE(cops_admin_center_enabled())) return(NULL)
      if (!upd_can_review()) return(NULL)
      res <- upd_preview_res()
      if (!isTRUE(res$ok)) return(NULL)
      plan <- res$data
      cur <- upd_inputs_d()
      fleet_mode <- identical(cur$mode, "fleet")
      scope <- cops_agent_update_scope(plan, mode = cur$mode,
        asset_id = cur$asset_id,
        asset_name = asset_display_name(cur$asset_id))
      ver <- cops_or_dash(plan$version, "")
      paused <- isTRUE(tryCatch(cops_agent_rollout_paused()$paused,
                                error = function(e) FALSE))
      cops_ds_card(title = "Review scope", compact = TRUE,
        div(class = "cops-upd-scope", style = "margin-bottom:10px;",
          div(class = "cops-upd-scope-title", scope$title),
          if (nzchar(scope$reason))
            div(class = "cops-upd-scope-sub", scope$reason) else NULL),
        cops_ds_dl(
          cops_ds_kv("Release", cops_ds_pill(ver, "info")),
          cops_ds_kv("Scope", if (fleet_mode)
            sprintf("Fleet — %d eligible agent%s", scope$count,
                    if (scope$count == 1L) "" else "s")
            else sprintf("Single agent — %s",
              cops_or_dash(cur$asset_id, "(none selected)"))),
          cops_ds_kv("Excluded", as.character(scope$excluded)),
          cops_ds_kv("Risks", paste0(
            "Each target removes its installed agent and reinstalls ",
            ver, " fresh — identity and enrollment survive.",
            if (paused) " Rollout is PAUSED — dispatch held."))))
    })

    output$upd_go_ui <- shiny::renderUI({
      checked <- upd_can_review()
      upd_checked()   # track the dry-run click so the button re-arms
      res <- if (checked) upd_preview_res() else list(ok = FALSE)
      ok <- isTRUE(res$ok)
      paused <- isTRUE(tryCatch(cops_agent_rollout_paused()$paused,
                                error = function(e) FALSE))
      p <- upd_inputs_d()
      fleet_mode <- identical(p$mode, "fleet")
      scope <- if (ok) cops_agent_update_scope(res$data, mode = p$mode,
        asset_id = p$asset_id,
        asset_name = asset_display_name(p$asset_id))
      else list(dispatchable = FALSE, title = "", reason = "")
      n <- scope$count %||% 0L
      btn_label <- if (fleet_mode) sprintf("Update %d agents", n)
        else if (nzchar(cops_or_dash(p$asset_id, "")))
          sprintf("Update %s", asset_display_name(p$asset_id))
        else "Update agent"
      blocked <- if (!ok) {
        if (!checked) "Run Check eligibility first — dispatch is unavailable until the dry-run is reviewed."
        else cops_or_dash(res$error$message %||% res$message,
                     "release cannot be resolved — update dispatch unavailable")
      } else if (!isTRUE(scope$dispatchable)) {
        sprintf("Dispatch unavailable — %s.", scope$reason)
      } else ""
      shiny::tagList(
        if (paused)
          shiny::div(class = "cops-muted",
            style = "margin-bottom:6px;font-size:10px;line-height:1.4;",
            "Rollout paused — dispatch is held until resumed."),
        cops_action_button(session$ns("upd_go"),
          btn_label,
          icon = shiny::icon("upload"), class = "btn btn-sm btn-primary",
          disabled = !ok || !isTRUE(scope$dispatchable)),
        if (nzchar(blocked))
          shiny::div(class = "cops-muted", style = "margin-top:8px;font-size:10px;line-height:1.4;",
            blocked))
    })

    # Dispatch always confirms through the shared overlay; the staged
    # action (release/mode/asset + nonce) is consumed by the confirm
    # observer before anything is submitted.
    upd_pending <- shiny::reactiveVal(NULL)
    upd_state <- shiny::reactiveVal(NULL)
    upd_all_state <- shiny::reactiveVal(NULL)
    upd_all_group <- shiny::reactiveVal(NULL)

    shiny::observeEvent(input$upd_go, {
      # Admin Center: no dispatch without a completed eligibility review —
      # a forged/early input dies here even if the button was enabled.
      if (!upd_can_review()) return()
      res <- upd_preview_res()
      if (!isTRUE(res$ok)) return()
      p <- upd_inputs_d()
      fleet_mode <- identical(p$mode, "fleet")
      name <- asset_display_name(p$asset_id)
      nonce <- cops_confirm_new_nonce()
      upd_pending(list(nonce = nonce, version = res$data$version,
                       mode = p$mode, asset_id = p$asset_id, name = name))
      cops_browser_confirm(session,
        title = if (fleet_mode) "Dispatch fleet update?"
                else "Dispatch agent update?",
        message = if (fleet_mode) sprintf(
            paste0("Clean-reinstall %d eligible agents to %s? ",
                   "Each node removes its installed agent and ",
                   "reinstalls %s fresh (identity + enrollment survive); ",
                   "pending profile assignments land during reinstall."),
            res$data$counts$eligible %||% 0L,
            res$data$version,
            res$data$version)
          else sprintf("Update %s to %s?", name, res$data$version),
        confirm_label = "Dispatch update",
        severity = "warning",
        details = list(Version = res$data$version,
          Target = if (fleet_mode) "Fleet (Update All)" else name),
        confirm_id = session$ns("upd_confirm"),
        cancel_id = session$ns("upd_cancel"),
        request_id = nonce)
    })
    shiny::observeEvent(input$upd_cancel, {
      upd_pending(NULL)
      cops_confirm_dismiss(session)
    })
    shiny::observeEvent(input$upd_confirm, {
      staged <- upd_pending()
      if (is.null(staged) ||
          !cops_confirm_ok(input$upd_confirm, staged$nonce)) return()
      upd_pending(NULL)
      cops_confirm_dismiss(session)
      if (!isTRUE(tryCatch(
        cops_is_permitted(who(), COPS_PERMISSIONS$agent.update),
        error = function(e) FALSE))) {
        upd_state(list(res = cops_error("forbidden",
          "Permission denied: agent.update"), name = staged$name,
          version = staged$version))
        return()
      }
      if (identical(staged$mode, "fleet")) {
        # One entry point for every Update-All surface: the service
        # submits the standardized parent job (a jobs-worker runs the
        # chunked fleet dispatch); a double-click or proxy retry attaches
        # to the same sweep via the idempotency key.
        res <- cops_svc_agent_update_all(staged$version, actor = who())
        upd_all_state(res)
        gid <- cops_or_dash(res$data$group_id, "")
        if (isTRUE(res$ok) && nzchar(gid)) upd_all_group(gid)
      } else {
        res <- cops_svc_agent_update(staged$asset_id, staged$version,
                                     actor = who())
        upd_state(list(res = res, name = staged$name,
                       version = staged$version))
      }
      refresh_all()
    })
    # Poll the dispatch worker's journal row until it seals — per-asset
    # jobs keep landing under the group while it runs.
    shiny::observe({
      shiny::invalidateLater(3000, session)
      gid <- upd_all_group()
      if (is.null(gid) || is.na(gid) || !nzchar(gid)) return()
      st <- cops_svc_agent_update_all_status(gid, actor = who())
      if (!isTRUE(st$ok)) return()
      prev <- upd_all_state()
      upd_all_state(list(ok = TRUE, data = modifyList(
        list(desired_version = cops_or_dash(prev$data$desired_version, ""),
             channel = cops_or_dash(prev$data$channel, ""),
             dispatched = st$data$jobs_total %||% 0L,
             failed = list()), st$data)))
      if (!identical(st$data$state, "DISPATCHING")) {
        upd_all_group(NULL)
        refresh_all()
      }
    })
    output$upd_all_out <- shiny::renderUI({
      res <- upd_all_state()
      if (is.null(res)) return(NULL)
      if (!isTRUE(res$ok)) {
        return(cops_ds_alert(res$error$message %||%
                               "fleet update failed", "bad"))
      }
      if (identical(res$data$state, "PAUSED") || isTRUE(res$paused)) {
        return(cops_ds_alert(cops_or_dash(res$data$message,
          "Rollout paused — fleet dispatch not started; in-flight updates continue."),
          "warn"))
      }
      if (identical(res$data$state, "DISPATCHING")) {
        return(cops_ds_alert(sprintf(
          "Fleet update dispatching (%s) — %s",
          cops_or_dash(res$data$desired_version, "latest"),
          cops_or_dash(res$data$message,
                       "starting per-asset update jobs")), "info"))
      }
      if (identical(res$data$state, "INTERRUPTED")) {
        return(cops_ds_alert(sprintf(
          paste0("Fleet update dispatch interrupted (%s) — the ",
                 "worker exited early; %d of %d jobs were dispatched. ",
                 "Re-run Update All to resume."),
          cops_or_dash(res$data$desired_version, "latest"),
          res$data$jobs_done %||% 0L, res$data$jobs_total %||% 0L),
          "warn"))
      }
      nfail <- length(res$data$failed %||% list()) +
        as.integer(res$data$jobs_failed %||% 0L)
      cops_ds_alert(sprintf(
        "Dispatched %d update jobs (%s)%s",
        res$data$dispatched %||% res$data$jobs_total %||% 0L,
        cops_or_dash(res$data$desired_version, "latest"),
        if (nfail) sprintf(" — %d failed dispatch", nfail) else ""),
        if (nfail) "warn" else "good")
    })

    # Display-name lookup for action result banners — one indexed asset
    # read, not a fleet scan.
    asset_display_name <- function(aid) {
      a <- tryCatch(cops_registry_get_asset(cops_registry_str(aid)),
                    error = function(e) NULL)
      if (is.null(a)) return(cops_registry_str(aid))
      cops_or_dash(a$inventory_name %||% a$canonical_hostname %||%
                   a$os_hostname %||% a$asset_id, "agent")
    }

    output$upd_out <- shiny::renderUI({
      st <- upd_state()
      if (is.null(st)) return(NULL)
      res <- st$res
      if (!isTRUE(res$ok)) {
        return(cops_ds_alert(res$error$message %||%
                               "update request failed", "bad"))
      }
      if (isTRUE(res$paused)) {
        return(cops_ds_alert(sprintf(
          "%s not dispatched — rollout is paused; in-flight updates keep running.",
          cops_or_dash(st$name, "agent")), "warn"))
      }
      if (isTRUE(res$data$already_current) ||
          !nzchar(cops_or_dash(res$data$job_id, ""))) {
        return(cops_ds_alert(sprintf(
          "%s is already current (%s) — nothing dispatched.",
          cops_or_dash(st$name, "agent"),
          cops_or_dash(res$data$desired_version, res$data$installed_version)),
          "good"))
      }
      cops_ds_card(title = sprintf("Update %s", cops_or_dash(st$name, "agent")),
                   compact = TRUE,
        cops_ds_dl(
          cops_ds_kv("Target version", st$version),
          cops_ds_kv("Job", cops_or_dash(res$data$job_id)),
          cops_ds_kv("State", cops_ds_pill(res$data$state %||% "QUEUED",
                                           "info"))))
    })

    # Per-row Update button in the fleet table — dispatches "latest" on
    # the production channel (same service call as the Updates tab form).
    row_update_state <- shiny::reactiveVal(NULL)
    shiny::observeEvent(input$row_update, {
      aid <- input$row_update
      if (!nzchar(aid %||% "")) return()
      res <- cops_svc_agent_update(aid, "latest", actor = who())
      row_update_state(list(res = res, name = asset_display_name(aid)))
      refresh_all()
    }, ignoreInit = TRUE)
    output$row_update_out <- shiny::renderUI({
      st <- row_update_state()
      if (is.null(st)) return(NULL)
      res <- st$res
      if (!isTRUE(res$ok)) {
        return(cops_ds_alert(res$error$message %||%
                               "update request failed", "bad"))
      }
      if (isTRUE(res$paused)) {
        return(cops_ds_alert(sprintf(
          "%s not dispatched — rollout is paused; in-flight updates keep running.",
          cops_or_dash(st$name, "agent")), "warn"))
      }
      if (identical(st$kind, "profile")) {
        if (isTRUE(res$data$pending)) {
          return(cops_ds_alert(sprintf(
            "Profile '%s' saved as desired on %s — agent unreachable now; on its next check-in it removes the installed agent and reinstalls clean onto this profile.",
            cops_or_dash(st$profile, ""),
            cops_or_dash(st$name, "agent")), "warning"))
        }
        return(cops_ds_alert(sprintf(
          "Profile '%s' dispatched to %s — the agent removes its installed package and reinstalls clean with this profile (identity + enrollment kept).",
          cops_or_dash(st$profile, ""), cops_or_dash(st$name, "agent")), "good"))
      }
      if (isTRUE(res$data$already_current) ||
          !nzchar(cops_or_dash(res$data$job_id, ""))) {
        return(cops_ds_alert(sprintf(
          "%s is already current (%s) — nothing dispatched.",
          cops_or_dash(st$name, "agent"),
          cops_or_dash(res$data$desired_version, res$data$installed_version)),
          "good"))
      }
      cops_ds_alert(sprintf("Update dispatched to %s (job %s).",
                            cops_or_dash(st$name, "agent"),
                            cops_or_dash(res$data$job_id)), "good")
    })

    # Per-row profile dropdown — manual assignment / re-assignment calls the
    # agent set-profile action (agent runs `cops-agent setup <profile>`).
    shiny::observeEvent(input$profile_set, {
      req_in <- input$profile_set
      aid <- cops_or_dash(req_in$asset, "")
      prof <- cops_or_dash(req_in$profile, "")
      if (!nzchar(aid) || !nzchar(prof)) return()
      res <- cops_svc_agent_set_profile(aid, prof, actor = who())
      row_update_state(list(res = res, kind = "profile", profile = prof,
                            name = asset_display_name(aid)))
      refresh_all()
    }, ignoreInit = TRUE)

    # Retry — resolves the asset fresh, re-runs preflight, mints a NEW
    # request_id on a NEW attempt linked to the same parent chain.
    job_retry_state <- shiny::reactiveVal(NULL)
    shiny::observeEvent(input$job_retry, {
      sel <- input$jobs_table_rows_selected
      jobs <- upd_jobs_df()
      if (is.null(sel) || !length(sel) || !nrow(jobs)) {
        job_retry_state(list(ok = FALSE,
                             msg = "select a failed job row first"))
        return()
      }
      jid <- as.character(jobs$job_id[sel[1L]])
      res <- cops_svc_agent_update_retry(jid, actor = who())
      job_retry_state(list(ok = isTRUE(res$ok), res = res, job_id = jid))
      refresh_all()
    })
    output$job_retry_out <- shiny::renderUI({
      st <- job_retry_state()
      if (is.null(st)) return(NULL)
      if (!isTRUE(st$ok)) {
        msg <- cops_or_dash(st$res$error$message %||% st$msg,
                            "retry failed")
        return(cops_ds_alert(msg, "bad"))
      }
      cops_ds_alert(sprintf(
        "Retry dispatched — attempt %d, job %s (previous: %s).",
        as.integer(st$res$data$attempt %||% 2L),
        cops_or_dash(st$res$data$job_id),
        cops_or_dash(st$job_id)), "good")
    })
    upd_jobs_df <- shiny::reactive({
      tryCatch({
        con <- cops_registry_db(); cops_registry_init(con)
        on.exit(cops_registry_close(con))
        cops_registry_query(con,
          "SELECT job_id, asset_id, state, desired_version, channel,
                  detail, error_code, request_id,
                  parent_id, attempt, preflight_json, created_at,
                  dispatched_at, finished_at
           FROM update_jobs ORDER BY created_at DESC LIMIT 50")
      }, error = function(e) data.frame())
    })
    output$jobs_table <- DT::renderDataTable({
      jobs <- upd_jobs_df()
      if (!is.data.frame(jobs) || !nrow(jobs)) return(data.frame(Note = character(0)))
      # Concise message + classified error — raw transport text never
      # becomes the primary cell.
      msg <- vapply(seq_len(nrow(jobs)), function(i) {
        det <- cops_or_dash(jobs$detail[i], "")
        code <- cops_or_dash(jobs$error_code[i], "")
        if (nzchar(code)) sprintf("[%s] %s", code, det) else det
      }, character(1))
      data.frame(Job = cops_or_dash_vec(jobs$job_id),
                 Attempt = ifelse(is.na(jobs$attempt), 1L, jobs$attempt),
                 Asset = cops_or_dash_vec(jobs$asset_id),
                 State = cops_or_dash_vec(jobs$state),
                 Version = cops_or_dash_vec(jobs$desired_version),
                 Failure = cops_or_dash_vec(jobs$error_code),
                 Created = cops_or_dash_vec(jobs$created_at),
                 Finished = cops_or_dash_vec(jobs$finished_at),
                 Result = msg,
                 check.names = FALSE, stringsAsFactors = FALSE)
    }, options = list(pageLength = 15, dom = "tip",
                      autoWidth = TRUE, scrollX = FALSE),
        escape = FALSE, rownames = FALSE, selection = "single")

  })
}

# ---------------------------------------------------------------------------
# Shared detail renderer — used by the fleet detail panel AND the node drawer
# ---------------------------------------------------------------------------

#' Render one asset's Agent detail block (versions, cert, update, identity).
#'
#' @param detail list(asset=, aliases=, provenance=, update_jobs=)
#' @param show_actions render Update/Reboot/Shutdown buttons (drawer only —
#'   the management page edits policy, not per-node actions).
cops_agent_detail_ui <- function(detail, show_actions = FALSE) {
  a <- detail$asset %||% list()
  prov <- detail$provenance
  state <- cops_agent_status_label(a)
  cert <- cops_agent_cert_state(a)
  caps <- cops_agent_capabilities(a)

  pmode <- tolower(cops_or_dash(a$profile_mode, ""))
  pdet <- cops_or_dash(a$detected_profile, "")
  peff <- cops_or_dash(a$profile, "")
  # Profile apply failure: under AUTO policy the agent's final profile
  # should equal its detection result; a mismatch is a REAL unresolved
  # failure — badge it as such, named by the actual failure (spec Part 8).
  apply_failed <- identical(pmode, "auto") && nzchar(pdet) &&
    nzchar(peff) && pdet != peff
  version_dl <- cops_ds_dl(
    cops_ds_kv("Agent status",
               span(class = "cops-agent-status-hero",
                    cops_ds_pill(state, cops_agent_state_kind(state)))),
    cops_ds_kv("Agent version", cops_or_dash(a$agent_version)),
    if (nzchar(cops_or_dash(a$build_sha, "")))
      cops_ds_kv("Build SHA", cops_or_dash(a$build_sha)) else NULL,
    cops_ds_kv("API version", cops_or_dash(a$api_version)),
    cops_ds_kv("Schema version", cops_or_dash(a$schema_version)),
    # ONE final classification — detected/mode provenance lives in the
    # identity card's diagnostics group, never parallel columns.
    cops_ds_kv("Profile", cops_agent_profile_label(a$profile)),
    if (nzchar(cops_or_dash(a$profile_source, "")))
      cops_ds_kv("Profile source",
                 cops_humanize_id(cops_or_dash(a$profile_source, "")))
    else NULL,
    if (nzchar(cops_or_dash(a$profile_previous, "")))
      cops_ds_kv("Previous profile",
                 cops_agent_profile_label(a$profile_previous))
    else NULL,
    if (apply_failed)
      cops_ds_kv("Reconciliation",
                 cops_ds_pill("PROFILE APPLY FAILED", "bad"))
    else NULL,
    cops_ds_kv("Last heartbeat", cops_agent_seen_age(a$last_seen)),
    cops_ds_kv("Last identity refresh",
               cops_agent_seen_age(a$last_identity_refresh)))

  cert_dl <- cops_ds_dl(
    cops_ds_kv("Certificate", cops_ds_pill(cert$label, cert$kind)),
    cops_ds_kv("Expiry", cops_or_dash(a$certificate_expiry)),
    cops_ds_kv("Serial", cops_or_dash(a$certificate_serial)))

  update_dl <- cops_ds_dl(
    cops_ds_kv("Installed", cops_or_dash(a$installed_version)),
    cops_ds_kv("Available", {
      dv <- cops_registry_str(a$desired_version %||% "")
      if (identical(dv, "latest"))
        cops_or_dash(cops_agent_latest_published(), "latest")
      else cops_or_dash(dv)}))

  caps_ui <- NULL
  if (!is.null(caps)) {
    grp <- function(title, keys) {
      present <- intersect(keys, names(caps))
      if (!length(present)) return(NULL)
      div(class = "cops-agent-caps-group",
        div(class = "cops-agent-caps-title", title),
        tagList(lapply(present, function(k) {
          on <- isTRUE(caps[[k]])
          span(class = paste("cops-agent-cap",
                             if (on) "on" else "off"),
               shiny::icon(if (on) "check" else "xmark"), " ", k)
        })))
    }
    caps_ui <- cops_ds_card(title = "Capabilities", compact = TRUE,
      grp("Collectors", c("system", "cpu", "memory", "network", "storage",
                          "gpu", "hardware", "slurm", "identity",
                          "user_activity", "virt")),
      grp("Actions", c("agent_update", "reboot", "shutdown", "uninstall")),
      grp("External", c("bmc", "vm")))
  }

  # Update progress is rendered by the live output
  # (output$agent_update_inline) inside the actions card — a second
  # static card here would duplicate the same job row.
  # Long secondary tables (aliases, lifecycle history) collapse behind
  # disclosure with counts in the summary — first paint is status +
  # identity, the audit trail is one click away.
  alias_card <- cops_agent_aliases_card(detail$aliases)
  hist_card <- cops_agent_history_card(detail$history)
  tagList(
    cops_ds_grid(cols = 3,
      cops_ds_card(title = "Agent", compact = TRUE, version_dl),
      cops_ds_card(title = "Certificate", compact = TRUE, cert_dl),
      cops_ds_card(title = "Updates", compact = TRUE, update_dl)),
    if (!is.null(caps_ui)) caps_ui else NULL,
    cops_agent_identity_card(a, prov, detail$aliases),
    if (!is.null(alias_card)) shiny::tags$details(
      class = "cops-advanced cops-agent-detail-secondary",
      shiny::tags$summary(
        sprintf("Aliases & routes (%d)", nrow(detail$aliases))),
      alias_card) else NULL,
    if (!is.null(hist_card)) shiny::tags$details(
      class = "cops-advanced cops-agent-detail-secondary",
      shiny::tags$summary(
        sprintf("Lifecycle history (%d events)", nrow(detail$history))),
      hist_card) else NULL,
    if (isTRUE(show_actions)) cops_agent_actions_ui(a) else NULL)
}

#' Aliases & Routes card — every verified alternate name/route for the
#' asset, kept out of the node title (exactly one canonical hostname).
cops_agent_aliases_card <- function(aliases = NULL) {
  if (is.null(aliases) || !is.data.frame(aliases) || !nrow(aliases))
    return(NULL)
  fmt_ts <- function(x) {
    x <- cops_or_dash(x, "")
    if (!nzchar(x)) "—" else sub("T", " ", sub("\\..*$", "", x))
  }
  rows <- lapply(seq_len(nrow(aliases)), function(i) {
    r <- aliases[i, , drop = FALSE]
    tags$tr(
      tags$td(r$alias),
      tags$td(cops_humanize_id(r$kind)),
      tags$td(cops_or_dash(if (nzchar(cops_or_dash(r$interface, "")))
        r$interface else r$source, "")),
      tags$td(if (isTRUE(as.integer(r$active %||% 0L) == 1L))
        cops_pill("ACTIVE", "good") else cops_pill("INACTIVE", "muted")),
      tags$td(fmt_ts(r$last_seen)))
  })
  cops_ds_card(title = "Aliases & Routes", compact = TRUE,
    tags$table(class = "table table-condensed cops-aliases-table",
      tags$thead(tags$tr(tags$th("Value"), tags$th("Kind"),
                         tags$th("Source"), tags$th("State"),
                         tags$th("Last seen"))),
      tags$tbody(rows)))
}

#' Lifecycle history card — commissioned/moved/renamed/retired events from
#' the temporal asset_history table.
cops_agent_history_card <- function(history = NULL) {
  if (is.null(history) || !is.data.frame(history) || !nrow(history))
    return(NULL)
  fmt_ts <- function(x) {
    x <- cops_or_dash(x, "")
    if (!nzchar(x)) "—" else sub("T", " ", sub("\\..*$", "", x))
  }
  rows <- lapply(seq_len(nrow(history)), function(i) {
    r <- history[i, , drop = FALSE]
    tags$tr(
      tags$td(fmt_ts(r$valid_from)),
      tags$td(cops_humanize_id(r$change_type)),
      tags$td(paste(c(cops_or_dash(r$hostname, ""),
                      if (nzchar(cops_or_dash(r$rack, "")))
                        sprintf("%s RU%s", r$rack, cops_or_dash(r$ru, "?"))),
                    collapse = " — ")),
      tags$td(cops_or_dash(r$changed_by, "")))
  })
  cops_disclosure("History", open = TRUE,
    class = "cops-agent-history",
    count = nrow(history),
    tags$table(class = "table table-condensed cops-history-table",
      tags$thead(tags$tr(tags$th("When"), tags$th("Change"),
                         tags$th("State"), tags$th("By"))),
      tags$tbody(rows)))
}

# Detector schema shipped by agent/cops_agent/profile_detect.py
# (DETECTOR_SCHEMA_VERSION).  Assets reporting an older schema render a
# "(stale)" marker in PROFILE DIAGNOSTICS — the operator knows the stored
# detection ran an old ruleset.
COPS_AGENT_DETECTOR_SCHEMA_CURRENT <- 4L

#' Human label for a profile_source token — the one place the stored
#' snake_case source ids map to operator language.  Unknown/blank tokens
#' degrade to a title-cased form, never to a second classification.
cops_agent_profile_source_label <- function(src) {
  s <- tolower(cops_or_dash(src, ""))
  if (!nzchar(s)) return("")
  switch(s,
    auto_detection = "Auto-detected",
    operator_lock = "Operator lock",
    locked = "Operator lock",
    inventory = "Inventory",
    import = "Inventory import",
    enrollment = "Enrollment",
    migration = "Migration",
    # Fallback: snake_case -> Title Case (e.g. "manual_edit" -> "Manual edit")
    gsub("(^|_)([a-z])", "\\1\\U\\2", s, perl = TRUE))
}

#' Confidence pill for the detector result: high=good, medium=warn,
#' low=muted (neutral).  Anything unexpected is neutral — confidence is a
#' diagnostic, never a classification.
cops_agent_detection_confidence_pill <- function(conf) {
  c <- tolower(cops_or_dash(conf, ""))
  kind <- switch(c, high = "good", medium = "warn", low = "neutral",
                 "neutral")
  cops_ds_pill(if (nzchar(c)) cops_display_label(c) else "—", kind)
}

#' Parse the persisted detection_json bundle — the agent detector's
#' report as stored by enrollment/heartbeat
#' ({detected_profile, confidence, evidence, gpu, operational_role}).
#' Returns NULL when no JSON is stored, list(ok=FALSE) when malformed —
#' callers render "unavailable" placeholders, never an error.
cops_agent_detection_parse <- function(json_text) {
  txt <- cops_or_dash(json_text, "")
  if (!nzchar(txt)) return(NULL)
  parsed <- tryCatch(jsonlite::fromJSON(txt, simplifyVector = FALSE),
                     error = function(e) NULL)
  if (!is.list(parsed)) return(list(ok = FALSE))
  ev <- parsed$evidence
  if (!is.list(ev)) ev <- list()
  # The compact GPU provider summary lives at detection_json$gpu; accept
  # evidence$gpu too so a nested-wire agent still renders.
  gpu <- parsed$gpu
  if (!is.list(gpu)) gpu <- ev$gpu
  if (!is.list(gpu)) gpu <- list()
  list(ok = TRUE,
       detected_profile = cops_or_dash(parsed$detected_profile, ""),
       confidence = tolower(cops_or_dash(parsed$confidence, "")),
       evidence = ev, gpu = gpu,
       operational_role = cops_or_dash(parsed$operational_role, ""))
}

# Display names for GPU evidence provider ids — the detector's
# `sources`/`probe_failures` vocabularies (profile_detect.py gpu_facts).
COPS_AGENT_DETECT_PROVIDERS <- c(
  sysfs = "sysfs PCI", sysfs_pci = "sysfs PCI",
  lspci_numeric = "lspci -Dn", nvidia_smi = "nvidia-smi",
  nvidia_proc = "/proc/driver/nvidia", dmi_platform = "DMI platform",
  lspci_text = "lspci (text)", sysfs_enclosure = "sysfs enclosure")

.cops_agent_detect_provider_label <- function(ids) {
  ids <- as.character(unlist(ids %||% character(0)))
  ids <- ids[nzchar(ids)]
  if (!length(ids)) return(character(0))
  unname(ifelse(ids %in% names(COPS_AGENT_DETECT_PROVIDERS),
                COPS_AGENT_DETECT_PROVIDERS[ids], ids))
}

#' Expandable evidence block for PROFILE DIAGNOSTICS — providers that
#' fired, probe-failed flags, display-only exclusions, operational role.
#' Compact <details> so the card stays one screen; the full bundle stays
#' in the registry row.
cops_agent_detection_evidence_ui <- function(parsed) {
  if (!isTRUE(parsed$ok)) {
    return(shiny::tags$details(class = "cops-diag-evidence",
      shiny::tags$summary("Evidence"),
      div(class = "cops-muted", "unavailable")))
  }
  gpu <- parsed$gpu; ev <- parsed$evidence
  providers <- .cops_agent_detect_provider_label(
    gpu$sources %||% gpu$evidence_sources %||% ev$gpu_sources)
  probe_failed <- isTRUE(gpu$probe_failed) ||
    isTRUE(ev$gpu_probe_failed)
  probe_failures <- .cops_agent_detect_provider_label(gpu$probe_failures)
  # Display-only devices are inventory evidence, never GPU evidence —
  # Matrox/ASPEED BMC graphics are the canonical exclusion case.
  displays <- ev$display_devices
  if (!is.list(displays)) displays <- list()
  display_names <- unique(vapply(displays, function(d)
    cops_or_dash(d$vendor_name %||% d$vendor, ""), character(1)))
  display_names <- display_names[nzchar(display_names)]
  rows <- list(
    cops_ds_kv("GPU providers",
      if (length(providers)) paste(providers, collapse = ", ")
      else "—"),
    if (probe_failed || length(probe_failures))
      cops_ds_kv("GPU probes", tagList(
        cops_ds_pill("PROBE FAILED", "warn"),
        if (length(probe_failures))
          span(class = "cops-muted",
               paste0(" ", paste(probe_failures, collapse = ", ")))
        else NULL))
    else NULL,
    if (length(display_names))
      cops_ds_kv("Exclusions",
        sprintf("%s (display-only)", paste(display_names, collapse = ", ")))
    else NULL,
    if (isTRUE(gpu$gpu_platform) && nzchar(cops_or_dash(
        gpu$platform_model, "")))
      cops_ds_kv("GPU platform", cops_or_dash(gpu$platform_model, ""))
    else NULL,
    if (isTRUE(gpu$pci_inventory_unavailable))
      cops_ds_kv("GPU inventory",
                 span(class = "cops-diag-text-warn",
                      "PCI inventory unavailable"))
    else NULL,
    cops_ds_kv("Operational role",
      if (nzchar(cops_or_dash(parsed$operational_role, "")))
        parsed$operational_role
      else if (nzchar(cops_or_dash(ev$machine_mark, "")))
        cops_or_dash(ev$machine_mark, "")
      else "—"))
  rows <- Filter(Negate(is.null), rows)
  shiny::tags$details(class = "cops-diag-evidence",
    shiny::tags$summary("Evidence"),
    cops_ds_dl(rows))
}

#' The asset identity card — ONE canonical hostname; everything else is a
#' fact, route, or alias with provenance, never a competing identity.
#'
#' Groups: IDENTITY (asset_id, canonical hostname, profile, lifecycle,
#' agent_id), PHYSICAL (rack/RU/height/serial/product_uuid/bmc_ip),
#' SCHEDULER (cluster, slurm node name/hostname/addr).
cops_agent_identity_card <- function(asset, provenance = NULL,
                                     aliases = NULL) {
  a <- asset %||% list()
  fp <- function(f) cops_agent_field_prov(provenance, f)
  canonical <- cops_registry_str(
    a$canonical_hostname %||% a$os_hostname %||% a$inventory_name)

  ssh_route <- if (nzchar(cops_or_dash(a$ssh_host, "")))
    sprintf("%s:%s", a$ssh_host, cops_or_dash(a$ssh_port, "22")) else ""

  ident <- cops_ds_dl(list(
    cops_agent_identity_kv("Asset ID", a$asset_id),
    cops_agent_identity_kv("Canonical hostname", canonical,
                           fp("os_hostname")),
    cops_agent_identity_kv("Profile", a$profile, fp("profile")),
    cops_agent_identity_kv("Lifecycle",
                           cops_display_label(cops_or_dash(a$lifecycle_state, "active"))),
    cops_agent_identity_kv("Agent ID", a$agent_id)))

  physical <- cops_ds_dl(list(
    cops_agent_identity_kv("Inventory name", a$inventory_name,
                           fp("inventory_name")),
    cops_agent_identity_kv("Rack / RU",
      if (nzchar(cops_or_dash(a$rack, "")))
        sprintf("%s / U%s", a$rack, cops_or_dash(a$ru, "?")) else ""),
    cops_agent_identity_kv("Height", a$height),
    cops_agent_identity_kv("Serial", a$serial, fp("serial")),
    cops_agent_identity_kv("Product UUID", a$product_uuid,
                           fp("product_uuid")),
    cops_agent_identity_kv("BMC IP", a$bmc_ip),
    cops_agent_identity_kv("OS hostname", a$os_hostname, fp("os_hostname")),
    cops_agent_identity_kv("FQDN", a$fqdn, fp("fqdn")),
    cops_agent_identity_kv("SSH route (verified)", ssh_route,
                           fp("ssh_host"))))

  scheduler <- cops_ds_dl(list(
    cops_agent_identity_kv("Cluster", a$cluster, fp("cluster")),
    cops_agent_identity_kv("Slurm NodeName", a$slurm_name, fp("slurm_name")),
    cops_agent_identity_kv("Slurm NodeHostName", a$slurm_hostname,
                           fp("slurm_hostname")),
    cops_agent_identity_kv("Slurm NodeAddr", a$slurm_addr,
                           fp("slurm_addr"))))

  # Profile diagnostics — detection evidence and policy provenance.
  # Diagnostic metadata only; never a second classification (the operator
  # answer is the single `Profile` field, spec Part 7).
  pmode <- tolower(cops_or_dash(a$profile_mode, ""))
  pdet <- cops_or_dash(a$detected_profile, "")
  pdet_schema <- cops_or_dash(a$detector_schema, "")
  psrc <- cops_or_dash(a$profile_source, "")
  pprev <- cops_or_dash(a$profile_previous, "")
  det_json <- cops_or_dash(a$detection_json, "")
  parsed_det <- cops_agent_detection_parse(det_json)
  schema_num <- suppressWarnings(as.integer(pdet_schema))
  schema_stale <- !is.na(schema_num) &&
    schema_num < COPS_AGENT_DETECTOR_SCHEMA_CURRENT
  diag_rows <- list(
    if (nzchar(pdet))
      cops_agent_identity_kv("Detector result",
                             cops_agent_profile_label(pdet),
                             fp("detected_profile")) else NULL,
    if (!is.null(parsed_det)) {
      if (isTRUE(parsed_det$ok))
        cops_ds_kv("Detection confidence",
                   cops_agent_detection_confidence_pill(
                     parsed_det$confidence))
      else
        cops_ds_kv("Detection confidence",
                   span(class = "cops-ds-na", "unavailable"))
    } else NULL,
    if (nzchar(pmode))
      cops_agent_identity_kv("Profile policy", cops_display_label(pmode),
                             fp("profile_mode")) else NULL,
    if (nzchar(psrc))
      cops_agent_identity_kv("Profile source",
                             cops_agent_profile_source_label(psrc),
                             fp("profile_source")) else NULL,
    # Previous profile only matters when it differs from the current
    # answer — identical values are noise, not diagnostics.
    if (nzchar(pprev) &&
        !identical(tolower(pprev),
                   tolower(cops_or_dash(a$profile, ""))))
      cops_agent_identity_kv("Previous profile",
                             cops_agent_profile_label(pprev)) else NULL,
    if (nzchar(pdet_schema))
      cops_ds_kv("Detector schema", tagList(
        span(class = "cops-ds-value-mono", pdet_schema),
        if (schema_stale)
          span(class = "cops-muted", " (stale)") else NULL)) else NULL)
  diag_rows <- Filter(Negate(is.null), diag_rows)
  diag <- if (length(diag_rows)) cops_ds_dl(diag_rows) else NULL
  # The evidence <details> renders whenever a detection bundle exists —
  # malformed JSON degrades to a muted "unavailable" body.
  evidence_ui <- if (!is.null(parsed_det))
    cops_agent_detection_evidence_ui(
      if (isTRUE(parsed_det$ok)) parsed_det else list(ok = FALSE))
  else NULL

  cops_ds_card(title = "Identity", compact = TRUE,
    tags$h5(class = "cops-identity-group", "IDENTITY"), ident,
    tags$h5(class = "cops-identity-group", "PHYSICAL"), physical,
    tags$h5(class = "cops-identity-group", "SCHEDULER"), scheduler,
    if (!is.null(diag) || !is.null(evidence_ui))
      tagList(tags$h5(class = "cops-identity-group",
                      "PROFILE DIAGNOSTICS"), diag, evidence_ui) else NULL)
}

cops_agent_actions_ui <- function(asset) {
  a <- asset %||% list()
  caps <- cops_agent_capabilities(a)
  can_update <- is.null(caps) || isTRUE(caps$agent_update)
  if (!can_update) return(NULL)
  cops_ds_card(title = "Update progress", compact = TRUE,
    shiny::p(class = "cops-muted",
      "Updates run through cops-updater (pip install --upgrade) via the ",
      "COPS API — the browser never executes node commands."),
    cops_action_button("agent_update_node", "Update Agent",
      icon = shiny::icon("upload"),
      class = "btn btn-sm btn-primary"),
    cops_action_button("agent_uninstall_node", "Remove Agent",
      icon = shiny::icon("trash-can"),
      class = "btn btn-sm btn-outline-danger"),
    shiny::uiOutput("agent_uninstall_inline"),
    shiny::uiOutput("agent_update_inline"))
}

#' Node drawer Agent tab content.
cops_tab_agent <- function(node, detail = NULL, actor = "") {
  if (is.null(detail)) {
    return(tagList(
      div(class = "cops-banner cops-banner-info",
        shiny::icon("info-circle"),
        " No Target Agent registered for this node. ",
        "Enroll it from Config > Infrastructure > Agents.")))
  }
  # Guest card keys on virt discovery, not a profile label — the node's
  # operational profile is unrelated to where it runs.
  vrt <- tryCatch(jsonlite::fromJSON(
    cops_or_dash(detail$asset$virt_json, "{}")), error = function(e) list())
  is_guest <- isTRUE(vrt$is_guest) ||
    identical(tolower(cops_or_dash(vrt$kind, "")), "guest") ||
    (function(t) nzchar(t) && !t %in%
      c("baremetal", "none", "physical", "host", "unknown"))(
      tolower(cops_or_dash(vrt$type %||% vrt$hypervisor_type, "")))
  tagList(
    cops_agent_detail_ui(detail, show_actions = TRUE),
    if (is_guest) cops_vm_guest_card(detail$asset) else NULL)
}

#' Cluster-login Activity tab content — privacy-bounded.
cops_tab_activity <- function(node, detail = NULL, activity = NULL,
                              permitted = FALSE) {
  if (is.null(detail)) {
    return(div(class = "cops-ds-empty",
               "No agent registered for this node."))
  }
  if (!isTRUE(permitted)) {
    return(div(class = "cops-banner cops-banner-info",
      shiny::icon("lock"),
      " Login user activity requires the user:activity:read permission."))
  }
  tagList(
    div(class = "cops-banner cops-banner-info",
      shiny::icon("shield-halved"),
      " Aggregate session counters only — COPS never collects command ",
      "history, terminal content, keystrokes, or process arguments."),
    shiny::uiOutput("node_activity_body"))
}

#' Render fetched user-activity payload (privacy-bounded view).
cops_activity_body <- function(data) {
  if (is.null(data)) {
    return(div(class = "cops-ds-empty",
               "No activity data — press Load Activity."))
  }
  users <- data$users %||% list()
  tagList(
    cops_ds_kpi_grid(
      cops_ds_kpi("Active users", cops_or_dash(data$active_users,
                                             length(users)), kind = "info"),
      cops_ds_kpi("Active sessions", cops_or_dash(data$active_sessions),
                  kind = "info"),
      cops_ds_kpi("Login rate /h", cops_or_dash(data$login_rate_per_hour),
                  kind = "neutral"),
      cops_ds_kpi("Auth failures /h",
                  cops_or_dash(data$auth_failures_per_hour),
                  kind = if (suppressWarnings(
                    as.numeric(data$auth_failures_per_hour)) > 10)
                    "warn" else "neutral")),
    if (length(users)) {
      rows <- lapply(users, function(u) {
        tags$tr(
          tags$td(tags$code(cops_or_dash(u$user))),
          tags$td(cops_or_dash(u$sessions)),
          tags$td(cops_or_dash(u$cpu_pct)),
          tags$td(cops_or_dash(u$memory_mb)),
          tags$td(cops_or_dash(u$processes)),
          tags$td(cops_or_dash(u$longest_session)),
          tags$td(cops_humanize_id(cops_or_dash(u$source, "—"))))
      })
      div(class = "cops-table-wrap",
        tags$table(class = "table table-condensed cops-ds-table",
          tags$thead(tags$tr(
            tags$th("User"), tags$th("Sessions"), tags$th("CPU %"),
            tags$th("Memory MB"), tags$th("Processes"),
            tags$th("Longest session"), tags$th("Source"))),
          do.call(tags$tbody, rows)))
    } else div(class = "cops-ds-empty", "No active user sessions."))
}

#' Hypervisor-profile Virtual Machines tab content.
cops_tab_vms <- function(node, detail = NULL, vms = NULL,
                         permitted = FALSE) {
  if (is.null(detail)) {
    return(div(class = "cops-ds-empty",
               "No agent registered for this node."))
  }
  if (!isTRUE(permitted)) {
    return(div(class = "cops-banner cops-banner-info",
      shiny::icon("lock"),
      " VM inventory requires the vm:read permission."))
  }
  tagList(
    shiny::p(class = "cops-muted",
      "VMs discovered by the host agent's virt collector. Actions are fixed ",
      "operations via the COPS API — never raw virsh."),
    shiny::uiOutput("node_vms_body"))
}

#' Render fetched VM list for the hypervisor tab.
cops_vms_body <- function(data) {
  if (is.null(data)) {
    return(div(class = "cops-ds-empty",
               "No VM data — press Load VMs."))
  }
  vms <- data$vms %||% data$domains %||% list()
  if (!length(vms)) {
    return(div(class = "cops-ds-empty", "No virtual machines reported."))
  }
  getf <- function(u, f) cops_or_dash(u[[f]])
  running <- sum(vapply(vms, function(u)
    tolower(getf(u, "state")) %in% c("running", "active", "on"), logical(1)))
  stopped <- sum(vapply(vms, function(u)
    tolower(getf(u, "state")) %in% c("shutoff", "stopped", "off",
                                     "shut off"), logical(1)))
  tagList(
    cops_ds_kpi_grid(
      cops_ds_kpi("VMs", length(vms), kind = "info"),
      cops_ds_kpi("Running", running, kind = "good"),
      cops_ds_kpi("Stopped", stopped, kind = "neutral"),
      cops_ds_kpi("Other", length(vms) - running - stopped, kind = "warn")),
    div(class = "cops-table-wrap",
      tags$table(class = "table table-condensed cops-ds-table",
        tags$thead(tags$tr(
          tags$th("VM"), tags$th("State"), tags$th("vCPU"),
          tags$th("Memory"), tags$th("Guest agent"), tags$th("OS"))),
        do.call(tags$tbody, lapply(vms, function(u) {
          tags$tr(
            tags$td(tags$code(getf(u, "name"))),
            tags$td(cops_ds_pill_state(getf(u, "state"))),
            tags$td(getf(u, "vcpus")),
            tags$td(getf(u, "memory_mb")),
            tags$td(getf(u, "guest_agent")),
            tags$td(getf(u, "os")))
        })))))
}

#' VM-guest identity block (Agent tab, driven by `virt_json` guest
#' evidence — never profile membership).
cops_vm_guest_card <- function(asset) {
  a <- asset %||% list()
  virt <- tryCatch(jsonlite::fromJSON(cops_or_dash(a$virt_json, "{}")),
                   error = function(e) list())
  if (is.null(virt)) virt <- list()
  cops_ds_card(title = "Virtual Machine", compact = TRUE,
    cops_ds_dl(
      cops_ds_kv("Type", cops_or_dash(virt$type %||% virt$hypervisor_type)),
      cops_ds_kv("Guest UUID",
                 cops_or_dash(virt$guest_uuid %||% virt$uuid)),
      cops_ds_kv("Hypervisor",
                 if (nzchar(cops_or_dash(virt$hypervisor, "")))
                   virt$hypervisor else "Not discovered")))
}
