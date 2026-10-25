#!/usr/bin/env Rscript
# Exercise the actual Shiny presentation controller with controllable child
# completion; no services, production stores or infrastructure are invoked.
suppressPackageStartupMessages(library(shiny))
source("R/utils.R"); source("R/ui_components.R"); source("R/display_labels.R")
source("R/admin_states.R"); source("R/admin_sections.R")
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
source_lines <- readLines("R/app_server.R", warn = FALSE)
first <- which(source_lines == "  cfg_oob_status <- reactiveVal(list(state = \"idle\"))")
last <- which(source_lines == "  # --- Config: edit out-of-band collection settings ----------------------------")
expect(length(first) == 1L && length(last) == 1L && first < last,
       "the actual Collection presentation controller is uniquely located")
controller <- parse(text = source_lines[first:(last - 1L)])
jobs <- list()
cops_admin_collection_status_start <- function(...) {
  proc <- new.env(parent = emptyenv())
  proc$alive <- TRUE; proc$killed <- FALSE; proc$waited <- FALSE; proc$status <- 0L
  proc$is_alive <- function() proc$alive
  proc$get_exit_status <- function() if (proc$alive) NULL else proc$status
  proc$kill_tree <- function() {proc$killed <- TRUE; proc$alive <- FALSE}
  proc$wait <- function(...) {proc$waited <- TRUE; invisible(TRUE)}
  job <- list(proc = proc, path = tempfile("collection-test-"), started = Sys.time())
  jobs[[length(jobs) + 1L]] <<- job
  job
}
sample_status <- list(
  coverage = list(mapped = 0L, total = 3L, credentialed = 0L,
    credential_missing = 0L, reachable = 0L),
  freeipmi = list(version = "", ok = FALSE), mode = "enabled",
  protocol_coverage = list(ipmi20 = 0L, ipmi15 = 0L),
  last_run = list(), stale_assets = character(), failures_by_reason = list(),
  workers = 8L, rate_limit_bmc_sec = 60L)
server <- function(input, output, session) {
  allowed <- reactiveVal(TRUE); config_reload <- reactiveVal(0L)
  session_capability_cached <- function(...) allowed()
  session$clientData <- reactiveValues(output_cfg_oob_summary_hidden = TRUE)
  eval(controller, envir = environment())
}
testServer(server, {
  session$flushReact()
  expect(length(jobs) == 0L, "hidden Collection does not start an expensive read")
  session$clientData$output_cfg_oob_summary_hidden <- FALSE
  session$flushReact()
  expect(length(jobs) == 1L && cfg_oob_status()$state == "loading",
         "visible Collection schedules a child and an honest loading state")
  session$flushReact()
  expect(length(jobs) == 1L, "reactive flushes never overlap a running read")
  expect(grepl("cops-state-loading", output$cfg_oob_summary$html, fixed = TRUE),
         "the actual output renders loading instead of fabricated counts")
  previous <- jobs[[1L]]
  saveRDS(list(ok = TRUE, data = sample_status), previous$path)
  config_reload(1L); session$flushReact()
  expect(previous$proc$killed && previous$proc$waited && !file.exists(previous$path),
         "new configuration stops/reaps/deletes the previous generation")
  expect(length(jobs) == 2L && cfg_oob_status()$state == "loading",
         "new configuration starts exactly one replacement read")
  current <- jobs[[2L]]
  saveRDS(list(ok = TRUE, data = sample_status), current$path)
  current$proc$alive <- FALSE
  session$elapse(300)
  expect(cfg_oob_status()$state == "ready" &&
         identical(cfg_oob_status()$data, sample_status),
         "the completed current-generation result reaches the actual output")
  expect(current$proc$waited && !file.exists(current$path),
         "successful completion reaps the child and removes its result")
  text <- output$cfg_oob_summary$html
  expect(all(vapply(c("FreeIPMI", "Collection mode", "BMC bindings",
    "Credential coverage", "Reachable BMCs", "IPMI 2.0 / 1.5", "Last sweep",
    "Stale assets", "Failures", "Concurrency", "0 of 3 assets", "never"),
    grepl, logical(1), x = text, fixed = TRUE)),
    "all ten original fields, real zero values and absent-sweep semantics remain")
  session$setInputs(cfg_oob_retry = 1L)
  expect(length(jobs) == 3L, "explicit Retry schedules one fresh read")
  failed <- jobs[[3L]]; failed$proc$status <- 1L; failed$proc$alive <- FALSE
  session$elapse(300)
  expect(cfg_oob_status()$state == "error" &&
         grepl('id="cfg_oob_retry"', output$cfg_oob_summary$html, fixed = TRUE),
         "crashed child shows an explicit error and working Retry control")
  session$setInputs(cfg_oob_retry = 2L)
  expect(length(jobs) == 4L && !is.null(cfg_oob_job()),
         paste("retry after failure starts a fresh read; jobs", length(jobs),
               "state", cfg_oob_status()$state))
  malformed <- jobs[[4L]]; saveRDS("not a status result", malformed$path)
  malformed$proc$alive <- FALSE; session$elapse(300)
  expect(cfg_oob_status()$state == "error" && malformed$proc$waited &&
         !file.exists(malformed$path),
         "malformed RDS is rejected without an output error or leaked result")
  session$setInputs(cfg_oob_retry = 3L)
  expired <- cfg_oob_job(); expired$started <- Sys.time() - 181
  cfg_oob_job(expired); session$flushReact()
  session$elapse(300)
  expect(jobs[[5L]]$proc$killed && jobs[[5L]]$proc$waited &&
         cfg_oob_status()$state == "error",
         "bounded timeout kills/reaps the child and reports error")
  session$setInputs(cfg_oob_retry = 4L)
  allowed(FALSE); session$flushReact()
  expect(jobs[[6L]]$proc$killed && jobs[[6L]]$proc$waited &&
         is.null(cfg_oob_job()) && cfg_oob_status()$state == "idle",
         "permission loss stops/reaps the child and clears protected data")
  allowed(TRUE); session$flushReact()
  expect(length(jobs) == 7L, "restored permission can read visible Collection")
  session$close()
  expect(jobs[[7L]]$proc$killed && jobs[[7L]]$proc$waited &&
         !file.exists(jobs[[7L]]$path),
         "session end stops/reaps the child and deletes its result")
})
cat("Mission Control async Collection presentation tests: OK\n")
