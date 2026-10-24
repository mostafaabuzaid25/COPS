#!/usr/bin/env Rscript
# tests/test-user-registry.R — canonical user registry, identity
# resolution, reputation credit ledger, incident lifecycle. Temp DBs,
# synthetic identities, no live lookups.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "user_store.R"))) repo <- getwd()

tmp <- tempfile("cops-ureg-"); dir.create(tmp)
Sys.setenv(COPS_LIB_DIR = tmp,
           COPS_USERS_DB = file.path(tmp, "users.sqlite"),
           COPS_WORKLOAD_DB = file.path(tmp, "workload.sqlite"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_ENV = "development")

for (f in c("utils.R", "site.R", "auth.R", "auth_identity.R",
            "workload_store.R",
            "user_store.R", "reputation.R", "user_identity.R"))
  source(file.path(repo, "R", f))

expect <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)
expect_equal <- function(a, b, msg)
  if (!identical(a, b))
    stop(msg, ": got ", deparse(a), ", expected ", deparse(b),
         call. = FALSE)

# --- canonical id: stable, realm-scoped, lowercase network id ---------------
id1 <- cops_canonical_user_id("ABC123", "site-a")
id2 <- cops_canonical_user_id("abc123", "site-a")
id3 <- cops_canonical_user_id("abc123", "site-b")
expect_equal(id1, id2, "canonical id is case-insensitive on network id")
expect(id1 != id3, "different realms must not merge canonical users")
expect(grepl("^usr-[0-9a-f]{20}$", id1), "canonical id shape")
expect(is.null(cops_canonical_user_id("")), "empty network id rejected")

# --- NSS normalization never guesses email ----------------------------------
rec <- cops_user_identity_normalize(
  list(username = "jsmith", uid = 4001, gid = 4001, gecos = "Smith,Jane,Lab",
       display_name = "Jane Smith", primary_group = "research",
       groups = c("research", "ga")),
  source = "agent_nss", node = "login1", cluster = "pioneer")
expect_equal(rec$network_id, "jsmith", "normalized network id")
expect(is.null(rec$email), "NSS record carries no email — never guessed")
expect(!isTRUE(rec$email_verified), "email starts unverified")

# --- upsert + profile round-trip ---------------------------------------------
cuid <- cops_user_upsert(rec)
expect_equal(cuid, cops_canonical_user_id("jsmith"), "upsert returns cuid")
u <- cops_user_get(canonical_user_id = cuid)
expect_equal(u$network_id, "jsmith", "stored network id")
expect_equal(as.integer(u$reputation_credit), 100L, "initial credit = 100")
expect_equal(as.integer(u$email_verified), 0L, "email unverified after sync")

# A later sync carrying no email must not clobber a verified email.
cops_user_set_email(cuid, "jsmith@example.edu", TRUE, "admin")
cops_user_upsert(rec)
u <- cops_user_get(canonical_user_id = cuid)
expect_equal(u$email, "jsmith@example.edu",
             "verified email survives directory resync")
expect_equal(as.integer(u$email_verified), 1L, "verified flag survives")

# --- realm change must not duplicate the same network_id ---------------------
# Rows written under a different realm hash to a different canonical id;
# re-sync must update that row (keeping its stored cuid, which incidents
# and identity links reference) rather than INSERT a second row and die
# on UNIQUE(network_id).
rec2 <- cops_user_identity_normalize(
  list(username = "kwang", uid = 5002, gid = 5002,
       primary_group = "research", groups = c("research")),
  source = "agent_nss", node = "login1", cluster = "pioneer")
old_cuid <- cops_canonical_user_id("kwang", "legacy-realm-xyz")
expect(old_cuid != cops_canonical_user_id("kwang"),
       "fixture realms must produce different cuids")
con <- cops_users_db()
DBI::dbExecute(con, paste0(
  "INSERT INTO users (canonical_user_id, network_id, display_name, ",
  "sync_status, created_at, updated_at) VALUES (?,?,?,?,?,?)"),
  list(old_cuid, "kwang", "K. Wang", "ok",
       cops_users_now(), cops_users_now()))
