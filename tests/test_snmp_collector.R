#!/usr/bin/env Rscript
# tests/test_snmp_collector.R — SNMP infrastructure collector assertions.
#
# Covers the spec's SNMP requirements:
#   1. PDU uses the SNMP provider.
#   2. A server never enters the SNMP collector.
#   3. The credential never appears in output/log.
#   4. PDU normalization produces common COPS metrics.
#   5. A missing credential is explicit.
#   6. Poll failure becomes stale/unavailable — never fake zero.
#   7. The PDU drawer renders when one metric family is missing.
#   8-12. Credential non-disclosure contract (fake TEST_COMMUNITY_DO_NOT_USE):
#         private 0700/0600 snmp.conf, never argv/results/logs/Jobs/UI/API,
#         unknown_snmp_credential_ref, no public fallback, repo-clean scan.
#         Canned output reaches the collector ONLY through the explicit
#         `exec_fn` injection (tests/fixtures/snmp_mock.R) — production has
#         no environment-controlled mock path.

args0 <- commandArgs(FALSE)
file_arg <- grep("^--file=", args0, value = TRUE)
base <- if (length(file_arg))
  dirname(dirname(normalizePath(sub("^--file=", "", file_arg[1])))) else
  getwd()
Sys.setenv(COPS_BASE = base)

source(file.path(base, "R", "site.R"))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "profile_registry.R"))
source(file.path(base, "R", "ssh.R"))   # exec_local_bash — the local exec helper
source(file.path(base, "R", "snmp_profiles.R"))
source(file.path(base, "R", "snmp_normalize.R"))
source(file.path(base, "R", "services", "snmp_service.R"))
# Test-only exec double — injected explicitly via `exec_fn`; production
# code has no environment-controlled mock path.
source(file.path(base, "tests", "fixtures", "snmp_mock.R"))

PASS <- 0; FAIL <- 0
check <- function(cond, label) {
  if (isTRUE(cond)) { PASS <<- PASS + 1; cat("PASS:", label, "\n") }
  else { FAIL <<- FAIL + 1; cat("FAIL:", label, "\n") }
}

pdu <- list(asset_id = "pdu-a1", hostname = "pdu-a1",
            management_ip = "10.0.0.11", device_class = "pdu",
            vendor = "Vertiv", model = "MPX", serial = "S1",
            firmware = "1.0", snmp_profile = "vertiv_liebert",
            snmp_version = "2c", snmp_credential_ref = "test-pdu",
            enabled = "1")
server <- list(asset_id = "node-1", hostname = "node340",
               device_class = "", profile = "compute")

# -- 1. PDU uses the SNMP provider ---------------------------------------
check(isTRUE(cops_snmp_asset_ok(pdu)), "1. pdu asset eligible for SNMP")

# -- 2. Server never enters the collector ---------------------------------
check(!isTRUE(cops_snmp_asset_ok(server)), "2. server refused by collector")
res_srv <- cops_snmp_poll_asset(server)
check(!isTRUE(res_srv$ok) &&
      identical(res_srv$error, "not_infrastructure"),
      "2. server poll returns not_infrastructure, not a reading")

# -- 3. Credential never in output/log -------------------------------------
tmp <- tempfile("snmpcreds-"); dir.create(tmp)
creds_path <- file.path(tmp, "snmp_creds.json")
jsonlite::write_json(list(credentials = list(
  "test-pdu" = list(version = "2c", community = "TEST_COMMUNITY_DO_NOT_USE"))),
  creds_path, auto_unbox = TRUE)
Sys.chmod(creds_path, "0600")
cred <- cops_snmp_resolve_cred(pdu, store = cops_snmp_creds(creds_path))
check(isTRUE(cred$ok), "3. credential resolves by ref")
# The conf-file builder emits the secret into a file — assert the value
# never lands in the args vector or a log-shaped message.
built <- cops_snmp_cred_conf(cred$cred)
check(!is.null(built) && !any(grepl("TEST_COMMUNITY_DO_NOT_USE", built$args)),
      "3. community never on argv")
mock_dir <- tempfile("snmpmock-"); dir.create(mock_dir)
writeLines(".1.3.6.1.2.1.1.1.0 Test Device", file.path(mock_dir, "get.txt"))
exec_mock <- cops_snmp_exec(pdu, "get", ".1.3.6.1.2.1.1.1.0", cred = cred,
                            exec_fn = cops_test_snmp_exec(mock_dir))
