#!/usr/bin/env Rscript

expect <- function(value, message) if (!isTRUE(value)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) {
    stop(message, ": got ", deparse(actual), ", expected ", deparse(expected),
         call. = FALSE)
  }
}

notify_cli <- paste(readLines("bin/cops-notify", warn = FALSE), collapse = "\n")
lock_at <- regexpr("dir.create(worker_lock", notify_cli, fixed = TRUE)[1]
db_at <- regexpr("cops_notify_init_db()", notify_cli, fixed = TRUE)[1]
expect(lock_at > 0L && db_at > lock_at,
       "notification evaluator must own its process lock before touching SQLite")
env_at <- regexpr('COPS_ENV_FILE', notify_cli, fixed = TRUE)[1]
app_dir_at <- regexpr('app_dir <- Sys.getenv', notify_cli, fixed = TRUE)[1]
expect(env_at > 0L && app_dir_at > env_at,
       "direct notification CLI use loads the deployment environment before choosing paths")

refresh_cli <- paste(readLines("bin/cops-refresh", warn = FALSE), collapse = "\n")
notify_at <- tail(gregexpr('"$BASE/bin/cops-notify" process', refresh_cli,
                          fixed = TRUE)[[1]], 1)
unlock_positions <- gregexpr("flock -u 9", refresh_cli, fixed = TRUE)[[1]]
unlock_at <- max(unlock_positions[unlock_positions < notify_at])
expect(grepl('COPS_NOTIFY_AFTER_REFRESH:-0', refresh_cli, fixed = TRUE),
       "timer-owned notification evaluation is the production default")
expect(unlock_at > 0L && notify_at > unlock_at,
       "legacy post-refresh notification evaluation must run after collection unlock")

test_root <- tempfile("cops-runtime-hardening-")
dir.create(test_root, recursive = TRUE, mode = "0700")
owned_lock <- file.path(test_root, "notify.lock")
dir.create(owned_lock, mode = "0700")
writeLines(as.character(Sys.getpid()), file.path(owned_lock, "pid"))
skipped <- processx::run(
  "Rscript", c("--vanilla", "bin/cops-notify", "process"),
  env = c(COPS_APP_DIR = normalizePath("."), COPS_NOTIFY_WORKER_LOCK = owned_lock),
  timeout = 5000, error_on_status = FALSE
)
expect_equal(skipped$status, 0L, "a competing notification evaluator exits cleanly")
expect(grepl("another worker owns", skipped$stdout, fixed = TRUE),
       "a competing notification evaluator skips before database work")
Sys.setenv(COPS_DIAG_LOG = file.path(test_root, "diagnostics.jsonl"))
source("R/site.R")
source("R/observability.R")
cops_diag_log("cache", "snapshot_loaded", "one", dedupe_key = "snapshot", min_interval = 60)
cops_diag_log("cache", "snapshot_loaded", "two", dedupe_key = "snapshot", min_interval = 60)
cops_diag_log("cache", "snapshot_loaded", "three", dedupe_key = "snapshot-other", min_interval = 60)
expect_equal(length(readLines(Sys.getenv("COPS_DIAG_LOG"), warn = FALSE)), 2L,
             "diagnostic throttling suppresses repeated per-session cache noise")

source("R/cache.R")
bad_snapshot <- file.path(test_root, "broken.json")
writeLines("{not-json", bad_snapshot)
expect(is.null(cops_cache_read_path(bad_snapshot)),
       "malformed snapshots fail closed without replacing current cache data")
diag_text <- paste(readLines(Sys.getenv("COPS_DIAG_LOG"), warn = FALSE), collapse = "\n")
expect(grepl("snapshot_read_failed", diag_text, fixed = TRUE),
       "malformed snapshot failures are observable")

# Parsed snapshots retain more than one immutable file version so switching
# between live and Time Machine views does not repeatedly parse large JSON.
snapshot_one <- file.path(test_root, "snapshot-one.json")
snapshot_two <- file.path(test_root, "snapshot-two.json")
writeLines('{"nodes":{"n1":{"node":"n1"}},"generated_at":"one"}', snapshot_one)
writeLines('{"nodes":{"n2":{"node":"n2"}},"generated_at":"two"}', snapshot_two)
one <- cops_cache_read_path(snapshot_one)
two <- cops_cache_read_path(snapshot_two)
expect(identical(names(one$nodes), "n1") && identical(names(two$nodes), "n2"),
       "snapshot cache parses independent files")
expect(identical(cops_cache_read_path(snapshot_one), one),
       "snapshot cache retains the live entry after another path is read")
one_id <- cops_cache_content_id(snapshot_one)
expect(nzchar(one_id) && identical(one_id, cops_cache_content_id(snapshot_one)),
       "snapshot content fingerprint is stable and cached")
Sys.sleep(0.01)
writeLines('{"nodes":{"n3":{"node":"n3"}},"generated_at":"three","padding":"changed"}', snapshot_one)
updated <- cops_cache_read_path(snapshot_one)
expect(identical(names(updated$nodes), "n3") && !identical(one_id, cops_cache_content_id(snapshot_one)),
       "snapshot file changes invalidate parsed data and its fingerprint")

source("R/auth.R")
source("R/api_client.R")
remote <- cops_ssh_remote_script("ZWNobyBvaw==")
expect(grepl("mktemp", remote, fixed = TRUE) && grepl("umask 077", remote, fixed = TRUE),
       "remote scripts use unique private temporary files")
expect(grepl("trap", remote, fixed = TRUE) && !grepl("/tmp/cops-remote-cmd.sh", remote, fixed = TRUE),
       "remote scripts are cleaned and never use the legacy fixed path")
invalid <- tryCatch({ cops_ssh_remote_script("bad command;"); NULL }, error = identity)
expect(inherits(invalid, "error"), "remote wrapper rejects non-base64 shell input")

app_text <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE)), collapse = "\n")
expect(grepl('setwd(args[1])', app_text, fixed = TRUE) &&
       !grepl("expr <- paste0('setwd(\"", app_text, fixed = TRUE),
       "telemetry child receives deployment paths through argv, not generated R source")
auth_init_hits <- gregexpr("cops_auth_init()", app_text, fixed = TRUE)[[1]]
auth_init_hits <- auth_init_hits[auth_init_hits > 0L]
expect_equal(length(auth_init_hits), 1L,
             "authentication storage initializes once per Shiny process")

unlink(test_root, recursive = TRUE, force = TRUE)
cat("runtime hardening tests: OK\n")