DBI::dbDisconnect(con)
cuid2 <- cops_user_upsert(rec2)
expect_equal(cuid2, old_cuid,
             "upsert under new realm binds to the stored cuid")
u2 <- cops_user_get(canonical_user_id = old_cuid)
expect_equal(as.integer(u2$uid), 5002L, "realm-migrated row updated in place")
expect_equal(u2$display_name, "K. Wang", "existing display_name kept")
n2 <- DBI::dbGetQuery(cops_users_db(),
  "SELECT COUNT(*) n FROM users WHERE lower(network_id)='kwang'")$n
expect_equal(n2, 1L, "no duplicate row for the same network_id")

# --- credit engine ------------------------------------------------------------
expect_equal(cops_credit_balance(cuid), 100L, "balance reads 100")
expect_equal(cops_reputation_category(100), "Good Standing", "category 100")
expect_equal(cops_reputation_category(89), "Advisory", "category 89")
expect_equal(cops_reputation_category(50), "Needs Guidance", "category 50")
expect_equal(cops_reputation_category(49), "Administrative Review",
             "category 49")

expect_equal(cops_credit_deduction_for("INFO"), 0L, "INFO deducts 0")
expect_equal(cops_credit_deduction_for("WARNING"), 2L, "WARNING deducts 2")
expect_equal(cops_credit_deduction_for("HIGH"), 6L, "HIGH deducts 6")
expect_equal(cops_credit_deduction_for("CRITICAL"), 12L, "CRITICAL 12")
expect_equal(cops_credit_deduction_for("HIGH", override = 99), 25L,
             "override clamped to per-incident cap")

# Deduction is atomic and clamped at zero.
u2 <- cops_user_upsert(list(network_id = "lowbal", display_name = "Low"))
cops_credit_apply(u2, "adjust", -95, actor = "test", reason = "setup",
                  dedupe_key = "setup|lowbal")
expect_equal(cops_credit_balance(u2), 5L, "adjust moves balance")
txn <- cops_credit_apply(u2, "deduct", -12, incident_id = "INC-X",
                         actor = "reviewer", reason = "confirmed",
                         dedupe_key = "deduct|INC-X")
expect_equal(txn$credit_before, 5L, "txn before snapshot")
expect_equal(txn$credit_after, 0L, "balance clamps at 0")

# Idempotency: same dedupe key never deducts twice.
dup <- cops_credit_apply(u2, "deduct", -12, incident_id = "INC-X",
                         actor = "reviewer", dedupe_key = "deduct|INC-X")
expect(cops_txn_failed(dup) && identical(cops_txn_reason(dup), "duplicate"),
       "dedupe_key blocks double deduction")
expect_equal(cops_credit_balance(u2), 0L, "balance unchanged on duplicate")

# Reversal restores via an explicit compensating txn — history preserved.
cops_user_upsert(list(network_id = "revu", display_name = "Rev"))
u3 <- cops_canonical_user_id("revu")
t1 <- cops_credit_apply(u3, "deduct", -6, incident_id = "INC-R",
                        actor = "rev", dedupe_key = "deduct|INC-R")
expect_equal(cops_credit_balance(u3), 94L, "deduction applied")
t2 <- cops_credit_reverse(u3, "INC-R", actor = "rev",
                          reason = "overturned")
expect_equal(t2$points, 6L, "reversal credits the original deduction")
expect_equal(cops_credit_balance(u3), 100L, "balance restored")
hist <- cops_credit_history(u3)
expect_equal(nrow(hist), 2L, "deduction + reversal both in ledger")

# Reset: exact previous and new balance recorded, requires nothing else.
u4 <- cops_canonical_user_id("resetu"); cops_user_upsert(
  list(network_id = "resetu"))
cops_credit_apply(u4, "deduct", -20, actor = "rev",
                  dedupe_key = "setup|resetu")
rt <- cops_credit_reset(u4, target = 100, actor = "admin",
                        reason = "new semester", ref = "CASE-1")
expect_equal(rt$credit_before, 80L, "reset records previous balance")
expect_equal(rt$credit_after, 100L, "reset records new balance")
expect_equal(cops_credit_balance(u4), 100L, "reset applied")

