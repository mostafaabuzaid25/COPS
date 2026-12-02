#!/usr/bin/env Rscript
# tests/test-directory-lifecycle.R — CWRU LDAP adapter (mocked transport),
# full incident lifecycle, and config-driven scoring with multipliers.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "user_store.R"))) repo <- getwd()

tmp <- tempfile("cops-dl-"); dir.create(tmp)
db <- file.path(tmp, "users.sqlite")
sendmail_stub <- file.path(tmp, "sendmail-stub.sh")
writeLines(c("#!/bin/sh", "cat > /dev/null", "exit 0"), sendmail_stub)
Sys.chmod(sendmail_stub, "0755")
Sys.setenv(COPS_LIB_DIR = tmp, COPS_USERS_DB = db,
           COPS_WORKLOAD_DB = file.path(tmp, "workload.sqlite"),
           COPS_NOTIFY_DB = file.path(tmp, "notifications.sqlite"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_SENDMAIL_PATH = sendmail_stub,
           COPS_NOTIFICATIONS_CONFIG = "",
           COPS_ENV = "test")

for (f in c("utils.R", "site.R", "auth.R", "auth_identity.R",
            "auth/permissions.R", "auth_config.R",
            "notification_config.R", "notification_time.R",
            "notification_store.R", "notification_templates.R",
            "zzz_brand_email.R", "mail_discovery.R", "auth_email.R",
            "notification_delivery.R",
            "workload_store.R", "user_store.R", "reputation.R",
            "directory_ldap.R", "user_identity.R",
            "user_warning_templates.R", "user_warning_engine.R",
            "services/user_service.R", "api/routes_users.R"))
  source(file.path(repo, "R", f))

# Capability seam — admin1 holds the wildcard, everyone else is a plain
# user (so self-appeal is allowed for owners and denied for strangers).
cops_user_capabilities <- function(u)
  if (identical(u, "admin1")) "*" else character(0)

expect <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)
expect_equal <- function(a, b, msg)
  if (!identical(a, b))
    stop(msg, ": got ", deparse(a), ", expected ", deparse(b),
         call. = FALSE)
ok <- function(msg) cat("[ok]", msg, "\n")

# Test LDAP config injected into the site cache (test env, no site.yml dep).
assign("COPS_SITE", modifyList(COPS_SITE %||% list(), list(
  directory = list(enabled = TRUE, provider = "cwru_ldap",
                   host = "ldap.case.edu", port = 636, tls = "ldaps",
                   base_dn = "ou=People,o=cwru.edu,o=isp",
                   cache_ttl_seconds = 3600, timeout_seconds = 5,
                   allowed_attributes = c("uid", "cn", "displayName",
                     "mail", "title", "department", "ou")))),
  envir = .GlobalEnv)

LDIF <- paste(c(
  "dn: uid=zzz9,ou=People,o=cwru.edu,o=isp",
  "uid: zzz9",
  "cn: Test Person",
  "displayName: Test Person",
  "mail: zzz9@case.edu",
  "title: Graduate Student",
  "ou: EECS",
  "", ""), collapse = "\n")

ldap_ok <- function(args, stdin, to) list(status = 0L, stdout = LDIF,
                                          stderr = "")
# Web directory stub — tests must never hit the live people-directory
# site; a failed GET short-circuits the fill exactly like an outage.
web_off <- function(u, t) list(status = 1L, stdout = "", stderr = "off")
ldap_down <- function(args, stdin, to) list(status = 1L, stdout = "",
  stderr = "Can't contact LDAP server")
ldap_empty <- function(args, stdin, to) list(status = 0L, stdout = "",
                                             stderr = "")
ldap_assert_pw <- function(args, stdin, to) {
  expect(!any(grepl("M0102", args)), "password must never hit argv")
  expect(is.null(stdin), "anonymous bind sends no stdin")
  ldap_ok(args, stdin, to)
}

# --- 1. LDAP lookup contract ------------------------------------------------
rec <- cops_directory_lookup("zzz9", run_fn = ldap_ok)
expect(!cops_lookup_failed(rec), "directory lookup succeeds")
expect_equal(rec$network_id, "zzz9", "uid carried")
expect_equal(rec$email, "zzz9@case.edu", "mail carried")
expect(isTRUE(rec$email_verified), "directory mail is verified")
expect_equal(rec$email_source, "cwru_ldap", "email provenance")
expect_equal(rec$title, "Graduate Student", "title carried")
expect_equal(rec$department, "EECS", "ou falls back to department")
expect(grepl("uid=zzz9", rec$ldap_dn), "dn provenance recorded")
ok("directory lookup returns verified profile attributes")

