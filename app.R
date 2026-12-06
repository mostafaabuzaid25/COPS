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
  if (!interactive()) quit(save = "no", status = 1L, runLast = FALSE)
}, shiny.maxRequestSize = 5 * 1024^2)

# The app-source loader warms the compiled-source cache. Run both startup
# guards before loading it so a contaminated fixture cannot write first.
source("R/site.R")
source("R/utils.R")
source("R/startup_guard.R")

# Fail closed on test contamination: no production boot with fixture/mock
# seams in the environment (explicit dev instances set COPS_DEV_INSTANCE=1).
cops_production_guard()
# Reverse direction: a declared dev/fixture instance must never resolve a
# writable path into production territory (/etc/cops*, auth/runtime DBs,
# caches, logs, the deployed racks.csv/registry). No-op on production.
cops_fixture_guard()

# Load all R modules in the required source order (see R/app_sources.R).
source("R/app_sources.R")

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
# Same bounded/LRU treatment for the sankey flow payload — keyed by
# network_flow_structure_id() so a new snapshot invalidates it.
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

COPS_R_SOURCES_LATE <- c(
  "R/recommendations.R",
  "R/report.R",
  "R/network_report.R",
  "R/report_ui.R",
  "R/notification_config.R",
  "R/notification_time.R",
  "R/notification_store.R",
  "R/notification_events.R",
  "R/notification_rules.R",
  "R/notification_slurm.R",
  "R/notification_templates.R",
  "R/zzz_brand_email.R",
  "R/notification_email.R",
  "R/notification_delivery.R",
  "R/notification_engine.R",
  "R/notification_digest.R",
  "R/notification_ui.R",
  "R/user_store.R",
  "R/reputation.R",
  "R/directory_ldap.R",
  "R/user_identity.R",
  "R/user_warning_templates.R",
  "R/user_warning_engine.R",
  "R/services/user_service.R",
  "R/api/routes_users.R",
  "R/user_ui.R",
  "R/metric_registry.R",
  "R/rule_engine.R",
  "R/incident_engine.R",
  "R/rule_ui.R",
  "R/rule_server.R",
  "R/rule_custom.R",
  "R/rule_custom_ui.R",
  "R/rule_custom_server.R",
  # AI provider + assistant — provider contract first (config/chat/
  # status/begin-poll), then fleet-context grounding, then the two UI
  # surfaces (Config panel + app-wide floating assistant).  Without this
  # block the modules exist but nothing loads them: cops_ai_assistant_server
  # and cops_ai_config_ui resolve to "could not find function" at runtime.
  "R/ai_provider.R",
  "R/ai_context.R",
  "R/ai_ui.R",
  "R/ai_chat_ui.R",
  "R/app_server.R"
)
# app_server.R sources local=TRUE (application environment) — handled below.
cops_rbc_warm(COPS_R_SOURCES_LATE)
for (.cops_src in COPS_R_SOURCES_LATE[COPS_R_SOURCES_LATE != "R/app_server.R"]) {
  cops_source(.cops_src)
}
rm(.cops_src)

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

