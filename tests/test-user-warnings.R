#!/usr/bin/env Rscript
# tests/test-user-warnings.R — warning catalog, render contract, send
# gates, dedupe/cooldown/rate limits, auto dispatch, resend, outbox
# delivery state.  Synthetic users + mock sendmail transport only.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "user_store.R"))) repo <- getwd()

tmp <- tempfile("cops-uwarn-"); dir.create(tmp)
sendmail_stub <- file.path(tmp, "sendmail-stub.sh")
writeLines(c("#!/bin/sh", "cat > /dev/null", "exit 0"), sendmail_stub)
Sys.chmod(sendmail_stub, "0755")
Sys.setenv(
  COPS_LIB_DIR = tmp,
  COPS_USERS_DB = file.path(tmp, "users.sqlite"),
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
            "workload_store.R",
            "user_store.R", "reputation.R", "user_identity.R",
            "user_warning_templates.R", "user_warning_engine.R",
            "services/user_service.R", "api/routes_users.R"))
  source(file.path(repo, "R", f))

# Deductions must actually move the balance in this suite — the shipped
# site.yml rolls out in observe_only; pin enforcement here.
if (exists("COPS_SITE"))
  COPS_SITE$reputation$mode <- "enforced"

expect <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)
expect_equal <- function(a, b, msg)
  if (!identical(a, b))
    stop(msg, ": got ", deparse(a), ", expected ", deparse(b), call. = FALSE)

COPS_NOTIFICATION_CFG$enabled <- TRUE
cops_notify_init_db()
mkuser <- function(nid, verified = TRUE, email = NULL) {
  cuid <- cops_canonical_user_id(nid)
  cops_user_upsert(list(network_id = nid, display_name = toupper(nid)))
  cops_user_set_email(cuid, email %||% paste0(nid, "@example.edu"),
                      verified, "test")
  cops_user_get(canonical_user_id = cuid)
}
actor <- "admin1"
cops_user_capabilities <- function(u) c(
  "user:profile:view", "user:profile:manage", "user:warning:view",
  "user:warning:send", "user:warning:templates:manage",
  "user:warning:auto:manage", "user:warning:history:view",
  "reputation:credit:reset", "reputation:incident:review")

# --- catalog seed -------------------------------------------------------------
tpls <- cops_user_warning_template_list()
expect_equal(nrow(tpls), 13L, "13 catalog templates seeded")
expect(all(c("user_first_warning", "user_credit_reset",
             "user_orientation",
             "user_violation_overturned") %in% tpls$template_id),
       "required template ids present")
orient <- cops_user_warning_template_get("user_orientation")
expect_equal(as.integer(orient$default_deduction), 0L,
             "orientation never deducts credit")
expect_equal(as.integer(orient$manual_enabled), 1L,
             "orientation is manually sendable")
expect(!grepl("{{incident_id}}", orient$body_text, fixed = TRUE) &&
       !grepl("{{violation_description}}", orient$body_text, fixed = TRUE),
       "orientation must not depend on an incident")
expect(!grepl("{{deduction_schedule}}", orient$body_text, fixed = TRUE) &&
       !grepl("credit|deduct|reputation", orient$body_text,
              ignore.case = TRUE),
       "orientation never exposes the credit system to users")
sched <- cops_uwarn_deduction_schedule()
expect(grepl("WARNING", sched, fixed = TRUE) &&
       grepl("HIGH", sched, fixed = TRUE) &&
       grepl("CRITICAL", sched, fixed = TRUE),
       "deduction schedule covers every severity tier")
expect(all(grepl("^- .+\\(\\w+\\): \\d+ point", readLines(
    textConnection(sched)))),
       "schedule renders as labeled point bullets")

# End users never receive COPS links — no *_url placeholder or app
# fragment may appear in any shipped user-facing body.
for (tid in names(COPS_USER_WARNING_DEFAULTS)) {
  b <- COPS_USER_WARNING_DEFAULTS[[tid]]$body_text
  expect(!grepl("_url}}", b) && !grepl("#workloads", b, fixed = TRUE),
         sprintf("template %s must not link users into COPS", tid))
}

