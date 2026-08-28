# tests/test-brand-splash.R — rail-free logo and brief splash regression tests

suppressPackageStartupMessages(library(shiny))
source("R/auth_ui.R")

html <- htmltools::renderTags(cops_login_ui())$html
stopifnot(
  grepl("cops-mark-animated.svg", html, fixed = TRUE),
  grepl("cops-brand-splash", html, fixed = TRUE),
  !grepl("cops_login_boot", html, fixed = TRUE),
  !grepl("Preparing secure login", html, fixed = TRUE),
  !grepl("10s", html, fixed = TRUE)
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
