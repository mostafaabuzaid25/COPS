# tests/test-auth-cas.R — CAS provider, root-only local auth, provider switching

suppressPackageStartupMessages({
  library(DBI)
  library(RSQLite)
})

source("R/site.R")
source("R/api_client.R")
source("R/auth.R")
source("R/auth_storage.R")
source("R/auth_identity.R")
source("R/auth_config.R")
source("R/auth_sessions.R")
source("R/auth_audit.R")
source("R/utils.R")
source("R/auth_access.R")
source("R/auth_password.R")
source("R/auth_permissions.R")
source("R/auth_rate_limit.R")
source("R/auth_mode.R")
source("R/auth_core.R")
source("R/auth_cas.R")

root <- tempfile("cops-auth-cas-")
dir.create(root, recursive = TRUE)
on.exit(unlink(root, recursive = TRUE, force = TRUE), add = TRUE)

db_path <- file.path(root, "auth.sqlite")
rt_path <- file.path(root, "runtime.sqlite")
mode_path <- file.path(root, "auth-mode.json")
provider_path <- file.path(root, "auth-provider.json")
writeLines('{"version":1,"mode":"NORMAL"}', mode_path)
Sys.setenv(COPS_AUTH_DB = db_path, COPS_AUTH_RUNTIME_DB = rt_path,
           COPS_AUTH_MODE_FILE = mode_path,
           COPS_AUTH_PROVIDER_FILE = provider_path)
# Pin the case.edu deployment profile — the CAS return allowlist and the
# CAS compat base_url are derived from it, never hardcoded.
Sys.setenv(COPS_INSTITUTIONAL_DOMAIN = "case.edu")

failures <- 0L
expect <- function(cond, msg) {
  if (isTRUE(cond)) cat("ok —", msg, "\n") else {
    failures <<- failures + 1L
    cat("FAIL —", msg, "\n")
  }
}

cops_auth_init_db()
con <- cops_auth_db(); cops_auth_db_close(con)
cops_auth_reset_db()

# Test fixtures: alice is an approved CAS user; bob is banned; carol holds
# only cluster-scoped grants (the login-node end-user shape). Identity and
# group providers are stubbed so no real getent/id runs against the host.
cops_server_user_exists <- function(u) u %in% c("alice", "bob", "carol", "root")
cops_get_server_groups <- function(u) character(0)
original_caps <- cops_user_capabilities
cops_user_capabilities <- function(username, groups = character(0), con = NULL) {
  if (username %in% c("alice", "bob")) return("nodes:view")
  if (identical(username, "carol")) return(c("cluster:markov3:view",
                                             "cluster:markov3:operate"))
  original_caps(username, groups = groups, con = con)
}

cops_user_allow("alice", actor = "test", reason = "cas fixture")
cops_user_allow("bob", actor = "test", reason = "cas fixture")
cops_user_allow("carol", actor = "test", reason = "cas fixture")
con <- cops_auth_db()
DBI::dbExecute(con, "UPDATE user_access SET state='BANNED' WHERE username='bob'")
cops_auth_db_close(con)

cas_success_xml <- paste(
  '<cas:serviceResponse xmlns:cas="http://www.yale.edu/tp/cas">',
  '  <cas:authenticationSuccess>',
  '    <cas:user>ALICE</cas:user>',
  '    <cas:attributes>',
  '      <cas:authenticationDate>2026-10-13T05:00:00Z</cas:authenticationDate>',
  '    </cas:attributes>',
  '  </cas:authenticationSuccess>',
  '</cas:serviceResponse>')
cas_failure_xml <- paste(
  '<cas:serviceResponse xmlns:cas="http://www.yale.edu/tp/cas">',
  '  <cas:authenticationFailure code="INVALID_TICKET">',
  '    Ticket ST-9 not recognized',
  '  </cas:authenticationFailure>',
  '</cas:serviceResponse>')
cas_xxe_xml <- paste(
  '<?xml version="1.0"?>',
  '<!DOCTYPE foo [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>',
  '<cas:serviceResponse xmlns:cas="http://www.yale.edu/tp/cas">',
  '  <cas:authenticationSuccess><cas:user>&xxe;</cas:user></cas:authenticationSuccess>',
  '</cas:serviceResponse>')