# Credit is an internal mechanic — no shipped user-facing name, subject,
# or body may mention credit, deductions, balances, or the reputation
# system, and none may bind a credit-derived placeholder.
for (tid in names(COPS_USER_WARNING_DEFAULTS)) {
  d <- COPS_USER_WARNING_DEFAULTS[[tid]]
  s <- paste(d$name, d$subject, d$body_text, sep = "\n")
  expect(!grepl("credit|deduct|reputation", s, ignore.case = TRUE),
         sprintf("template %s keeps credit language internal", tid))
  expect(!grepl("\\{\\{(credit|deduction|signed_credit|credits_restored)",
                s), sprintf("template %s binds no credit placeholder", tid))
}
crit <- cops_user_warning_template_get("user_critical_violation")
expect_equal(as.integer(crit$require_admin_confirm), 1L,
             "critical template requires admin confirmation")

# --- render contract ----------------------------------------------------------
u <- mkuser("wuser1")
inc <- cops_incident_from_finding(
  list(finding_id = "F-RENDER", policy_id = "login_cpu",
       policy_name = "Login CPU Guard", policy_type = "cpu",
       severity = "HIGH", node = "login1", cluster = "pioneer",
       user = "wuser1", measured_value = "310%",
       threshold = "200%", duration = "2h",
       title = "CPU violation"), u$canonical_user_id)
data <- cops_user_warning_data(u, inc, NULL,
                               cops_user_warning_template_get(
                                 "user_cpu_violation"))
r <- cops_user_warning_render("user_cpu_violation", data)
expect(grepl("\\[COPS\\]\\[HIGH\\]", r$subject), "severity-tagged subject")
expect(!grepl("credit|deduct", r$text, ignore.case = TRUE),
       "rendered plaintext keeps the balance internal")
expect(grepl("Hello WUSER1", r$text, fixed = TRUE), "display name rendered")
expect(grepl("<html", r$html, ignore.case = TRUE), "html document rendered")
expect(!grepl("\\{\\{", r$text), "no unresolved placeholders in text")

# Escaping: hostile display_name cannot inject markup into HTML output.
u_evil <- mkuser("evil<script>")
cops_user_set_email(u_evil$canonical_user_id, "evil@example.edu", TRUE, "t")
cops_users_init()
con <- cops_users_db()
DBI::dbExecute(con, "UPDATE users SET display_name = ? WHERE canonical_user_id = ?",
  list("Evil <script>alert(1)</script>", u_evil$canonical_user_id))
DBI::dbDisconnect(con)
u_evil <- cops_user_get(canonical_user_id = u_evil$canonical_user_id)
r2 <- cops_user_warning_render("user_usage_advisory",
  cops_user_warning_data(u_evil, NULL, NULL,
    cops_user_warning_template_get("user_usage_advisory")))
expect(!grepl("<script>alert", r2$html, fixed = TRUE),
       "script tag escaped in HTML body")
expect(!grepl("\n", r2$subject), "subject carries no header injection")

# --- send gate: verified recipient required -----------------------------------
u3 <- mkuser("unverified", verified = FALSE, email = "u3@example.edu")
gate <- cops_uwarn_gate(u3)
expect(!gate$ok && identical(gate$reason, "unverified_recipient"),
       "unverified recipient blocked")
u4 <- mkuser("nomail", verified = TRUE, email = "")
cops_user_set_email(u4$canonical_user_id, NULL, FALSE, "")
u4 <- cops_user_get(canonical_user_id = u4$canonical_user_id)
expect(!cops_uwarn_gate(u4)$ok, "missing email blocked")

# --- manual send: preview → queue, credit snapshot from committed txn --------
u <- mkuser("send1")
inc1 <- cops_incident_from_finding(
  list(finding_id = "F-SEND1", policy_id = "login_cpu",
       policy_name = "Login CPU Guard", policy_type = "cpu",
       severity = "HIGH", node = "login1", user = "send1",
       measured_value = "310%", threshold = "200%",
       title = "CPU violation"), u$canonical_user_id)
conf <- cops_svc_incident_confirm(actor, inc1$incident_id)
expect(isTRUE(conf$ok), "incident confirms")
expect_equal(conf$data$txn$credit_after, 94L, "HIGH deducts 6 → 94")

# Manual send renders the committed txn, not a recomputed balance.
snd <- cops_svc_warn_send(actor, u$canonical_user_id,
                          "user_cpu_violation", inc1$incident_id)
expect(isTRUE(snd$ok), "manual send queues")
con <- cops_users_db()
notice <- DBI::dbGetQuery(con,
  "SELECT * FROM user_notice_log WHERE notice_id = ?",
  list(snd$data$notice_id))
