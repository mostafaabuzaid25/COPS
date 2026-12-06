#!/usr/bin/env Rscript
# User-card (User Directory modal) reactive contract — fixture + testServer.
#
# Guards the three defects fixed in the userdir module:
#   1. profile() must re-fetch on the refresh edge — after credit/incident
#      actions the card used to keep rendering stale data until reopen.
#   2. Warn preview is bound to the profile + exact template/incident it
#      rendered — Confirm queues what was previewed, never the live
#      dropdown values, and a stale preview can never surface on a
#      different profile.
#   3. The credit bar fill is clamped so a bad stored value cannot
#      overflow the card.

repo <- local({
  d <- getwd()
  while (!file.exists(file.path(d, "R", "user_ui.R")) && dirname(d) != d)
    d <- dirname(d)
  d
})
setwd(repo)

fail <- 0L
expect <- function(ok, msg) {
  if (isTRUE(ok)) cat("[ok]", msg, "\n")
  else { cat("[FAIL]", msg, "\n"); fail <<- fail + 1L }
}

# --- private fixture state ---------------------------------------------------
work <- tempfile(pattern = "cops-ui-verify.userdir.")
dir.create(work, recursive = TRUE, showWarnings = FALSE)
stopifnot(grepl("/cops-ui-verify\\.[^/]+$", normalizePath(work)))
dir.create(file.path(work, "lib"), showWarnings = FALSE)
dir.create(file.path(work, "collection"), recursive = TRUE,
           showWarnings = FALSE)
file.copy("config/site.yml", file.path(work, "site.yml"))
Sys.setenv(
  COPS_DEV_INSTANCE = "1",
  COPS_SITE_CONFIG = file.path(work, "site.yml"),
  COPS_LIB_DIR = file.path(work, "lib"),
  COPS_USERS_DB = file.path(work, "users.sqlite"),
  COPS_COLLECTION_DIR = file.path(work, "collection"),
  COPS_RACKS = file.path(work, "racks.csv"),
  COPS_AUTH_DB = file.path(work, "auth.sqlite"),
  COPS_AUTH_RUNTIME_DB = file.path(work, "runtime.sqlite"),
  COPS_AGENT_REGISTRY = file.path(work, "agent-registry.sqlite"),
  COPS_WORKLOAD_DB = file.path(work, "workload.sqlite"),
  COPS_AUTH_MODE_FILE = file.path(work, "auth-mode.json"),
  COPS_COLLECTION_FILE = file.path(work, "collection/merged/all.json"),
  COPS_LOG_DIR = file.path(work, "log"),
  COPS_CACHE_DIR = file.path(work, "cache"),
  COPS_AUDIT_LOG = file.path(work, "audit.log"))

source("R/site.R"); source("R/utils.R"); source("R/startup_guard.R")
cops_fixture_guard()
stopifnot(startsWith(normalizePath(cops_site()$users_db, mustWork = FALSE),
                     paste0(normalizePath(work), "/")))

source("R/identity/identity_registry.R")
source("R/display_labels.R")
source("R/ui_components.R")
source("R/browser_confirm.R")
source("R/user_store.R")
source("R/reputation.R")
source("R/notification_templates.R")
source("R/notification_config.R")
source("R/notification_time.R")
source("R/notification_store.R")
source("R/zzz_brand_email.R")
source("R/user_warning_engine.R")
source("R/user_warning_templates.R")
source("R/services/user_service.R")
source("R/workload_store.R")
source("R/user_ui.R")

# Deterministic capability grant — this test asserts reactive plumbing and
# preview binding, not authorization (that contract lives elsewhere).
cops_is_permitted <- function(actor, perm, ...) TRUE
cops_guard_capability <- function(...) TRUE

suppressPackageStartupMessages(library(shiny))

# --- fixture users ------------------------------------------------------------
cuid_a <- cops_user_upsert(list(
  network_id = "alice", display_name = "Alice Fixture Researcher",
  email = "alice@example.invalid", email_verified = TRUE,
  email_source = "fixture", title = "Research Scientist",
  department = "Synthetic Computing Research", uid = 1001L, gid = 1001L,
  primary_group = "research", groups_json = '["research","ui-test"]',
  clusters_json = '["ui-test"]', directory_source = "fixture_agent_nss",
  sync_status = "ok"))