expect_equal(cops_lookup_error(
  cops_directory_lookup("nobody9", run_fn = ldap_empty,
                        web_fn = web_off)),
  "not_found", "empty result -> not_found")
expect_equal(cops_lookup_error(
  cops_directory_lookup("zzz9", run_fn = ldap_down,
                        web_fn = web_off)),
  "directory_unreachable", "contact failure -> unreachable")
expect_equal(cops_lookup_error(
  cops_directory_lookup("bad*)(uid=x")),
  "invalid_username", "injection-style input rejected pre-filter")
rec_pw <- cops_directory_lookup("zzz9", run_fn = ldap_assert_pw)
expect(!cops_lookup_failed(rec_pw), "anonymous path works without creds")
ok("missing/outage/injection/no-cred paths all behave")

# --- 2. Filter escaping ----------------------------------------------------
expect_equal(cops_ldap_escape("a*b"), "a\\2ab", "star escaped")
expect_equal(cops_ldap_escape("a(b)"), "a\\28b\\29", "parens escaped")
expect_equal(cops_ldap_escape("a\\b"), "a\\5cb", "backslash escaped")
ok("RFC4515 escaping")

# --- 2b. URI derivation + tls=starttls upgrades ldap:// in flight ------
st_args <- NULL
assign("COPS_SITE", modifyList(COPS_SITE, list(directory = modifyList(
  COPS_SITE$directory, list(tls = "starttls", port = 389L)))),
  envir = .GlobalEnv)
cops_ldap_search("(uid=zzz9)", c("uid", "mail"),
                 run_fn = function(a, s, t) { st_args <<- a
                                             ldap_ok(a, s, t) })
expect(any(st_args == "-ZZ"), "tls=starttls adds the -ZZ flag")
expect(any(st_args == "ldap://ldap.case.edu:389"),
       "starttls keeps the ldap:// URI scheme")
expect(identical(cops_directory_cfg()$uri, "ldap://ldap.case.edu:389"),
       "cfg uri derives ldap:// under starttls")
assign("COPS_SITE", modifyList(COPS_SITE, list(directory = modifyList(
  COPS_SITE$directory, list(tls = "ldaps", port = 636L)))),
  envir = .GlobalEnv)
expect(identical(cops_directory_cfg()$uri,
                 "ldaps://ldap.case.edu:636"),
       "cfg uri derives ldaps:// under tls=ldaps")
ok("uri derivation + starttls flag")

# --- 3. Sync merge: unix identity + directory provenance --------------------
cops_users_init()
fake_agent <- list(username = "zzz9", uid = 4242, gid = 4242,
                   gecos = "Test Person", display_name = "Test Person",
                   primary_group = "zzz9", groups = c("zzz9", "eecs"))
res <- cops_user_sync("zzz9",
  asset = list(hostname = "hpc5", cluster = "markov"),
  fetch_fn = function(a, p) list(ok = TRUE,
    data = list(status = "ok", user = fake_agent)),
  ldap_fn = ldap_ok, web_fn = web_off, actor = "test")
expect(isTRUE(res$ok), "merged sync succeeds")
u <- res$user
expect_equal(as.integer(u$uid), 4242L, "unix uid from agent")
expect_equal(u$email, "zzz9@case.edu", "mail enriched from LDAP")
expect(grepl("agent_nss", u$directory_source, fixed = TRUE) &&
       grepl("cwru_ldap", u$directory_source, fixed = TRUE),
       "dual provenance recorded")
con <- cops_users_db()
srcs <- DBI::dbGetQuery(con, paste0(
  "SELECT DISTINCT source FROM user_identities ",
  "WHERE canonical_user_id = ?"), list(u$canonical_user_id))$source
DBI::dbDisconnect(con)
expect(all(c("agent_nss", "cwru_ldap") %in% srcs),
       "per-source provenance rows written")
ok("agent unix identity + LDAP attributes merge with distinct provenance")

# --- 4. Agent down, LDAP up → directory-only profile ------------------------
res2 <- cops_user_sync("zzz10",
  asset = list(hostname = "hpc5"),
  fetch_fn = function(a, p) list(error_code = "http_404"),
  web_fn = web_off,
  ldap_fn = function(a, s, t) list(status = 0L, stdout = gsub(
    "zzz9", "zzz10", LDIF), stderr = ""), actor = "test")
expect(isTRUE(res2$ok), "directory-only profile resolves")
expect_equal(res2$user$directory_source, "cwru_ldap",
             "directory-only provenance")