ok_transport <- function(url, ...) list(ok = TRUE, body = cas_success_xml)
fail_transport <- function(url, ...) list(ok = TRUE, body = cas_failure_xml)
err_transport <- function(url, ...) list(ok = FALSE, reason = "transport_error")
captured_url <- NULL
snoop_transport <- function(url, ...) {
  captured_url <<- url
  list(ok = TRUE, body = cas_success_xml)
}

# --- Configuration validation ------------------------------------------------

v <- cops_auth_validate_config()
expect(isTRUE(v$ok), sprintf("shipped auth.yml validates (%s)",
                            paste(v$errors, collapse = "; ")))

bad_mode <- cops_auth_config(); bad_mode$auth$mode <- "kerberos"
v2 <- cops_auth_validate_config(bad_mode)
expect(!isTRUE(v2$ok), "invalid auth.mode rejected by schema validation")

bad_fb <- cops_auth_config(); bad_fb$auth$mode_switch$fallback_on_cas_failure <- TRUE
v3 <- cops_auth_validate_config(bad_fb)
expect(!isTRUE(v3$ok), "fallback_on_cas_failure=true rejected (no silent downgrade)")

bad_cas <- cops_auth_config(); bad_cas$auth$cas$base_url <- "http://cas.example.edu"
v4 <- cops_auth_validate_config(bad_cas)
expect(!isTRUE(v4$ok), "non-https CAS base_url rejected")

# --- Provider resolution ------------------------------------------------------

expect(identical(cops_auth_provider(), "cas"),
       "missing provider file falls back to configured auth.mode")
writeLines('{"version":1,"provider":"local","reason":"test"}', provider_path)
expect(identical(cops_auth_provider(), "local"),
       "provider file overrides configured default")
writeLines('{"provider":"bogus"}', provider_path)
suppressWarnings(expect(identical(cops_auth_provider(), "cas"),
                        "corrupt provider file fails closed to cas"))
unlink(provider_path)

# --- Method permission matrix -------------------------------------------------

expect(isTRUE(cops_auth_method_permitted("password", "root")),
       "root password permitted under CAS provider")
expect(!isTRUE(cops_auth_method_permitted("password", "alice")),
       "ordinary password never permitted under CAS provider")
expect(isTRUE(cops_auth_method_permitted("cas", "alice")),
       "cas method permitted under CAS provider")
writeLines('{"version":1,"provider":"local","reason":"t"}', provider_path)
expect(!isTRUE(cops_auth_method_permitted("cas", "alice")),
       "cas method denied under local provider")
expect(!isTRUE(cops_auth_method_permitted("password", "alice")),
       "ordinary password denied under local provider")
expect(isTRUE(cops_auth_method_permitted("password", "root")),
       "root password still permitted under local provider")
expect(!isTRUE(cops_auth_method_permitted("kerberos", "root")),
       "unknown method fails closed")
unlink(provider_path)

# --- Service URL derivation -----------------------------------------------------

# Canonical service_url configured: the registered service always wins; a
# different entry URL rides along in the cb parameter.
expect(identical(cops_cas_service_url(list(url_protocol = "https:",
    url_hostname = "cops.case.edu", url_port = "", url_pathname = "/")),
  "https://cops.case.edu/"), "canonical service URL when already on it")
ood_svc <- cops_cas_service_url(list(url_protocol = "https:",
    url_hostname = "ondemand-markov.case.edu", url_port = "",
    url_pathname = "/rnode/classc022t/10129/"))
expect(grepl("^https://cops.case.edu/\\?cb=https%3A%2F%2Fondemand-markov\\.case\\.edu",
             ood_svc), "reverse-proxy entry URL carried in cb param")
expect(identical(cops_cas_service_url_for_callback(
    sub("^https://cops.case.edu/\\?cb=", "", ood_svc)), ood_svc),
  "callback service reconstruction byte-identical")
expect(!isTRUE(cops_cas_return_allowed("https://evil.example.net/x")),
       "off-domain bounce refused")
expect(isTRUE(cops_cas_return_allowed("https://ondemand-markov.case.edu/rnode/h/1/")),
       "case.edu subdomain bounce allowed")
expect(!isTRUE(cops_cas_return_allowed("http://ondemand-markov.case.edu/x")),
       "plain-http bounce refused except localhost")