# Canonical user registry + warning template catalog (lazy CREATE IF NOT
# EXISTS; seeding never overwrites admin edits).
tryCatch({
  cops_users_init()
  cops_user_warning_templates_seed()
}, error = function(e) {
  warning("COPS user registry startup initialization failed: ", conditionMessage(e))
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
    tags$style(HTML("html,body{margin:0;background:#0b1017;color:#f4f7fb}html[data-theme=\"light\"],html[data-theme=\"light\"] body{background:#f3f7fb;color:#172638}")),
    # Restore the browser appearance before external CSS can paint. Storage
    # may be unavailable (privacy policies); the existing light default stays
    # usable, independently of the server-owned operational color palettes.
    tags$script(HTML("(function(){var theme='light';try{var saved=localStorage.getItem('cops-theme');if(saved==='light'||saved==='dark')theme=saved;}catch(e){}document.documentElement.setAttribute('data-theme',theme);})();")),
    tags$link(rel = "icon", type = "image/svg+xml", href = paste0("brand/favicon/favicon.svg?v=", cops_asset_version("www/brand/favicon/favicon.svg"))),
    tags$link(rel = "icon", type = "image/x-icon", href = "favicon.ico"),
    tags$link(rel = "apple-touch-icon", href = "brand/favicon/apple-touch-icon.png"),
    # --- Minimal login bundle -------------------------------------------------
    # Only what the unauthenticated login shell needs.  Feature CSS/JS
    # (topology, issues, docs, agent admin) loads after
    # authentication via the COPS_ASSET_MANIFEST + cops-assets.js loader —
    # the login page must not wait on feature bundles it never runs.
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("design-system.css?v=", cops_asset_version("www/design-system.css"))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("styles.css?v=", cops_asset_version("www/styles.css"))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("brand/cops-brand.css?v=", cops_asset_version("www/brand/cops-brand.css"))),
    tags$link(rel = "stylesheet", type = "text/css", href = paste0("theme.css?v=", cops_asset_version("www/theme.css"))),
    tags$script(src = paste0("theme.js?v=", cops_asset_version("www/theme.js"))),
    # Asset versions are content-derived (mtime+size); the URL changes only
    # when the file changes, so browsers/upstream proxies cache them strongly.
    tags$script(HTML(sprintf("window.COPS_ASSET_MANIFEST = %s;",
      jsonlite::toJSON(cops_asset_manifest(), auto_unbox = TRUE)))),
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
      // Dropdown widgets must escape clipped ancestors — config panels,
      // drawers and modals use overflow:hidden which amputates menus
      // rendered in-place.  Parenting on <body> fixes every selectize
      // and datepicker input app-wide (static and renderUI-inserted).
      if (window.jQuery && jQuery.fn) {
        if (jQuery.fn.selectize && jQuery.fn.selectize.defaults)
          jQuery.fn.selectize.defaults.dropdownParent = 'body';
        if (jQuery.fn.datepicker && jQuery.fn.datepicker.defaults)
          jQuery.fn.datepicker.defaults.container = 'body';
      }
    ")),
    tags$script(src = paste0("cops-assets.js?v=", cops_asset_version("www/cops-assets.js")))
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
                             cops_asset_version("www/brand/logos/svg/cops-mark-animated.svg")),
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
          // Authenticated-asset loader hook (cops-assets.js) — loads the
          // common bundle + marks cops_authenticated_shell.
          if (window.CopsAssets && CopsAssets.onUiReady) CopsAssets.onUiReady(msg || {});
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
      // Hard cap: if the server never sends cops:ui-ready, never trap the
      // user.  CAS callback loads (?ticket= / ?cops_auth=) run a
      // synchronous ticket validation before the first flush — give the
      // IdP round-trip room so the cap never reveals a half-resolved page.
      var cap = /[?&](ticket|cops_auth)=/.test(window.location.search)
        ? 8000 : 2000;
      window.setTimeout(reveal, cap);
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

# Accessible loading placeholder for lazy top-level tab bodies: real text
# (screen readers announce it) plus the shared spinner styling.  The
# sibling rule in node-drawer.css hides it once the uiOutput fills.
cops_tab_loading <- function(label) {
  div(class = "cops-tab-loading", role = "status", `aria-live` = "polite",
    div(class = "cops-spinner", `aria-hidden` = "true"),
    span(sprintf("Loading %s\u2026", label)))
}

# Compact-viewport navigation: an accessible <details> menu that mirrors
# the main_nav tabset — each item delegates to the real (hidden) tab link
# so selection state, localStorage restore, and URL state stay single-
# sourced on #main_nav.
cops_nav_menu <- function(groups) {
  nav_link <- function(it) {
    tags$a(href = "#", role = "menuitem", `data-nav-value` = it[[2]],
      onclick = paste0(
        "var l=document.querySelector('#main_nav a[data-value=",
        jsonlite::toJSON(it[[2]], auto_unbox = TRUE), "]');",
        "if(l)l.click();",
        "var d=this.closest('details');if(d)d.removeAttribute('open');",
        "return false;"),
      it[[1]])
  }
  tags$details(class = "cops-nav-menu",
    tags$summary(class = "cops-nav-toggle", `aria-label` = "Open navigation menu",
      icon("bars"), span(`data-cops-nav-current` = "", "Menu")),
    tags$div(class = "cops-nav-menu-list", role = "menu",
      `aria-label` = "Primary navigation",
      lapply(groups, function(g) {
        tagList(
          div(class = "cops-nav-menu-group", `aria-hidden` = "true", g[[1]]),
          lapply(g[[2]], nav_link))
      })))
}

