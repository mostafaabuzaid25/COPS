#!/usr/bin/env Rscript

# tests/test-csv-sync-outbox.R — v16 durable racks.csv export outbox.
#
# Fixture registry + fixture CSV only — never production paths.
#
#   * every committed placement mutation queues a csv_sync_events row
#     inside the same transaction and the post-commit drain exports the
#     4-column file (event settles 'done')
#   * content-identical re-drain writes nothing (idempotent)
#   * export failure settles 'failed' with last_error; the event retries
#     on the next drain and lands 'done'
#   * processing is path-scoped: draining path A never settles path B's
#     events
#   * a stale 'processing' row is reclaimed after the stale window
#   * automatic drains (allow_empty=FALSE) never write an empty
#     placement set over a populated file; explicit operator drains may

repo <- normalizePath(file.path(dirname(
  commandArgs(FALSE)[grep("^--file=", commandArgs(FALSE))]), ".."),
  mustWork = FALSE)
if (!dir.exists(file.path(repo, "R"))) repo <- normalizePath(getwd())

tmp <- tempfile("cops-csv-sync-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
writeLines("hostname,KH,RU,H", csv)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "auth.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "inventory_validator.R"))
source(file.path(repo, "R", "inventory_csv.R"))
source(file.path(repo, "R", "inventory_live_sync.R"))

assign("COPS_RACKS_PATH", csv, envir = .GlobalEnv)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_true <- function(x, message) expect(isTRUE(x), message)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}

con <- cops_registry_db(); cops_registry_init(con)

upsert_srv <- function(con, asset_id, host, bmc = "") {
  cops_registry_upsert_asset(list(
    asset_id = asset_id, inventory_name = host,
    canonical_hostname = host, os_hostname = host,
    agent_bmc_ip = bmc, profile = "cpu",
    status = "healthy", lifecycle_state = "discovered",
    last_seen = cops_registry_now()), con)
}

