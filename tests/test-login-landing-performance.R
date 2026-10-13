# tests/test-login-landing-performance.R — login/landing fast-path
# architectural invariants + auth transaction counters.
#
# Not a wall-clock CI gate: these assert the STRUCTURE of the fast path —
# stable asset versions, one capability/group resolution per login,
# deferred wiring, lazy tabs, and a snapshot-free landing summary.

suppressPackageStartupMessages({ library(DBI); library(RSQLite) })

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

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
count_fixed <- function(needle, hay) {
  parts <- strsplit(hay, needle, fixed = TRUE)[[1]]
  length(parts) - 1L
}

app <- paste(readLines("app.R", warn = FALSE), collapse = "\n")
srv <- paste(readLines("R/app_server.R", warn = FALSE), collapse = "\n")

# --- 1. Static asset versioning ---------------------------------------------
expect(!grepl('format(Sys.time(), "%s")', app, fixed = TRUE),
       "no wall-clock cache busts remain in app.R")
expect(grepl("cops_asset_version", app, fixed = TRUE),
       "asset URLs use cops_asset_version")
expect(!grepl('src = paste0("docs.js?v="', app, fixed = TRUE) &&
       !grepl('src = paste0("network-topology.js', app, fixed = TRUE),
       "feature JS is not eagerly loaded in the login HEAD")

# cops_asset_version: stable for unchanged files, changes with content.
source("R/cache.R")
af <- tempfile(fileext = ".css"); writeLines("a{color:red}", af)
v1 <- cops_asset_version(af); v2 <- cops_asset_version(af)
expect(identical(v1, v2), "asset version stable for unchanged file")
Sys.setFileTime(af, Sys.time() + 10)
v3 <- cops_asset_version(af)
expect(!identical(v1, v3), "asset version changes when file changes")
expect(nzchar(cops_asset_version(file.path(tempdir(), "definitely-missing.css"))),
       "missing asset still yields a stable fallback version")

# --- 2. Minimal login bundle + deferred manifest ----------------------------
expect(grepl("COPS_ASSET_MANIFEST", app, fixed = TRUE) &&
       grepl("cops-assets.js", app, fixed = TRUE),
       "deferred asset loader + manifest are wired")
m <- cops_asset_manifest()
expect(is.list(m$common) && is.list(m$tabs), "manifest has common + tab bundles")
expect(any(grepl("racks.css", unlist(m$common$css), fixed = TRUE)),
       "racks.css ships in the authenticated common bundle")
expect(any(grepl("network-topology.js", unlist(m$tabs[["Network Topology"]]$js),
                 fixed = TRUE)),
       "network-topology.js is a tab-scoped deferred bundle")
expect(!any(grepl("docs.js", unlist(m$common$js), fixed = TRUE)),
       "docs.js stays out of the common bundle")
js <- paste(readLines("www/cops-assets.js", warn = FALSE), collapse = "\n")
expect(grepl("performance.mark", js, fixed = TRUE) &&
       grepl("cops_authenticated_shell", js, fixed = TRUE) &&
       grepl("requestIdleCallback", js, fixed = TRUE),
       "loader marks the auth shell and idle-preloads tab bundles")
expect(!grepl('addCustomMessageHandler("cops:ui-ready"', js, fixed = TRUE),
       "loader must not clobber the single cops:ui-ready handler")

# --- 3. Deferred pre-auth wiring --------------------------------------------
expect(count_fixed("cops_job_stream_wire(session)", srv) == 1L &&
       grepl("auth_init_done", srv, fixed = TRUE),
       "job stream wires once, post-auth")
expect(grepl("agent_mgmt_ready", srv, fixed = TRUE) &&
       count_fixed("cops_agent_server(\"agent_mgmt\"", srv) == 1L,
       "agent fleet module initializes lazily, once")
expect(!grepl('cops_agent_server("agent_mgmt", actor = session_user)\n\n  # --- VMs',
             srv, fixed = TRUE),
       "agent server no longer runs at session construction")

# --- 4. Lazy tab bodies ------------------------------------------------------
lazy_tabs <- c(vms_body = "VMs", slurm_body = "Slurm",
               network_body = "Network Topology")
