#!/usr/bin/env Rscript

# Offline cron allowlist/range/flood-safety tests. dry_run never executes a job.

expect <- function(value, message) if (!isTRUE(value)) stop(message, call. = FALSE)
expect_false <- function(value, message) expect(identical(value, FALSE), message)

source("R/utils.R")
source("R/notification_cron.R")

base_job <- list(enabled = TRUE, command = "bin/cops-notify status",
                 schedule = list(minute = "5", hour = "2", dow = "1"))
expect(isTRUE(cops_cron_validate_job(base_job, "status-check")$ok),
       "approved bounded job validates")

for (bad in c("-1", "60", "1.5", "01x", "")) {
  job <- base_job
  job$schedule$minute <- bad
  expect_false(cops_cron_validate_job(job, "status-check")$ok,
               paste("invalid minute rejected:", bad))
}
job <- base_job; job$schedule$hour <- "24"
expect_false(cops_cron_validate_job(job)$ok, "hour above 23 rejected")
job <- base_job; job$schedule$dow <- "7"
expect_false(cops_cron_validate_job(job)$ok, "day above 6 rejected")
job <- base_job; job$command <- "/bin/sh -c id"
expect_false(cops_cron_validate_job(job)$ok, "arbitrary executable rejected")
expect_false(cops_cron_validate_job(base_job, "bad name;touch")$ok,
             "unsafe job name rejected")

weekly <- list(enabled = TRUE, command = "bin/cops-weekly-report --send",
               schedule = list(minute = "*", hour = "*", dow = "*"))
expect_false(cops_cron_validate_job(weekly, "weekly")$ok,
             "mail report cannot run every minute")
weekly$schedule <- list(minute = "0", hour = "8", dow = "1")
expect(isTRUE(cops_cron_validate_job(weekly, "weekly")$ok),
       "weekly mail accepts one explicit weekly slot")

invalid_due <- base_job
invalid_due$schedule$minute <- "999"
expect_false(cops_cron_due(invalid_due, as.POSIXct("2026-08-31 02:05:00", tz = "UTC")),
             "runtime due check independently rejects malformed schedule")

COPS_CRON_JOBS <- list(hostile = list(enabled = TRUE, command = "/bin/false",
  schedule = list(minute = "*", hour = "*", dow = "*")))
expect(length(cops_cron_run(dry_run = TRUE)) == 0L,
       "unapproved job is not even selected in dry-run mode")

cat("cron security tests: OK\n")