events <- function(p = csv)
  cops_registry_query(con,
    "SELECT id, path, status, attempts, last_error, actor, op,
            processed_at FROM csv_sync_events WHERE path = ?
     ORDER BY id", list(p))

# =============================================================================
# 1. Committed placement mutation queues + drains an event
# =============================================================================
upsert_srv(con, "a-srv1", "n1", "10.0.0.1")
upsert_srv(con, "a-srv2", "srv2", "10.0.0.2")
res <- cops_inventory_mutate(csv, function(f) {
  f$rack[f$hostname == "n1"] <- "KH01"; f$ru[f$hostname == "n1"] <- "10"
  f$height[f$hostname == "n1"] <- "1"
  f$rack[f$hostname == "srv2"] <- "KH01"; f$ru[f$hostname == "srv2"] <- "12"
  f$height[f$hostname == "srv2"] <- "2"; f
}, actor = "test", op = "place_pair")
expect(isTRUE(res$ok), paste("mutation ok:", res$error))
expect(isTRUE(res$csv_exported), "post-commit drain exported")

ev <- events()
expect(nrow(ev) >= 1L, "outbox event recorded for the mutation")
expect(all(ev$status == "done"), "claimed events settle 'done'")
expect(all(!is.na(ev$processed_at) & nzchar(ev$processed_at)),
       "done events carry processed_at")
lines <- readLines(csv, warn = FALSE)
expect_equal(lines[1], "hostname,KH,RU,H", "4-column header written")
expect(any(grepl("^n1,KH01,10,1$", lines)), "placement row exported")

# =============================================================================
# 2. Idempotent: content-identical drain writes nothing
# =============================================================================
mt <- file.info(csv)$mtime
Sys.sleep(0.05)
sync <- cops_csv_sync_process(csv, con = con)
expect(isTRUE(sync$ok) && isTRUE(sync$current),
       "identical content short-circuits")
expect_equal(file.info(csv)$mtime, mt, "no write when content matches")

# =============================================================================
# 3. Export failure -> 'failed' + retryable; next drain lands 'done'
# =============================================================================
.orig_export <- cops_racks_csv_export
# Fail only the real path write — the renderer's tempfile probe must
# still succeed so the failure lands at the export stage itself.
cops_racks_csv_export <- function(con = NULL, path = NULL, ...) {
  if (identical(cops_or_dash(path, ""), csv))
    return(list(ok = FALSE, error = "simulated export failure", rows = 0L))
  .orig_export(con, path, ...)
}
res <- cops_inventory_mutate(csv, function(f) {
  f$ru[f$hostname == "srv2"] <- "15"; f
}, actor = "test", op = "force_fail")
cops_racks_csv_export <- .orig_export
expect(isTRUE(res$ok) && !isTRUE(res$csv_exported),
       "DB commit survives export failure")
ev_fail <- events()
expect(any(ev_fail$status == "failed"), "failed event persisted")
expect(any(grepl("simulated",
                 ifelse(is.na(ev_fail$last_error), "",
                        ev_fail$last_error), fixed = TRUE)),
       "last_error recorded")

st <- cops_csv_sync_status(csv, con = con)
expect(st$failed >= 1L, "status reports failed count")
expect(nzchar(cops_or_dash(st$last_error, "")), "status reports last_error")
expect(!isTRUE(st$ok), "status not ok while failed work exists")

# Retry: real exporter drains the failed event.
sync <- cops_csv_sync_process(csv, con = con)
expect(isTRUE(sync$ok), "retry drain succeeds")
ev2 <- events()
expect(all(ev2$status == "done"), "failed event settles done on retry")
expect(all(ev2$attempts >= 1L), "attempts counted")
st2 <- cops_csv_sync_status(csv, con = con)
expect(isTRUE(st2$ok), "status ok after retry")
expect(nzchar(cops_or_dash(st2$last_processed_at, "")),
       "status reports last_processed_at")
expect(any(grepl("^srv2,KH01,15,2$", readLines(csv, warn = FALSE))),
       "retried export carried the committed change")

# =============================================================================
# 4. Path scoping — draining path A never settles path B's events
# =============================================================================
other <- file.path(tmp, "other-racks.csv")
.cops_csv_sync_event_tx(con, other, actor = "test", op = "probe")
n_other_pre <- nrow(cops_registry_query(con,
  "SELECT id FROM csv_sync_events WHERE path = ? AND status = 'pending'",
  list(other)))
expect(n_other_pre == 1L, "foreign-path event queued")

# Queue a pending event for our path without exporting, then drain it
# manually — the foreign event must stay 'pending'.
.cops_csv_sync_event_tx(con, csv, actor = "test", op = "pending-probe")
sync <- cops_csv_sync_process(csv, con = con)
expect(isTRUE(sync$ok), "path drain ok")
n_other_post <- cops_registry_query(con,
  "SELECT COUNT(*) n FROM csv_sync_events
   WHERE path = ? AND status = 'pending'", list(other))$n[1]
expect(n_other_post == 1L,
       "events for another path are never claimed or settled")
ev_csv <- events()
expect(all(ev_csv$status == "done"),
       "same-path events all settled by the drain")

# =============================================================================
# 5. Stale 'processing' reclaim
# =============================================================================
.cops_csv_sync_event_tx(con, csv, actor = "test", op = "stale-probe")
sid <- cops_registry_query(con,
  "SELECT id FROM csv_sync_events WHERE path = ? AND status = 'pending'
   ORDER BY id DESC LIMIT 1", list(csv))$id[1]
old_ts <- format(Sys.time() - 3600, "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC")
cops_registry_exec(con,
  "UPDATE csv_sync_events SET status = 'processing', updated_at = ?
   WHERE id = ?", list(old_ts, sid))
sync <- cops_csv_sync_process(csv, con = con, stale_s = 120)
row <- cops_registry_query(con,
  "SELECT status FROM csv_sync_events WHERE id = ?", list(sid))
expect_equal(row$status[1], "done",
             "stale processing row reclaimed and settled")

# A fresh 'processing' row is NOT reclaimed inside the window.
.cops_csv_sync_event_tx(con, csv, actor = "test", op = "fresh-probe")
fid <- cops_registry_query(con,
  "SELECT id FROM csv_sync_events WHERE path = ? AND status = 'pending'
   ORDER BY id DESC LIMIT 1", list(csv))$id[1]
cops_registry_exec(con,
  "UPDATE csv_sync_events SET status = 'processing', updated_at = ?
   WHERE id = ?", list(cops_registry_now(), fid))
sync <- cops_csv_sync_process(csv, con = con, stale_s = 120)
row <- cops_registry_query(con,
  "SELECT status FROM csv_sync_events WHERE id = ?", list(fid))
expect_equal(row$status[1], "processing",
             "in-flight processing row left alone inside the window")
cops_registry_exec(con,
  "UPDATE csv_sync_events SET status = 'done', processed_at = ?
   WHERE id = ?", list(cops_registry_now(), fid))

# =============================================================================
# 6. Empty-placement guard — auto drain defers; explicit drain may write
# =============================================================================
csv_guard <- file.path(tmp, "guard.csv")
writeLines(c("hostname,KH,RU,H", "n1,KH01,10,1"), csv_guard)
.cops_csv_sync_event_tx(con, csv_guard, actor = "test", op = "guard")
DBI::dbWithTransaction(con, {
  cops_registry_exec(con, "DELETE FROM rack_placements", NULL)
})
sync <- cops_csv_sync_process(csv_guard, con = con, allow_empty = FALSE)
expect(!isTRUE(sync$ok) && isTRUE(sync$deferred),
       "auto drain refuses to clobber a populated file with empty truth")
expect_equal(length(readLines(csv_guard, warn = FALSE)), 2L,
             "populated file untouched by the deferred drain")
ge <- cops_registry_query(con,
  "SELECT status, attempts FROM csv_sync_events WHERE path = ?",
  list(csv_guard))
expect(all(ge$status == "pending"),
       "deferred events return to pending")
expect(all(ge$attempts == 0L), "deferred events refund the attempt")

sync <- cops_csv_sync_process(csv_guard, con = con, allow_empty = TRUE)
expect(isTRUE(sync$ok) && isTRUE(sync$exported),
       "explicit drain may export an intentionally empty placement set")
expect_equal(length(readLines(csv_guard, warn = FALSE)), 1L,
             "explicit drain writes header-only file")

cops_registry_close(con)
cat("csv sync outbox tests: OK\n")
