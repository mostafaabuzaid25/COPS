#!/usr/bin/env Rscript
# tests/test-ledger-concurrency.R — race/idempotency hardening for the
# reputation ledger and incident lifecycle. Forked writers exercise the
# SQLite IMMEDIATE-transaction path; sequential checks cover the
# select-then-insert and transition guards added for cross-process races.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "user_store.R"))) repo <- getwd()

tmp <- tempfile("cops-ledger-"); dir.create(tmp)
db <- file.path(tmp, "users.sqlite")
Sys.setenv(COPS_LIB_DIR = tmp, COPS_USERS_DB = db,
           COPS_WORKLOAD_DB = file.path(tmp, "workload.sqlite"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_ENV = "development")

for (f in c("utils.R", "site.R", "auth.R", "auth_identity.R",
            "workload_store.R",
            "user_store.R", "reputation.R", "user_identity.R"))
  source(file.path(repo, "R", f))

# This suite asserts real deductions — pin enforced mode (site.yml
# ships observe_only for rollout).
if (exists("COPS_SITE"))
  COPS_SITE$reputation$mode <- "enforced"

expect <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)
expect_equal <- function(a, b, msg)
  if (!identical(a, b))
    stop(msg, ": got ", deparse(a), ", expected ", deparse(b),
         call. = FALSE)

mkuser <- function(nid) cops_user_upsert(list(network_id = nid,
                                              display_name = nid))

# --- 1. Forked writers: same incident, one deduction wins --------------------
cuid <- mkuser("race1")
fnd <- list(finding_id = "F-RACE-1", policy_id = "user_cpu",
            policy_type = "cpu", severity = "HIGH", node = "n1",
            title = "cpu", evidence_json = "{}")
inc <- cops_incident_from_finding(fnd, cuid)

jobs <- lapply(1:4, function(i) parallel::mcparallel(
  cops_credit_deduct_incident(inc, actor = paste0("w", i))))
res <- lapply(jobs, parallel::mccollect, wait = TRUE)
res <- unlist(res, recursive = FALSE)
ok_n <- sum(vapply(res, function(x) is.list(x) &&
                     !cops_txn_failed(x), logical(1)))
dup_n <- sum(vapply(res, function(x) cops_txn_failed(x) &&
                      cops_txn_reason(x) == "duplicate", logical(1)))
expect_equal(ok_n, 1L, "exactly one deduction commits across forked writers")
expect_equal(ok_n + dup_n, 4L,
             "losers report duplicate, not a database error")
expect_equal(cops_credit_balance(cuid), 94L,
             "balance deducted exactly once (100 - 6)")
ledger <- cops_credit_history(cuid)
expect_equal(nrow(ledger), 1L, "exactly one ledger row for one incident")
expect_equal(ledger$credit_before[1], 100L, "ledger before = 100")
expect_equal(ledger$credit_after[1], 94L, "ledger after = 94")

# --- 2. Forked writers: distinct incidents, all deductions land --------------
cuid2 <- mkuser("race2")
fnds <- lapply(1:4, function(i)
  list(finding_id = paste0("F-RACE2-", i), policy_id = "user_cpu",
       policy_type = "cpu", severity = "WARNING", node = "n1",
       title = "cpu", evidence_json = "{}"))
incs <- lapply(fnds, cops_incident_from_finding, canonical_user_id = cuid2)
jobs2 <- lapply(incs, function(x) parallel::mcparallel(
  cops_credit_deduct_incident(x, actor = "w")))
res2 <- unlist(lapply(jobs2, parallel::mccollect, wait = TRUE),
               recursive = FALSE)
expect(all(vapply(res2, function(x) is.list(x) &&
                    !cops_txn_failed(x), logical(1))),
       "all four distinct-incident deductions commit")
expect_equal(cops_credit_balance(cuid2), 92L,
             "balance = 100 - 4*2 under concurrent distinct incidents")
expect_equal(nrow(cops_credit_history(cuid2)), 4L, "four ledger rows")
expect(all(vapply(seq_len(4), function(i)
  cops_credit_history(cuid2)$credit_after[i] ==
    cops_credit_history(cuid2)$credit_before[i] - 2L, logical(1))),
  "every ledger row is internally consistent (after = before - 2)")

# --- 3. Absolute reset: delta resolved inside the transaction ----------------
cuid3 <- mkuser("race3")
r <- cops_credit_reset(cuid3, target = 55L, actor = "admin",
                       reason = "test reset")
expect(!cops_txn_failed(r), "reset commits")
expect_equal(r$credit_before, 100L, "reset ledger before = 100")
expect_equal(r$credit_after, 55L, "reset lands exactly on target")
expect_equal(r$points, -45L, "reset points = actual applied delta")
expect_equal(cops_credit_balance(cuid3), 55L, "stored balance = target")

# --- 4. Incident dedupe under repeated registration --------------------------
fnd_dup <- list(finding_id = "F-DUP-1", policy_id = "p", severity = "INFO",
                node = "n9", title = "x", evidence_json = "{}")
a <- cops_incident_from_finding(fnd_dup, cuid3)
b <- cops_incident_from_finding(fnd_dup, cuid3)
expect_equal(a$incident_id, b$incident_id,
             "repeated finding registration returns the same incident")

# --- 5. Conditional transitions block double finalize ------------------------
cops_incident_set_status(a$incident_id, "pending")
expect(cops_user_incident_transition(a$incident_id, "pending", "confirmed"),
       "first pending->confirmed claim wins")
expect(!cops_user_incident_transition(a$incident_id, "pending", "confirmed"),
       "second pending->confirmed claim loses")
expect(cops_user_incident_transition(a$incident_id, "confirmed", "overturned"),
       "confirmed->overturned claim wins")
expect(!cops_user_incident_transition(a$incident_id, "confirmed", "overturned"),
       "double overturn claim loses")
expect(!cops_user_incident_transition(a$incident_id,
                                 c("pending", "confirmed"), "resolved"),
       "finalized incident cannot be resolved")

# --- 6. Unreadable balance is never silently defaulted -----------------------
expect(is.null(cops_credit_balance("usr-does-not-exist")),
       "missing user has no balance — callers must not substitute 100")
fake <- list(canonical_user_id = "usr-x", network_id = "x",
             reputation_credit = NA_integer_)
expect(is.na(suppressWarnings(as.integer(fake$reputation_credit))),
       "NA balance propagates — warning data must fail closed")
if (exists("cops_user_warning_data", mode = "function"))
  expect(is.null(cops_user_warning_data(fake)),
         "warning data contract fails closed on unreadable balance")

cat("ledger concurrency tests: OK\n")