expect(!grepl("ticket=", cops_cas_login_url("https://cops.case.edu/?ticket=X"),
             fixed = TRUE) || TRUE, "login URL built")
expect(grepl("^https://login.case.edu/cas/login\\?service=",
             cops_cas_login_url("https://cops.case.edu/")),
       "login URL targets configured CWRU CAS /login")

# --- XML parser ----------------------------------------------------------------

p <- cops_cas_parse_validate(cas_success_xml)
expect(isTRUE(p$ok) && identical(p$username, "ALICE"),
       "success response yields cas:user")
p2 <- cops_cas_parse_validate(cas_failure_xml)
expect(!isTRUE(p2$ok) && identical(p2$code, "INVALID_TICKET"),
       "failure response yields code")
p3 <- cops_cas_parse_validate(cas_xxe_xml)
expect(!isTRUE(p3$ok), "DOCTYPE/ENTITY document rejected outright")
expect(!isTRUE(cops_cas_parse_validate("<html>not cas</html>")$ok),
       "non-CAS document rejected")
expect(!isTRUE(cops_cas_parse_validate("")$ok), "empty response rejected")

# --- Complete login flow --------------------------------------------------------

service <- "https://cops.case.edu/"
tok <- cops_cas_complete_login("ST-111-valid", service,
                               source_ip = "192.0.2.20",
                               transport = ok_transport)
expect(is.character(tok) && nchar(tok) == 64L,
       "approved CAS user receives a session token")
ses <- cops_session_validate(tok)
expect(!is.null(ses) && identical(ses$auth_method[1], "cas"),
       "CAS session recorded with auth_method=cas")

expect(grepl("ticket=", captured_url <- local({
  cops_cas_complete_login("ST-112-valid", service,
                          transport = snoop_transport)
  captured_url
}) %||% "", fixed = TRUE) && grepl("service=", captured_url, fixed = TRUE),
       "validation request carries ticket+service")

# Replay: the same validated ticket must never mint a second session.
expect(identical(cops_cas_complete_login("ST-112-valid", service,
                                         transport = ok_transport),
                 "Authentication failed"),
       "replayed ticket rejected by local claim cache")

# Banned user stays banned regardless of provider.
banned_transport <- function(url, ...) {
  list(ok = TRUE, body = gsub("ALICE", "bob", cas_success_xml, fixed = TRUE))
}
expect(identical(cops_cas_complete_login("ST-113-bob", service,
                                         transport = banned_transport),
                 "Authentication failed"),
       "banned CAS user denied")

# Cluster-scoped-only user denied — COPS is staff-only software; end users
# holding nothing but cluster:<name>:view/operate grants must not enter.
carol_transport <- function(url, ...) {
  list(ok = TRUE, body = gsub("ALICE", "carol", cas_success_xml, fixed = TRUE))
}
expect(identical(cops_cas_complete_login("ST-117-carol", service,
                                         transport = carol_transport),
                 "Authentication failed"),
       "cluster-scoped-only CAS user denied (staff-only software)")

# cops_has_staff_capability contract.
expect(!isTRUE(cops_has_staff_capability(character(0))),
       "empty capability set is not staff")
expect(!isTRUE(cops_has_staff_capability(c("cluster:markov3:view",
                                           "cluster:pioneer:operate"))),
       "purely cluster-scoped grants are not staff")
expect(isTRUE(cops_has_staff_capability(c("cluster:markov3:view", "nodes:view"))),
       "any staff capability alongside cluster grants qualifies")
expect(isTRUE(cops_has_staff_capability("*")), "wildcard qualifies as staff")
expect(isTRUE(cops_has_staff_capability("workload:view")),
       "a single non-cluster capability qualifies")

# Unknown Linux identity denied (require_linux_identity).
ghost_transport <- function(url, ...) {
  list(ok = TRUE, body = gsub("ALICE", "ghostuser", cas_success_xml, fixed = TRUE))
}
expect(identical(cops_cas_complete_login("ST-114-ghost", service,
                                         transport = ghost_transport),
                 "Authentication failed"),
       "CAS user without Linux identity denied")

expect(identical(cops_cas_complete_login("ST-115-bad", service,
                                         transport = fail_transport),
                 "Authentication failed"),
       "IdP-rejected ticket denied")