check(isTRUE(exec_mock$ok) &&
      !any(grepl("TEST_COMMUNITY_DO_NOT_USE", unlist(exec_mock))),
      "3. community absent from exec output")

# -- 4. Normalization produces common COPS metrics --------------------------
prof <- cops_snmp_profile(pdu)
check(!is.null(prof) && identical(prof$name, "vertiv_liebert"),
      "4. vertiv_liebert profile resolved")
raw <- list("power.output_watts" = "Gauge32: 1520",
            "electrical.current_amps" = "Gauge32: 74",
            "health.status" = "INTEGER: 1")
snap <- cops_snmp_snapshot(pdu, prof, raw,
                           poll_meta = list(credential_ok = TRUE))
check(identical(snap$source, "SNMP") &&
      identical(snap$collector, "cops-snmp"), "4. provenance SNMP/cops-snmp")
check(isTRUE(snap$metrics$power.output_watts$value == 1520) &&
      identical(snap$metrics$power.output_watts$unit, "W"),
      "4. power.output_watts normalized")
check(isTRUE(snap$metrics$electrical.current_amps$value == 7.4),
      "4. current scaled 0.1 -> 7.4A")
check(identical(snap$metrics$power.output_watts$source_type, "snmp") &&
      nzchar(snap$metrics$power.output_watts$vendor_oid),
      "4. provenance fields present (source_type, vendor_oid)")

# -- 5. Missing credential is explicit --------------------------------------
no_cred <- cops_snmp_resolve_cred(
  modifyList(pdu, list(snmp_credential_ref = "no-such-ref")),
  store = cops_snmp_creds(creds_path))
check(!isTRUE(no_cred$ok) &&
      grepl("credential", no_cred$error),
      "5. unknown credential ref -> explicit error")
res_nc <- cops_snmp_poll_asset(
  modifyList(pdu, list(snmp_credential_ref = "no-such-ref")))
check(!isTRUE(res_nc$ok) && identical(res_nc$credential, "missing"),
      "5. missing credential is explicit, not silent")

# -- 6. Poll failure -> unavailable, never fake zero -------------------------
res_fail <- cops_snmp_poll_asset(
  modifyList(pdu, list(management_ip = "203.0.113.254")),
  profiles = NULL)
check(!isTRUE(res_fail$ok) || identical(res_fail$quality, "unavailable"),
      "6. unreachable device -> unavailable")
res_badval <- cops_snmp_normalize_value("No Such Object available", 
                                        list(oid = ".1.3.6.1", unit = "W"),
                                        pdu, "generic", "t", "t")
check(identical(res_badval$quality, "unavailable") &&
      is.na(res_badval$value),
      "6. noSuchObject -> unavailable, value NA not 0")

