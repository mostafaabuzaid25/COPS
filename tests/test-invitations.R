# tests/test-invitations.R — Regression tests for user and group invitations

source("R/utils.R")
source("R/site.R")
source("R/auth_config.R")
source("R/auth_storage.R")
source("R/auth_identity.R")
source("R/auth.R")
source("R/auth_sessions.R")
source("R/auth_audit.R")
source("R/auth_password.R")
source("R/auth_permissions.R")
source("R/auth_access.R")
source("R/auth_core.R")
source("R/auth_enrollment.R")

# Use a throw-away auth database so this test does not affect production data.
tmp <- tempfile(fileext = ".sqlite")
Sys.setenv(COPS_AUTH_DB = tmp)
on.exit(unlink(tmp, force = TRUE))
cops_auth_init_db()

# Avoid sending real emails during tests.
cops_send_access_approved_email <- function(username) TRUE
cops_mail_available <- function() TRUE
cops_send_temporary_password <- function(...) TRUE

# Pick a low-privilege system user for live group lookup.
test_user <- "nobody"
if (!cops_server_user_exists(test_user)) {
  cat(sprintf("System user '%s' not available; skipping live user tests\n", test_user))
  q("no")
}

# Determine a Linux group the test user is actually in.
user_groups <- cops_get_server_groups(test_user)
if (length(user_groups) == 0) {
  cat(sprintf("No groups for '%s'; skipping group invitation tests\n", test_user))
  q("no")
}
test_group <- user_groups[1]

cat("group invitation create/list/revoke: ")
code <- cops_invitation_create_group(test_group, role = "viewer", max_uses = 2,
                                     expiry_minutes = 60, actor = "tester")
stopifnot(nzchar(code), grepl("^[0-9A-F]{8}-[0-9A-F]{8}-[0-9A-F]{8}-[0-9A-F]{8}$", code))

df <- cops_invitation_list()
stopifnot(nrow(df) == 1, df$type[1] == "group", df$target[1] == test_group,
          df$status[1] == "ACTIVE", df$max_uses[1] == 2)

cops_invitation_revoke(df$invitation_id[1], actor = "tester")
df <- cops_invitation_list()
stopifnot(nrow(df) == 1, df$status[1] == "REVOKED")
cat("OK\n")

cat("group invitation redeem: ")
# Create a fresh group invitation
state <- cops_user_access_state(test_user, ensure = FALSE)
if (state %in% c("ALLOWED", "BANNED")) {
  # keep test deterministic
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  DBI::dbExecute(con, "DELETE FROM user_access WHERE username = :u", list(u = test_user))
  on.exit(NULL, add = FALSE)
}

code2 <- cops_invitation_create_group(test_group, role = "viewer", max_uses = 1,
                                      expiry_minutes = 60, actor = "tester")

issued <- cops_invitation_redeem(test_user, code2, actor = test_user)
# Invitations are an allow action only: access becomes ALLOWED and no
# COPS-local credential is created.
stopifnot(isTRUE(issued),
          identical(cops_user_access_state(test_user, ensure = FALSE), "ALLOWED"),
          identical(cops_password_state(test_user), "NOT_SET"))

df <- cops_invitation_list()
row <- df[df$invitation_id == df$invitation_id[1], ]
stopifnot(row$use_count[1] == 1, row$status[1] == "USED")

cat("OK\n")

cat("user invitation create/redeem: ")
# Reset user access so create_user will allow them
con <- cops_auth_db()
on.exit(cops_auth_db_close(con))
DBI::dbExecute(con, "DELETE FROM user_access WHERE username = :u", list(u = test_user))
on.exit(NULL, add = FALSE)

created <- cops_invitation_create_user(test_user, actor = "tester", reason = "test")
stopifnot(isTRUE(created))

df <- cops_invitation_list()
stopifnot(nrow(df) >= 1, any(df$type == "user" & df$target == test_user))

cat("OK\n")
cat("\ninvitation tests: OK\n")