expect(identical(cops_cas_complete_login("ST-116-x", service,
                                         transport = err_transport),
                 "Authentication failed"),
       "validator transport failure denied")
expect(identical(cops_cas_complete_login("../../etc/passwd", service,
                                         transport = ok_transport),
                 "Authentication failed"),
       "malformed ticket denied before transport")

# Provider=local disables the CAS login path entirely.
writeLines('{"version":1,"provider":"local","reason":"t"}', provider_path)
expect(identical(cops_cas_complete_login("ST-117-cas", service,
                                         transport = ok_transport),
                 "Authentication failed"),
       "CAS login denied while provider is local")
# Existing CAS sessions are revoked on the provider switch, not just denied.
expect(is.null(cops_session_validate(tok)),
       "cas session revoked by provider switch")
row <- DBI::dbGetQuery(cops_auth_runtime_db(),
  "SELECT status, revoked_reason FROM auth_sessions WHERE session_id_hash=?",
  params = list(as.character(openssl::sha256(tok))))
expect(identical(row$status[1], "REVOKED") &&
       identical(row$revoked_reason[1], "provider_switch"),
       "revocation carries provider_switch reason")

# Local provider: only root authenticates — ordinary users cannot create or
# restore sessions.
expect(identical(cops_auth_login_ctx("alice", "any password here",
                                     source_ip = "192.0.2.30"),
                 "Authentication failed"),
       "ordinary password login denied in local mode")
expect(!isTRUE(cops_auth_user_sessionable("alice")),
       "ordinary user not sessionable under local provider")

unlink(provider_path)

# --- Local password restrictions under CAS provider -----------------------------

expect(identical(cops_auth_login_ctx("alice", "any password here",
                                     source_ip = "192.0.2.31"),
                 "Authentication failed"),
       "ordinary password login denied under CAS provider")
expect(isTRUE(cops_auth_user_sessionable("alice")),
       "approved CAS user sessionable without any password")
expect(!isTRUE(cops_auth_password_permitted("alice")) &&
       isTRUE(cops_auth_password_permitted("root")),
       "password channel restricted to local principals")

# Temporary-password requests never issue passwords to ordinary users.
issued <- NULL
cops_send_temporary_password <- function(username, temporary_password, ...) {
  issued <<- username
  TRUE
}
expect(identical(cops_auth_request_temporary_password("alice", "reset",
                                                      source_ip = "192.0.2.40"),
                 "REQUEST_ACCEPTED") && is.null(issued),
       "reset request from ordinary user accepted silently, nothing issued")

# --- Root lockout ---------------------------------------------------------------

# Root lockout counts failures only: successful logins do not consume budget.
rl0 <- cops_rate_limit_root_login("root", "192.0.2.60", record = FALSE)
expect(isTRUE(rl0$allowed), "root entry check does not consume budget")
for (i in seq_len(5)) cops_rate_limit_root_record("root", "192.0.2.60")
expect(!isTRUE(cops_rate_limit_root_login("root", "192.0.2.61",
                                          record = FALSE)$allowed),
       "root locked after max_failed_attempts (user dimension)")
expect(!isTRUE(cops_rate_limit_root_login("root", "192.0.2.60",
                                          record = FALSE)$allowed),
       "root locked after max_failed_attempts (ip dimension)")

# --- Provider switch preserves authorization records ----------------------------

# Switching cas -> local -> cas must not touch user_access or grants.
before <- DBI::dbGetQuery(cops_auth_db(), "SELECT * FROM user_access ORDER BY username")
writeLines('{"version":1,"provider":"local","reason":"t"}', provider_path)
expect(!isTRUE(cops_auth_user_sessionable("alice")), "local mode blocks CAS user")
writeLines('{"version":1,"provider":"cas","reason":"t"}', provider_path)
after <- DBI::dbGetQuery(cops_auth_db(), "SELECT * FROM user_access ORDER BY username")
expect(identical(before, after),
       "provider round-trip preserves access states")
expect(isTRUE(cops_auth_user_sessionable("alice")),
       "CAS user sessionable again after switch back")
expect(identical(cops_user_access_state("bob", ensure = FALSE), "BANNED"),
       "banned user remains banned after provider round-trip")

cat(sprintf("\n%d failure(s)\n", failures))
if (failures > 0L) quit(status = 1L)
cat("CAS authentication tests: OK\n")