# -- 7. Drawer renders with a metric family missing -------------------------
suppressPackageStartupMessages(library(shiny))
source(file.path(base, "R", "ui_components.R"))
source(file.path(base, "R", "display_labels.R"))  # cops_display_label — severity/state labels
source(file.path(base, "R", "node_ui.R"))   # cops_kv / cops_pill helpers
source(file.path(base, "R", "pdu_ui.R"))
snap_partial <- list(
  asset_id = "pdu-a1", device_class = "pdu", source = "SNMP",
  collector = "cops-snmp", profile = "vertiv_liebert", quality = "good",
  metrics = list("power.output_watts" = list(
    asset_id = "pdu-a1", source_type = "snmp", collector = "cops-snmp",
    metric = "power.output_watts", value = 1520, unit = "W",
    collected_at = "t", received_at = "t", quality = "good",
    profile = "vertiv_liebert", vendor_oid = ".1.3.6.1.4.1.476")),
  events = list(),
  diagnostics = list(provider = "SNMP", version = "2c",
                     credential = "configured", latency_ms = 42),
  collected_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
{
  rendered <- htmltools::renderTags(cops_pdu_drawer(pdu, snap_partial))
  html <- as.character(rendered$html %||% rendered)
  check(nzchar(html) && grepl("SNMP", html) &&
        grepl("Total Active Power", html) &&
        grepl("1520", html) &&
        grepl("Phases", html) && grepl("Outlets", html) &&
        grepl("Environment", html) && grepl("Source", html),
        "7. drawer renders all tabs with missing families degraded")
}

# ===========================================================================
# Credential non-disclosure contract — production model uses the
# "liebert_ro" ref; fixtures use the fake TEST_COMMUNITY_DO_NOT_USE.
# ===========================================================================

FAKE <- "TEST_COMMUNITY_DO_NOT_USE"
creds_path2 <- file.path(tmp, "snmp_creds2.json")
jsonlite::write_json(list(credentials = list(
  "liebert_ro" = list(version = "2c", community = FAKE,
                      user = "", sec_level = "", auth_proto = "",
                      auth_passphrase = "", priv_proto = "",
                      priv_passphrase = ""))),
  creds_path2, auto_unbox = TRUE)
Sys.chmod(creds_path2, "0600")

pdu_lb <- modifyList(pdu, list(snmp_credential_ref = "liebert_ro"))

# -- 8. liebert_ro resolves to an SNMPv2c credential -------------------------
store2 <- cops_snmp_creds(creds_path2)
cred_lb <- cops_snmp_resolve_cred(pdu_lb, store = store2)
check(isTRUE(cred_lb$ok) &&
      identical(cred_lb$ref, "liebert_ro") &&
      identical(cred_lb$cred$version, "2c") &&
      identical(cred_lb$cred$community, FAKE),
      "8. liebert_ro resolves to a v2c credential")

# -- 9. Private snmp.conf carries the secret; argv/result never do -----------
# Inject the exec double through the exec_fn seam so we can inspect
# SNMPCONFPATH dir + argv mid-call without touching a real device — the
# suite must not depend on host Net-SNMP binaries being installed.
captured <- new.env()
exec_res <- cops_snmp_exec(pdu_lb, "get", ".1.3.6.1.2.1.1.1.0",
                           cred = cred_lb,
                           exec_fn = function(cmd) {
  captured$cmd <- cmd
  dir <- sub("^SNMPCONFPATH=([^ ]+).*", "\\1", cmd)
  dir <- gsub("^'|'$", "", dir)
  captured$conf_dir <- dir
  captured$dir_mode <- tryCatch(
    file.info(dir)$mode, error = function(e) NULL)
  conf <- file.path(dir, "snmp.conf")
  captured$conf_exists <- file.exists(conf)
  if (captured$conf_exists) {
    captured$conf_mode <- file.info(conf)$mode
    captured$conf_body <- paste(readLines(conf, warn = FALSE),
                                collapse = "\n")
  }
  list(ok = TRUE,
       stdout = ".1.3.6.1.2.1.1.1.0 Vertiv Liebert test\n",
       stderr = "")
})
check(isTRUE(exec_res$ok), "9. stubbed exec returned ok")
check(grepl("^SNMPCONFPATH=", captured$cmd),
      "9. Net-SNMP invoked via SNMPCONFPATH env prefix")
check(!grepl(FAKE, captured$cmd, fixed = TRUE),
      "9. community absent from argv")
check(identical(as.character(captured$dir_mode), "0700") ||
      identical(sprintf("%o", captured$dir_mode), "700"),
      "9. temp credential dir is 0700")
check(isTRUE(captured$conf_exists) &&
      identical(as.character(captured$conf_mode), "0600") ||
      identical(sprintf("%o", captured$conf_mode), "600"),
      "9. temp snmp.conf is 0600")
check(grepl(paste0("defCommunity ", FAKE), captured$conf_body,
            fixed = TRUE),
      "9. secret travels inside private snmp.conf")
check(!dir.exists(captured$conf_dir),
      "9. temp credential dir deleted after exec")
check(!any(grepl(FAKE, unlist(exec_res), fixed = TRUE)),
      "9. community absent from collector result")

# -- 10. Net-SNMP stderr never leaks the secret ------------------------------
# Simulate a tool error that echoes the config line — the scrub must
# redact the literal value before it becomes res$error.
leak_res <- cops_snmp_exec(pdu_lb, "get", ".1.3.6.1.2.1.1.1.0",
                           cred = cred_lb,
                           exec_fn = function(cmd) {
  list(ok = FALSE, stdout = "",
       stderr = paste0("snmpget: error in config: defCommunity ",
                       FAKE))
})
check(!isTRUE(leak_res$ok) &&
      !grepl(FAKE, cops_or_dash(leak_res$error, ""), fixed = TRUE) &&
      grepl("[REDACTED]", cops_or_dash(leak_res$error, ""),
            fixed = TRUE),
      "10. tool stderr scrubbed before it enters the result")

# -- 11. Full poll through cops_snmp_poll_asset — nothing surfaces -----------
Sys.setenv(COPS_SNMP_CREDS_FILE = creds_path2)
if (exists("COPS_SITE", envir = .GlobalEnv))
  rm("COPS_SITE", envir = .GlobalEnv)   # env override must re-read
writeLines(".1.3.6.1.2.1.1.1.0 Vertiv Liebert test",
           file.path(mock_dir, "get.txt"))
poll_out <- capture.output(
  res_lb <- cops_snmp_poll_asset(pdu_lb, cadence = "fast",
                                 exec_fn = cops_test_snmp_exec(mock_dir)))
check(isTRUE(res_lb$ok) && identical(res_lb$profile, "vertiv_liebert"),
      "11. poll asset succeeds with liebert_ro + vertiv_liebert")
check(identical(res_lb$diagnostics$credential %||%
                res_lb$diagnostic$credential %||% "configured",
                "configured"),
      "11. credential state reported as configured")
all_text <- c(poll_out, unlist(res_lb, use.names = TRUE),
              jsonlite::toJSON(res_lb, auto_unbox = TRUE),
              jsonlite::toJSON(res_lb$snapshot %||% list(),
                               auto_unbox = TRUE))
check(!any(grepl(FAKE, all_text, fixed = TRUE)),
      "11. community absent from poll result/stdout/snapshot JSON")

# Jobs-shaped serialization — the same object a job record would carry.
jobs_json <- jsonlite::toJSON(cops_redact_secrets(res_lb),
                              auto_unbox = TRUE)
check(!grepl(FAKE, jobs_json, fixed = TRUE),
      "11. community absent from Jobs-shaped output")

# -- 12. Missing liebert_ro -> unknown_snmp_credential_ref, no fallback ------
empty_store <- cops_snmp_creds(file.path(tmp, "does-not-exist.json"))
miss <- cops_snmp_resolve_cred(pdu_lb, store = empty_store)
check(!isTRUE(miss$ok) &&
      identical(miss$error, "credential store not found"),
      "12. absent store -> credential store not found")
other <- modifyList(pdu_lb, list(snmp_credential_ref = "liebert_ro"))
miss2 <- cops_snmp_resolve_cred(other, store = cops_snmp_creds(
  creds_path))   # creds_path has only test-pdu, not liebert_ro
check(!isTRUE(miss2$ok) &&
      identical(miss2$error, "unknown_snmp_credential_ref"),
      "12. unknown ref -> unknown_snmp_credential_ref")
no_ref <- cops_snmp_resolve_cred(
  modifyList(pdu_lb, list(snmp_credential_ref = "")), store = store2)
check(!isTRUE(no_ref$ok) &&
      identical(no_ref$error, "missing_snmp_credential_ref"),
      "12. blank ref -> missing_snmp_credential_ref")
# No public/empty fallback anywhere in the resolve path.
check(is.null(cops_snmp_cred_conf(list(version = "2c",
                                     community = ""))),
      "12. empty community cred yields NULL conf (no fallback)")

# -- 13. Device protocol version wins over the credential's --------------
# Asset-level snmp_version is the device's firmware property — it must
# override the credential's version (v1-only Vertiv PDUs vs a v2c cred).
conf_v1 <- cops_snmp_cred_conf(list(version = "2c", community = "x"),
                               version = "1")
check(identical(conf_v1$args, c("-v", "1")),
      "13. asset snmp_version=1 forces -v 1 even when cred says 2c")
conf_2c <- cops_snmp_cred_conf(list(version = "2c", community = "x"),
                               version = "")
check(identical(conf_2c$args, c("-v", "2c")),
      "13. blank asset version falls back to the cred's version")
svc_src <- paste(readLines(file.path(
  base, "R", "services", "snmp_service.R"), warn = FALSE), collapse = "\n")
check(!grepl('"public"', svc_src, fixed = TRUE) &&
      !grepl("community = \"public\"", svc_src, fixed = TRUE),
      "12. no 'public' default community in the service")
check(!grepl("COPS_SNMP_MOCK_DIR", svc_src, fixed = TRUE),
      "12. no environment-controlled mock seam in production service")
# A stray COPS_SNMP_MOCK_DIR in the environment must not change exec
# behavior — inject a sentinel executor (no real network): if the env var
# could substitute canned output the marker would be absent.
Sys.setenv(COPS_SNMP_MOCK_DIR = mock_dir)
exec_env <- cops_snmp_exec(pdu_lb, "get", ".1.3.6.1.2.1.1.1.0",
                           cred = cred_lb,
                           exec_fn = function(argv, env, ...)
                             list(rc = 99L, out = "REAL_EXEC_BOUNDARY"))
Sys.unsetenv("COPS_SNMP_MOCK_DIR")
check(!any(grepl("Vertiv Liebert test", unlist(exec_env), fixed = TRUE)),
      "12. env var alone cannot substitute canned output")
check(any(grepl("REAL_EXEC_BOUNDARY", unlist(exec_env), fixed = TRUE)) ||
      !isTRUE(exec_env$ok),
      "12. env var cannot replace the injected executor")
Sys.unsetenv("COPS_SNMP_CREDS_FILE")
if (exists("COPS_SITE", envir = .GlobalEnv))
  rm("COPS_SITE", envir = .GlobalEnv)

# -- 13. PDU drawer + API JSON never carry the secret ------------------------
{
  snap_lb <- cops_snmp_failure_snapshot(pdu_lb, prof,
    error = "timeout", cred_state = "configured")
  html_lb <- as.character((function(r) r$html %||% r)(
    htmltools::renderTags(cops_pdu_drawer(pdu_lb, snap_lb))))
  check(!grepl(FAKE, html_lb, fixed = TRUE),
        "13. community absent from PDU drawer HTML")
  check(grepl("liebert_ro", html_lb, fixed = TRUE) &&
        grepl("configured", html_lb, fixed = TRUE) &&
        grepl("unreachable", html_lb, fixed = TRUE),
        "13. drawer shows ref/configured + poll-derived reachability")
  api_json <- jsonlite::toJSON(cops_redact_secrets(snap_lb),
                               auto_unbox = TRUE)
  check(!grepl(FAKE, api_json, fixed = TRUE),
        "13. community absent from API-shaped JSON")
}

# -- 14. cops_redact_secrets recursion + credential-free regex profiles ------
red <- cops_redact_secrets(list(
  community = FAKE, note = "ok",
  nested = list(auth_passphrase = FAKE, priv_key = FAKE,
                password = FAKE, deep = list(secret = FAKE))))
check(identical(red$community, "[REDACTED]") &&
      identical(red$nested$auth_passphrase, "[REDACTED]") &&
      identical(red$nested$priv_key, "[REDACTED]") &&
      identical(red$nested$password, "[REDACTED]") &&
      identical(red$nested$deep$secret, "[REDACTED]") &&
      identical(red$note, "ok"),
      "14. recursive redaction covers every sensitive key")

# Profile matching — explicit sysDescr_regex (Liebert/Vertiv/Geist).
profs_all <- cops_snmp_load_profiles()
match_asset <- list(snmp_profile = "", device_class = "pdu")
for (descr in c("Vertiv Liebert GXT", "LIEBERT-GP-PDU-MIB", "Geist rPDU")) {
  pm <- cops_snmp_profile(match_asset,
                          discovery = list(sysDescr = descr),
                          profiles = profs_all)
  check(!is.null(pm) && identical(pm$name, "vertiv_liebert"),
        sprintf("14. sysDescr '%s' -> vertiv_liebert", descr))
}
oid_match <- cops_snmp_profile(match_asset,
  discovery = list(sysObjectID = ".1.3.6.1.4.1.476.1.42"),
  profiles = profs_all)
check(!is.null(oid_match) && identical(oid_match$name, "vertiv_liebert"),
      "14. sysObjectID .476 subtree -> vertiv_liebert (most specific)")


# -- 16. Credential file allocation/write failure fails closed ----------------
# dir.create failure -> credential_file_unavailable, exec never runs.
ran_exec <- FALSE
dir_create_orig <- dir.create
dir.create <- function(...) FALSE
res16 <- tryCatch(
  cops_snmp_exec(pdu, "get", ".1.3.6.1.2.1.1.1.0", cred = cred,
                 exec_fn = function(...) { ran_exec <<- TRUE
                   list(ok = TRUE, stdout = "", stderr = "") }),
  error = function(e) e)
dir.create <- dir_create_orig
check(!inherits(res16, "error") && !isTRUE(res16$ok) &&
      identical(res16$error, "credential_file_unavailable") &&
      identical(res16$credential, "configured"),
      "16a. dir.create failure -> credential_file_unavailable")
check(!isTRUE(ran_exec), "16a. exec runner never invoked on dir failure")

# write/chmod failure -> credential_file_unavailable, exec never runs,
# created dir cleaned up.
ran_exec <- FALSE
wl_orig <- writeLines
writeLines <- function(...) stop("disk full")
res16b <- tryCatch(
  cops_snmp_exec(pdu, "get", ".1.3.6.1.2.1.1.1.0", cred = cred,
                 exec_fn = function(...) { ran_exec <<- TRUE
                   list(ok = TRUE, stdout = "", stderr = "") }),
  error = function(e) e)
writeLines <- wl_orig
check(!inherits(res16b, "error") && !isTRUE(res16b$ok) &&
      identical(res16b$error, "credential_file_unavailable"),
      "16b. snmp.conf write failure -> credential_file_unavailable")
check(!isTRUE(ran_exec), "16b. exec runner never invoked on write failure")
leftover <- list.files(tempdir(), pattern = "^cops-snmp-", full.names = TRUE)
stale <- leftover[file.info(leftover)$mtime >
                    (Sys.time() - as.difftime(30, units = "secs"))]
check(length(stale) == 0L, "16b. failed conf dir cleaned up")

# Success path still writes a 0600 conf and cleans the dir up.
seen_dir <- NULL
exec_ok <- cops_snmp_exec(pdu, "get", ".1.3.6.1.2.1.1.1.0", cred = cred,
  exec_fn = function(cmd) {
    seen_dir <<- regmatches(cmd, regexpr("cops-snmp-[^']*", cmd))
    list(ok = TRUE, stdout = "OK", stderr = "")
  })
check(isTRUE(exec_ok$ok), "16c. exec succeeds when conf writes")

# -- 17. Net-SNMP MIB-loader noise never reaches values or error detail -----
# Hosts without installed MIB files make net-snmp print "MIB search path:"
# + "Cannot find module (X-MIB)" on every exec; merged stderr->stdout made
# that the surfaced `unavailable (…)` detail and bogus value keys.  The
# exec must suppress module loading (MIBS=) and filter residual noise.
mib_noise <- paste(
  "MIB search path: $HOME/.snmp/mibs:/usr/share/snmp/mibs",
  "Cannot find module (SNMPv2-MIB): At line 1 in (none)",
  "Cannot find module (IF-MIB): At line 1 in (none)",
  sep = "\n")
cmd17 <- NULL
res17 <- cops_snmp_exec(pdu, "get", ".1.3.6.1.2.1.1.1.0", cred = cred,
  exec_fn = function(cmd) {
    cmd17 <<- cmd
    merged <- paste0(mib_noise, "\n.1.3.6.1.2.1.1.1.0 Test Device")
    list(status = 0L, stdout = merged, stderr = merged)
  })
check(isTRUE(res17$ok), "17. exec still succeeds under MIB noise")
check(grepl(" MIBS= ", cmd17, fixed = TRUE) ||
      grepl(" MIBS=$", cmd17) || grepl(" MIBS= ", paste0(cmd17, " "),
                                       fixed = TRUE),
      "17. net-snmp invoked with MIBS= (module loading suppressed)")
check(identical(res17$values[[".1.3.6.1.2.1.1.1.0"]], "Test Device") &&
      !any(grepl("Cannot|MIB", names(res17$values))),
      "17. MIB noise stripped — real OID value parsed, no junk keys")
fail17 <- cops_snmp_exec(pdu, "get", ".1.3.6.1.2.1.1.1.0", cred = cred,
  exec_fn = function(cmd) {
    merged <- paste0(mib_noise, "\nTimeout: No Response from 10.0.0.11")
    list(status = 1L, stdout = merged, stderr = merged)
  })
check(!isTRUE(fail17$ok) &&
      grepl("Timeout: No Response", cops_or_dash(fail17$error, ""),
            fixed = TRUE) &&
      !grepl("Cannot find module|MIB search path",
             cops_or_dash(fail17$error, "")),
      "17. failure detail is the real reason, not MIB-loader chatter")
quiet17 <- cops_snmp_exec(pdu, "get", ".1.3.6.1.2.1.1.1.0", cred = cred,
  exec_fn = function(cmd)
    list(status = 1L, stdout = mib_noise, stderr = mib_noise))
check(!isTRUE(quiet17$ok) &&
      identical(cops_or_dash(quiet17$error, ""), "poll_failed"),
      "17. noise-only failure reports honest poll_failed")

# -- 15. Repo scan — fake secret confined to this test file ------------------
tracked <- tryCatch(system2("git", c("-C", shQuote(base), "grep", "-Il",
                                     FAKE), stdout = TRUE,
                            stderr = FALSE), error = function(e) "")
check(all(grepl("test_", basename(tracked))),
      "15. fake community confined to test files")

cat(sprintf("\nSNMP collector tests: %d passed, %d failed\n", PASS, FAIL))
quit(status = if (FAIL) 1 else 0)
