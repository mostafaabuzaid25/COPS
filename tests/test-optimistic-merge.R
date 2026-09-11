#!/usr/bin/env Rscript

# Offline regression coverage for the optimistic action-state contract.
#
# Drain/resume/power actions write an expected state at trigger time. When a
# backend snapshot loads, cops_merge_optimistic() must keep the optimistic
# label while the backend record is older than (or equal to) the action
# timestamp, and must drop the override once the backend record is newer.
# A failed action must restore the pre-action values exactly.

repo <- getwd()
tmp <- tempfile("cops-optimistic-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_BASE = repo)

suppressPackageStartupMessages(library(shiny))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "collect.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) {
    stop(message, ": got ", deparse(actual), ", expected ", deparse(expected),
         call. = FALSE)
  }
}

# The optimistic-state helpers live inside server(); pull their definitions out
# of the server body and evaluate them here with inert reactive stubs.
server_exprs <- parse(file.path(repo, "R", "app_server.R"))
is_named_assign <- function(expr, nms) {
  is.call(expr) && length(expr) == 3L && is.name(expr[[1L]]) &&
    identical(as.character(expr[[1L]]), "<-") && is.name(expr[[2L]]) &&
    as.character(expr[[2L]]) %in% nms
}
server_def <- Filter(function(expr) is_named_assign(expr, "server"), server_exprs)
expect_equal(length(server_def), 1L, "app_server.R must define one server function")

body <- as.list(server_def[[1]][[3]][[3]])[-1L]
wanted <- c("cops_flex_ts", "cops_mark_optimistic", "cops_update_optimistic_values",
            "cops_clear_optimistic", "cops_restore_prev", "cops_revert_optimistic",
            "cops_set_busy", "cops_merge_optimistic")
defs <- Filter(function(expr) is_named_assign(expr, wanted), body)
expect_equal(length(defs), length(wanted),
             "server() must define every optimistic-state helper")
for (d in defs) eval(d, envir = environment())

optimistic_states <- reactiveVal(list())
busy_nodes <- reactiveVal(list())
raw_snapshot <- reactiveVal(NULL)
node_data <- reactiveVal(NULL)
current_node <- reactiveVal(NULL)
maint_revision <- reactiveVal(0L)

