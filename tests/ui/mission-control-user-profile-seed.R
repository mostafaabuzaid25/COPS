# Canonical synthetic profile, incident, ledger and suppressed notice only.
# This fixture never resolves identity, queues a message or invokes delivery.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) == 1L, identical(Sys.getenv("COPS_DEV_INSTANCE"), "1"))
work <- normalizePath(args[[1L]], mustWork = TRUE)
stopifnot(startsWith(work, "/tmp/cops-ui-verify."))
for (key in c("COPS_AUTH_DB", "COPS_AUTH_RUNTIME_DB", "COPS_AGENT_REGISTRY",
              "COPS_LIB_DIR", "COPS_WORKLOAD_DB", "COPS_AUDIT_LOG"))
  stopifnot(startsWith(normalizePath(Sys.getenv(key), mustWork = FALSE), paste0(work, "/")))
source("R/site.R"); source("R/utils.R"); source("R/startup_guard.R")
cops_fixture_guard()
stopifnot(startsWith(normalizePath(cops_site()$users_db, mustWork = FALSE), paste0(work, "/")))
source("R/user_store.R"); source("R/reputation.R"); source("R/user_warning_engine.R")
cuid <- cops_user_upsert(list(
  network_id = "alice", display_name = "Alice Fixture Researcher",
  email = "alice@example.invalid", email_verified = TRUE, email_source = "fixture",
  title = "Research Scientist", department = "Synthetic Computing Research",
  uid = 1001L, gid = 1001L, primary_group = "research",
  groups_json = '["research","ui-test"]',
  slurm_json = '{"accounts":["ui-research"],"running_jobs":2,"pending_jobs":1}',
  clusters_json = '["ui-test"]', directory_source = "fixture_agent_nss", sync_status = "ok"))
cops_user_identity_link(cuid, source = "fixture_agent_nss", cluster = "ui-test",
                        node = "login01", uid = 1001L, gid = 1001L)
incident <- cops_incident_from_finding(list(
  finding_id = "fixture-user-profile-incident", policy_id = "cpu_limit",
  policy_name = "Shared-node CPU policy", policy_type = "cpu", severity = "WARNING",
  node = "login01", cluster = "ui-test", measured_value = "250 %", threshold = "200 %",
  duration = "1h 29m", title = "Synthetic shared-node CPU usage review",
  impact_summary = "Synthetic review record; no action was dispatched.",
  evidence_json = '{"source":"guarded fixture","cpu_pct":250}'), cuid)
txn <- cops_credit_apply(cuid, "adjust", -12L, actor = "fixture",
  reason = "Synthetic historical adjustment", dedupe_key = "fixture-user-profile-adjust")
stopifnot(!cops_txn_failed(txn))
user <- cops_user_get(canonical_user_id = cuid)
cops_uwarn_log_suppressed(user,
  list(template_id = "user_cpu_violation", version = 1L, severity = "WARNING"),
  incident = incident, reason = "fixture_read_only_no_delivery")
stopifnot(identical(user$network_id, "alice"), as.integer(user$reputation_credit) == 88L,
          nrow(cops_incident_list(cuid)) == 1L,
          nrow(cops_uwarn_notice_history(cuid)) == 1L)
jsonlite::write_json(list(user = user, policy_label = cops_humanize_id(incident$policy_name), incidents = cops_incident_list(cuid),
  credits = cops_credit_history(cuid), notices = cops_uwarn_notice_history(cuid)),
  file.path(work, "user-profile-reference.json"), auto_unbox = TRUE, pretty = TRUE, na = "null")
cat("Guarded canonical user profile fixture: Alice, one pending incident, credit88, one suppressed notice; no queue or delivery.\n")
