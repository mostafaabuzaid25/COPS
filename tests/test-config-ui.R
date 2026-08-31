#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
source("R/site.R")
source("R/utils.R")
source("R/ui_components.R")
source("R/auth_ui.R")
source("R/https_security.R")
source("R/notification_cron.R")

expect <- function(value, message) if (!isTRUE(value)) stop(message, call. = FALSE)

COPS_CRON_JOBS <<- list(
  test = list(enabled = TRUE, command = "bin/cops-notify process",
              schedule = list(minute = "5", hour = "*", dow = "*"),
              last_run = "2026-08-31T00:00")
)

surfaces <- list(
  authentication = cops_auth_config_ui(),
  security = cops_https_security_ui(),
  users = cops_user_access_ui(),
  cron = cops_cron_config_ui()
)
for (name in names(surfaces)) {
  markup <- as.character(surfaces[[name]])
  expect(grepl("cops-config-workspace", markup, fixed = TRUE),
         paste(name, "does not use the shared Config workspace"))
  expect(grepl("cops-config-hero", markup, fixed = TRUE),
         paste(name, "is missing the Config hero"))
  expect(grepl("cops-config-panel", markup, fixed = TRUE),
         paste(name, "is missing structured Config panels"))
}

app_text <- paste(readLines("app.R", warn = FALSE), collapse = "\n")
for (needle in c('class = "cops-config-root"', 'uiOutput("cron_config_view")',
                 'class = "cops-config-infrastructure"',
                 'class = "cops-config-colors"')) {
  expect(grepl(needle, app_text, fixed = TRUE), paste("Config application wiring missing", needle))
}

styles <- paste(readLines("www/styles.css", warn = FALSE), collapse = "\n")
for (needle in c(".cops-config-root", ".cops-config-workspace", ".cops-config-panel",
                 ".cops-config-subtabs", ".cops-cron-job", ".cops-retired-editor")) {
  expect(grepl(needle, styles, fixed = TRUE), paste("Config styling missing", needle))
}

cat("config UI tests: OK\n")