outbox <- cops_notify_db()
ob <- DBI::dbGetQuery(outbox,
  "SELECT * FROM outbox WHERE message_id = ?",
  list(snd$data$message_id))
expect_equal(notice$credit_after, 94L, "notice log stores committed balance")
expect_equal(nrow(ob), 1L, "one outbox row queued")
body <- DBI::dbGetQuery(outbox,
  "SELECT body_text FROM outbox WHERE message_id = ?",
  list(snd$data$message_id))$body_text[1]
# Credit is internal — user-facing copy carries the incident facts only.
expect(!grepl("credit|deduct", body, ignore.case = TRUE),
       "email body never mentions credit or deductions")
expect(grepl("Incident ID:", body, fixed = TRUE) &&
         grepl("login1", body, fixed = TRUE),
       "email body still carries the incident/policy facts")

# Manual sends are deliberate: same incident+template+recipient queues a
# fresh notice on every click (dedupe/cooldown only gate automatic ones).
dup <- cops_svc_warn_send(actor, u$canonical_user_id,
                          "user_cpu_violation", inc1$incident_id)
expect(isTRUE(dup$ok), "manual resend on click is not suppressed")

cd <- cops_svc_warn_send(actor, u$canonical_user_id,
                         "user_usage_advisory", inc1$incident_id)
expect(isTRUE(cd$ok), "manual send is not gated by cooldown")

# --- incident confirm respects auto_mode ---------------------------------------
u_a <- mkuser("autouser")
inc_a <- cops_incident_from_finding(
  list(finding_id = "F-AUTO", policy_id = "login_cpu", policy_type = "cpu",
       severity = "HIGH", node = "login1", user = "autouser",
       title = "CPU violation"), u_a$canonical_user_id)
conf_a <- cops_svc_incident_confirm(actor, inc_a$incident_id)
expect(!isTRUE(conf_a$data$dispatch$dispatched),
       "manual-mode template does not auto-send")

# Flip the mapped template to observe → logged suppressed, nothing queued.
cops_user_warning_template_save("user_cpu_violation",
                                list(auto_mode = "observe"), "tester")
u_b <- mkuser("obsuser")
inc_b <- cops_incident_from_finding(
  list(finding_id = "F-OBS", policy_id = "login_cpu", policy_type = "cpu",
       severity = "HIGH", node = "login1", user = "obsuser",
       title = "CPU violation"), u_b$canonical_user_id)
conf_b <- cops_svc_incident_confirm(actor, inc_b$incident_id)
expect(identical(conf_b$data$dispatch$reason, "observe_only"),
       "observe mode records observe_only")
con2 <- cops_users_db()
obs <- DBI::dbGetQuery(con2,
  "SELECT * FROM user_notice_log WHERE canonical_user_id = ? AND status = 'suppressed'",
  list(u_b$canonical_user_id))
expect(nrow(obs) >= 1L, "observe-only writes a suppressed audit row")

# Automatic → queued post-commit.
cops_user_warning_template_save("user_cpu_violation",
                                list(auto_mode = "automatic"), "tester")
u_c <- mkuser("autonow")
inc_c <- cops_incident_from_finding(
  list(finding_id = "F-AUTO2", policy_id = "login_cpu", policy_type = "cpu",
       severity = "HIGH", node = "login1", user = "autonow",
       title = "CPU violation"), u_c$canonical_user_id)
conf_c <- cops_svc_incident_confirm(actor, inc_c$incident_id)
expect(isTRUE(conf_c$data$dispatch$dispatched),
       "automatic mode queues after commit")
auto_notice <- DBI::dbGetQuery(con2,
  "SELECT * FROM user_notice_log WHERE canonical_user_id = ?",
  list(u_c$canonical_user_id))
expect_equal(auto_notice$origin[1], "automatic", "auto notice tagged")
expect_equal(auto_notice$credit_after[1], 94L,
             "auto notice carries committed balance")

# Critical requires admin review even under automatic mode.
cops_user_warning_template_save("user_critical_violation",
                                list(auto_mode = "automatic"), "tester")
u_d <- mkuser("crituser")
inc_d <- cops_incident_from_finding(
  list(finding_id = "F-CRIT", policy_id = "gpu", policy_type = "gpu",
       severity = "CRITICAL", node = "gpu1", user = "crituser",
       title = "GPU violation"), u_d$canonical_user_id)
