# R/admin_sections.R — Administration Center Phase C: rebuilt section bodies.
#
# Flag-ON rebuilds for the Access & Security, Operations & Recovery,
# Communications, and Appearance sections.  Same rule as admin_infra.R:
# every control keeps its EXISTING input id and observer — these layouts are
# presentation only; the registered save paths, confirm funnel, and draft
# model keep doing the work.  The flag-OFF legacy Config still renders the
# original markup (same renderUI outputs, untouched branches).
#
# Consumed primitives:
#   * cops_state_*             — loading/empty/error/stale/noperm shells
#   * cops_display_label()     — every user-facing machine key is humanized
#   * data-cops-draft-scope    — staged edits through the pending bar
#   * cops_browser_confirm     — destructive/real-effect confirms
#
# Honesty rule: a missing value renders "unavailable" — never a guess.

#' Partially mask an email-ish recipient for list display ("j***@e***").
#' The full address stays available only behind an explicit detail view;
#' list surfaces must not leak it into text, title, or aria attributes.
cops_admin_mask_recipient <- function(addr) {
  a <- trimws(cops_or_dash(addr, ""))
  if (!nzchar(a)) return("—")
  if (grepl("@", a, fixed = TRUE)) {
    parts <- strsplit(a, "@", fixed = TRUE)[[1L]]
    local <- parts[1L]; dom <- parts[length(parts)]
    mask_side <- function(s) {
      s <- trimws(s)
      if (!nzchar(s)) return("*")
      paste0(substr(s, 1L, 1L), "***")
    }
    return(paste0(mask_side(local), "@", mask_side(dom)))
  }
  # Non-address recipient ids (group names, channels): keep only a hint.
  if (nchar(a) <= 2L) paste0(substr(a, 1L, 1L), "*") else
    paste0(substr(a, 1L, 2L), "***")
}

#' Human "X ago" freshness for a timestamp string; NA when unparseable.
cops_admin_time_ago <- function(ts, now = Sys.time()) {
  t <- suppressWarnings(tryCatch(
    as.POSIXct(as.character(ts %||% ""), tz = "UTC"),
    error = function(e) NA))
  if (length(t) != 1L || is.na(t)) {
    t <- suppressWarnings(tryCatch(
      as.POSIXct(as.character(ts %||% ""),
                 format = "%Y-%m-%d %H:%M:%S", tz = "UTC"),
      error = function(e) NA))
  }
  if (length(t) != 1L || is.na(t)) return(NULL)
  d <- as.numeric(difftime(now, t, units = "secs"))
  if (!is.finite(d)) return(NULL)
  if (d < 60) return("just now")
  if (d < 3600) return(sprintf("%d min ago", floor(d / 60)))
  if (d < 86400) return(sprintf("%.1f h ago", d / 3600))
  sprintf("%.1f d ago", d / 86400)
}

#' Compact status card used by the admin status sections.
cops_admin_stat_card <- function(title, icon_name = "circle-info",
                                 badge = NULL, ...) {
  div(class = "cops-ds-card compact cops-admin-stat-card",
    div(class = "cops-ds-card-header", title,
        if (!is.null(badge)) div(style = "margin-left:auto;", badge)),
    div(class = "cops-ds-card-body", ...))
}

# Collection coverage is a potentially expensive local read. Run the existing
# service in a supervised child, just as the node telemetry presentation does,
# so a section switch never waits for an inventory-wide identity resolution.
# The child loads the canonical source order, not app.R (no app/server startup
# or operational collection), and inherits the same site/fixture configuration.
cops_admin_collection_status_start <- function(app_dir = cops_site()$app_dir) {
  path <- tempfile("cops-collection-status-", fileext = ".rds")
  expr <- paste0(
    'args <- commandArgs(TRUE); setwd(args[1]); ',
    'source("R/site.R"); source("R/utils.R"); source("R/startup_guard.R"); ',
    'cops_production_guard(); cops_fixture_guard(); ',
    'suppressPackageStartupMessages(library(shiny)); ',
    # The app has already warmed its compiled cache. Preserve every canonical
    # source expression/order, but do not fork warm-up workers inside a child
    # that can be cancelled while parallel::mclapply is creating descendants.
    'for (expr in parse("R/app_sources.R")) { ',
    'if (is.call(expr) && identical(expr[[1L]], quote(cops_rbc_warm))) next; ',
    'eval(expr, envir = .GlobalEnv) }; ',
    'value <- tryCatch(list(ok = TRUE, data = cops_oob_collection_status()), ',
    'error = function(e) list(ok = FALSE)); saveRDS(value, args[2])')
  proc <- tryCatch(processx::process$new("Rscript",
    c("--vanilla", "-e", expr, app_dir, path), wd = app_dir,
    supervise = TRUE, stdout = NULL, stderr = NULL), error = function(e) NULL)
  if (is.null(proc)) {
    unlink(path)
    return(NULL)
  }
  list(proc = proc, path = path, started = Sys.time())
}