expect(is.na(suppressWarnings(as.integer(res2$user$uid))),
       "no fabricated uid")
ok("LDAP-only profile when the node agent cannot answer")

# --- 4b. Node-side LDAP via the agent API is preferred when it answers ------
# A genuine directory-lookup payload (source = node_ldap) is used without
# consulting the management-host ldapsearch; any other record shape or an
# unreachable agent falls back to the local runner.
node_dir <- list(ok = TRUE, data = list(
  status = "ok", source = "node_ldap",
  user = list(username = "zzz11", display_name = "Node Person",
              email = "zzz11@case.edu", title = "Graduate Student",
              department = "EECS",
              ldap_dn = "uid=zzz11,ou=People,o=cwru.edu,o=isp")))
local_ran <- FALSE
agent_path <- ""
res3 <- cops_user_sync("zzz11",
  asset = list(hostname = "hpc5"),
  fetch_fn = function(a, p) {
    if (grepl("directory-lookup", p)) {
      agent_path <<- p
      return(node_dir)
    }
    list(ok = TRUE, data = list(status = "ok",
      user = list(username = "zzz11", uid = 5555, gid = 5555,
                  primary_group = "zzz11", groups = "zzz11")))
  },
  ldap_fn = function(a, s, t) { local_ran <<- TRUE; ldap_ok(a, s, t) },
  web_fn = web_off,
  actor = "test")
expect(isTRUE(res3$ok), "node-ldap sync succeeds")
expect_equal(res3$user$email, "zzz11@case.edu",
             "email came from the node-side directory search")
expect_equal(res3$user$title, "Graduate Student",
             "title came from the node-side directory search")
expect(!local_ran, "management-host ldapsearch not needed")
# Under tls=ldaps the node must receive the LDAPS URI — the cfg used to
# re-derive it from nonexistent keys and always sent ldap://...:636.
expect(grepl("uri=ldaps%3A%2F%2Fldap.case.edu%3A636", agent_path,
             fixed = TRUE),
       sprintf("agent path carries the ldaps URI (got: %s)", agent_path))
expect(grepl("base=ou%3DPeople%2Co%3Dcwru.edu%2Co%3Disp", agent_path,
             fixed = TRUE),
       "agent path carries the People base DN")

# A response that is not a node_ldap record (e.g. an NSS-shaped payload
# on the wrong route) must fall back to the local ldapsearch.
res4 <- cops_user_sync("zzz12",
  asset = list(hostname = "hpc5"),
  fetch_fn = function(a, p) {
    if (grepl("directory-lookup", p))
      return(list(ok = TRUE, data = list(status = "ok",
        user = list(username = "zzz12", uid = 6666))))
    list(ok = TRUE, data = list(status = "ok",
      user = list(username = "zzz12", uid = 6666, gid = 6666,
                  primary_group = "zzz12", groups = "zzz12")))
  },
  web_fn = web_off,
  ldap_fn = function(a, s, t) list(status = 0L, stdout = gsub(
    "zzz9", "zzz12", LDIF), stderr = ""), actor = "test")
expect(isTRUE(res4$ok), "fallback sync succeeds")
expect_equal(res4$user$email, "zzz12@case.edu",
             "NSS-shaped directory response rejected, local LDAP used")
ok("node-side LDAP preferred; bad shapes fall back to local search")

# --- 5. Lifecycle: pending → under_review → confirmed → appealed → upheld ---
mkinc <- function(nid, fid) {
  cuid <- cops_user_upsert(list(network_id = nid))
  cops_incident_from_finding(
    list(finding_id = fid, policy_id = "p", policy_type = "cpu",
         severity = "WARNING", node = "n1", evidence_json = "{}"), cuid)
}
actor <- "admin1"
i1 <- mkinc("zzl1", "F-LC-1")
expect(isTRUE(cops_svc_incident_mark_review(actor, i1$incident_id)$ok),
       "pending -> under_review")
expect_equal(cops_incident_get(i1$incident_id)$status, "under_review",
             "status stored")
r <- cops_svc_incident_confirm(actor, i1$incident_id)
expect(isTRUE(r$ok), "under_review -> confirmed")
expect_equal(cops_incident_get(i1$incident_id)$status, "confirmed", "confirmed")
r <- cops_svc_incident_appeal("zzl1", i1$incident_id, "was on maintenance")
expect(isTRUE(r$ok), "owner self-appeal")
expect_equal(cops_incident_get(i1$incident_id)$status, "appealed", "appealed")
r <- cops_svc_incident_uphold(actor, i1$incident_id, "verified")
expect(isTRUE(r$ok), "appealed -> upheld")
r <- cops_svc_incident_close(actor, i1$incident_id)
expect(isTRUE(r$ok), "upheld -> closed")
ok("full lifecycle transitions work atomically")

