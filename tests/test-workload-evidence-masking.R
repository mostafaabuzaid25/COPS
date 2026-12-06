#!/usr/bin/env Rscript
# Actual SQLite/store/service/REST readers. No network or operational writes.
tmp <- tempfile("cops-evidence-"); dir.create(tmp)
Sys.setenv(COPS_DEV_INSTANCE = "1", COPS_ENV = "development",
  COPS_LIB_DIR = tmp, COPS_CONFIG_DIR = file.path(tmp, "config"),
  COPS_COLLECTION_DIR = file.path(tmp, "collection"),
  COPS_WORKLOAD_DB = file.path(tmp, "workload.sqlite"),
  COPS_AGENT_REGISTRY = file.path(tmp, "registry.sqlite"),
  COPS_AUTH_DB = file.path(tmp, "auth.sqlite"),
  COPS_AUTH_RUNTIME_DB = file.path(tmp, "auth-runtime.sqlite"),
  COPS_CACHE_DIR = file.path(tmp, "cache"),
  COPS_AUTH_MODE_FILE = file.path(tmp, "auth-mode.json"),
  COPS_COLLECTION_FILE = file.path(tmp, "collection/merged/all.json"),
  COPS_LOG_DIR = file.path(tmp, "log"),
  COPS_AUDIT_LOG = file.path(tmp, "audit.log"))
source("R/utils.R"); source("R/site.R"); source("R/startup_guard.R")
cops_fixture_guard()
for (file in c("pagination.R", "workload_store.R", "workload_policy.R",
               "services/workload_service.R", "api/routes_workloads.R",
               "http_api.R", "api_client.R")) source(file.path("R", file))
results <- list()
check <- function(name, expression) {
  value <- tryCatch(isTRUE(force(expression)), error = function(e) e)
  ok <- identical(value, TRUE)
  results[[length(results) + 1L]] <<- list(name = name, ok = ok,
    error = if (inherits(value, "error")) conditionMessage(value) else NULL)
  cat(if (ok) "PASS " else "FAIL ", name, "\n", sep = "")
}
con <- cops_workload_db()
json1 <- DBI::dbGetQuery(con, paste0("SELECT sqlite_version() version, ",
  "json_set('{\"n\":12345678901234567,\"d\":99.12500,\"user\":\"alice\"}', ",
  "'$.user', 'uid:1005') value"))
check("supported RSQLite has JSON1 without new package", nrow(json1) == 1L)
check("SQLite JSON replacement retains integer and decimal literal precision",
  grepl('"n":12345678901234567', json1$value, fixed = TRUE) &&
  grepl('"d":99.12500', json1$value, fixed = TRUE))
rich <- paste0('{ "user":"alice", "uid":1005, "measured":12345678901234567,',
  '"threshold":99.12500,"workload":"CPU-bound process",',
  '"metadata":{"username":"alice","note":"visible-needle",',
  '"children":[{"user":"bob","uid":0},{"User":"eve","UID":2007},',
  '{"user":{"name":"nested-secret"}},{"username":["array-secret"]}]},',
  '"future":{"unknown":"future-visible","enabled":false,"zero":0},',
  '"escaped":"quoted \\" content", "u\\u0073ername":"escaped-secret" }')
plain <- '{"user":"alice","uid":1005,"measured":400,"threshold":100,"workload":"CPU-bound process"}'
seed <- function(id, json, node = "login01", policy = "login_cpu", state = "firing") {
  DBI::dbExecute(con, paste0("INSERT INTO workload_findings ",
    "(finding_id,policy_id,policy_type,node,user,uid,pid,comm,state,severity,",
    "first_seen,last_seen,occurrences,evidence_json,fingerprint,dry_run) ",
    "VALUES(?,?,'cpu',?,'alice',1005,777,'hpcapp',?,'HIGH',",
    "'2026-10-25T00:00:00Z','2026-10-25T01:00:00Z',1,?,?,0)"),
    params = list(id, policy, node, state, json, paste0("fp-", id)))
}
invisible(seed("wf-rich", rich)); invisible(seed("wf-plain", plain))
invisible(seed("wf-invalid", '{"user":"malformed-secret"'))
invisible(seed("wf-visible", '{"user":"alice","uid":1005,"note":"visible-needle"}', "login02"))
stored <- DBI::dbGetQuery(con, "SELECT * FROM workload_findings ORDER BY finding_id")
masked <- cops_workload_findings_page(con, list(limit = 50L), FALSE)$rows
revealed <- cops_workload_findings_page(con, list(limit = 50L), TRUE)$rows
by_id <- function(rows, id) rows[rows$finding_id == id, , drop = FALSE]
hidden <- c("alice", "bob", "eve", "nested-secret", "array-secret", "escaped-secret")
check("masked outer user handles retained", all(masked$user == "uid:1005"))
check("paged evidence excludes all structured identities recursively",
  !any(vapply(hidden, grepl, logical(1), x = by_id(masked, "wf-rich")$evidence_json, fixed = TRUE)))
