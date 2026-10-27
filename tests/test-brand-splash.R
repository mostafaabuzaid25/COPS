# tests/test-brand-splash.R — rail-free logo and brief splash regression tests

suppressPackageStartupMessages(library(shiny))
source("R/auth_identity.R")
source("R/cache.R")   # cops_asset_version() — stable asset fingerprints
source("R/auth_config.R")  # cops_auth_cfg() — provider config
source("R/auth_mode.R")    # cops_auth_provider() — login UI default
source("R/ui_components.R")  # cops_action_button() — design-system buttons
source("R/auth_ui.R")

html <- htmltools::renderTags(cops_login_ui())$html
token_html <- htmltools::renderTags(cops_auth_token_ui())$html
app_source <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE)), collapse = "\n")
shell_css <- paste(readLines("www/styles.css", warn = FALSE), collapse = "\n")
stopifnot(
  grepl("id = \"cops_initial_splash\"", app_source, fixed = TRUE),
  grepl("cops-mark-animated.svg", app_source, fixed = TRUE),
  grepl("cops:ui-ready", app_source, fixed = TRUE),
  grepl('"SYNC"', app_source, fixed = TRUE),
  grepl('"LIVE"', app_source, fixed = TRUE),
  grepl('"STUCK"', app_source, fixed = TRUE),
  !grepl("cops-refresh-badge-mark", app_source, fixed = TRUE),
  grepl("html,body{margin:0;background:#0b1017", app_source, fixed = TRUE),
  !grepl("cops-brand-splash", html, fixed = TRUE),
  !grepl("cops-login-card-waiting", html, fixed = TRUE),
  !grepl("cops_login_boot", html, fixed = TRUE),
  !grepl("Preparing secure login", html, fixed = TRUE),
  !grepl("10s", html, fixed = TRUE),
  grepl("setToken(t)", token_html, fixed = TRUE),
  grepl("__COPS_NO_SESSION__", token_html, fixed = TRUE),
  grepl("localStorage.getItem('cops_session_token') || ''", token_html, fixed = TRUE),
  grepl("cops_login_submit_state", token_html, fixed = TRUE),
  grepl("button.disabled = !!pending", token_html, fixed = TRUE),
  grepl("Signing In…", token_html, fixed = TRUE),
  grepl('session$sendCustomMessage("cops_login_submit_state"', app_source, fixed = TRUE),
  grepl("#cops_login_btn:disabled", shell_css, fixed = TRUE),
  grepl("session$onFlushed(function()", app_source, fixed = TRUE),
  grepl("auth_ready(TRUE)", app_source, fixed = TRUE)
)

stopifnot(
  grepl('if (identical(tok, "__COPS_NO_SESSION__")) tok <- ""', app_source, fixed = TRUE),
  grepl("window.setTimeout(reveal, cap)", app_source, fixed = TRUE),
  grepl("(ticket|cops_auth)=/.test(window.location.search)", app_source, fixed = TRUE),
  grepl("? 8000 : 2000", app_source, fixed = TRUE),
  grepl("}, delay = 0.5)", app_source, fixed = TRUE)
)

# CAS-callback auth race: a session activated at server start must not be
# wiped by the stale init-time localStorage report — the fresh token echo
# re-fires the observer with the matching value.
stopifnot(
  grepl("stale init value wipe a live session", app_source, fixed = TRUE),
  grepl("isTRUE(authenticated()) && !is.null(session_token())", app_source, fixed = TRUE)
)

stopifnot(
  grepl("cops-appbar-brand-copy", app_source, fixed = TRUE),
  grepl("cops-appbar-status", app_source, fixed = TRUE),
  grepl("cops-snapshots-menu", app_source, fixed = TRUE),
  grepl("cops-account-menu", app_source, fixed = TRUE),
  grepl("cops-main-navigation", app_source, fixed = TRUE),
  grepl("cops-appbar-action", app_source, fixed = TRUE),
  grepl(".cops-main-navigation > .tabbable > .nav-tabs", shell_css, fixed = TRUE),
  grepl(".cops-appbar-meta .cops-appbar-logout", shell_css, fixed = TRUE)
)

logo_paths <- c(
  "www/brand/logos/svg/cops-mark.svg",
  "www/brand/logos/svg/cops-mark-light.svg",
  "www/brand/logos/svg/cops-mark-dark.svg",
  "www/brand/logos/svg/cops-logo-horizontal.svg",
  "www/brand/logos/svg/cops-logo-horizontal-dark.svg",
  "www/brand/logos/svg/cops-logo-stacked.svg",
  "www/brand/logos/svg/cops-logo-stacked-dark.svg",
  "www/brand/favicon/favicon.svg"
)
logos <- vapply(logo_paths, function(path) paste(readLines(path, warn = FALSE), collapse = "\n"), "")
stopifnot(
  all(grepl("#D9252A", logos, fixed = TRUE)),
  all(grepl("#155EEF", logos, fixed = TRUE)),
  !any(grepl("cops-login-rack-rail", logos, fixed = TRUE)),
  !any(grepl("width=\"18\" height=\"3", logos, fixed = TRUE)),
  !any(grepl("width=\"24\" height=\"360\"", logos, fixed = TRUE))
)

cat("brand splash tests: OK\n")