conf_d <- cops_svc_incident_confirm(actor, inc_d$incident_id)
expect(identical(conf_d$data$dispatch$reason, "requires_admin_review"),
       "critical auto-send held for admin review")

# --- promote bypasses manual confirm when the template is automatic -----------
# user_cpu_violation is still automatic from the block above: promoting a
# HIGH/cpu finding must land the incident already confirmed by "system",
# with the deduction applied and the notice queued — no confirm click.
wcon <- cops_workload_db(); cops_workload_init_db(wcon)
u_e <- mkuser("autoprom")
DBI::dbExecute(wcon, paste0(
  "INSERT INTO workload_findings (finding_id, policy_id, policy_type, ",
  "node, user, uid, pid, comm, state, severity, first_seen, last_seen, ",
  "occurrences, evidence_json, fingerprint, dry_run) ",
  "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,1,?,?,0)"),
  list("WF-AUTOPROM", "login_cpu", "cpu", "login1", "autoprom", 1009, 777,
       "hpcapp", "firing", "HIGH", "2026-01-01T00:00:00Z",
       "2026-01-01T01:00:00Z", "{}", "fp-WF-AUTOPROM"))
prom <- cops_svc_incidents_from_finding(actor, "WF-AUTOPROM")
expect(isTRUE(prom$ok), "promote succeeds")
expect_equal(prom$data$incident$status, "confirmed",
             "automatic template self-confirms on promote")
expect_equal(prom$data$incident$confirmed_by, "system",
             "auto-confirm records the system actor")
expect_equal(cops_credit_balance(u_e$canonical_user_id), 94L,
             "auto-confirm still applies the HIGH deduction")
ap_notice <- DBI::dbGetQuery(con2, paste0(
  "SELECT * FROM user_notice_log WHERE canonical_user_id = ? ",
  "AND incident_id = ?"),
  list(u_e$canonical_user_id, prom$data$incident$incident_id))
expect_equal(ap_notice$origin[1], "automatic",
             "bypassed confirm still queues the automatic notice")

# Manual-mode template keeps the pending gate on the same path.
cops_user_warning_template_save("user_cpu_violation",
                                list(auto_mode = "manual"), "tester")
u_f <- mkuser("manprom")
DBI::dbExecute(wcon, paste0(
  "INSERT INTO workload_findings (finding_id, policy_id, policy_type, ",
  "node, user, uid, pid, comm, state, severity, first_seen, last_seen, ",
  "occurrences, evidence_json, fingerprint, dry_run) ",
  "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,1,?,?,0)"),
  list("WF-MANPROM", "login_cpu", "cpu", "login1", "manprom", 1010, 777,
       "hpcapp", "firing", "HIGH", "2026-01-01T00:00:00Z",
       "2026-01-01T01:00:00Z", "{}", "fp-WF-MANPROM"))
prom_m <- cops_svc_incidents_from_finding(actor, "WF-MANPROM")
expect_equal(prom_m$data$incident$status, "pending",
             "manual template still parks the incident for review")
cops_user_warning_template_save("user_cpu_violation",
                                list(auto_mode = "automatic"), "tester")

# --- zero-touch: firing findings auto-promote + confirm + send ----------------
u_g <- mkuser("sweepbot")
DBI::dbExecute(wcon, paste0(
  "INSERT INTO workload_findings (finding_id, policy_id, policy_type, ",
  "node, user, uid, pid, comm, state, severity, first_seen, last_seen, ",
  "occurrences, evidence_json, fingerprint, dry_run) ",
  "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,1,?,?,0)"),
  list("WF-SWEEP", "login_cpu", "cpu", "login1", "sweepbot", 1011, 778,
       "hpcapp", "firing", "HIGH", "2026-01-01T00:00:00Z",
       "2026-01-01T01:00:00Z", "{}", "fp-WF-SWEEP"))
# The scan covers every live firing finding: WF-SWEEP promotes+confirms,
# and WF-MANPROM's pending incident (parked above while the template was
# manual) self-heals — that's the backfill semantic.
n <- cops_uwarn_auto_promote()
expect_equal(n, 2L, "auto-promote confirms new + parked firing findings")
inc_sw <- DBI::dbGetQuery(con2, paste0(
  "SELECT status, confirmed_by FROM incidents WHERE finding_id = 'WF-SWEEP'"))
expect_equal(inc_sw$status[1], "confirmed",
             "sweep-created incident lands confirmed")