cops_admin_collection_status_stop <- function(job) {
  if (is.null(job)) return(invisible(NULL))
  tryCatch({
    if (job$proc$is_alive()) job$proc$kill_tree()
    job$proc$wait(1000)
  }, error = function(e) NULL)
  unlink(job$path)
  invisible(NULL)
}

# The field labels, units and formatting are shared verbatim with the original
# synchronous renderer. Missing/failed reads never acquire fabricated counts.
cops_admin_collection_status_ui <- function(st) {
  cov <- st$coverage
  last <- st$last_run %||% list()
  failures <- st$failures_by_reason %||% list()
  fail_txt <- if (length(failures)) {
    paste(vapply(names(failures), function(k)
      sprintf("%s: %s", cops_display_label(k), failures[[k]]),
      character(1)), collapse = ", ")
  } else "none"
  div(class = "cops-config-kv-grid",
    cops_ds_kv("FreeIPMI", sprintf("v%s%s",
      cops_or_dash(st$freeipmi$version, "?"),
      if (isTRUE(st$freeipmi$ok)) "" else " (incomplete)")),
    cops_ds_kv("Collection mode", cops_display_label(st$mode)),
    cops_ds_kv("BMC bindings", sprintf("%d of %d assets", cov$mapped, cov$total)),
    cops_ds_kv("Credential coverage", sprintf("%d bound, %d missing",
      cov$credentialed, cov$credential_missing)),
    cops_ds_kv("Reachable BMCs", sprintf("%d", cov$reachable)),
    cops_ds_kv("IPMI 2.0 / 1.5", sprintf("%d / %d",
      st$protocol_coverage$ipmi20, st$protocol_coverage$ipmi15)),
    cops_ds_kv("Last sweep", cops_or_dash(last$finished_at, "never")),
    cops_ds_kv("Stale assets", sprintf("%d", length(st$stale_assets))),
    cops_ds_kv("Failures", fail_txt),
    cops_ds_kv("Concurrency", sprintf("%d workers, %ds per-BMC rate",
      st$workers, st$rate_limit_bmc_sec)))
}

#' Per-field error slot; `field` names the control it annotates.
cops_admin_field_error <- function(field, messages = NULL) {
  msgs <- messages %||% character(0)
  div(class = "cops-field-error", id = paste0(field, "_err"),
      `data-for` = field, role = "alert",
      `aria-live` = "polite",
      if (length(msgs)) paste(msgs, collapse = " ") else NULL)
}

# --- Capability descriptions ---------------------------------------------------
# One line per grantable capability; ids mirror cops_all_capabilities().
# Extend as new capabilities land — the fallback humanizes the id.
COPS_CAPABILITY_DESCRIPTIONS <- c(
  `*` = "Full administrative access — every capability, every surface.",
  `auth:users:view` = "View user access states, sessions, and capability grants.",
  `auth:users:manage` = "Invite, allow, ban, and remove COPS access records.",
  `auth:audit:view` = "Read the authentication and activity audit logs.",
  `auth:mail:test` = "Send CA bundle and test mail to users.",
  `config:admin` = "Manage deployment configuration, security, and diagnostics.",
  `security:manage` = "Edit trusted-subnet rules and apply them to the frontend.",
  `notifications:view` = "View notification rules, deliveries, and settings.",
  `notifications:manage` = "Change notification routing, rules, and the outbox.",
  `notifications:test` = "Send test email to the pinned test recipient.",
  `notifications:template.preview` = "Preview rendered notification templates.",
  `notifications:template.test` = "Send a template test email.",
  `backup:manage` = "Create and verify deployment rollback backups.",
  `inventory:view` = "View the authoritative asset inventory.",
  `inventory:import` = "Import and repair asset inventory bundles/CSV.",
  `inventory:commission` = "Commission, edit, and retire asset records.",
  `asset:bmc:manage` = "Bind assets to BMC credential profiles.",
  `bmc:creds:manage` = "Create and edit out-of-band credential profiles.",
  `agent:enroll` = "Install or enroll Target Agents on nodes.",
  `agent:update` = "Dispatch agent release updates.",
  `agent:read` = "View registered agents and update eligibility.",
  `agent:profile:manage` = "Assign or override agent profiles.",
  `oob:view` = "View out-of-band hardware state.",
  `power:request` = "Request node power actions.",
  `slurm:maintain` = "Drain and resume Slurm nodes.",
  `sel:manage` = "Read and clear hardware system event logs.",
  `console:open` = "Open remote console sessions (SOL/VNC/BMC web).",
  `snapshot:restore` = "Activate Time Machine restore points.",
  `workload:manage` = "Manage workload policies and findings.")

