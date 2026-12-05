# Notification outbox regression tests. Every database and transport is isolated;
# no system sendmail, production queue, or authentication database is used.
suppressPackageStartupMessages({
  library(DBI)
  library(RSQLite)
  source("R/utils.R")
})
`%||%` <- function(x, y) if (is.null(x)) y else x
cops_site <- function() list(admin_email = "mxa1026@case.edu")
cops_config_file <- function(name) file.path(getwd(), "config", name)
source("R/notification_config.R")
source("R/notification_time.R")
source("R/notification_store.R")
source("R/notification_events.R")
source("R/notification_delivery.R")
source("R/mail_discovery.R")

main <- function() {
  root <- tempfile("cops-delivery-")
  dir.create(root)
  on.exit(unlink(root, recursive = TRUE), add = TRUE)
  db_path <- file.path(root, "notifications.sqlite")
  cops_notification_db_path <<- function() db_path
  Sys.setenv(COPS_ENV = "development", COPS_NOTIFY_TEST_RECIPIENT = "mxa1026@case.edu")
  Sys.unsetenv("COPS_DEV_SEND_EMAIL")
  COPS_NOTIFICATION_CFG <<- COPS_NOTIFICATION_DEFAULTS
  COPS_NOTIFICATION_CFG$enabled <<- TRUE
  COPS_NOTIFICATION_CFG$delivery$retry_minutes <<- c(1, 2, 3)
  COPS_NOTIFICATION_CFG$delivery$max_retries <<- 3L
  COPS_NOTIFICATION_CONFIG_STATUS <<- list(ok = TRUE)
  cops_notify_from <<- function() "COPS <cops@example.edu>"
  cops_notify_suppress_audit <<- function(...) invisible(NULL)
  cops_notify_init_db()
  con <- cops_notify_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  mails <- list()
  outcome <- "accepted"
  cops_discover_mail <<- function() list(ready = outcome != "unavailable",
    sendmail_path = "/mock/sendmail", reason = "No test transport")
  cops_send_email_sendmail_result <<- function(to, from, subject, body, sendmail_path, ...) {
    stopifnot(identical(to, "mxa1026@case.edu"), identical(sendmail_path, "/mock/sendmail"))
    mails[[length(mails) + 1L]] <<- list(to = to, subject = subject, extra = list(...))
    if (outcome == "exception") stop("mock transport exception")
    list(ok = outcome == "accepted", exit_code = if (outcome == "accepted") 0L else 75L,
      response = if (outcome == "accepted") "accepted by test transport" else "temporary failure")
  }
  queue <- function(subject = "test", ...) cops_notify_queue("mxa1026@case.edu", "test_email",
    subject, "body", test_mode = TRUE, con = con, ...)
  row <- function(id) DBI::dbGetQuery(con, "SELECT * FROM outbox WHERE message_id=?", params = list(id))
  process <- function(ids) cops_notify_process_outbox(con = con, message_ids = ids)
  due <- function(id) DBI::dbExecute(con,
    "UPDATE outbox SET next_attempt_at=? WHERE message_id=?",
    params = list(cops_notify_timestamp(Sys.time() - 60), id))
  fails <- function(expr) inherits(tryCatch(force(expr), error = identity), "error")

  cat("test recipient guard and malformed input: ")
  stopifnot(fails(cops_notify_queue("other@example.edu", "test_email", "test", "body", con = con)),
    fails(cops_notify_queue(c("mxa1026@case.edu", "other@example.edu"), "rule_alert", "test", "body", con = con)),
    fails(cops_notify_queue("mxa1026@case.edu\r\n", "rule_alert", "test", "body", con = con)))
  id <- queue("guard")
  DBI::dbExecute(con, "UPDATE outbox SET recipient='other@example.edu' WHERE message_id=?", params = list(id))
  process(id)
  stopifnot(row(id)$status == "FAILED", length(mails) == 0L)
  cat("OK\n")

  cat("targeted processing excludes unrelated and stale rows: ")
  unrelated <- queue("unrelated")
  stale <- queue("stale")
  DBI::dbExecute(con,
    "UPDATE outbox SET status='SENDING', last_attempt_at=?, claim_expires_at=0 WHERE message_id=?",
    params = list(cops_notify_timestamp(Sys.time() - 1000), stale))
  target <- queue("target")
  process(target)
  stopifnot(row(target)$status == "SENT", row(unrelated)$status == "PENDING", row(stale)$status == "SENDING",
    length(mails) == 1L, mails[[1]]$subject == "target")
  process(character())
  stopifnot(row(unrelated)$status == "PENDING")
  cat("OK\n")

  cat("cc stored on queue and passed to transport: ")
  stopifnot(fails(cops_notify_queue("mxa1026@case.edu", "test_email", "ccbad", "body",
                                  test_mode = TRUE, cc = "not-an-email", con = con)))
  cc_id <- cops_notify_queue("mxa1026@case.edu", "test_email", "withcc", "body",
                             test_mode = TRUE,
                             cc = c("hpc-admin@case.edu", " MXA1026@case.edu ", "hpc-admin@case.edu"),
                             con = con)
  stopifnot(row(cc_id)$cc == "hpc-admin@case.edu")
  process(cc_id)
  stopifnot(row(cc_id)$status == "SENT",
    identical(mails[[length(mails)]]$extra$cc, "hpc-admin@case.edu"))
  cat("OK\n")

  cat("explicit test works while operational mail is paused: ")
  COPS_NOTIFICATION_CFG$enabled <<- FALSE
  paused_test <- queue("paused test")
  operational <- cops_notify_queue("ops@example.edu", "rule_alert", "production", "body", con = con)
  process(c(paused_test, operational))
  stopifnot(row(paused_test)$status == "SENT", row(operational)$status == "PENDING")
  cops_notify_process_outbox(con = con)
  stopifnot(row(operational)$status == "PENDING")
  COPS_NOTIFICATION_CONFIG_STATUS <<- list(ok = FALSE)
  blocked_test <- queue("bad config")
  process(blocked_test)
  stopifnot(row(blocked_test)$status == "PENDING")
  COPS_NOTIFICATION_CONFIG_STATUS <<- list(ok = TRUE)
  COPS_NOTIFICATION_CFG$enabled <<- TRUE
  cat("OK\n")

  cat("missing transport has bounded retries: ")
  outcome <- "unavailable"
  retry <- queue("bounded")
  for (attempt in seq_len(3L)) {
    due(retry)
    process(retry)
    stopifnot(row(retry)$attempt_count == attempt,
      row(retry)$status == if (attempt < 3L) "RETRY" else "FAILED")
  }
  stopifnot(is.na(row(retry)$next_attempt_at),
    DBI::dbGetQuery(con, "SELECT COUNT(*) n FROM delivery_attempts WHERE message_id=?", params = list(retry))$n == 3L)
  cat("OK\n")

  cat("stale reader cannot claim a completed competitor retry: ")
  race <- queue("race")
  selected <- row(race)
  competitor <- cops_notify_db()
  token <- cops_notify_claim_message(selected, competitor)
  stopifnot(nzchar(token), row(race)$attempt_count == 1L,
    is.null(cops_notify_claim_message(selected, con)))
  cops_notify_finish_attempt(race, token, "RETRY", error = "temporary", con = competitor)
  stopifnot(is.null(cops_notify_claim_message(selected, con)), row(race)$status == "RETRY")
  DBI::dbDisconnect(competitor)
  cat("OK\n")

  cat("accepted result and attempt audit commit atomically: ")
  atomic <- queue("atomic")
  token <- cops_notify_claim_message(row(atomic), con)
  DBI::dbExecute(con,
    "CREATE TEMP TRIGGER fail_attempt BEFORE INSERT ON delivery_attempts BEGIN SELECT RAISE(ABORT, 'mock audit failure'); END")
  stopifnot(fails(cops_notify_finish_attempt(atomic, token, "SENT", con = con)),
    row(atomic)$status == "SENDING", row(atomic)$attempt_count == 1L)
  DBI::dbExecute(con, "DROP TRIGGER fail_attempt")
  stopifnot(!cops_notify_finish_attempt(atomic, "not-owner", "SENT", con = con), row(atomic)$status == "SENDING")
  stopifnot(cops_notify_finish_attempt(atomic, token, "SENT", con = con), row(atomic)$status == "SENT")
  cat("OK\n")

  cat("unknown crashed submissions are not resent: ")
  count_before <- length(mails)
  outcome <- "accepted"
  process(stale)
  stopifnot(row(stale)$status == "FAILED", grepl("outcome unknown", row(stale)$error_summary),
    length(mails) == count_before,
    DBI::dbGetQuery(con, "SELECT status FROM delivery_attempts WHERE message_id=?", params = list(stale))$status == "UNKNOWN")
  cat("OK\n")

  cat("retry scheduling respects offsets and does not starve new mail: ")
  delayed <- replicate(10L, queue("delayed"))
  for (id in delayed) DBI::dbExecute(con,
    "UPDATE outbox SET status='RETRY', attempt_count=1, created_at='2000-01-01T00:00:00+0000',
      last_attempt_at=?, next_attempt_at=NULL WHERE message_id=?", params = list(cops_notify_timestamp(), id))
  ready <- queue("ready")
  pending <- cops_notify_outbox_pending(limit = 1, con = con, message_ids = c(delayed, ready))
  stopifnot(nrow(pending) == 1L, pending$message_id == ready)
  past_offset <- format(Sys.time() - 30, "%Y-%m-%dT%H:%M:%S%z", tz = "Asia/Tokyo")
  DBI::dbExecute(con, "UPDATE outbox SET next_attempt_at=? WHERE message_id=?", params = list(past_offset, ready))
  stopifnot(nrow(cops_notify_outbox_pending(1, con, ready)) == 1L)
  process(ready)
  stopifnot(row(ready)$status == "SENT")
  cat("OK\n")

  cat("transport errors do not strand the remaining batch: ")
  outcome <- "exception"
  broken <- queue("exception")
  next_broken <- queue("exception next")
  process(c(broken, next_broken))
  stopifnot(row(broken)$status == "RETRY", row(next_broken)$status == "RETRY",
    grepl("mock transport exception", row(broken)$error_summary))
  outcome <- "accepted"
  due(broken)
  process(broken)
  stopifnot(row(broken)$status == "SENT", row(broken)$attempt_count == 2L,
    identical(tail(mails, 1)[[1]]$extra$message_id, paste0("<", broken, "@cops.local>")))
  cat("OK\n")

  cat("recipient caps count in-flight mail and recently sent backlog: ")
  COPS_NOTIFICATION_CFG$delivery$max_pending_per_recipient <<- 1L
  cap1 <- cops_notify_queue("cap@example.edu", "rule_alert", "cap1", "body", con = con)
  cap_token <- cops_notify_claim_message(row(cap1), con)
  cap2 <- cops_notify_queue("CAP@example.edu", "rule_alert", "cap2", "body", con = con)
  stopifnot(row(cap2)$status == "SUPPRESSED")
  COPS_NOTIFICATION_CFG$delivery$max_pending_per_recipient <<- 0L
  COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour <<- 1L
  DBI::dbExecute(con, "UPDATE outbox SET created_at='2000-01-01T00:00:00+0000' WHERE message_id=?", params = list(cap1))
  cops_notify_finish_attempt(cap1, cap_token, "SENT", con = con)
  cap3 <- cops_notify_queue("cap@example.edu", "rule_alert", "cap3", "body", con = con)
  stopifnot(row(cap3)$status == "SUPPRESSED", grepl("hourly", row(cap3)$error_summary))
  cat("OK\n")

  cat("queue writes compose with caller transactions and concurrent producers: ")
  DBI::dbBegin(con)
  rolled <- queue("rollback")
  DBI::dbRollback(con)
  stopifnot(nrow(row(rolled)) == 0L)
  same <- queue("dedupe", dedupe_key = "same-key")
  stopifnot(identical(same, queue("dedupe", dedupe_key = "same-key")))
  if (.Platform$OS.type == "unix") {
    results <- parallel::mclapply(seq_len(4), function(i) {
      worker_con <- cops_notify_db()
      on.exit(DBI::dbDisconnect(worker_con))
      cops_notify_queue("mxa1026@case.edu", "test_email", "concurrent", "body", test_mode = TRUE,
        dedupe_key = "concurrent-key", con = worker_con)
    }, mc.cores = 4L)
    stopifnot(length(unique(unlist(results))) == 1L,
      DBI::dbGetQuery(con, "SELECT COUNT(*) n FROM outbox WHERE dedupe_key='concurrent-key'")$n == 1L)
  }
  cat("OK\n")

  cat("event lifecycle preserves identity and recovery status: ")
  event <- cops_notify_event("SSH_UNREACHABLE", "SSH", "HIGH", "OPEN", "node unavailable", hostname = "node01")
  stored <- cops_notify_store_event(event, con)
  updated <- cops_notify_store_event(event, con)
  stopifnot(isTRUE(updated$updated), identical(updated$event_id, stored$event_id),
    updated$category == "SSH", updated$occurrence_count == 2L)
  recovered <- cops_notify_event_recovery(event$fingerprint, "node recovered", con)
  saved <- cops_notify_store_event(recovered, con)
  stopifnot(saved$status == "RECOVERED", !saved$updated,
    is.null(cops_notify_event_exists(event$fingerprint, con)),
    isTRUE(cops_notify_store_event(recovered, con)$updated))
  reopened <- cops_notify_store_event(event, con)
  stopifnot(!identical(reopened$event_id, stored$event_id), !reopened$updated)
  cat("OK\n")

  cat("read-only connection and executable discovery: ")
  read_con <- cops_notify_db(read_only = TRUE)
  stopifnot("outbox" %in% DBI::dbListTables(read_con),
    fails(DBI::dbExecute(read_con, "DELETE FROM outbox")))
  DBI::dbDisconnect(read_con)
  stopifnot(cops_command_exists("Rscript"), !cops_command_exists("cops-missing-executable"),
    !cops_command_exists(root), !cops_command_exists(NA_character_))
  cat("OK\n")
}
main()
cat("notification delivery tests: OK\n")
