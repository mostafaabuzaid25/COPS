#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(shiny))
# Site helpers must precede api_client.R, matching the application bootstrap.
source("R/site.R")
for (file in sort(list.files("R", pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

fixture <- list(nodes = list(
  node01 = list(sel = list(events = list(
    list(severity = "Critical", timestamp = "2026-08-31 01:00:00", sensor = "Power Supply", description = "Failure detected"),
    list(severity = "Critical", timestamp = "2026-08-31 01:05:00", sensor = "Power Supply", description = "Failure detected"),
    list(severity = "Warning", timestamp = "2026-08-31 01:02:00", sensor = "Fan", description = "Lower non-critical")
  ))),
  node02 = list(sel = list(events = list(
    list(severity = "Recovered", timestamp = "2026-08-31 01:06:00", sensor = "Fan", description = "Deasserted"),
    list(severity = "Informational", timestamp = "2026-08-31 01:07:00", sensor = "System Event", description = "Boot complete"),
    list(severity = "Informational", timestamp = "2026-08-31 01:08:00", sensor = "SEL", description = "Log area reset/cleared")
  )))
))

summary <- cops_hardware_issues_summary(fixture)
expect_equal(summary$total_events, 5L, "reset entries must be excluded from raw event totals")
expect_equal(summary$unique_alerts, 4L, "identical node alerts must collapse into one record")
expect_equal(summary$affected_nodes, 2L, "affected node count must be unique")
expect_equal(summary$event_counts[["critical"]], 2L, "critical occurrence count must include repeats")
expect_equal(summary$alert_counts[["critical"]], 1L, "critical grouped count must collapse repeats")
expect_equal(summary$records[[1L]]$severity, "critical", "critical records must sort first")
expect_equal(summary$records[[1L]]$count, 2L, "repeat count must remain attached to the grouped record")
expect_equal(summary$records[[1L]]$first_ts, "2026-08-31 01:00:00", "first timestamp must be preserved")
expect_equal(summary$records[[1L]]$last_ts, "2026-08-31 01:05:00", "last timestamp must be preserved")
expect_equal(summary$stale_node_count, 0L, "healthy fixture nodes must not be marked stale")

# FreeIPMI ipmi-sel emits "%b-%d-%Y %H:%M:%S" stamps that do not sort
# lexicographically ("Dec-02" < "Nov-29" as strings) — grouping must order
# chronologically or First detected lands AFTER Last detected.
skew_fixture <- list(nodes = list(
  compt337 = list(sel = list(events = list(
    list(severity = "Critical", timestamp = "Dec-02-2026 12:09:14", sensor = "Processor 1 Temp", description = "Upper Critical"),
    list(severity = "Critical", timestamp = "Nov-29-2026 20:10:12", sensor = "Processor 1 Temp", description = "Upper Critical"),
    list(severity = "Critical", timestamp = "11/30/2026 06:00:00", sensor = "Processor 1 Temp", description = "Upper Critical")
  )))
))
skew <- cops_hardware_issues_summary(skew_fixture)
expect_equal(skew$records[[1L]]$first_ts, "Nov-29-2026 20:10:12",
             "first detected must be the chronologically earliest event")
expect_equal(skew$records[[1L]]$last_ts, "Dec-02-2026 12:09:14",
             "last detected must be the chronologically latest event")
expect(is.null(skew$records[[1L]]$first_ord) && is.null(skew$records[[1L]]$last_ord),
       "internal ordering fields must not leak into emitted records")

# Sentinel/OEM stamps the producer cannot shape (record indices, PostInit
# markers, non-date text) must NEVER crash the tab: .cops_sel_event_time's
# contract is "unparseable stamps fall back to string order rather than
# dropping evidence".  as.POSIXct(tryFormats=...) still stop()s when no
# format matches — suppressWarnings cannot contain a stop().
bad_fixture <- list(nodes = list(
  compt371 = list(sel = list(events = list(
    list(severity = "Critical", timestamp = "395", sensor = "PS Redundancy", description = "Fully Redundant"),
    list(severity = "Critical", timestamp = "17", sensor = "PS Redundancy", description = "Fully Redundant"),
    list(severity = "Warning", timestamp = "PostInit", sensor = "Fan", description = "Fan event")
  )))
))
bad <- tryCatch(cops_hardware_issues_summary(bad_fixture),
                error = function(e) e)
expect(!inherits(bad, "error"),
       paste("unparseable SEL stamps must not crash the summary — got:",
             if (inherits(bad, "error")) conditionMessage(bad) else "?"))
expect_equal(bad$total_events, 3L, "unparseable stamps must still count as events")
expect_equal(bad$records[[1L]]$first_ts, "17",
             "unparseable stamps must fall back to string order (17 < 395)")
expect_equal(bad$records[[1L]]$last_ts, "395",
             "unparseable stamps must fall back to string order (395 > 17)")

# cops_sel_events boundary: persisted events whose stamp is a bare N/A
# sentinel (FreeIPMI pre-RTC records) must surface as honest empty to
# every consumer — "N/A N/A" is not evidence.
persisted <- cops_sel_events(list(events = list(
  list(record_id = "9", timestamp = "N/A N/A", sensor = "Fan",
       description = "Fan event", state = "Nominal", severity = "Info"))))
expect(identical(persisted[[1]]$timestamp, ""),
       "persisted N/A N/A stamps normalize at the sel_events boundary")

# Raw-only fallback must accept both producer shapes: six-field ipmitool
# elist AND the four-field FreeIPMI legacy lines already persisted in
# snapshots ("id | ts | sensor | event").  Pre-fix snapshots carry the
# four-field shape — a strict six-field parser silently dropped them.
four <- cops_parse_sel_raw("1 | Nov-21-2026 19:15:36 | SEL | Log Area Reset/Cleared")
six <- cops_parse_sel_raw("2 | Nov-21-2026 | 19:15:36 | Fan | Lower non-critical | Asserted")
expect(length(four) == 1L && identical(four[[1]]$timestamp, "Nov-21-2026 19:15:36") &&
         identical(four[[1]]$sensor, "SEL"),
       "four-field FreeIPMI legacy raw must parse with full timestamp")
expect(length(six) == 1L && identical(six[[1]]$timestamp, "Nov-21-2026 19:15:36") &&
         identical(six[[1]]$sensor, "Fan") && identical(six[[1]]$state, "Asserted"),
       "six-field ipmitool elist raw must keep parsing")

live_result <- cops_sel_live_result(c(
  "progress",
  "[cops-sel-live] RESULT action=clear targets=269 succeeded=250 failed=19 patched=250 events=3 discovery_failures=0"
))
expect_equal(live_result$action, "clear", "live result action must be parsed")
expect_equal(live_result$targets, 269L, "live result target count must be parsed")
expect_equal(live_result$failed, 19L, "live result failure count must be parsed")
expect(is.null(cops_sel_live_result("no result")), "missing live completion marker must remain an error")

html <- as.character(cops_hardware_issues_ui(summary))
expect(grepl("cops-hardware-workspace", html, fixed = TRUE), "issues page must use the unified workspace")
expect(grepl("cops-hardware-kpi-strip", html, fixed = TRUE), "issues page must expose severity KPIs")
expect(grepl("cops_issues_search", html, fixed = TRUE), "issues page must expose client-side search")
expect(grepl("cops_issues_severity", html, fixed = TRUE), "issues page must expose severity filtering")
expect(grepl("issues_action_buttons", html, fixed = TRUE),
       "issues page must expose the action-button slot")
# The refresh/clear buttons render server-side into uiOutput
# ("issues_action_buttons") — the stable-ID contract is checked against the
# app source below (app <- app.R + app_server.R).
expect(grepl("node_click", html, fixed = TRUE), "node rows must continue to open the node drawer")
expect(grepl("First detected", html, fixed = TRUE) && grepl("Last detected", html, fixed = TRUE),
       "grouped rows must expose separate first and last timestamps")

empty_html <- as.character(cops_hardware_issues_ui(cops_hardware_issues_summary(NULL)))
expect(grepl("No hardware events", empty_html, fixed = TRUE), "empty issue sets need a designed empty state")
expect(grepl("issues_action_buttons", empty_html, fixed = TRUE),
       "live refresh slot must remain available when the log is empty")

js <- paste(readLines("www/issues.js", warn = FALSE), collapse = "\n")
css <- paste(readLines("www/issues.css", warn = FALSE), collapse = "\n")
app <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE),
               # Asset wiring lives in cops_asset_manifest() (R/cache.R).
               readLines("R/cache.R", warn = FALSE)), collapse = "\n")
