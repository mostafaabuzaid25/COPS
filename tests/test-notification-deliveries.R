# tests/test-notification-deliveries.R — paginated outbox audit query checks

suppressPackageStartupMessages({
  library(shiny)
  source("R/site.R")
  source("R/utils.R")
  source("R/notification_config.R")
  source("R/notification_time.R")
  source("R/notification_store.R")
})

fail <- function(message) stop(message, call. = FALSE)
Sys.setenv(TZ = "UTC")

# --- fixture DB: 130 outbox rows across statuses/templates -----------------
db_path <- tempfile("cops-notify-deliveries-", fileext = ".sqlite")
cops_notification_db_path <- function() db_path
con <- DBI::dbConnect(RSQLite::SQLite(), db_path)
cops_notify_init_db(con)
DBI::dbDisconnect(con)

con <- cops_notify_db()
templates <- c("slurm_alert", "rule_batch", "test_email", "daily_digest")
statuses <- c("PENDING", "RETRY", "SENDING", "SENT", "FAILED", "SUPPRESSED")
now <- Sys.time()
rows <- data.frame(
  message_id = sprintf("MSG%03d", seq_len(130)),
  recipient = sprintf("user%03d@case.edu", seq_len(130)),
  subject = sprintf("[COPS] subject %03d CPU %s", seq_len(130),
                    ifelse(seq_len(130) %% 9 == 0, "100%", "load")),
  template = rep(templates, length.out = 130),
  status = rep(statuses, length.out = 130),
  event_id = ifelse(seq_len(130) %% 3 == 0, sprintf("EV%03d", seq_len(130)), ""),
  created_at = vapply(seq_len(130), function(i) {
    # rows 1-10 within last hour, 11-60 ~2 days ago, 61-130 ~10 days ago
    secs <- if (i <= 10) i * 60 else if (i <= 60) 86400 + i * 60 else 864000 + i
    cops_notify_timestamp(now - secs)
  }, character(1)),
  attempt_count = 1L,
  error_summary = "sample error",
  stringsAsFactors = FALSE)
for (i in seq_len(nrow(rows))) {
  r <- rows[i, ]
  DBI::dbExecute(con,
    "INSERT INTO outbox (message_id, recipient, subject, template, status,
       event_id, created_at, attempt_count, error_summary, body_text)
     VALUES (?,?,?,?,?,?,?,?,?,?)",
    params = list(r$message_id, r$recipient, r$subject, r$template, r$status,
                  r$event_id, r$created_at, r$attempt_count, r$error_summary,
                  "body"))
}

# --- total counts ----------------------------------------------------------
page1 <- cops_notify_outbox_page(list(), 25, 0, con)
if (page1$total != 130L || nrow(page1$rows) != 25L) fail("unfiltered page 1 wrong")
# Ordering is created_at DESC: row MSG001 is the newest.
if (!identical(page1$rows$message_id[1], "MSG001")) fail("page not ordered by created_at desc")

# --- page 2 offset ---------------------------------------------------------
page2 <- cops_notify_outbox_page(list(), 25, 25, con)
if (nrow(page2$rows) != 25L || identical(page2$rows$message_id[1], "MSG001"))
  fail("page 2 offset incorrect")
if (any(page2$rows$message_id %in% page1$rows$message_id)) fail("pages overlap")

# --- status filter ---------------------------------------------------------
sent <- cops_notify_outbox_page(list(status = "SENT"), 200, 0, con)
if (sent$total != 22L || any(sent$rows$status != "SENT")) fail("status filter wrong")

# --- template filter -------------------------------------------------------
slurm <- cops_notify_outbox_page(list(template = "slurm_alert"), 200, 0, con)
if (slurm$total != 33L || any(slurm$rows$template != "slurm_alert"))
  fail("template filter wrong")

# --- search: recipient -----------------------------------------------------
recip <- cops_notify_outbox_page(list(search = "user007@"), 50, 0, con)
if (recip$total != 1L || recip$rows$recipient[1] != "user007@case.edu")
  fail("recipient search wrong")

# --- search: subject -------------------------------------------------------
subj <- cops_notify_outbox_page(list(search = "subject 042"), 50, 0, con)
if (subj$total != 1L || !grepl("subject 042", subj$rows$subject[1], fixed = TRUE))
  fail("subject search wrong")

# --- search: literal % must not act as a wildcard ---------------------------
pct_rows <- cops_notify_outbox_page(list(search = "100%"), 200, 0, con)
# only subjects containing literal "100%" (i %% 9 == 0 -> i = 9..126 => 14 rows)
if (pct_rows$total != 14L || any(!grepl("100%", pct_rows$rows$subject, fixed = TRUE)))
  fail("percent search is not literal")
# bare "%" escaped finds only the 14 literal-"100%" subjects; unescaped it
# would match all 130 rows.
esc <- cops_notify_outbox_page(list(search = "%"), 200, 0, con)
if (esc$total != 14L) fail("bare % must be escaped, not a wildcard")
esc2 <- cops_notify_outbox_page(list(search = "subject_"), 200, 0, con)
if (esc2$total != 0L) fail("underscore must be escaped, not a wildcard")

# --- date preset boundaries -------------------------------------------------
day <- cops_notify_outbox_page(list(range = "24h"), 200, 0, con)
if (day$total != 10L) fail("24h preset boundary wrong")
week <- cops_notify_outbox_page(list(range = "7d"), 200, 0, con)
if (week$total != 60L) fail("7d preset boundary wrong")
allr <- cops_notify_outbox_page(list(range = "all"), 200, 0, con)
if (allr$total != 130L) fail("all preset wrong")
bad_range <- tryCatch({ cops_notify_outbox_page(list(range = "bogus"), 10, 0, con); FALSE },
                      error = function(e) TRUE)
if (!bad_range) fail("unsupported date preset must error")

# --- combined filters -------------------------------------------------------
combo <- cops_notify_outbox_page(
  list(status = "FAILED", template = "rule_batch", range = "30d"), 200, 0, con)
if (any(combo$rows$status != "FAILED") || any(combo$rows$template != "rule_batch"))
  fail("combined filters wrong")
exp_combo <- sum(rows$status == "FAILED" & rows$template == "rule_batch")
if (combo$total != exp_combo) fail("combined filter count wrong")

# --- detail + retry helpers -------------------------------------------------
info <- cops_notify_outbox_message("MSG001", con)
if (is.null(info$row) || info$row$message_id != "MSG001") fail("message detail lookup failed")
ret <- cops_notify_outbox_retry("MSG001", con)
if (ret) fail("retry must only apply to FAILED messages")
failed_id <- rows$message_id[rows$status == "FAILED"][1]
DBI::dbExecute(con, "UPDATE outbox SET next_attempt_at = ? WHERE message_id = ?",
               params = list("2099-01-01T00:00:00+0000", failed_id))
if (!cops_notify_outbox_retry(failed_id, con)) fail("FAILED retry failed")
chk <- DBI::dbGetQuery(con, "SELECT status, attempt_count FROM outbox WHERE message_id = ?",
                       params = list(failed_id))
if (!identical(chk$status, "RETRY") || chk$attempt_count != 0L)
  fail("retry semantics do not match bin/cops-notify retry")
tpls <- cops_notify_outbox_templates(con)
if (!all(templates %in% tpls)) fail("distinct template list incomplete")
ev <- cops_notify_event_lookup(rows$event_id[nzchar(rows$event_id)][1], con)
if (!is.null(ev)) fail("event lookup should return NULL for unknown id")

DBI::dbDisconnect(con)
unlink(db_path)
cat("notification deliveries paging tests: OK\n")
