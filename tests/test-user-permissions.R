# tests/test-user-permissions.R — Regression tests for per-user COPS capabilities

source("R/utils.R")
source("R/site.R")
source("R/auth_config.R")
source("R/auth_storage.R")
source("R/auth_identity.R")
source("R/auth.R")
source("R/auth_sessions.R")
source("R/auth_audit.R")
source("R/auth_permissions.R")

# Use a throw-away auth database so this test does not affect production data.
tmp <- tempfile(fileext = ".sqlite")
Sys.setenv(COPS_AUTH_DB = tmp)
on.exit(unlink(tmp, force = TRUE))
cops_auth_init_db()

# Capability assignment now prevents an actor from delegating authority they
# do not possess. Keep this persistence test explicit about its administrator
# fixture instead of relying on an arbitrary actor name having implicit power.
real_user_capabilities <- cops_user_capabilities
cops_user_capabilities <- function(username) {
  if (identical(cops_normalise_username(username), "tester")) return("*")
  real_user_capabilities(username)
}

# Pick a low-privilege system user so Linux group mapping does not grant admin.
test_user <- "nobody"
if (!cops_server_user_exists(test_user)) {
  cat(sprintf("System user '%s' not available; skipping live user tests\n", test_user))
  q("no")
}

cat("all capabilities list: ")
all <- cops_all_capabilities()
stopifnot(length(all) > 0, all("dashboard:view" %in% all, "auth:users:manage" %in% all))
cat("OK\n")

cat("set/list/extra capabilities: ")
cops_user_capabilities_set(test_user, c("dashboard:view", "racks:view"),
                           actor = "tester", reason = "initial grant")
extra <- cops_user_extra_capabilities(test_user)
stopifnot(all(c("dashboard:view", "racks:view") %in% extra))

caps <- cops_user_capabilities(test_user)
stopifnot(all(c("dashboard:view", "racks:view") %in% caps))

df <- cops_user_capabilities_list()
stopifnot(nrow(df) == 2, all(df$username == test_user))
cat("OK\n")

cat("update replaces capabilities: ")
cops_user_capabilities_set(test_user, c("inventory:view"),
                           actor = "tester", reason = "narrowed access")
extra <- cops_user_extra_capabilities(test_user)
stopifnot(identical(extra, "inventory:view"))
cat("OK\n")

cat("clear capabilities: ")
cops_user_capabilities_set(test_user, character(0),
                           actor = "tester", reason = "revoke all")
extra <- cops_user_extra_capabilities(test_user)
stopifnot(length(extra) == 0)
df <- cops_user_capabilities_list()
stopifnot(nrow(df) == 0)
cat("OK\n")

cat("\nuser permission tests: OK\n")