expect(grepl("issues_refresh_btn", app, fixed = TRUE), "live refresh action ID must remain stable")
expect(grepl("issues_clear_btn", app, fixed = TRUE), "clear-all action ID must remain stable")
expect(grepl("copsIssueFilterTable", js, fixed = TRUE), "issue filtering must be implemented client-side")
expect(grepl("row.hidden", js, fixed = TRUE), "issue filtering must hide nonmatching grouped rows")
expect(grepl("cops-hardware-table th", css, fixed = TRUE), "issue table must use theme-aware styling")
expect(grepl('"issues.css"', app, fixed = TRUE) && grepl('"issues.js"', app, fixed = TRUE) &&
       grepl("?v=", app, fixed = TRUE),
       "issue workspace assets must be loaded by the application")
expect(grepl("Live SEL collection running", app, fixed = TRUE),
       "a running live collection must expose visible progress")
expect(grepl("issues_job_status(label)", app, fixed = TRUE),
       "the live collection status must retain its action-specific label")
expect(grepl("Clear verified on", app, fixed = TRUE) && grepl("failed or unreachable", app, fixed = TRUE),
       "clear status must distinguish verified and failed nodes")
expect(grepl("exit_file", app, fixed = TRUE), "the UI must read the SEL process exit result")
expect(grepl("issues_clear_confirm", app, fixed = TRUE) && grepl("Archive and Clear SEL", app, fixed = TRUE),
       "clear-all must require an explicit archive-aware confirmation")

snapshot <- tryCatch(cops_cache_read(), error = function(error) NULL)
if (is.list(snapshot) && length(snapshot$nodes)) {
  elapsed <- system.time(live <- cops_hardware_issues_summary(snapshot))[["elapsed"]]
  expect(elapsed < 2, "live issue aggregation should complete in under two seconds")
  expect(live$total_events >= live$unique_alerts, "live occurrence totals cannot be below grouped totals")
}

cat("hardware issues UI tests: OK\n")