cops_capability_description <- function(cap) {
  cap <- as.character(cap %||% "")
  hit <- unname(COPS_CAPABILITY_DESCRIPTIONS[cap])
  if (!is.na(hit) && nzchar(hit)) return(hit)
  lab <- tryCatch(cops_display_label(cap), error = function(e) cap)
  paste0(lab, ".")
}

# --- Access & Security -----------------------------------------------------------

#' Auth status section — compact status cards.  Identity provider and
#' session context are rendered by the shared outputs (auth_status_summary,
#' auth_mail_summary) so legacy and admin never diverge on data; this body
#' only adds the audit-freshness card and the honest-unavailable fallbacks.
cops_admin_auth_status_ui <- function() {
  div(class = "cops-admin-auth-status",
    div(class = "cops-admin-card-grid",
      cops_admin_stat_card("Identity provider", icon_name = "fingerprint",
        badge = cops_ds_pill(
          toupper(cops_or_dash(
            tryCatch(cops_auth_provider_configured(),
                     error = function(e) "unknown"), "unknown")),
          "info"),
        cops_ds_dl(
          cops_ds_kv("Configured mode",
            cops_display_label(cops_or_dash(
              tryCatch(cops_auth_cfg("mode"), error = function(e) NULL),
              "unavailable"))),
          cops_ds_kv("Institutional domain",
            cops_or_dash(
              tryCatch(cops_auth_cfg("institutional_domain"),
                       error = function(e) NULL), "unavailable")))),
      cops_admin_stat_card("Session & role", icon_name = "id-badge",
        uiOutput("auth_status_summary")),
      cops_admin_stat_card("Mail transport", icon_name = "mail-bulk",
        uiOutput("auth_mail_summary")),
      cops_admin_stat_card("Audit freshness", icon_name = "clipboard-list",
        uiOutput("admin_auth_audit_fresh")))
  )
}

#' Users & capabilities section — Invite/Add is a primary action card
#' separate from directory search; the selected-user detail pane reuses the
#' existing auth_user_detail output (capability grid, sessions, actions).
cops_admin_user_access_ui <- function() {
  div(class = "cops-admin-users",
    cops_config_panel(
      "Invite or add a user",
      subtitle = paste0("Grant COPS access to an existing Linux account — ",
                        "Linux accounts and groups are never modified here."),
      icon_name = "user-plus",
      class = "cops-admin-user-invite",
      div(class = "cops-config-control-grid cops-config-user-controls",
        div(
          textInput("auth_add_user", "Linux username", value = "",
                    placeholder = "Type a Linux username"),
          uiOutput("auth_add_user_msg")),
        div(class = "cops-config-control-actions is-end",
          cops_action_button("auth_user_add", "Add / Invite",
                             icon = icon("user-plus"),
                             class = "btn btn-sm btn-primary")))),
    cops_config_panel(
      "Access directory",
      subtitle = "Search current access records; select a row to review state, capabilities, sessions, and recent actions.",
      icon_name = "address-book",
      div(class = "cops-config-control-grid cops-config-user-controls",
        textInput("auth_user_search", "Search users", value = "",
                  placeholder = "Username"),
        selectInput("auth_user_filter_state", "Access state",
                    choices = c("All states" = "all", "Pending" = "PENDING",
                                "Allowed" = "ALLOWED", "Banned" = "BANNED")),
        div(class = "cops-config-control-actions is-end",
          cops_action_button("auth_user_refresh", "Refresh", icon = icon("sync"),
                       class = "btn btn-sm btn-default"))),
      div(class = "cops-config-datatable", DT::DTOutput("auth_user_table"))),
    cops_config_panel(
      "User detail",
      subtitle = "Access state, extra capabilities, active sessions, and pending requests for the selected user.",
      icon_name = "user-check",
      div(class = "cops-config-selection", uiOutput("auth_user_detail"))))
}

# --- Network boundary ------------------------------------------------------------

#' Operator source address for the lockout check — the same proxy-aware
#' resolution the auth layer uses.
cops_admin_source_ip <- function(session) {
  req <- tryCatch(session$request, error = function(e) NULL)
  if (is.null(req)) return("")
  tryCatch(cops_request_source_ip(req), error = function(e) "")
}