ts_ago <- function(secs) format(Sys.time() - secs, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

make_snapshot <- function(slurm_state = "IDLE", slurm_at = ts_ago(600),
                          power_state = "on", bmc_at = ts_ago(600)) {
  list(nodes = list(comp340 = list(
    hostname = "comp340", cluster = "pioneer",
    slurm = list(state = slurm_state, state_base = slurm_state,
                 state_flags = character(0), reason = "", collected_at = slurm_at),
    bmc = list(power_state = power_state, collected_at = bmc_at),
    power = power_state,
    modes = list(slurm = list(value = NULL, status = "ok", label = slurm_state),
                 power_state = list(value = NULL, status = "ok", label = power_state)))))
}

# --- stale backend keeps the optimistic label --------------------------------
raw_snapshot(make_snapshot())
cops_mark_optimistic("comp340", "slurm",
                     values = list(state = "DRAINING", state_base = "DRAINING",
                                   state_flags = character(0), reason = "maint"),
                     previous = list(state = "IDLE", state_base = "IDLE",
                                     state_flags = character(0), reason = ""))
merged <- cops_merge_optimistic(make_snapshot(slurm_at = ts_ago(600)))
expect_equal(merged$nodes$comp340$slurm$state, "DRAINING",
             "stale backend record must not overwrite the optimistic Slurm state")
expect_equal(merged$nodes$comp340$modes$slurm$label, "DRAINING",
             "optimistic merge must sync the wrapped modes label used by rack tiles")
expect_equal(merged$nodes$comp340$slurm$reason, "maint",
             "optimistic drain reason must surface while the backend is stale")
expect_equal(length(isolate(optimistic_states())), 1L,
             "override must survive while backend data is older than the action")

# --- fresh backend wins and clears the override ------------------------------
merged <- cops_merge_optimistic(make_snapshot(slurm_state = "DRAINED",
                                            slurm_at = format(Sys.time() + 60,
                                                              "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")))
expect_equal(merged$nodes$comp340$slurm$state, "DRAINED",
             "backend record newer than the action must apply")
expect_equal(length(isolate(optimistic_states())), 0L,
             "override must clear once the backend postdates the action")

# --- confirmed values still beat an older backend ----------------------------
cops_mark_optimistic("comp340", "slurm",
                     values = list(state = "DRAINING"),
                     previous = NULL)
cops_update_optimistic_values("comp340", "slurm",
                              list(state = "DRAINED", state_base = "DRAINED",
                                   state_flags = character(0), reason = "maint"))
merged <- cops_merge_optimistic(make_snapshot(slurm_at = ts_ago(600)))
expect_equal(merged$nodes$comp340$slurm$state, "DRAINED",
             "confirmed values must replace the expected values under the same timestamp")

# --- power override splits bmc$power_state and top-level power ----------------
raw_snapshot(make_snapshot())
cops_mark_optimistic("comp340", "power",
                     values = list(power_state = "off", power = "off"),
                     previous = list(power_state = "on", power = "on"))
merged <- cops_merge_optimistic(make_snapshot(bmc_at = ts_ago(600)))
expect_equal(merged$nodes$comp340$bmc$power_state, "off",
             "stale backend must not overwrite the optimistic bmc power_state")
expect_equal(merged$nodes$comp340$power, "off",
             "stale backend must not overwrite the optimistic top-level power")
merged <- cops_merge_optimistic(make_snapshot(power_state = "off",
                                            bmc_at = format(Sys.time() + 60,
                                                            "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")))
expect_equal(merged$nodes$comp340$bmc$power_state, "off",
             "fresh backend power record must apply")
expect(is.null(isolate(optimistic_states())$comp340$power),
       "power override must clear once the backend postdates the action")
cops_clear_optimistic("comp340")

# --- failed action reverts the snapshot and the drawer copy -------------------
snap <- make_snapshot()
raw_snapshot(snap)
node <- snap$nodes$comp340
node_data(node)
current_node("comp340")
cops_mark_optimistic("comp340", "slurm",
                     values = list(state = "DRAINING", state_base = "DRAINING",
                                   state_flags = character(0), reason = "maint"),
                     previous = list(state = "IDLE", state_base = "IDLE",
                                     state_flags = character(0), reason = ""))
snap$nodes$comp340$slurm$state <- "DRAINING"   # the trigger-time patch
raw_snapshot(snap)
nd <- isolate(node_data()); nd$slurm$state <- "draining"; node_data(nd)

cops_revert_optimistic("comp340", "slurm")
expect_equal(isolate(raw_snapshot())$nodes$comp340$slurm$state, "IDLE",
             "failed action must restore the pre-action snapshot state")
expect_equal(isolate(node_data())$slurm$state, "IDLE",
             "failed action must restore the pre-action drawer state")
expect_equal(length(isolate(optimistic_states())), 0L,
             "revert must drop the override")
expect(isolate(maint_revision()) >= 1L, "revert must invalidate the merged view cache")

# --- node absent from the snapshot drops the override -------------------------
cops_mark_optimistic("ghost-node", "slurm",
                     values = list(state = "DRAINING"), previous = NULL)
merged <- cops_merge_optimistic(make_snapshot())
expect_equal(length(isolate(optimistic_states())), 0L,
             "an override for a node missing from the snapshot must be dropped")

# --- busy markers ride the snapshot so every view sees pending actions --------
optimistic_states(list()); busy_nodes(list())
raw_snapshot(make_snapshot()); node_data(NULL)
cops_set_busy("comp340", "power", TRUE)
expect(isTRUE(isolate(raw_snapshot())$nodes$comp340$cops_busy$power),
       "busy marker must be stamped on the snapshot node (rack view)")
merged <- cops_merge_optimistic(make_snapshot())
expect(isTRUE(merged$nodes$comp340$cops_busy$power),
       "merge must re-apply busy markers while the action is pending")
cops_set_busy("comp340", "power", FALSE)
expect(is.null(isolate(raw_snapshot())$nodes$comp340$cops_busy),
       "clearing busy must remove the snapshot marker")
merged <- cops_merge_optimistic(make_snapshot())
expect(is.null(merged$nodes$comp340$cops_busy),
       "merge must not resurrect cleared busy markers")

# Backend confirmation drops the override and its busy marker together.
cops_set_busy("comp340", "power", TRUE)
cops_mark_optimistic("comp340", "power",
                     values = list(power_state = "off", power = "off"),
                     previous = list(power_state = "on", power = "on"))
merged <- cops_merge_optimistic(make_snapshot(bmc_at = ts_ago(-10)))
expect(is.null(merged$nodes$comp340$cops_busy),
       "newer backend must clear the busy marker (backend confirmed)")
expect_equal(merged$nodes$comp340$bmc$power_state, "on",
             "newer backend must apply the confirmed state")
expect(is.null(isolate(busy_nodes())$comp340),
       "backend confirmation must clear the busy registry entry")

cat("optimistic merge tests: OK\n")