cops_main_app_ui <- function() {
  # Grouped destinations — the mobile navigation menu mirrors main_nav in
  # this order; the desktop tab bar keeps one-click access to every
  # workspace (single-sourced on #main_nav for URL state and restore).
  nav_groups <- list(
    list("Infrastructure", list(
      c("Racks", "Racks"),
      c("Clusters", "Slurm"),
      c("Virtual machines", "VMs"),
      c("Network topology", "Network Topology"))),
    list("Operations", list(
      c("Users & workloads", "Workloads"),
      c("Hardware issues", "Hardware Issues"),
      c("Jobs", "Jobs"))),
    list("Administration", list(
      c("Config", "Config"))),
    list("Help", list(
      c("Documentation", "Documentation"))))
  tagList(
    tags$a(href = "#cops-main", class = "cops-skip-link", "Skip to main content"),
    tags$h1(class = "sr-only", "COPS — Cluster Operations Platform"),
    tags$header(class = "cops-appbar", role = "banner",
      div(class = "cops-appbar-title cops-appbar-brand",
        tags$img(src = paste0("brand/logos/svg/cops-mark-light.svg?v=", cops_asset_version("www/brand/logos/svg/cops-mark-light.svg")),
                 class = "cops-appbar-logo", alt = "COPS"),
        div(class = "cops-appbar-brand-copy",
          strong("COPS"),
          span("Data center operations")
        )
      ),
      div(class = "cops-appbar-meta",
        div(class = "cops-appbar-status",
          # The refresh badge is the only appbar live region (polite).
          span(role = "status", `aria-live` = "polite",
               uiOutput("cache_badge", inline = TRUE))
        ),
        cops_menu("Snapshots", icon = icon("clock-rotate-left"),
          id = "cops-snapshots-menu",
          trigger_class = "btn btn-sm cops-appbar-action",
          menu_label = "Snapshot restore points",
          dismiss_items = FALSE, width = "240px",
          div(class = "cops-menu-body",
              uiOutput("time_machine_dropdown", inline = TRUE))),
        cops_menu("Account", icon = icon("user-gear"),
          id = "cops-account-menu",
          trigger_class = "btn btn-sm cops-appbar-action",
          menu_label = "Account and preferences",
          div(class = "cops-menu-note",
              uiOutput("appbar_account", inline = TRUE)),
          actionButton("cops-theme-toggle",
                       label = tagList(span(class = "cops-theme-label", "Theme")),
                       icon = icon("adjust"),
                       title = "Toggle light/dark theme",
                       `aria-label` = "Toggle light/dark theme",
                       class = "btn btn-sm cops-appbar-action"),
          tags$hr(),
          actionButton("logout_btn", "Sign out", icon = icon("right-from-bracket"),
                       class = "btn btn-sm cops-appbar-action cops-appbar-logout")
        )
      )
    ),

    uiOutput("global_alerts"),
    uiOutput("time_machine_banner"),
    uiOutput("global_cluster_indicator"),

    cops_nav_menu(nav_groups),

    tags$main(id = "cops-main", `aria-label` = "Workspace",
      div(class = "cops-main-navigation",
      tabsetPanel(id = "main_nav", type = "tabs",

    # Racks is the default operational view (rule 52).  Its shell is static
    # and cheap — it renders with KPI/card skeletons before data arrives.
    tabPanel("Racks", value = "Racks", cops_racks_workspace_ui()),

    # Hidden tabs are uiOutput shells: bodies build on first activation,
    # never during the authenticated first paint.
    tabPanel("VMs", value = "VMs",
      tagList(uiOutput("vms_body"), cops_tab_loading("virtual machines"))),

    tabPanel("Clusters", value = "Slurm",
      tagList(uiOutput("slurm_body"), cops_tab_loading("clusters"))),

    tabPanel("Users & Workloads", value = "Workloads",
      tagList(uiOutput("workload_body"),
              cops_tab_loading("users & workloads"))),

    tabPanel("Hardware Issues",
      tagList(uiOutput("issues_view"),
              cops_tab_loading("hardware issues"))
    ),

    tabPanel("Network Topology", value = "Network Topology",
      tagList(uiOutput("network_body"),
              cops_tab_loading("network topology"))
    ),

    tabPanel(tagList("Jobs", tags$span(id = "cops-jobs-active-badge",
                                     class = "cops-jobs-active-badge")),
           value = "Jobs",
      tagList(uiOutput("jobs_view"), cops_tab_loading("jobs"))
    ),

    tabPanel("Documentation", value = "Documentation",
      div(style = "padding: 12px 14px;",
        div(class = "cops-docs-tab",
          tagList(uiOutput("docs_view"), cops_tab_loading("documentation")))
      )
    ),

    tabPanel("Config",
      div(style = "padding: 12px 14px;",
        tagList(uiOutput("config_view"), cops_tab_loading("configuration")))
    )
      )  # tabsetPanel
      )
    ),

    uiOutput("ai_assistant_shell")
  )
}

# --- server -----------------------------------------------------------------

# The server() function lives in R/app_server.R and is sourced last so it is
# evaluated in the same environment as the COPS_* constants defined above.
cops_source("R/app_server.R", local = TRUE)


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
