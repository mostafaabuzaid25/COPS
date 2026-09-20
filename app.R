# =============================================================================
# COPS — Cluster Operations Platform & Services — Shiny frontend (v1.0.0)
# =============================================================================
#
# Production operations dashboard with server-side authorization.
# Racks, Slurm state, CPU/memory, GPU, inventory, node drawer, jobs,
# drain/resume, power control, SEL management, and cluster configuration.
#
# Architecture: this process enforces authentication and authorization
# (R/auth.R) on every mutation handler. Infrastructure commands are executed
# through typed action functions in R/api_client.R using argv vectors.
# User input is validated before use. All state-changing operations are
# audit-logged. Console sessions are isolated per Shiny session.

library(shiny)
library(jsonlite)
library(ipaddress)

options(error = function() {
  cat("\n--- SHINY ERROR ---\n")
  cat(geterrmessage(), "\n")
  try(traceback())
  cat("\n")
})

# Load all R modules in the required source order (see R/app_sources.R).
source("R/app_sources.R")

# Fail closed on test contamination: no production boot with fixture/mock
# seams in the environment (explicit dev instances set COPS_DEV_INSTANCE=1).
cops_production_guard()

# Polling cadence: Slurm data refreshes every 15s (near-live), IPMI every 180s.
# The Shiny UI polls the cache file every 2s for instant updates.
# Version — single source of truth from the VERSION file.
COPS_VERSION <- tryCatch({
  v <- trimws(readLines("VERSION", n = 1, warn = FALSE))
  if (nzchar(v)) v else "1.0.0"
}, error = function(e) "1.0.0")

# Bounded, time-limited cache for the network topology model. Shared across
# sessions; invalidated by the snapshot content hash and rack layout edits.
NETWORK_MODEL_CACHE <- cachem::cache_mem(
  max_size = 64 * 1024 * 1024,
  max_age = 3600,
  evict = "lru"
)
NETWORK_FLOW_CACHE <- cachem::cache_mem(
  max_size = 16 * 1024 * 1024,
  max_age = 3600,
  evict = "lru"
)
# Snapshot merging, retirement filtering, and capability redaction traverse the
# complete fleet payload. Cache the resulting view across sessions, while the
# key below keeps every authorization scope and configuration version isolated.
VIEW_DATA_CACHE <- cachem::cache_mem(
  max_size = 512 * 1024 * 1024,
  max_age = 1800,
  evict = "lru"
)

source("R/recommendations.R")
source("R/report.R")
source("R/network_report.R")
source("R/report_ui.R")
source("R/notification_config.R")
source("R/notification_store.R")
source("R/notification_events.R")
source("R/notification_rules.R")
source("R/notification_templates.R")
source("R/zzz_brand_email.R")
source("R/notification_delivery.R")
source("R/notification_engine.R")
source("R/notification_digest.R")
source("R/notification_ui.R")
source("R/metric_registry.R")
source("R/rule_engine.R")
source("R/incident_engine.R")
source("R/rule_ui.R")
source("R/rule_server.R")
source("R/rule_custom.R")
source("R/rule_custom_ui.R")
source("R/rule_custom_server.R")

# Initialize authentication schema and key material once per Shiny process.
# Re-running CREATE TABLE/INDEX statements for every browser session creates
# avoidable SQLite writer contention with login, audit, and enrollment work.
COPS_AUTH_STARTUP_READY <- tryCatch({
  cops_auth_init()
  TRUE
}, error = function(e) {
  warning("COPS auth startup initialization failed: ", conditionMessage(e))
  FALSE
})

# Initialize notification configuration and schema once for the Shiny process.
# The previous per-session migration made every new browser wait on the same
# SQLite DDL work even though the background worker already uses this schema.
tryCatch({
  cops_load_notification_config()
  cops_notify_init_db()
  cops_rules_sync_generated_names(actor = "app_startup")
}, error = function(e) {
  warning("COPS notification startup initialization failed: ", conditionMessage(e))
})