# --- 6. Appeal guards: stranger denied, pending can't appeal ----------------
i2 <- mkinc("zzl2", "F-LC-2")
r <- cops_svc_incident_appeal("stranger", i2$incident_id, "x")
expect(!isTRUE(r$ok) || !is.null(r$error), "non-owner appeal rejected")
cops_svc_incident_confirm(actor, i2$incident_id)
r <- cops_svc_incident_appeal("stranger", i2$incident_id, "x")
expect(!isTRUE(r$ok), "stranger appeal on confirmed rejected")
r <- cops_svc_incident_dismiss(actor, i2$incident_id, "wrong attr")
expect(!isTRUE(r$ok), "confirmed incident cannot be dismissed")
ok("appeal/dismiss guards hold")

# --- 7. Scoring: severity x impact x repeat, cap at max ---------------------
expect_equal(cops_credit_deduction_for("CRITICAL"), 12L, "base critical")
expect_equal(cops_credit_deduction_for("CRITICAL",
  impact_class = "measured_degradation"), 18L, "x1.5 impact")
expect_equal(cops_credit_deduction_for("CRITICAL",
  impact_class = "confirmed_disruption", repeat_count = 5), 25L,
  "repeat x cap at 25")
expect_equal(cops_credit_deduction_for("WARNING", override = 9), 9L,
             "override wins")
expect_equal(cops_credit_deduction_for("WARNING", override = 99), 25L,
             "override capped")
ok("scoring schedule + multipliers + cap")

# --- 8. observe_only records but doesn't deduct -----------------------------
i3 <- mkinc("zzl3", "F-LC-3")
before <- cops_credit_balance(
  cops_user_get(network_id = "zzl3")$canonical_user_id)
cops_svc_incident_confirm(actor, i3$incident_id)
after <- cops_credit_balance(
  cops_user_get(network_id = "zzl3")$canonical_user_id)
expect_equal(after, before, "observe_only leaves balance untouched")
led <- cops_credit_history(
  cops_user_get(network_id = "zzl3")$canonical_user_id)
expect(any(led$kind == "observe"), "observe ledger row written")
expect(grepl("would_deduct:-2", led$ref[led$kind == "observe"][1],
             fixed = TRUE), "would-be deduction recorded for backtest")
ok("observe_only mode: balance static, hypothetical pinned to ledger")

# --- 9. Group aggregates suppress small cohorts -----------------------------
for (i in 1:6) {
  cu <- cops_user_upsert(list(network_id = paste0("grp", i)))
  cops_user_identity_link(cu, "agent_nss", cluster = "c", node = "n",
                          groups = c("biggroup"))
}
cu <- cops_user_upsert(list(network_id = "solo1"))
cops_user_identity_link(cu, "agent_nss", cluster = "c", node = "n",
                        groups = c("tinygroup"))
grp <- cops_reputation_groups()
g_big <- Filter(function(x) x$group == "biggroup", grp)[[1]]
g_tiny <- Filter(function(x) x$group == "tinygroup", grp)[[1]]
expect(!isTRUE(g_big$suppressed), "large group reported")
expect(isTRUE(g_tiny$suppressed), "small group suppressed")
expect(is.na(g_tiny$confirmed_incidents), "suppressed group hides counts")
ok("group reliability aggregates with small-sample suppression")

cat("directory + lifecycle + scoring tests: OK\n")

# --- 10. Identity safety: UIDs never merge across clusters ------------------
# Same numeric uid on two clusters must never collapse into one identity, and
# numeric uid alone is never a canonical key.
ca <- cops_user_upsert(list(network_id = "zzm1", uid = 7777))
cb <- cops_user_upsert(list(network_id = "zzm2", uid = 7777))
expect(!identical(ca, cb), "same uid, different netids -> distinct users")
cops_user_identity_link(ca, "agent_nss", cluster = "markov", node = "n1",
                        uid = 7777)
cops_user_identity_link(cb, "agent_nss", cluster = "pioneer", node = "p1",
                        uid = 7777)
expect_equal(cops_user_get(ca)$network_id, "zzm1", "no uid-driven merge")
expect_equal(cops_user_get(cb)$network_id, "zzm2", "no uid-driven merge")
ok("identical numeric uids across clusters never merge identities")

cat("directory + lifecycle + scoring tests: OK\n")