for (out in names(lazy_tabs)) {
  pat <- sprintf('output$%s <- renderUI({\n    req(input$main_nav == "%s")',
                 out, lazy_tabs[[out]])
  expect(grepl(pat, srv, fixed = TRUE),
         paste(out, "is lazy-gated on its tab"))
}
expect(!grepl('cops_network_tab()', app, fixed = TRUE) &&
       !grepl('cops_vms_workspace_ui()', app, fixed = TRUE) &&
       !grepl('cops_clusters_workspace_ui()', app, fixed = TRUE),
       "main shell no longer constructs hidden tab bodies")
expect(grepl('network_structure_id <- reactiveVal("")', srv, fixed = TRUE),
       "network model is cold until its tab opens")
expect(grepl('req(nzchar(network_structure_id()))', srv, fixed = TRUE),
       "network build requires the tab-activated structure id")
expect(grepl('if (isTRUE(authenticated())) cops_retired_version() else ""',
             srv, fixed = TRUE),
       "retired polling is auth-gated")

# --- 5. ui-ready on first authenticated flush --------------------------------
expect(grepl("session$onFlushed(function()", srv, fixed = TRUE) &&
       grepl('sendCustomMessage("cops:ui-ready", list(authenticated = TRUE))',
             srv, fixed = TRUE),
       "authenticated ui-ready is emitted on the first shell flush")

# --- 6. Auth context: one identity pass per login ----------------------------
root <- tempfile("cops-login-perf-")
dir.create(root, recursive = TRUE)
on.exit(unlink(root, recursive = TRUE, force = TRUE), add = TRUE)
Sys.setenv(COPS_AUTH_DB = file.path(root, "auth.sqlite"),
           COPS_AUTH_RUNTIME_DB = file.path(root, "runtime.sqlite"),
           COPS_AUTH_MODE_FILE = file.path(root, "auth-mode.json"),
           COPS_SUPERUSERS = "")
writeLines('{"version":1,"mode":"NORMAL"}', Sys.getenv("COPS_AUTH_MODE_FILE"))
# Fixture auth config: root-only local login is the production default, so
# the perf user must be an explicit allowed local principal.  cops_auth_cfg()
# re-reads config/auth.yml relative to cwd — point it at the fixture root.
dir.create(file.path(root, "config"), recursive = TRUE, showWarnings = FALSE)
writeLines(c(
  "default:",
  "  auth:",
  "    mode: cas",
  "    local:",
  "      enabled: true",
  "      allowed_users:",
  "        - perfuser"),
  file.path(root, "config", "auth.yml"))
perf_wd <- setwd(root)
on.exit(setwd(perf_wd), add = TRUE)
cops_auth_init_db()

# Mock Linux/SSSD provider with call counters — one login must not fork
# getent/id more than once each.
proc_calls <- new.env()
proc_calls$getent <- 0L; proc_calls$id <- 0L
cops_safe_process_run <- function(cmd, args = character(0), ...) {
  if (grepl("getent", cmd)) {
    proc_calls$getent <- proc_calls$getent + 1L
    return(list(status = 0L, stderr = "",
                stdout = "perfuser:x:42001:42001:Perf User:/home/perfuser:/bin/bash\n"))
  }
  if (grepl("id", cmd)) {
    proc_calls$id <- proc_calls$id + 1L
    return(list(status = 0L, stdout = "perfuser cops-agent-viewer\n", stderr = ""))
  }
  list(status = 1L, stdout = "", stderr = "unexpected process")
}

cops_user_allow("perfuser", actor = "test", reason = "perf fixture")
# Give the fixture user an ACTIVE permanent password.
pw <- "Perf!test1234"
con <- cops_auth_db()
DBI::dbExecute(con,
  "INSERT INTO password_credentials (username, password_hash, status, created_at, updated_at)
   VALUES ('perfuser', :h, 'ACTIVE', :t, :t)",
  list(h = cops_password_hash(pw), t = cops_ts()))
DBI::dbDisconnect(con)

proc_calls$getent <- 0L; proc_calls$id <- 0L
res <- cops_auth_login_ctx("perfuser", pw, source_ip = "192.0.2.30",
                           user_agent = "perf-test")
expect(is.character(res) && nchar(res) == 64L,
       "fixture login returns a raw session token")
expect(proc_calls$getent == 1L,
       sprintf("exactly one getent per login (got %d)", proc_calls$getent))
expect(proc_calls$id == 1L,
       sprintf("exactly one id lookup per login (got %d)", proc_calls$id))
