library(testthat)

# Set safe test paths
Sys.setenv(COPS_AUTH_DB = file.path(tempdir(), "cops_auth_test.sqlite"))

source(file.path("..", "..", "R", "auth.R"))
source(file.path("..", "..", "R", "auth_storage.R"))
source(file.path("..", "..", "R", "auth_identity.R"))
source(file.path("..", "..", "R", "auth_config.R"))
source(file.path("..", "..", "R", "auth_master_key.R"))
source(file.path("..", "..", "R", "auth_totp.R"))
source(file.path("..", "..", "R", "auth_totp_db.R"))
source(file.path("..", "..", "R", "auth_sessions.R"))
source(file.path("..", "..", "R", "auth_audit.R"))
source(file.path("..", "..", "R", "auth_access.R"))
source(file.path("..", "..", "R", "auth_permissions.R"))
source(file.path("..", "..", "R", "auth_rate_limit.R"))
source(file.path("..", "..", "R", "auth_mode.R"))
source(file.path("..", "..", "R", "auth_enrollment.R"))
source(file.path("..", "..", "R", "mail_discovery.R"))
source(file.path("..", "..", "R", "auth_email.R"))
source(file.path("..", "..", "R", "auth_core.R"))

test_that("database initialises", {
  unlink(Sys.getenv("COPS_AUTH_DB"), force = TRUE)
  expect_true(cops_auth_init())
})

test_that("username validation rejects dangerous input", {
  expect_null(cops_validate_username(";rm -rf"))
  expect_null(cops_validate_username("user|other"))
  expect_null(cops_validate_username("$(whoami)"))
  expect_equal(cops_validate_username("  TESTuser  "), "testuser")
})

test_that("root is a valid Linux user", {
  expect_true(cops_server_user_exists("root"))
  expect_true("root" %in% cops_get_server_groups("root"))
})

test_that("user access state defaults to PENDING then can be allowed", {
  cops_auth_reset_db()
  cops_user_access_state("root", ensure = TRUE)
  expect_equal(cops_user_access_state("root"), "PENDING")
  cops_user_allow("root", actor = "admin", reason = "test")
  expect_equal(cops_user_access_state("root"), "ALLOWED")
})

test_that("ban immediately revokes sessions", {
  cops_auth_reset_db()
  cops_user_allow("root", actor = "admin")
  sec <- cops_totp_generate_secret()
  cops_totp_store("root", sec)
  code <- cops_totp_current(sec)
  tok <- cops_auth_login("root", as.character(code))
  expect_equal(nchar(tok), 64)
  expect_equal(cops_session_count("root"), 1)
  cops_user_ban("root", actor = "admin", reason = "test ban")
  expect_equal(cops_user_access_state("root"), "BANNED")
  expect_equal(cops_session_count("root"), 0)
  expect_equal(cops_auth_login("root", as.character(code)), "Authentication failed")
})

test_that("TOTP works and replay is rejected", {
  cops_auth_reset_db()
  cops_user_allow("root", actor = "admin")
  sec <- cops_totp_generate_secret()
  cops_totp_store("root", sec)
  code <- cops_totp_current(sec)
  expect_true(cops_totp_verify_user("root", as.character(code)))
  expect_false(cops_totp_verify_user("root", as.character(code)))
})

test_that("capabilities map root group to admin wildcard", {
  expect_equal(cops_user_capabilities("root"), "*")
  expect_equal(cops_capabilities_to_role(cops_user_capabilities("root")), "admin")
})

test_that("auth mode fail-closed on missing file", {
  old_mode_file <- Sys.getenv("COPS_AUTH_MODE_FILE", unset = NA_character_)
  old_test_mode <- Sys.getenv("COPS_TEST_MODE", unset = NA_character_)
  on.exit({
    if (is.na(old_mode_file)) Sys.unsetenv("COPS_AUTH_MODE_FILE") else Sys.setenv(COPS_AUTH_MODE_FILE = old_mode_file)
    if (is.na(old_test_mode)) Sys.unsetenv("COPS_TEST_MODE") else Sys.setenv(COPS_TEST_MODE = old_test_mode)
  }, add = TRUE)

  Sys.setenv(COPS_AUTH_MODE_FILE = file.path(tempdir(), "nonexistent.json"))
  Sys.unsetenv("COPS_TEST_MODE")
  expect_equal(cops_auth_mode(), "LOCKDOWN")

  # The permissive missing-file behavior is reserved for explicitly isolated
  # test processes and must never become the production default.
  Sys.setenv(COPS_TEST_MODE = "1")
  expect_equal(cops_auth_mode(), "NORMAL")
})

test_that("maintenance mode can be set/read via root script", {
  # Simulate mode file creation (run as root in real life)
  d <- file.path(tempdir(), "cops-auth-control")
  dir.create(d, showWarnings = FALSE, recursive = TRUE)
  f <- file.path(d, "auth-mode.json")
  writeLines(jsonlite::toJSON(list(version = 1, mode = "MAINTENANCE", changed_at = "2026-08-23T10:00:00Z", changed_by = "root", reason = "test", expected_until = jsonlite::unbox(NULL)), auto_unbox = TRUE, null = "null"), f)
  Sys.setenv(COPS_AUTH_MODE_FILE = f)
  expect_equal(cops_auth_mode(), "MAINTENANCE")
})
