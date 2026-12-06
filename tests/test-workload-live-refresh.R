#!/usr/bin/env Rscript
# Users & Workloads console must not freeze at first render: pin the
# live-refresh contract — a reactivePoll driven by the workload DB mtime
# plus a cops_paged_refresh fan-out over every paged table so parked
# sessions track each poller sweep.  Structural parse, no Shiny needed.
args <- commandArgs(trailingOnly = TRUE)
target <- if (length(args)) args[[1L]] else "R/workload_ui.R"
exprs <- parse(target)
src <- paste(deparse(exprs), collapse = "\n")

checks <- c(
  "module refreshes node strip on a poll" =
    grepl("reactivePoll", src, fixed = TRUE),
  "poll check keys on the workload DB mtime" =
    grepl("cops_workload_db_path", src, fixed = TRUE) &&
    grepl("file.info", src, fixed = TRUE),
  "poll invalidation fans out to paged tables" =
    grepl("observeEvent(nodes_react()", src, fixed = TRUE) &&
    grepl("cops_paged_refresh", src, fixed = TRUE),
  "users table is in the refresh set" =
    grepl("workload_users_table", src, fixed = TRUE),
  "processes table is in the refresh set" =
    grepl("workload_proc_table", src, fixed = TRUE),
  "findings table is in the refresh set" =
    grepl("workload_findings_table", src, fixed = TRUE),
  "initial paint does not double-refresh" =
    grepl("ignoreInit = TRUE", src, fixed = TRUE))

for (nm in names(checks))
  cat(if (isTRUE(checks[[nm]])) "PASS" else "FAIL", nm, "\n")
cat(sprintf("workload live refresh contract: %d/%d\n",
            sum(checks), length(checks)))
if (all(checks)) cat("workload live refresh contract: OK\n") else quit(status = 1)