#' Would `subnets` admit `ip`?  Returns TRUE/FALSE, or NA when the source
#' address cannot be determined — callers must treat NA as "warn anyway".
cops_security_lockout_check <- function(subnets, ip) {
  ip <- trimws(cops_or_dash(ip, ""))
  if (!nzchar(ip) || identical(ip, "unknown")) return(NA)
  parsed <- tryCatch(ipaddress::ip_address(ip), error = function(e) NULL)
  if (is.null(parsed)) return(NA)
  nets <- tryCatch(cops_security_validate_cidrs(subnets),
                   error = function(e) NULL)
  if (is.null(nets) || !length(nets)) return(FALSE)
  any(vapply(nets, function(n) {
    tryCatch({
      if (grepl("/", n, fixed = TRUE)) {
        ipaddress::is_within(parsed, ipaddress::ip_network(n, strict = FALSE))
      } else {
        parsed == ipaddress::ip_address(n)
      }
    }, error = function(e) FALSE)
  }, logical(1)))
}

#' Effective-access preview: what the CURRENT saved ruleset allows, rendered
#' readably, plus whether the operator's own source is covered.
cops_admin_security_preview <- function(cfg, source_ip = "") {
  subnets <- cops_or_dash(cfg$allowed_subnets, character(0))
  subnets <- subnets[nzchar(trimws(subnets))]
  port <- suppressWarnings(as.integer(cfg$internal_proxy_port))
  if (is.na(port) || port <= 0L || port > 65535L) port <- 3838L
  covered <- if (length(subnets)) cops_security_lockout_check(subnets, source_ip) else NA
  src_label <- if (nzchar(cops_or_dash(source_ip, ""))) source_ip else "unavailable"
  div(class = "cops-admin-sec-preview",
    div(class = "cops-admin-sec-preview-title",
        icon("eye"), " Effective access — saved rules"),
    if (!length(subnets)) {
      div(class = "cops-banner cops-banner-warn",
          "The saved ruleset has no subnets — the generated includes fall back to loopback only (127.0.0.1).")
    } else {
      tagList(
        div(class = "cops-admin-chip-row",
          lapply(subnets, function(s)
            span(class = "cops-admin-chip is-static", tags$code(s)))),
        div(class = "cops-muted",
          sprintf("Browsers whose source address matches one of %d entr%s may reach the frontend. The internal proxy listens on 127.0.0.1:%d.",
                  length(subnets), if (length(subnets) == 1L) "y" else "ies",
                  port)),
        div(class = paste("cops-banner",
              if (isTRUE(covered)) "cops-banner-ok" else "cops-banner-warn"),
          if (isTRUE(covered))
            sprintf("Your current source address %s is covered by the saved rules.", src_label)
          else if (is.na(covered))
            "Your current source address could not be determined — lockout coverage is unknown."
          else
            sprintf("Your current source address %s is NOT covered by the saved rules.", src_label)))
    })
}

#' Network boundary section body — same inputs, plus per-field error slots,
#' an effective-access preview of the SAVED ruleset, a standing lockout
#' note, and an honest Reset description.
cops_admin_security_ui <- function(cfg, status = NULL, errors = list(),
                                   source_ip = "") {
  div(class = "cops-security-config cops-admin-security",
      `data-cops-draft-scope` = "network-boundary",
    div(class = "cops-banner cops-banner-warn cops-admin-lockout-note",
        icon("triangle-exclamation"),
        " Applying these rules rewrites the frontend access list immediately. A ruleset that excludes your own source address locks you out — the review step re-checks coverage before anything is written."),
    cops_config_panel(
      "Access rules",
      subtitle = "Restrict browser access to trusted subnets and set the internal proxy port.",
      icon_name = "network-wired",
      div(class = "cops-config-control-grid",
        div(
          textInput("sec_fnd", "Frontend host", value = cfg$fnd, width = "100%"),
          cops_admin_field_error("sec_fnd", errors$fnd)),
        div(
          numericInput("sec_internal_proxy_port", "Internal proxy port",
                       value = cfg$internal_proxy_port, min = 1L,
                       max = 65535L, width = "160px"),
          cops_admin_field_error("sec_internal_proxy_port",
                                 errors$internal_proxy_port))),
      div(
        textAreaInput("sec_allowed_subnets",
          "Allowed subnets (one host or CIDR per line)",
          value = paste(cfg$allowed_subnets, collapse = "\n"),
          rows = 8L, width = "100%"),
        cops_admin_field_error("sec_allowed_subnets",
                               errors$allowed_subnets)),
      if (!is.null(status)) {
        div(class = paste("cops-banner",
              if (isTRUE(status$ok)) "cops-banner-ok" else "cops-banner-warn"),
            status$message)
      },
      div(class = "cops-config-panel-actions",
        cops_action_button("sec_save_apply", "Save & Apply",
                     icon = icon("check"), class = "btn btn-sm btn-primary"),
        cops_action_button("sec_reset", "Reset",
                     icon = icon("rotate-left"), class = "btn btn-sm btn-default",
                     title = "Discard unsaved edits and reload the last applied rules from security.yml"))),
    cops_config_panel(
      "Effective access preview",
      subtitle = "What the saved ruleset currently permits — no staged edits are reflected here.",
      icon_name = "shield-halved",
      cops_admin_security_preview(cfg, source_ip)))
}

