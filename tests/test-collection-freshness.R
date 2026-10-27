#!/usr/bin/env Rscript

# Offline freshness and rule-input contract tests. No collector is executed.

expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) {
    stop(message, ": got ", deparse(actual), ", expected ", deparse(expected),
         call. = FALSE)
  }
}
expect <- function(value, message) if (!isTRUE(value)) stop(message, call. = FALSE)

source("R/utils.R")
source("R/collect.R")
source("R/metric_registry.R")

now <- as.POSIXct("2026-08-31 12:00:00", tz = "UTC")
stamp <- function(seconds) format(now + seconds, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

expect_equal(cops_record_state(NULL, 120, now), "missing", "missing record is missing")
expect_equal(cops_record_state(list(state = "failed"), 120, now), "failed", "failed remains failed")
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(-120)), 120, now),
             "collected", "exact freshness boundary is current")
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(-121)), 120, now),
             "stale", "old record is stale")
expect_equal(cops_record_state(list(state = "collected", collected_at = "bad"), 120, now),
             "stale", "malformed timestamp fails closed")
expect_equal(cops_record_state(list(state = "collected"), 120, now),
             "stale", "missing timestamp fails closed")
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(61)), 120, now),
             "stale", "large future timestamp fails closed")

# OOB cadence contract: ipmi records are written once per OOB sweep cycle
# (full-refresh interval + fleet sweep duration ≈ 30 min, plus a missed
# cycle when a sweep is killed and relaunched).  A window that only
# covered the agent cadence marks every healthy record stale mid-cycle
# and power/PSU/inlet metrics vanish fleet-wide.  The ipmi window must
# exceed the worst-case age inside a healthy steady state; ssh stays on
# the agent cadence.
Sys.unsetenv("COPS_IPMI_MAX_AGE_SECONDS")
ipmi_window <- cops_source_max_age("ipmi")
expect(ipmi_window >= 1800,
       "ipmi freshness window must span OOB interval + sweep duration")
expect(ipmi_window <= 7200,
       "ipmi window stays bounded — genuinely lost OOB collection still goes stale")
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(-1800)),
                               ipmi_window, now),
             "collected", "record aged one full OOB cycle stays collected")
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(-(ipmi_window + 60))),
                               ipmi_window, now),
             "stale", "record beyond the widened window is honestly stale")
expect_equal(cops_source_max_age("ssh"), 1200,
             "ssh remains on the agent-cadence window")

# Generation membership: a fleet-wide agent sweep can outlast the per-record
# freshness window.  Records produced inside the current generation stay
# "collected" while that generation is recent; everything else is honest
# stale evidence.
sweep_age <- 1200
gen_start <- now - 1500
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(-1300)),
                               sweep_age, now, generation_start = gen_start),
             "collected", "current-generation record beyond max_age stays collected")
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(-1600)),
                               sweep_age, now, generation_start = gen_start),
             "stale", "record predating the generation start is stale")
newer_gen <- now - 60
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(-1300)),
                               sweep_age, now, generation_start = newer_gen),
             "stale", "a newer sweep's start demotes older records")
dead_gen <- now - 3700
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(-3600)),
                               sweep_age, now, generation_start = dead_gen),
             "stale", "records from an abandoned generation still go stale")
expect_equal(cops_record_state(list(state = "failed", collected_at = stamp(-1300)),
                               sweep_age, now, generation_start = gen_start),
             "failed", "generation membership never resurrects failed evidence")
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(120)),
                               sweep_age, now, generation_start = gen_start),
             "stale", "future timestamp stays closed inside a generation")

node <- list(
  sources = list(ipmi = list(state = "stale")),
  bmc = list(cpu_temp_max_c = list(value = 99, unit = "C", status = "ok"))
)
stale_metric <- cops_rule_extract_metric(node, "cpu_temp_max_c")
expect_equal(stale_metric$status, "stale", "stale source status reaches rule engine")
expect(is.na(stale_metric$value), "stale metric value is not actionable")

node$sources$ipmi$state <- "collected"
fresh_metric <- cops_rule_extract_metric(node, "cpu_temp_max_c")
expect_equal(fresh_metric$status, "ok", "fresh metric remains actionable")
expect_equal(fresh_metric$value, 99, "fresh metric preserves value")

# The scheduler fast cycle nominally ticks every ~2 min but a multi-cluster
# collection takes ~2 min and interactive refresh requests can defer whole
# ticks — observed healthy start-to-start spacing reaches ~7 min.  A window
# sized only for the nominal interval marks every drained node stale in the
# gap and the power interlock denies power actions with scheduler_stale /
# scheduler_untrusted on nodes that are verifiably drained.
Sys.unsetenv("COPS_SLURM_MAX_AGE_SECONDS")
slurm_window <- cops_source_max_age("slurm")
expect(slurm_window >= 450,
       "slurm freshness window must span fast interval + collect duration + one missed tick")
expect(slurm_window <= 1200,
       "slurm window stays bounded — genuinely lost scheduler evidence still goes stale")
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(-420)),
                               slurm_window, now),
             "collected", "record aged one deferred slurm cycle stays collected")
expect_equal(cops_record_state(list(state = "collected", collected_at = stamp(-(slurm_window + 60))),
                               slurm_window, now),
             "stale", "record beyond the widened slurm window is honestly stale")

collect_text <- paste(readLines("R/collect.R", warn = FALSE), collapse = "\n")
expect(!grepl("apt-get -y|yum -y|dnf -y|zypper -n", collect_text),
       "collector probe must never install packages on managed nodes")

cat("collection freshness tests: OK\n")