expect_equal(inc_sw$confirmed_by[1], "system",
             "sweep auto-confirm records system actor")
expect_equal(cops_credit_balance(u_g$canonical_user_id), 94L,
             "sweep path still applies the deduction")
sw_notice <- DBI::dbGetQuery(con2, paste0(
  "SELECT origin FROM user_notice_log WHERE canonical_user_id = ?"),
  list(u_g$canonical_user_id))
expect_equal(sw_notice$origin[1], "automatic",
             "sweep notice logged as automatic")

# A firing finding whose template is manual creates NO incident at all.
DBI::dbExecute(wcon, paste0(
  "INSERT INTO workload_findings (finding_id, policy_id, policy_type, ",
  "node, user, uid, pid, comm, state, severity, first_seen, last_seen, ",
  "occurrences, evidence_json, fingerprint, dry_run) ",
  "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,1,?,?,0)"),
  list("WF-SWEEP-MAN", "login_cpu", "cpu", "login1", "sweepbot", 1011, 779,
       "hpcapp", "firing", "WARNING", "2026-01-01T00:00:00Z",
       "2026-01-01T01:00:00Z", "{}", "fp-WF-SWEEP-MAN"))
n_man <- cops_uwarn_auto_promote()
expect_equal(n_man, 0L, "manual-mapped finding never auto-promotes")
expect_equal(nrow(DBI::dbGetQuery(con2, paste0(
  "SELECT 1 FROM incidents WHERE finding_id = 'WF-SWEEP-MAN'"))), 0L,
  "manual-mapped finding leaves no incident row")
DBI::dbDisconnect(wcon)

# --- overturn restores credit + lifecycle notice ------------------------------
ovt <- cops_svc_incident_overturn(actor, inc_a$incident_id,
                                  "evidence was stale")
expect(isTRUE(ovt$ok), "overturn succeeds")
expect_equal(ovt$data$txn$points, 6L, "overturn restores the deduction")
expect_equal(cops_credit_balance(u_a$canonical_user_id), 100L,
             "balance restored after overturn")
inc_a2 <- cops_incident_get(inc_a$incident_id)
expect_equal(inc_a2$status, "overturned", "incident marked overturned")

# --- reset + reset confirmation email ------------------------------------------
u_r <- mkuser("resetme")
cops_credit_apply(u_r$canonical_user_id, "deduct", -30,
                  dedupe_key = "setup|r", actor = "setup")
rst <- cops_svc_users_credit_reset(actor, u_r$canonical_user_id,
                                   target = 100, reason = "term reset")
expect(isTRUE(rst$ok), "reset succeeds")
expect_equal(rst$data$txn$credit_before, 70L, "reset shows previous")
expect_equal(rst$data$txn$credit_after, 100L, "reset shows new")
# user_credit_reset is automatic → a lifecycle notice is queued.
rst_notice <- DBI::dbGetQuery(con2,
  "SELECT * FROM user_notice_log WHERE canonical_user_id = ? AND template_id = 'user_credit_reset'",
  list(u_r$canonical_user_id))
expect_equal(nrow(rst_notice), 1L, "reset notice queued automatically")
rst_body <- DBI::dbGetQuery(outbox,
  "SELECT body_text FROM outbox WHERE message_id = ?",
  list(rst_notice$message_id[1]))$body_text[1]
# The lifecycle notice still goes out, but credit stays internal —
# the user sees an account-standing update, not balances.
expect(!grepl("credit|deduct", rst_body, ignore.case = TRUE),
       "reset email never mentions credit")
expect(grepl("term reset", rst_body, fixed = TRUE),
       "reset email still carries the operator reason")

# --- resend: new id, resend_of, audited ----------------------------------------
rs <- cops_svc_warn_resend(actor, rst_notice$notice_id[1], "user missed it")
expect(isTRUE(rs$ok), "resend queues a new notice")
rs_row <- DBI::dbGetQuery(con2,
  "SELECT * FROM user_notice_log WHERE notice_id = ?",
  list(rs$data$notice_id))
expect_equal(rs_row$resend_of, rst_notice$notice_id[1],
             "resend links the original notice")
noreason <- cops_svc_warn_resend(actor, rst_notice$notice_id[1], "")
expect(!isTRUE(noreason$ok), "resend requires a reason")

# --- template save: permission split -------------------------------------------
cops_user_capabilities <- function(u) c("user:warning:templates:manage")
res_noauto <- cops_svc_warn_template_save(actor, "user_first_warning",
                                          list(auto_mode = "automatic"))