# --- Audit sections ---------------------------------------------------------------

#' Shared admin audit filter bar — one id set reused by the Auth audit and
#' Activity audit sections (never mounted simultaneously).
cops_admin_audit_filters <- function(actor_label = "Actor") {
  div(class = "cops-config-filterbar", role = "search",
      `aria-label` = "Audit filters",
    textInput("admin_audit_actor", actor_label, value = "",
              placeholder = "username", width = "170px"),
    textInput("admin_audit_event", "Event / action", value = "",
              placeholder = "e.g. login", width = "180px"),
    selectInput("admin_audit_result", "Result",
      choices = c("All results" = "", "Success" = "success",
                  "Failed" = "failed", "Denied" = "denied",
                  "Initiated" = "initiated"),
      selectize = FALSE, width = "140px"),
    selectInput("admin_audit_range", "Date range",
      choices = c("All time" = "", "Last 24 hours" = "1",
                  "Last 7 days" = "7", "Last 30 days" = "30"),
      selectize = FALSE, width = "140px"),
    textInput("admin_audit_search", "Search", value = "",
              placeholder = "target or reason contains…", width = "200px"),
    cops_action_button("admin_audit_refresh", "Refresh", icon = icon("sync"),
                 class = "btn btn-sm btn-default"))
}

# --- Shared admin datatable treatment ------------------------------------------
# CopsAdminTable (www/cops-admin-table.js) wraps CopsPagedTable, which is a
# /api/v1 keyset-cursor controller — surfaces backed by DT::renderDT (audit
# logs, the rule catalog) have no paged endpoint, so the unified wrapper does
# not apply to them.  Server-rendered admin tables instead get the matching
# subset of that chrome here:
#   * a screen-reader-only <caption> (the aria caption paged tables already
#     carry),
#   * a drawCallback that stamps data-label on every cell so the <=560px
#     CSS card layout (admin-center.css .cops-admin-dt) can label each
#     stacked field (drawCallback, not rowCallback — DataTables fires the
#     row callback before the <tr> is attached, so closest('table') would
#     be null and the stamp would throw),
#   * shared density/sort/scroll defaults.
# State shells (noperm/error/empty) are emitted by the renderUI wrappers in
# the server layer — a DT output itself can only ever return a datatable.
COPS_ADMIN_DATALABEL_CB <- htmlwidgets::JS(paste(
  "function() {",
  "  var api = this.api();",
  "  var ths = api.columns().header().toArray();",
  "  api.rows().nodes().each(function(row) {",
  "    Array.prototype.forEach.call(row.cells, function(td, i) {",
  "      td.setAttribute('data-label', ths[i] ? ths[i].textContent : '');",
  "    });",
  "  });",
  "}"))

#' Admin-flavored DataTables widget — aria caption, card-layout hooks, and
#' the shared defaults.  `options` merges over the defaults; `escape`,
#' `selection`, and `elementId` pass straight through to DT::datatable.
cops_admin_dt_table <- function(df, caption, escape = TRUE,
                                selection = "none", elementId = NULL,
                                class = "cops-admin-dt",
                                options = list()) {
  opts <- utils::modifyList(
    list(pageLength = 25L, scrollX = TRUE,
         drawCallback = COPS_ADMIN_DATALABEL_CB),
    options)
  DT::datatable(df,
    caption = htmltools::tags$caption(class = "sr-only", caption),
    class = class, rownames = FALSE, escape = escape,
    selection = selection, elementId = elementId, options = opts)
}