decoded <- tryCatch(jsonlite::fromJSON(by_id(masked, "wf-rich")$evidence_json,
  simplifyVector = FALSE), error = function(e) list())
check("root and sibling identities use local UID regardless of field order",
  identical(decoded$user, "uid:1005") && identical(decoded$metadata$username, "uid:1005"))
check("UID zero stays real zero", identical(decoded$metadata$children[[1L]]$user, "uid:0"))
check("case-insensitive nested identity and UID keys", identical(decoded$metadata$children[[2L]]$User, "uid:2007"))
check("nested object identities inherit parent UID", identical(decoded$metadata$children[[3L]]$user, "uid:1005"))
check("identity array values are masked as a complete identity field", identical(decoded$metadata$children[[4L]]$username, "uid:1005"))
check("escaped identity key is interpreted structurally", identical(decoded$username, "uid:1005"))
check("unknown metadata and distinct false/zero remain", identical(decoded$future$unknown, "future-visible") && identical(decoded$future$enabled, FALSE) && identical(decoded$future$zero, 0L))
check("masked evidence retains long numeric and decimal literals",
  grepl('"measured":12345678901234567', by_id(masked, "wf-rich")$evidence_json, fixed = TRUE) &&
  grepl('"threshold":99.12500', by_id(masked, "wf-rich")$evidence_json, fixed = TRUE))
check("malformed masked evidence fails closed", identical(by_id(masked, "wf-invalid")$evidence_json, "{}"))
check("authorized evidence remains byte-for-byte unchanged",
  identical(revealed$evidence_json[match(stored$finding_id, revealed$finding_id)], stored$evidence_json))
check("authorized names remain original", all(revealed$user == "alice"))
detail <- cops_workload_finding("wf-rich", con, FALSE)
check("single finding evidence uses same masking as page",
  identical(detail$evidence_json, by_id(masked, "wf-rich")$evidence_json))
check("authorized detail preserves exact evidence", identical(cops_workload_finding("wf-rich", con, TRUE)$evidence_json, rich))
check("unknown finding remains NULL", is.null(cops_workload_finding("missing", con, FALSE)))
special <- list()
special[['a"b']] <- list(user = "quote-secret", keep = "quote-visible")
special[["a.b"]] <- list(username = "dot-secret", keep = "dot-visible")
special[["snow☃"]] <- list(User = "unicode-secret", keep = "snow-visible")
special_json <- as.character(jsonlite::toJSON(special, auto_unbox = TRUE))
special_masked <- tryCatch(.cops_workload_mask_evidence(special_json, 1005L, con),
  error = function(e) special_json)
check("quoted dotted and Unicode metadata paths keep all unrelated content",
  all(vapply(c("quote-visible", "dot-visible", "snow-visible"), grepl,
    logical(1), x = special_masked, fixed = TRUE)))
check("quoted dotted and Unicode paths mask identities",
  !any(vapply(c("quote-secret", "dot-secret", "unicode-secret"), grepl,
    logical(1), x = special_masked, fixed = TRUE)))
invisible(seed("wf-special", special_json, "login-special"))
for (word in c("quote-secret", "dot-secret", "unicode-secret"))
  check(paste("masked query cannot infer special-path identity", word),
    nrow(cops_workload_findings_page(con, list(q = word), FALSE)$rows) == 0L)
for (word in c("quote-visible", "dot-visible", "snow-visible"))
  check(paste("masked query retains special-path metadata", word),
    nrow(cops_workload_findings_page(con, list(q = word), FALSE)$rows) == 1L)
invisible(DBI::dbExecute(con, "DELETE FROM workload_findings WHERE finding_id='wf-special'"))
check("missing UID has an honest unknown handle", identical(
  .cops_workload_mask_evidence('{"user":"secret"}', NA, con), '{"user":"uid:?"}'))
check("existing prose is never scrubbed by username text", identical(
  .cops_workload_mask_evidence('{"note":"alice remains a visible word"}', 1005L, con),
  '{"note":"alice remains a visible word"}'))
for (ambiguous in c('{"user":"alice","user":"bob"}',
  '{"m":{"user":"alice"},"m":{"user":"bob"}}',
  '{"user":"alice","u\\u0073er":"bob"}',
  '{"m":{"note":"public"},"m":{"user":"secret"}}',
  '{"m":{"note":"public"},"\\u006d":{"user":"secret"}}'))
  check(paste("ambiguous identity paths fail closed", ambiguous),
    identical(.cops_workload_mask_evidence(ambiguous, 1005L, con), "{}"))