# --- incidents ----------------------------------------------------------------
finding <- list(finding_id = "FIND-1", policy_id = "login_cpu",
                policy_name = "Login CPU Guard", policy_type = "cpu",
                severity = "HIGH", node = "login1", cluster = "pioneer",
                user = "jsmith", measured_value = "310%",
                threshold = "200%", duration = "2h",
                title = "CPU policy violation on login1",
                evidence = list(comm = "python3"))
inc <- cops_incident_from_finding(finding, cuid)
expect(grepl("^INC-", inc$incident_id), "incident id minted")
expect_equal(inc$status, "pending", "new incident is pending review")
expect_equal(inc$severity, "HIGH", "incident severity carried")
# Repeated telemetry for the same finding deduplicates.
inc2 <- cops_incident_from_finding(finding, cuid)
expect_equal(inc2$incident_id, inc$incident_id,
             "same finding maps to the same incident")
incs <- cops_incident_list(cuid)
expect_equal(nrow(incs), 1L, "one incident stored")

# --- local lookup via stubbed getent/id (mock NSS) ----------------------------
.real_run <- cops_safe_process_run
cops_safe_process_run <- function(cmd, args, timeout = 10, ...) {
  if (identical(args, c("passwd", "fakeu1")))
    return(list(status = 0L, stdout = "fakeu1:x:5001:5001:Fake User:/home/fakeu1:/bin/bash\n", stderr = ""))
  if (identical(args, c("-nG", "fakeu1")))
    return(list(status = 0L, stdout = "research ga\n", stderr = ""))
  if (identical(args, c("-gn", "fakeu1")))
    return(list(status = 0L, stdout = "research\n", stderr = ""))
  list(status = 2L, stdout = "", stderr = "not found")
}
lk <- cops_user_lookup_local("fakeu1")
expect_equal(lk$network_id, "fakeu1", "local lookup resolves username")
expect_equal(lk$uid, 5001L, "local lookup resolves uid")
expect(is.null(lk$email), "local lookup never guesses email")
bad <- cops_user_lookup_local("no;such")
expect(cops_lookup_failed(bad) &&
         identical(cops_lookup_error(bad), "invalid_username"),
       "unsafe username rejected before getent")
missing <- cops_user_lookup_local("ghostuser")
expect(cops_lookup_failed(missing), "missing user fails")
cops_safe_process_run <- .real_run

# --- agent lookup via injected fetch_fn (mock agent API) ----------------------
fake_agent <- function(asset, path) {
  expect(grepl("user-lookup\\?username=abc123", path),
         "agent endpoint path carries encoded username")
  list(ok = TRUE, data = list(
    status = "ok",
    user = list(username = "abc123", uid = 7001, gid = 7001,
                gecos = "Agent User,,,", display_name = "Agent User",
                primary_group = "research",
                groups = c("research", "wheel"))))
}
ag <- cops_user_lookup_agent(list(hostname = "login1"), "abc123",
                             fetch_fn = fake_agent)
expect_equal(ag$network_id, "abc123", "agent lookup resolves username")
expect_equal(ag$primary_group, "research", "agent lookup resolves group")
nf <- cops_user_lookup_agent(list(hostname = "login1"), "ghost",
  fetch_fn = function(a, p) list(ok = TRUE, data = list(status = "not_found")))
expect(cops_lookup_failed(nf) &&
         identical(cops_lookup_error(nf), "not_found"),
       "agent not_found propagates")
unreach <- cops_user_lookup_agent(list(hostname = "login1"), "abc123",
  fetch_fn = function(a, p) list(error_code = "backend_unreachable"))
expect(cops_lookup_failed(unreach) &&
         identical(cops_lookup_error(unreach), "backend_unreachable"),
       "agent unreachable propagates")

# --- sync end-to-end into registry ----------------------------------------------
sync <- cops_user_sync("abc123", asset = list(hostname = "login1"),
                       fetch_fn = fake_agent, actor = "tester")
expect(isTRUE(sync$ok), "sync succeeds through mock agent")
u5 <- cops_user_get(network_id = "abc123")
expect(!is.null(u5), "synced user persisted")
expect_equal(u5$directory_source, "agent_nss", "source recorded")

cat("user registry tests: OK\n")