#' "Technical details" disclosure cell — raw keys + metadata stay available
#' behind a <details>, never inline.
cops_admin_audit_details_cell <- function(pairs) {
  pairs <- pairs[vapply(pairs, function(p) nzchar(cops_or_dash(p[[2]], "")),
                        logical(1))]
  if (!length(pairs)) return(as.character("—"))
  inner <- paste(vapply(pairs, function(p) {
    sprintf("<dt>%s</dt><dd>%s</dd>",
            htmltools::htmlEscape(as.character(p[[1]])),
            htmltools::htmlEscape(as.character(p[[2]])))
  }, character(1)), collapse = "")
  paste0("<details class='cops-audit-tech'><summary>Technical details</summary>",
         "<dl>", inner, "</dl></details>")
}

#' Humanize an audit data.frame: display columns only — the raw frame is
#' never mutated for export/backend use.
cops_admin_audit_humanize <- function(df, cols) {
  for (nm in intersect(cols, names(df))) {
    df[[nm]] <- vapply(as.character(df[[nm]]), function(v) {
      if (!nzchar(v)) return("—")
      cops_display_label(v)
    }, character(1))
  }
  df
}

#' Auth audit section body — filter bar + the humanized audit table.
cops_admin_auth_audit_ui <- function() {
  cops_config_panel(
    "Authentication audit",
    subtitle = "Append-only sign-in and security events — all values humanized; raw metadata lives behind each row's Technical details.",
    icon_name = "clipboard-list",
    cops_admin_audit_filters(actor_label = "Actor"),
    # renderUI (not DTOutput): the server swaps between cops_state_* shells
    # and the captioned datatable — a DT output can only emit a datatable.
    div(class = "cops-config-datatable",
        uiOutput("admin_auth_audit_table")))
}

#' Activity audit section body — same shared table treatment for the
#' operational JSONL log.
cops_admin_activity_audit_ui <- function() {
  cops_config_panel(
    "Operational activity log",
    subtitle = "Console, power, maintenance, SEL, and config actions — newest first, humanized; node targets stay linked to their drawer.",
    icon_name = "user-clock",
    cops_admin_audit_filters(actor_label = "Actor"),
    div(class = "cops-config-datatable",
        uiOutput("admin_activity_audit_table")))
}

# --- Operations & Recovery ---------------------------------------------------------

#' Backups section — readiness card on top; Create is the only write
#' action and stays visually separated from the restore note.
cops_admin_backup_ui <- function() {
  div(class = "cops-admin-backups",
    uiOutput("cops_backup_readiness"),
    cops_config_panel(
      "Deployment backups",
      subtitle = "Verified, root-only rollback archives created by bin/cops-deployment-backup.",
      icon_name = "box-archive",
      uiOutput("cops_backup_status"),
      uiOutput("cops_backup_table"),
      div(class = "cops-config-panel-footer",
        cops_action_button("cops_backup_refresh", "Refresh",
                     icon = icon("sync"), class = "btn btn-sm btn-default"),
        cops_action_button("cops_backup_create", "Create backup",
                           icon = icon("plus"),
                           class = "btn btn-sm btn-primary"))),
    cops_config_panel(
      "Restore",
      icon_name = "rotate-left",
      div(class = "cops-muted",
        "Browser restore is not supported: restoring a deployment is the root-only, confirmation-gated uninstall/reinstall workflow (bin/cops-uninstall then reinstall). Download a manifest to hand to that workflow — the UI never rewrites the running deployment.")))
}

#' Readiness card for the backups section.
cops_admin_backup_readiness <- function(backups_payload, authorized_now) {
  if (!isTRUE(authorized_now)) {
    return(cops_state_noperm("Backup readiness",
      "Backup administration requires the backup:manage capability."))
  }
  if (is.null(backups_payload)) {
    return(cops_state_error("Backup readiness",
      detail = "The backup backend could not be read — readiness is unknown, not healthy.",
      retry_input = "cops_backup_refresh"))
  }
  items <- backups_payload$backups %||% list()
  root <- cops_or_dash(backups_payload$root, "/var/backups/cops")
  if (!length(items)) {
    return(cops_admin_stat_card("Backup readiness", icon_name = "box-archive",
      badge = cops_ds_pill("NO BACKUPS", "bad"),
      div(class = "cops-banner cops-banner-warn",
        sprintf("No backups exist under %s.", root)),
      p(class = "cops-muted",
        "Safe next step: create a backup now — a verified archive is required before any reset or upgrade.")))
  }
  created <- vapply(items, function(r) cops_or_dash(r$created_at, ""), character(1))
  latest <- items[[which.max(order(created))[1L] %||% length(items)]]
  if (is.null(latest)) latest <- items[[length(items)]]
  ready <- isTRUE(latest$rollback_ready)
  age <- cops_admin_time_ago(latest$created_at)
  cops_admin_stat_card("Backup readiness", icon_name = "box-archive",
    badge = cops_ds_pill(if (ready) "VERIFIED" else "UNVERIFIED",
                         if (ready) "good" else "warn"),
    cops_ds_dl(
      cops_ds_kv("Latest backup",
        paste(cops_or_dash(latest$backup_id, "unknown"),
              if (!is.null(age)) paste0("· ", age) else "")),
      cops_ds_kv("Verification",
        if (ready) "Rollback-ready" else "Not verified — run Verify"),
      cops_ds_kv("Archives on record", as.character(length(items))),
      cops_ds_kv("Location", tags$code(root))))
}