# Initialize the bounded snapshot-history schema once. Seed the current merged
# observation in a background child so application startup remains immediate.
tryCatch({
  cops_snapshot_init()
  if (file.exists(COPS_COLLECTION_FILE) && nrow(cops_snapshot_list(limit = 1L, restorable_only = FALSE)) == 0L) {
    history_log <- file.path(cops_site()$log_dir, "snapshot-history.log")
    system2(file.path(cops_site()$app_dir, "bin", "cops-snapshot-record"),
            c("initial_seed", "force"), stdout = history_log, stderr = history_log, wait = FALSE)
  }
}, error = function(e) {
  warning("COPS snapshot history startup initialization failed: ", conditionMessage(e))
})

# --- UI ---------------------------------------------------------------------

# The page is a function of `req` so in-process API requests under
# /api/v1/ return JSON (httpResponse) instead of the app HTML — the
# browser stays same-origin (existing tunnel/reverse-proxy unchanged)
# and hot reads never spawn a subprocess.  Anything else falls through
# to the normal app page.
cops_app_ui_page <- function() {
fluidPage(
  title = "COPS — Cluster Operations Platform & Services",
  tags$head(
    # Prevent a light browser canvas before external styles and Shiny outputs
    # arrive. The static splash below is present in the first HTML response.
    tags$style(HTML("html,body{margin:0;background:#0b1017;color:#f4f7fb}html[data-theme=\"light\"],html[data-theme=\"light\"] body{background:#f6f8fa;color:#1f2328}")),
    tags$script(HTML("document.documentElement.setAttribute('data-theme','light');")),
    tags$link(rel = "icon", type = "image/svg+xml", href = paste0("brand/favicon/favicon.svg?v=", as.integer(file.info("www/brand/favicon/favicon.svg")$mtime))),
    tags$link(rel = "icon", type = "image/x-icon", href = "favicon.ico"),
    tags$link(rel = "apple-touch-icon", href = "brand/favicon/apple-touch-icon.png"),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("design-system.css?v=", format(Sys.time(), "%s"))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("styles.css?v=", format(Sys.time(), "%s"))),

    tags$link(rel = "stylesheet", type = "text/css", href = paste0("topology.css?v=", as.integer(file.info("www/topology.css")$mtime))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("network-topology.css?v=", as.integer(file.info("www/network-topology.css")$mtime))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("clusters.css?v=", as.integer(file.info("www/clusters.css")$mtime))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("racks.css?v=", as.integer(file.info("www/racks.css")$mtime))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("node-drawer.css?v=", as.integer(file.info("www/node-drawer.css")$mtime))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("issues.css?v=", as.integer(file.info("www/issues.css")$mtime))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("reports.css?v=", as.integer(file.info("www/reports.css")$mtime))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("docs.css?v=", as.integer(file.info("www/docs.css")$mtime))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("brand/cops-brand.css?v=", as.integer(file.info("www/brand/cops-brand.css")$mtime))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("theme.css?v=", as.integer(file.info("www/theme.css")$mtime))),
    tags$script(src = paste0("theme.js?v=", as.integer(file.info("www/theme.js")$mtime), "-", format(Sys.time(), "%s"))),
    tags$meta(name = "viewport", content = "width=device-width, initial-scale=1"),
    tags$script(HTML("
      // Native color input binding so palette edits are reported to Shiny.
      var copsColorInputBinding = $.extend(new Shiny.InputBinding(), {
        find: function(scope) { return $(scope).find('input.cops-native-color[type=\"color\"]'); },
        getValue: function(el) { return $(el).val(); },
        setValue: function(el, value) { $(el).val(value); },
        subscribe: function(el, callback) {
          $(el).on('input.copsColor change.copsColor', function() { callback(false); });
        },
        unsubscribe: function(el) { $(el).off('.copsColor'); },
        receiveMessage: function(el, data) {
          if (data && data.hasOwnProperty('value')) { $(el).val(data.value); }
          $(el).trigger('change');
        }
      });
      Shiny.inputBindings.register(copsColorInputBinding, 'cops.color');
      Shiny.addCustomMessageHandler('cops:copy-text', function(message) {
        if (!message || !message.text || !navigator.clipboard) return;
        navigator.clipboard.writeText(message.text).catch(function() {});
      });
    ")),
    tags$script(src = paste0("sol_terminal.js?v=", as.integer(file.info("www/sol_terminal.js")$mtime))),
    tags$script(src = paste0("action-busy.js?v=", as.integer(file.info("www/action-busy.js")$mtime))),
    tags$script(src = paste0("confirm-modal.js?v=", as.integer(file.info("www/confirm-modal.js")$mtime))),
    tags$script(src = paste0("rack-interactions.js?v=", as.integer(file.info("www/rack-interactions.js")$mtime))),
    tags$script(src = paste0("cops-api-client.js?v=", as.integer(file.info("www/cops-api-client.js")$mtime))),
    tags$script(src = paste0("cops-job-stream.js?v=", as.integer(file.info("www/cops-job-stream.js")$mtime))),
    tags$script(src = paste0("cops-paged-table.js?v=", as.integer(file.info("www/cops-paged-table.js")$mtime))),
    tags$script(src = paste0("agent-fleet.js?v=", as.integer(file.info("www/agent-fleet.js")$mtime))),
    tags$script(src = paste0("network-topology.js?v=", as.integer(file.info("www/network-topology.js")$mtime))),
    tags$script(src = paste0("issues.js?v=", as.integer(file.info("www/issues.js")$mtime))),

    tags$script(src = paste0("docs.js?v=", as.integer(file.info("www/docs.js")$mtime), "-", format(Sys.time(), "%s")))
  ),

  # First-paint splash: covers the browser while Shiny establishes its initial
  # connection, then reveals either the login page or a restored session.
  div(
    id = "cops_initial_splash",
    class = "cops-initial-splash",
    role = "status",
    `aria-label` = "Opening COPS",
    # Inline opacity ensures the brand is visible even if styles.css fails to
    # load or the browser has a stale cached version without the active class.
    div(class = "cops-brand-splash cops-brand-splash-active", style = "opacity:1",
      tags$img(src = paste0("brand/logos/svg/cops-mark-animated.svg?v=",
                             as.integer(file.info("www/brand/logos/svg/cops-mark-animated.svg")$mtime)),
               class = "cops-brand-splash-mark", alt = ""),
      div(class = "cops-brand-splash-title", "COPS"),
      div(class = "cops-brand-splash-sub", "Cluster Operations Platform & Services")
    )
  ),
  tags$script(HTML(r"---(
    (function() {
      var shell = document.getElementById('cops_initial_splash');
      if (!shell) return;
      var mark = shell.querySelector('.cops-brand-splash');
      var reduced = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
      var finished = false;
      var debounce = null;

      function reveal() {
        if (finished) return;
        if (debounce) { window.clearTimeout(debounce); debounce = null; }
        finished = true;
        if (mark) mark.classList.add('cops-brand-splash-done');
        shell.classList.add('cops-initial-splash-done');
        shell.setAttribute('aria-hidden', 'true');
        window.setTimeout(function() {
          if (shell.parentNode) shell.parentNode.removeChild(shell);
          var username = document.getElementById('cops_login_username');
          if (username) username.focus();
        }, reduced ? 0 : 120);
      }

      if (typeof Shiny !== 'undefined' && Shiny.addCustomMessageHandler) {
        Shiny.addCustomMessageHandler('cops:ui-ready', function(msg) {
          if (finished) return;
          if (msg && msg.authenticated) {
            if (debounce) { window.clearTimeout(debounce); debounce = null; }
            reveal();
          } else {
            if (debounce) window.clearTimeout(debounce);
            debounce = window.setTimeout(reveal, 100);
          }
        });
      }
      // Hard cap: if the server never sends cops:ui-ready, never trap the user.
      window.setTimeout(reveal, 2000);
    })();
  )---")),

  # --- Hidden session token input (always present for token restore) ---
  cops_auth_token_ui(),

  # --- Login layer (shown until authenticated) ---
  uiOutput("login_page"),

  # --- Main app (rendered only after login) ---
  uiOutput("main_app")
)
}

ui <- function(req) {
  api <- tryCatch(cops_http_api(req), error = function(e) NULL)
  if (!is.null(api)) return(api)
  cops_app_ui_page()
}

# --- Main app UI (rendered server-side after authentication) ---------------
cops_main_app_ui <- function() {
  tagList(
    div(class = "cops-appbar",
      div(class = "cops-appbar-title cops-appbar-brand",
        tags$img(src = paste0("brand/logos/svg/cops-mark-light.svg?v=", as.integer(file.info("www/brand/logos/svg/cops-mark-light.svg")$mtime)),
                 class = "cops-appbar-logo", alt = "COPS"),
        div(class = "cops-appbar-brand-copy",
          strong("COPS"),
          span("Data center operations")
        )
      ),
      div(class = "cops-appbar-meta",
        div(class = "cops-appbar-status",
          span(class = "cops-appbar-status-label", "Snapshot"),
          uiOutput("cache_badge", inline = TRUE)
        ),
        uiOutput("time_machine_dropdown", inline = TRUE),
        div(class = "cops-appbar-actions",
          actionButton("cops-theme-toggle", label = NULL, icon = icon("adjust"),
                       title = "Toggle light/dark theme",
                       class = "btn btn-sm cops-appbar-icon-btn"),
          actionButton("logout_btn", "Logout", icon = icon("right-from-bracket"),
                       class = "btn btn-sm cops-appbar-action cops-appbar-logout")
        )
      )
    ),

    uiOutput("global_alerts"),
    uiOutput("time_machine_banner"),
    uiOutput("global_cluster_indicator"),

    div(class = "cops-main-navigation",
      tabsetPanel(id = "main_nav", type = "tabs",

    # Racks is the default operational view (rule 52).
    tabPanel("RACKS", value = "Racks", cops_racks_workspace_ui()),

    tabPanel("VMs", value = "VMs", cops_vms_workspace_ui()),

    tabPanel("CLUSTERS", value = "Slurm",
      cops_clusters_workspace_ui()
    ),

    tabPanel("Hardware Issues",
      uiOutput("issues_view")
    ),

    tabPanel("Network Topology",
      cops_network_tab()
    ),

    tabPanel("REPORTS", value = "Reports",
      uiOutput("reports_page")
    ),

    tabPanel(tagList("JOBS", tags$span(id = "cops-jobs-active-badge",
                                     class = "cops-jobs-active-badge")),
           value = "Jobs",
      uiOutput("jobs_view")
    ),

    tabPanel("DOCUMENTATION", value = "Documentation",
      div(style = "padding: 12px 14px;",
        div(class = "cops-docs-tab", uiOutput("docs_view"))
      )
    ),

    tabPanel("Config",
      div(style = "padding: 12px 14px;", uiOutput("config_view"))
    )
      )  # tabsetPanel
    )
  )
}

# --- server -----------------------------------------------------------------

# The server() function lives in R/app_server.R and is sourced last so it is
# evaluated in the same environment as the COPS_* constants defined above.
source("R/app_server.R", local = TRUE)


#' Text-only metric rendering for data tables.
# Build a static, unauthenticated site containing only the curated public guide
# catalog. A build failure does not expose the authenticated application.
COPS_PUBLIC_DOCS_ROOT <- tryCatch(
  cops_docs_build_public_site(version = COPS_VERSION),
  error = function(error) {
    warning("Public documentation build failed: ", conditionMessage(error))
    NULL
  }
)
if (!is.null(COPS_PUBLIC_DOCS_ROOT) && dir.exists(COPS_PUBLIC_DOCS_ROOT)) {
  addResourcePath("documentation", COPS_PUBLIC_DOCS_ROOT)
}

# Serve only validated, allowlisted final report artifacts. The working report
# directory contains mutable render state and must never be exposed wholesale.
COPS_PUBLIC_REPORTS_ROOT <- tryCatch(
  cops_reports_build_public_site(),
  error = function(error) {
    warning("Public report build failed: ", conditionMessage(error))
    NULL
  }
)
if (!is.null(COPS_PUBLIC_REPORTS_ROOT) && dir.exists(COPS_PUBLIC_REPORTS_ROOT)) {
  addResourcePath("reports", COPS_PUBLIC_REPORTS_ROOT)
}
# Only published infographic assets are exposed for the in-application Markdown
# reader. Markdown source itself remains behind the authenticated Shiny UI.
addResourcePath("documentation-assets",
                normalizePath(file.path(getwd(), "docs", "infographics"), mustWork = TRUE))

shinyApp(ui, server, uiPattern = "(?:/api.*|/)")