ctx <- attr(res, "cops_auth_ctx")
expect(isTRUE(ctx$ok) && length(ctx$capabilities) > 0L &&
       "agent:read" %in% ctx$capabilities,
       "login context carries the resolved capability set")

# Session-restore path: one consolidated context, no password work.
proc_calls$getent <- 0L; proc_calls$id <- 0L
sc <- cops_auth_session_context(as.character(res), source_ip = "192.0.2.30")
expect(isTRUE(sc$ok) && identical(sc$ctx$username, "perfuser"),
       "session context validates + resolves in one pass")
expect(proc_calls$getent == 1L && proc_calls$id == 1L,
       sprintf("restore does one getent + one id (got %d/%d)",
               proc_calls$getent, proc_calls$id))

# Benchmark: 100 successful fixture logins (hash cost intentionally included;
# the counter check is the invariant, not the wall clock).
# Bench excludes the intentional rate limiter — it is a throttle, not
# per-login work. Each login still pays the real password-hash cost.
real_rl <- cops_rate_limit_login
cops_rate_limit_login <- function(...) list(allowed = TRUE)
on.exit(cops_rate_limit_login <- real_rl, add = TRUE)
proc_calls$getent <- 0L; proc_calls$id <- 0L
t0 <- Sys.time()
tokens <- character(100)
for (i in seq_len(100L)) {
  r <- cops_auth_login_ctx("perfuser", pw)
  if (is.null(r)) stop(sprintf("fixture login %d failed", i))
  tokens[i] <- as.character(r)
}
elapsed <- as.numeric(difftime(Sys.time(), t0, units = "secs"))
expect(proc_calls$getent == 100L && proc_calls$id == 100L,
       sprintf("100 logins = 100 getent + 100 id (got %d/%d)",
               proc_calls$getent, proc_calls$id))
expect(length(unique(tokens)) == 100L, "each login mints a distinct session")
cat(sprintf("  [bench] 100 logins: %.2fs total, %.1fms median-equivalent\n",
            elapsed, elapsed * 10))

# Restore benchmark over the minted tokens.
t1 <- Sys.time()
ok_n <- sum(vapply(tokens, function(tk)
  isTRUE(cops_auth_session_context(tk)$ok), logical(1)))
expect(ok_n == 100L, "100 minted sessions all restore")
cat(sprintf("  [bench] 100 session restores: %.2fs total\n",
            as.numeric(difftime(Sys.time(), t1, units = "secs"))))
setwd(perf_wd)  # repo-relative readLines resume below; on.exit still guards

# --- 7. Landing summary: no snapshot parse ----------------------------------
expect(grepl("cops_landing_summary", paste(readLines("R/read_models.R",
       warn = FALSE), collapse = "\n"), fixed = TRUE) &&
       grepl("cops_cache_read_cached", paste(readLines("R/cache.R",
       warn = FALSE), collapse = "\n"), fixed = TRUE) &&
       grepl('pat = "^/api/v1/landing$"', paste(readLines("R/http_api.R",
       warn = FALSE), collapse = "\n"), fixed = TRUE),
       "landing endpoint + cache-hit-only snapshot path exist")
expect(grepl("cops_landing_summary()", srv, fixed = TRUE) &&
       grepl("cops-racks-skeleton", srv, fixed = TRUE),
       "Racks KPI/landing path uses the read model with a skeleton state")
expect(is.null(cops_cache_read_cached()),
       "cache-hit-only read returns NULL cold — no implicit snapshot parse")

# --- 8. Multi-session snapshot reuse ----------------------------------------
expect(grepl("snapshot_hash(), rack_layout_id(), rack_pdu_id()", srv,
             fixed = TRUE) &&
       grepl("cache = VIEW_DATA_CACHE", srv, fixed = TRUE),
       "view_data bindCache keys generation identity into the shared cache")
rm_lines <- readLines("R/read_models.R", warn = FALSE)
land_rng <- seq(grep("cops_landing_summary <- function", rm_lines, fixed = TRUE),
                grep("cops_api_landing <- function", rm_lines, fixed = TRUE) - 1L)
land_fn <- paste(rm_lines[land_rng], collapse = "\n")
expect(grepl("cops_cache_read_cached()", land_fn, fixed = TRUE) &&
       !grepl("cops_cache_read()", land_fn, fixed = TRUE),
       "landing summary never parses the snapshot file")

cat("login/landing performance tests: OK\n")