#' Time Machine section — the shared settings renderer plus a projection
#' card when the storage data supports one (never fabricated).
cops_admin_time_machine_ui <- function() {
  div(class = "cops-admin-time-machine",
    uiOutput("cfg_time_machine"),
    uiOutput("admin_tm_projection"))
}

#' Projected storage: payload_bytes growth rate over the recorded span ×
#' configured history retention.  Honest NULL when the span is too short.
cops_admin_tm_projection <- function(stats, eff) {
  days_span <- suppressWarnings(tryCatch({
    oldest <- as.POSIXct(stats$oldest_at %||% "", tz = "UTC")
    newest <- as.POSIXct(stats$newest_at %||% "", tz = "UTC")
    if (is.na(oldest) || is.na(newest)) NA_real_
    else as.numeric(difftime(newest, oldest, units = "days"))
  }, error = function(e) NA_real_))
  bytes <- suppressWarnings(as.numeric(stats$payload_bytes %||% NA))
  if (!is.finite(days_span) || days_span < 1 || !is.finite(bytes) || bytes <= 0) {
    return(div(class = "cops-muted cops-admin-tm-projection",
      "Projected storage is unavailable until at least a day of snapshot history exists."))
  }
  per_day <- bytes / days_span
  projected <- per_day * suppressWarnings(as.numeric(eff$history_days %||% 0))
  cap <- suppressWarnings(as.numeric(eff$max_payload_bytes %||% 0))
  div(class = "cops-ds-card compact cops-admin-tm-projection",
    div(class = "cops-ds-card-header", "Projected storage"),
    div(class = "cops-ds-card-body",
      cops_ds_dl(
        cops_ds_kv("Recorded span", sprintf("%.1f days", days_span)),
        cops_ds_kv("Observed rate",
          sprintf("%s / day", cops_history_format_bytes(per_day))),
        cops_ds_kv("Projected at retention",
          cops_history_format_bytes(projected)),
        if (is.finite(cap) && cap > 0)
          cops_ds_kv("Payload cap",
            tagList(cops_history_format_bytes(cap),
              if (projected > cap)
                cops_ds_pill("cap binds first", "warn") else NULL))),
      p(class = "cops-muted",
        "Estimate from recorded history — not a guarantee.")))
}

# --- Appearance ---------------------------------------------------------------

#' Per-palette admin body: the shared palette editor (its observers own all
#  behavior) plus the sticky live-preview pane.
cops_admin_appearance_ui <- function() {
  div(class = "cops-admin-appearance",
    div(class = "cops-admin-appearance-editor",
      uiOutput("cfg_color_scheme")),
    div(class = "cops-admin-appearance-side",
      uiOutput("admin_appearance_preview")))
}

#' WCAG-style contrast ratio between two hex colors (luminance math shared
#' with cops_slot_text_color).
cops_admin_contrast_ratio <- function(fg, bg) {
  lum <- function(hex) {
    rgb <- tryCatch(col2rgb(hex, alpha = FALSE), error = function(e) NULL)
    if (is.null(rgb)) return(NA_real_)
    chan <- as.numeric(rgb) / 255
    lin <- ifelse(chan <= 0.03928, chan / 12.92, ((chan + 0.055) / 1.055)^2.4)
    sum(c(0.2126, 0.7152, 0.0722) * lin)
  }
  a <- lum(fg); b <- lum(bg)
  if (!is.finite(a) || !is.finite(b)) return(NA_real_)
  hi <- max(a, b); lo <- min(a, b)
  (hi + 0.05) / (lo + 0.05)
}

#' One color row's contrast chip: slot text color vs the swatch.
cops_admin_contrast_chip <- function(bg) {
  fg <- cops_slot_text_color(bg)
  ratio <- cops_admin_contrast_ratio(fg, bg)
  if (!is.finite(ratio)) {
    return(span(class = "cops-contrast-chip cops-muted", "contrast n/a"))
  }
  kind <- if (ratio >= 4.5) "good" else if (ratio >= 3) "warn" else "bad"
  span(class = paste("cops-contrast-chip cops-pill",
                     paste0("cops-pill-", kind)),
       title = "Contrast of the automatic text color on this swatch (WCAG ratio; 4.5+ is comfortable)",
       sprintf("%.1f:1", ratio))
}