expect(!isTRUE(res_noauto$ok) &&
         identical(res_noauto$error$status, "forbidden"),
       "auto toggle needs user:warning:auto:manage")
res_edit <- cops_svc_warn_template_save(actor, "user_first_warning",
                                        list(subject = "[COPS][WARNING] Edited"))
expect(isTRUE(res_edit$ok), "subject edit allowed with templates.manage")
expect_equal(res_edit$data$template$version, 2L, "version bumps on save")
cops_user_capabilities <- function(u) "*"

# --- delivery state: queued → SENT via mock sendmail ---------------------------
# COPS_ENV=test is not "development" so nothing is dev-suppressed.
pend <- cops_notify_process_outbox(limit = 50)
con_o <- cops_notify_db()
final <- DBI::dbGetQuery(con_o,
  "SELECT status, COUNT(*) AS n FROM outbox GROUP BY status")
sent_n <- final$n[final$status == "SENT"]
expect(!is.na(sent_n) && sent_n >= 3L,
       "queued warnings delivered through mock sendmail")

# --- feature flag off → gate disabled ------------------------------------------
COPS_NOTIFICATION_CFG$user_warning_email$enabled <- FALSE
g <- cops_uwarn_gate(u)
expect(!g$ok && identical(g$reason, "disabled"),
       "disabled feature blocks sends")
COPS_NOTIFICATION_CFG$user_warning_email$enabled <- TRUE

# --- NSS placeholder GECOS never becomes a name ------------------------------
expect_equal(cops_user_strip_placeholder_name("mxa1026 LDAP User"),
             "mxa1026", "uid + LDAP User placeholder strips to uid")
expect_equal(cops_user_strip_placeholder_name("LDAP User"), "",
             "bare LDAP User strips to empty")
expect_equal(cops_user_strip_placeholder_name("System User"), "",
             "bare System User strips to empty")
expect_equal(cops_user_strip_placeholder_name("Mostafa Abouzaid"),
             "Mostafa Abouzaid", "real names survive the stripper")
expect_equal(cops_user_strip_placeholder_name("JDoe2 AD User"),
             "JDoe2", "AD User placeholder tail strips")
n <- cops_user_identity_normalize(list(
  username = "jdoe1", display_name = "jdoe1 LDAP User", uid = 1, gid = 1))
expect_equal(n$display_name, "jdoe1",
             "normalize never persists a placeholder GECOS")
n2 <- cops_user_identity_normalize(list(
  username = "jdoe1", display_name = "LDAP User", uid = 1, gid = 1))
expect_equal(n2$display_name, "jdoe1",
             "pure-placeholder GECOS falls back to uid")
expect_equal(cops_uwarn_friendly_name("mxa1026 LDAP User", "fb"),
             "mxa1026", "friendly name strips placeholder tail")
expect_equal(cops_uwarn_friendly_name("LDAP User", "fb"),
             "fb", "pure-placeholder name falls back")
expect_equal(cops_uwarn_friendly_name("Mostafa Abouzaid", "fb"),
             "Mostafa Abouzaid", "friendly name keeps real names")

# ldap_fill treats a placeholder name as a gap and overwrites it.
cuid_ph <- cops_canonical_user_id("jph1")
cops_user_upsert(list(network_id = "jph1",
                      display_name = "jph1 LDAP User"))
u_ph <- cops_user_get(canonical_user_id = cuid_ph)
ldap_stub <- list(network_id = "jph1",
                  display_name = "Mostafa Abouzaid",
                  email = "ma@case.edu", title = "Researcher",
                  department = "Math", ldap_dn = "uid=jph1,ou=x")
cops_directory_lookup <- function(...) ldap_stub
cops_directory_cfg <- function() list(enabled = TRUE, provider = "cwru_ldap",
                                      cache_ttl = 3600L)
filled <- cops_uwarn_ldap_fill(u_ph)
expect_equal(filled$display_name, "Mostafa Abouzaid",
             "ldap_fill replaces a placeholder display name")
expect_equal(filled$email, "ma@case.edu", "ldap_fill supplies mail")
rm(cops_directory_lookup, cops_directory_cfg)

DBI::dbDisconnect(con); DBI::dbDisconnect(con2); DBI::dbDisconnect(outbox)
DBI::dbDisconnect(con_o)
cat("user warning tests: OK\n")