query <- function(q, reveal = FALSE, ...) cops_workload_findings_page(con,
  c(list(q = q, limit = 50L), list(...)), reveal)$rows
for (word in c(hidden, "malformed-secret")) check(paste("masked query cannot infer", word), nrow(query(word)) == 0L)
check("authorized query retains raw username and JSON matching", nrow(query("alice", TRUE)) == 4L)
check("authorized malformed evidence search unchanged", nrow(query("malformed-secret", TRUE)) == 1L)
for (word in c("visible-needle", "future-visible", "12345678901234567", "99.12500", "CPU-bound", "future", "1005", "hpcapp", "login_cpu", "login01"))
  check(paste("masked query retains visible field", word), nrow(query(word)) > 0L)
check("masked query accepts the displayed UID handle", nrow(query("uid:1005")) == 4L)
check("masked visible evidence search combines node/state filters",
  nrow(query("visible-needle", node = "login02", state = "active")) == 1L &&
  nrow(query("visible-needle", node = "login02", state = "resolved")) == 0L)
check("existing LIKE wildcards remain supported", nrow(query("visible%needle")) == 2L)
first <- cops_workload_findings_page(con, list(q = "visible-needle", limit = 1L), FALSE)
second <- cops_workload_findings_page(con, list(q = "visible-needle", limit = 1L,
  cursor = first$next_cursor), FALSE)
check("visible evidence filtering precedes signed keyset pagination", nrow(first$rows) == 1L && isTRUE(first$has_more) && nrow(second$rows) == 1L && !identical(first$rows$finding_id, second$rows$finding_id))
check("signed cursor contains no source usernames", !grepl("alice", cops_b64url_decode(strsplit(first$next_cursor, ".", fixed = TRUE)[[1L]][1L]), fixed = TRUE))
cops_is_permitted <- function(actor, capability) {
  if (identical(capability, "workload.view")) actor %in% c("viewer", "revealer")
  else identical(actor, "revealer")
}
cops_audit_log <- function(...) invisible(TRUE)
for (actor in c("viewer", "revealer")) {
  reveal <- identical(actor, "revealer")
  overview <- cops_svc_workload_overview(actor)
  check(paste(actor, "overview uses store masking boundary"), isTRUE(overview$ok) && identical(overview$data$reveal, reveal) &&
    identical(by_id(overview$data$latest_findings, "wf-rich")$evidence_json,
      if (reveal) rich else detail$evidence_json))
  ctx <- new.env(); ctx$t0 <- proc.time()[["elapsed"]]; ctx$db_ms <- 0
  ctx$request_id <- "fixture-evidence"; ctx$route <- "workloads/findings"
  ctx$method <- "GET"; ctx$etag <- NULL; ctx$inventory_revision <- NULL
  response <- cops_api_workloads_findings(list(q = "alice"), actor, ctx, list())
  body <- jsonlite::fromJSON(response$content, simplifyVector = FALSE)
  check(paste(actor, "actual REST serializer preserves capability-dependent query"), response$status == 200L && isTRUE(body$ok) && length(body$data$findings) == if (reveal) 4L else 0L)
  response <- cops_api_workloads_finding(list(), actor, ctx, "wf-rich")
  body <- jsonlite::fromJSON(response$content, simplifyVector = FALSE)
  check(paste(actor, "actual REST detail preserves evidence contract"), response$status == 200L && identical(body$data$finding$evidence_json, if (reveal) rich else detail$evidence_json))
}
denied <- cops_svc_workload_findings("denied")
check("permission denial remains at service boundary", !isTRUE(denied$ok) && identical(denied$error$status, "forbidden"))
check("all readers leave persisted source rows unchanged", identical(stored, DBI::dbGetQuery(con, "SELECT * FROM workload_findings ORDER BY finding_id")))
DBI::dbDisconnect(con)
con <- cops_workload_db()
check("masked contract survives close/reopen", identical(cops_workload_finding("wf-rich", con, FALSE)$evidence_json, detail$evidence_json))
DBI::dbDisconnect(con)
cat("RESULTS_JSON ", jsonlite::toJSON(results, auto_unbox = TRUE), "\n", sep = "")
passed <- sum(vapply(results, function(r) r$ok, logical(1)))
cat(sprintf("workload evidence masking tests: %d/%d\n", passed, length(results)))
if (passed != length(results)) quit(status = 1L)
cat("workload evidence masking tests: OK\n")
