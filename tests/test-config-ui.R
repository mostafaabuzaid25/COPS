#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
source("R/site.R")
source("R/utils.R")
source("R/ui_components.R")
source("R/auth_ui.R")
source("R/security_config.R")

expect <- function(value, message) if (!isTRUE(value)) stop(message, call. = FALSE)

surfaces <- list(
  authentication = cops_auth_config_ui(),
  security = cops_security_config_ui(),
  users = cops_user_access_ui()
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

app_text <- paste(c(readLines("app.R", warn = FALSE),
                    readLines("R/app_server.R", warn = FALSE),
                    # Shared config bodies extracted for the Administration
                    # Center shell (cops_config_collection_ui et al.).
                    readLines("R/admin_shell.R", warn = FALSE)), collapse = "\n")
for (needle in c('class = "cops-config-root"',
                 'class = "cops-config-infrastructure"',
                 'class = "cops-config-colors"')) {
  expect(grepl(needle, app_text, fixed = TRUE), paste("Config application wiring missing", needle))
}

styles <- paste(readLines("www/styles.css", warn = FALSE), collapse = "\n")
for (needle in c(".cops-config-root", ".cops-config-workspace", ".cops-config-panel",
                 ".cops-config-subtabs", ".cops-retired-editor")) {
  expect(grepl(needle, styles, fixed = TRUE), paste("Config styling missing", needle))
}

for (removed in c('tabPanel("Cron Jobs"', 'cron_config_view', 'cfg_cron_')) {
  expect(!grepl(removed, app_text, fixed = TRUE),
         paste("removed Config scheduler surface is still wired", removed))
}

for (removed_path in c(
  "R/notification_cron.R", "bin/cops-cron", "config/cron-jobs.yml",
  "deploy/systemd/cops-hpc-ops-cron.service",
  "deploy/systemd/cops-hpc-ops-cron.timer"
)) {
  expect(!file.exists(removed_path),
         paste("removed Config scheduler file still exists", removed_path))
}

cat("config UI tests: OK\n")