txn <- cops_credit_apply(cuid_a, "adjust", -12L, actor = "fixture",
  reason = "Synthetic historical adjustment",
  dedupe_key = "userdir-card-adjust")
stopifnot(!cops_txn_failed(txn),
          as.integer(cops_user_get(canonical_user_id = cuid_a)$reputation_credit) == 88L)
cops_notify_init_db()  # outbox schema — the manual send lands a real queue row

# --- module reactive contract -------------------------------------------------
testServer(cops_user_dir_server, args = list(
    authenticated = TRUE,
    session_user = "operator",
    session_token = NULL,
    session_capability_cached = function(cap) TRUE,
    focus = NULL), {

  # 1. profile() resolves the fixture user through the real service.
  selected(cuid_a)
  session$flushReact()
  expect(identical(profile()$user$network_id, "alice"),
         "profile resolves the selected user")
  expect(as.integer(profile()$user$reputation_credit) == 88L,
         "card shows the stored credit")

  # 2. Stale until refresh, then re-fetched — the edge that was missing.
  cops_credit_apply(cuid_a, "adjust", -5L, actor = "test",
                    reason = "post-open mutation")
  expect(as.integer(profile()$user$reputation_credit) == 88L,
         "profile caches between refresh edges")
  refresh(refresh() + 1L)
  session$flushReact()
  expect(as.integer(profile()$user$reputation_credit) == 83L,
         "refresh edge re-fetches the profile (post-action card is fresh)")
  body <- paste(as.character(output$userdir_modal_body), collapse = "")
  # Capable-actor contract: credit standing + ledger render for actors
  # holding reputation:credit:reset (this fixture grants all caps).
  expect(grepl("<b>83</b>", body, fixed = TRUE) &&
           grepl("REPUTATION CREDIT", body, fixed = TRUE),
         "card renders credit standing for a capable actor")
  expect(grepl("University email", body, fixed = TRUE) &&
           grepl("Unix groups", body, fixed = TRUE),
         "card carries user + groups + email")

  # 3. Preview binds the profile + exact selection it rendered.
  session$setInputs(userdir_tpl = "user_orientation",
                    userdir_warn_inc = "")
  fire_preview("user_orientation", "")
  pv <- warn_preview()
  expect(identical(pv$cuid, cuid_a) &&
           identical(pv$tpl, "user_orientation") &&
           identical(pv$inc, ""),
         "preview binds profile + template + incident")
  session$flushReact()
  panel <- paste(as.character(output$userdir_send_panel), collapse = "")
  expect(grepl("Send Warning Email", panel, fixed = TRUE),
         "preview panel renders for the previewed profile")

  # 4. Confirm queues what was previewed — never the live dropdown values.
  session$setInputs(userdir_tpl = "user_cpu_violation")  # changed after preview
  before <- cops_uwarn_notice_history(cuid_a)
  session$setInputs(userdir_send_confirm = 1L)
  session$flushReact()
  notices <- cops_uwarn_notice_history(cuid_a)
  manual <- notices[notices$origin == "manual", , drop = FALSE]
  expect(nrow(notices) > nrow(before),
         "confirm queues one notice")
  expect(any(manual$template_id == "user_orientation"),
         "queued notice uses the previewed template")
  expect(!any(manual$template_id == "user_cpu_violation"),
         "queued notice never uses the un-previewed live selection")
  expect(is.null(warn_preview()),
         "preview clears after send")

  # 5. A stale preview can never surface on another profile.
  fire_preview("user_orientation", "")
  session$flushReact()
  expect(grepl("Send Warning Email",
               paste(as.character(output$userdir_send_panel), collapse = ""),
               fixed = TRUE),
         "preview renders while bound profile is open")
  selected("cuid-other-user")
  session$flushReact()
  expect(!grepl("Send Warning Email",
                paste(as.character(output$userdir_send_panel), collapse = ""),
                fixed = TRUE),
         "stale preview suppressed on a different profile")
})

# --- credit bar clamp (render-level, no module needed) ------------------------
expect(cops_credit_clamp(105L) == 100L && cops_credit_clamp(-7L) == 0L,
       "credit bar fill clamps out-of-range values")

if (fail > 0L) stop(sprintf("%d userdir card checks failed", fail))
unlink(work, recursive = TRUE)
cat("userdir card reactive contract tests: OK\n")