#' Sticky live preview — sample widgets rendered with the CURRENT (possibly
#' unsaved) draft palette.  CVD toggle is a CSS/SVG-matrix approximation and
#' never mutates the palette.
cops_admin_appearance_preview <- function(slurm_pal, health_pal, profile_pal,
                                          metric_stops, cvd = "none") {
  first_of <- function(pal) if (length(pal)) pal[[1L]] else NULL
  slot_bg <- cops_or_dash(slurm_pal[["RUNNING"]] %||% first_of(slurm_pal),
                          "#888888")
  slot_fg <- cops_slot_text_color(slot_bg)
  alert_bg <- cops_or_dash(health_pal[["critical"]] %||% first_of(health_pal),
                         "#b91c1c")
  badge_bg <- cops_or_dash(first_of(profile_pal) %||% "#3b82f6", "#3b82f6")
  badge_fg <- cops_slot_text_color(badge_bg)
  stroke <- cops_or_dash(metric_stops[length(metric_stops)], "#22c55e")
  cvd <- cops_or_dash(cvd, "none")
  div(class = paste("cops-appearance-preview",
                    if (cvd != "none") paste0("cvd-", cvd) else ""),
      `data-cvd` = cvd,
    div(class = "cops-appearance-preview-head",
      strong("Live preview"),
      cops_pill("current draft — unsaved", "info")),
    # SVG feColorMatrix CVD approximations (Machado/Brettel-style matrices —
    # a readability approximation, not a simulator).
    tags$svg(width = 0, height = 0, `aria-hidden` = "true",
      style = "position:absolute;",
      tags$filter(id = "cops-cvd-protan",
        tags$feColorMatrix(type = "matrix",
          values = "0.567 0.433 0 0 0  0.558 0.442 0 0 0  0 0.242 0.758 0 0  0 0 0 1 0")),
      tags$filter(id = "cops-cvd-deutan",
        tags$feColorMatrix(type = "matrix",
          values = "0.625 0.375 0 0 0  0.7 0.3 0 0 0  0 0.3 0.7 0 0  0 0 0 1 0")),
      tags$filter(id = "cops-cvd-tritan",
        tags$feColorMatrix(type = "matrix",
          values = "0.95 0.05 0 0 0  0 0.433 0.567 0 0  0 0.475 0.525 0 0  0 0 0 1 0"))),
    selectInput("admin_cvd_mode", "Color-vision preview",
      choices = c("Off" = "none", "Protan (approx.)" = "protan",
                  "Deutan (approx.)" = "deutan", "Tritan (approx.)" = "tritan"),
      selected = cvd, selectize = FALSE, width = "180px"),
    p(class = "cops-muted", style = "font-size:11px;",
      "Approximation via color-matrix transform — not a clinical simulator."),
    div(class = "cops-appearance-samples",
      div(class = "cops-sample",
        div(class = "cops-sample-label", "Rack slot"),
        div(class = "cops-sample-slot",
            style = sprintf("background:%s;color:%s;", slot_bg, slot_fg),
            "node001 · RUNNING")),
      div(class = "cops-sample",
        div(class = "cops-sample-label", "Table row"),
        div(class = "cops-sample-row",
          span("node042"), span(class = "cops-sample-badge",
            style = sprintf("background:%s;color:%s;", badge_bg, badge_fg),
            "compute"))),
      div(class = "cops-sample",
        div(class = "cops-sample-label", "Alert"),
        div(class = "cops-sample-alert",
            style = sprintf("border-left:4px solid %s;", alert_bg),
            "Critical hardware alert")),
      div(class = "cops-sample",
        div(class = "cops-sample-label", "Chart stroke"),
        tags$svg(width = "120", height = "28",
          `aria-hidden` = "true",
          tags$polyline(points = "0,22 20,14 40,18 60,8 80,12 100,4 118,10",
            fill = "none", stroke = stroke, `stroke-width` = "2.5"))),
      div(class = "cops-sample",
        div(class = "cops-sample-label", "Focus ring"),
        tags$button(type = "button", class = "btn btn-sm btn-default cops-sample-focus",
          "Focusable control")),
      div(class = "cops-sample",
        div(class = "cops-sample-label", "Metric ramp"),
        div(class = "cops-sample-ramp",
          style = paste0("background:linear-gradient(90deg,",
                         paste(metric_stops, collapse = ", "), ");")))))
}
