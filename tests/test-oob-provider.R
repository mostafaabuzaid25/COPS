#!/usr/bin/env Rscript
# tests/test-oob-provider.R — CopsOobProvider / LANplus control-plane contract.
#
# LANplus exists ONLY as an explicit, operator-triggered OOB control plane.
# These tests prove:
#   * the single execution boundary (allowlist, argv construction, secret
#     hygiene) with an injected runner — no real ipmitool, no real BMC;
#   * permission/confirmation gating and clean failure normalization;
#   * the telemetry plane never reaches the provider (static assertions);
#   * iDRAC/KVM are verified-metadata browser navigation, not LANplus.

suppressPackageStartupMessages(library(jsonlite))

`%||%` <- function(x, y) if (is.null(x)) y else x
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

repo <- getwd()

# --- Minimal harness --------------------------------------------------------
# Stub the platform surface the provider consults: site config, identity,
# permissions, audit, jobs.  Everything is in-memory; nothing touches the
# network, the filesystem outside tempdir(), or a real ipmitool.

tmp <- tempfile("cops-oob-test-")
dir.create(tmp, recursive = TRUE)

creds_path <- file.path(tmp, "bmc_creds.json")
writeLines(toJSON(list(
  profiles = list(list(id = "dell-idrac", username = "cops_oob",
                       password = "s3cret-not-in-argv")),
  node_credentials = list(comp340 = "dell-idrac"),
  username = "fallback_user", password = ""
), auto_unbox = TRUE), creds_path)

.test_env <- new.env()
.test_env$inventory <- data.frame(
  hostname = "comp340", bmc_ip = "10.0.0.40", bmc_user = "",
  manufacturer = "Dell Inc.", bmc_check = "", stringsAsFactors = FALSE)

cops_site <- function() {
  list(oob_lanplus = "", bmc_creds_file = creds_path,
       console_log_dir = tmp, audit_log = file.path(tmp, "audit.log"))
}
cops_or_dash <- function(x, dash = "") {
  v <- as.character(x)[1L]
  if (length(v) == 0L || is.na(v) || !nzchar(v)) dash else v
}
cops_validate_node <- function(node) {
  n <- cops_or_dash(node, "")
  if (!grepl("^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$", n)) return(NULL)
  n
}
cops_registry_str <- function(x) {
  v <- as.character(x)[1L]
  if (length(v) == 0L || is.na(v)) return(NA_character_)
  v
}
cops_validate_bmc_ipv4 <- function(value) {
  grepl("^([0-9]{1,3}\\.){3}[0-9]{1,3}$", cops_or_dash(value, ""))
}
cops_clean_scalar <- function(x, default = "") cops_or_dash(x, default)
cops_timestamp <- function() format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
cops_error <- function(status, message, detail = NULL, data = NULL) {
  list(ok = FALSE, data = data,
       error = list(status = status, message = message, detail = detail))
}
cops_vendor_short <- function(name) name
cops_parse_sel_raw <- function(raw) {
  if (!nzchar(raw)) return(list())
  list(list(severity = "Critical", timestamp = "01/01/2024 00:00:01",
            sensor = "PSU", description = "Power supply failed"))
}
cops_ipmi_power_state <- function(out, err = "") {
  if (grepl("power is on", tolower(out), fixed = TRUE)) return("on")
  if (grepl("power is off", tolower(out), fixed = TRUE)) return("off")
  ""
}
# Identity: explicit registry/inventory/bmc_map relationships only.
cops_resolve_asset <- function(name, ...) list(asset = NULL)
cops_identity_inventory_lookup <- function(name, ...) {
  df <- .test_env$inventory
  i <- match(tolower(name), tolower(df$hostname))
  if (is.na(i)) return(NULL)
  as.list(df[i, , drop = FALSE])
}
cops_asset_name_candidates <- function(node) node
.test_env$bmc_map <- c(comp340 = "10.0.0.40")
cops_bmc_map_entries <- function(path = NULL) .test_env$bmc_map

# Permissions: the test actor set is explicit — generic BMC capability names
# plus the legacy aliases (kept grant-compatible).
.test_env$allowed <- c("oob.power.on", "oob.power.off", "oob.power.reset",
                       "oob.power.cycle", "oob.power.status", "oob.sel.read",
                       "oob.sel.clear", "oob.sol.open", "oob.idrac.open",
                       "oob.kvm.open", "oob.view", "console.open",
                       "bmc.web.open", "bmc.kvm.open", "bmc.creds.manage")
COPS_PERMISSIONS <- lapply(.test_env$allowed, function(x) x)
names(COPS_PERMISSIONS) <- .test_env$allowed
cops_is_permitted <- function(actor, perm) {
  isTRUE(as.character(perm)[1L] %in% .test_env$granted)
}
.test_env$granted <- .test_env$allowed

# Audit/journal capture — proves secrets never reach the record.
.test_env$audit <- list()
.test_env$jobs <- list()
cops_audit_log <- function(...) {
  .test_env$audit[[length(.test_env$audit) + 1L]] <- list(...)
  invisible(TRUE)
}
cops_job_journal_write <- function(job) {
  .test_env$jobs[[length(.test_env$jobs) + 1L]] <- job
  list(ok = TRUE)
}
# SOL session helpers used by cops_oob_sol_start.
cops_sol_session_name <- function(node) paste0("cops-sol-", node)
cops_sol_capture <- function(node) .test_env$sol_pane %||% ""
cops_sol_stop <- function(node, token = NULL) list(ok = TRUE)
cops_agent_for_node <- function(node_name, con = NULL) NULL

source(file.path(repo, "R", "services", "oob_service.R"))

# Runner that records argv/env instead of spawning ipmitool.
record_runner <- function(rc = 0L, out = "") {
  force(rc); force(out)
  function(argv, env, timeout) {
    .test_env$last_argv <- argv
    .test_env$last_env <- env
    list(rc = rc, out = out)
  }
}

# ---------------------------------------------------------------------------
# 3. An explicit power request invokes ONLY the allowlisted power command.
# ---------------------------------------------------------------------------
res <- cops_oob_power("comp340", "on", actor = "op1",
                      runner = record_runner(0L, "Chassis Power Control: Up/On"))
expect(isTRUE(res$ok), "explicit power on succeeds via provider")
argv <- .test_env$last_argv
expect(identical(tail(argv, 3), c("chassis", "power", "on")),
       "power on emits exactly 'chassis power on'")
expect("-I" %in% argv && argv[which(argv == "-I") + 1L] == "lanplus",
       "argv uses the lanplus interface")

# ---------------------------------------------------------------------------
# 7/8. No injection; argv carries -H/-U but NEVER the password; the secret
# travels only in the IPMI_PASSWORD env entry.
# ---------------------------------------------------------------------------
expect(grepl("-H", paste(.test_env$last_argv, collapse = " ")) &&
       "10.0.0.40" %in% .test_env$last_argv &&
       "cops_oob" %in% .test_env$last_argv,
       "BMC host/user come from the verified endpoint")
expect(!any(grepl("s3cret", .test_env$last_argv, fixed = TRUE)),
       "password never appears on argv")
expect(any(grepl("^IPMI_PASSWORD=s3cret-not-in-argv$", .test_env$last_env)),
       "password travels via IPMI_PASSWORD env (ipmitool -E)")

bad <- cops_oob_exec(list(ok = TRUE, bmc_ip = "10.0.0.40", bmc_user = "u",
                          cred = list(ok = TRUE, password = "x")),
                     "raw; rm -rf /", runner = record_runner())
expect(!isTRUE(bad$ok) && identical(bad$error_code, "ipmi_command_failed"),
       "non-allowlisted subcommands cannot be injected")

# ---------------------------------------------------------------------------
# 4. SEL list invokes only SEL commands.
# ---------------------------------------------------------------------------
res <- cops_oob_sel_list("comp340", actor = "op1",
                         runner = record_runner(0L, "1 | 01/01/2024 | x"))
expect(isTRUE(res$ok), "OOB SEL list succeeds")
expect(identical(tail(.test_env$last_argv, 2), c("sel", "elist")),
       "SEL list emits exactly 'sel elist'")
expect(identical(res$data$source, "lanplus_oob"),
       "OOB SEL records are labelled lanplus_oob, not agent")
expect(length(res$data$events) >= 0L && !is.null(res$data$raw),
       "normalized events + raw BMC text are returned")

# ---------------------------------------------------------------------------
# 5. SEL clear requires the permission; denied actors never spawn a process.
# ---------------------------------------------------------------------------
.test_env$granted <- setdiff(.test_env$allowed, "oob.sel.clear")
.test_env$last_argv <- NULL
denied <- cops_oob_sel_clear("comp340", actor = "op1",
                             runner = record_runner())
expect(!isTRUE(denied$ok) &&
         identical(denied$error$status, "permission_denied"),
       "SEL clear without oob.sel.clear is denied")
expect(is.null(.test_env$last_argv),
       "denied SEL clear spawns no ipmitool process")
.test_env$granted <- .test_env$allowed

res <- cops_oob_sel_clear("comp340", actor = "op1",
                          runner = record_runner(0L, ""))
expect(isTRUE(res$ok) &&
       identical(tail(.test_env$last_argv, 2), c("sel", "clear")),
       "authorized SEL clear emits exactly 'sel clear'")

# ---------------------------------------------------------------------------
# 9. Secrets never appear in Jobs/audit/API results.
# ---------------------------------------------------------------------------
blob <- paste(capture.output(str(.test_env$jobs)),
              capture.output(str(.test_env$audit)),
              capture.output(str(res)), collapse = "\n")
expect(!grepl("s3cret-not-in-argv", blob, fixed = TRUE),
       "no secret material reaches Jobs, audit, or API results")
job_cmds <- vapply(.test_env$jobs, function(j) cops_or_dash(j$command, ""),
                   character(1))
expect(any(grepl("ipmitool -I lanplus sel clear", job_cmds, fixed = TRUE)),
       "jobs record the allowlisted op, not argv or secrets")

# ---------------------------------------------------------------------------
# 10/11. Missing credential and unreachable BMC fail cleanly.
# ---------------------------------------------------------------------------
.test_env$bmc_map <- c(other = "10.0.0.99")  # no binding for nodedark
dark <- cops_oob_endpoint("nodedark")
expect(!isTRUE(dark$ok) && identical(dark$error_code, "bmc_address_missing"),
       "unbound asset fails with bmc_address_missing")

no_cred <- cops_oob_credential_lookup("comp340",
                                      creds_path = file.path(tmp, "absent.json"))
expect(!isTRUE(no_cred$ok) &&
         identical(no_cred$error_code, "credential_missing"),
       "missing credential store fails cleanly")

res <- cops_oob_power("comp340", "status", actor = "op1",
                      runner = record_runner(1L, "Error: Unable to establish IPMI v2 / RMCP+ session"))
expect(!isTRUE(res$ok) &&
         identical(res$error$status, "lanplus_unreachable"),
       "unreachable BMC normalizes to lanplus_unreachable")

res <- cops_oob_power("comp340", "status", actor = "op1",
                      runner = record_runner(1L, "Error: authentication failed"))
expect(identical(res$error$status, "lanplus_authentication_failed"),
       "auth failure normalizes to lanplus_authentication_failed")

res <- cops_oob_power("comp340", "status", actor = "op1",
                      runner = record_runner(1L, "SOL payload already active"))
expect(identical(res$error$status, "sol_already_active"),
       "already-active payload normalizes to sol_already_active")

# ---------------------------------------------------------------------------
# 12. BMC web URL comes from verified asset BMC metadata — pure navigation.
#     Vendor never gates it: the same verified endpoint serves Dell, HPE,
#     Supermicro, generic and unknown vendors alike.
# ---------------------------------------------------------------------------
res <- cops_oob_bmc_web_url("comp340", actor = "op1")
expect(isTRUE(res$ok) && identical(res$data$url, "https://10.0.0.40/"),
       "OPEN BMC opens https://<verified-bmc>/ with no credentials in the URL")

# The deprecated alias resolves identically for out-of-tree callers.
alias_res <- cops_oob_idrac_url("comp340", actor = "op1")
expect(isTRUE(alias_res$ok) &&
         identical(alias_res$data$url, res$data$url),
       "deprecated cops_oob_idrac_url alias still resolves the BMC web URL")

.test_env$inventory$manufacturer <- "Supermicro"
nondell <- cops_oob_bmc_web_url("comp340", actor = "op1")
expect(isTRUE(nondell$ok) &&
         identical(nondell$data$url, "https://10.0.0.40/"),
       "non-Dell asset gets generic BMC web navigation — no vendor gate")
.test_env$inventory$manufacturer <- "Dell Inc."

# ---------------------------------------------------------------------------
# 13. KVM is not a fake LANplus command — it resolves through the explicit
#     BmcConsoleProvider model, never the BMC address alone.
# ---------------------------------------------------------------------------
expect(!any(grepl("kvm", names(COPS_OOB_LANPLUS_OPS), ignore.case = TRUE)),
       "the LANplus allowlist contains no KVM operation")
cops_bmc_console_runtime_available <- function(which_fn = NULL) TRUE
kvm <- cops_oob_kvm_info("comp340", actor = "op1")
expect(isTRUE(kvm$ok) && grepl("Virtual Console", kvm$data$note) &&
         identical(kvm$data$provider, "dell_idrac") &&
         identical(kvm$data$launcher, "embedded_browser"),
       "Dell KVM resolves through the dell_idrac provider — no invented URL")

# The provider contract: a supported descriptor MUST carry an executable
# launcher + mode + console target — never supported=TRUE alone.
prov_dell <- cops_bmc_kvm_provider("comp340")
expect(isTRUE(prov_dell$supported) && identical(prov_dell$launcher,
       "embedded_browser") && nzchar(prov_dell$console_path) &&
       identical(prov_dell$provider, "dell_idrac"),
       "supported provider descriptor carries the executable launcher contract")

# Diagnostics report the full contract — provider, mode, launcher,
# support, reason, note — metadata only.
diag <- cops_bmc_kvm_diagnostics("comp340")
expect(identical(diag$provider, "dell_idrac") && isTRUE(diag$supported) &&
       identical(diag$launcher, "embedded_browser") &&
       nzchar(diag$mode) && !nzchar(diag$reason) && nzchar(diag$note),
       "KVM diagnostics expose provider/mode/launcher/support/reason/note")

# generic_web is NOT a KVM provider — "open the BMC web UI and pick
# Virtual Console" is the bmc_web console's own workflow, so an adapter
# with no real launcher reports kvm_provider_not_implemented.
prov_gen <- cops_bmc_kvm_provider("comp340")  # resolved via vendor → dell
expect(!identical(prov_gen$provider, "generic_web") ||
       !isTRUE(prov_gen$supported),
       "generic_web is never a supported KVM provider")
gen_adapter <- COPS_KVM_PROVIDERS$generic_web
expect(is.null(gen_adapter$launcher) && identical(gen_adapter$mode,
       "unimplemented"),
       "the generic_web adapter carries no executable launcher")

# BmcKvmProvider.start dispatches the launcher contract — never the BMC
# Web launcher.  Stub the URL-parameterized X pipeline and the web
# launcher to prove which backend a KVM start takes.
.test_env$kvm_url <- NULL; .test_env$web_calls <- 0L
cops_console_start_x_session_url <- function(session_id, url) {
  .test_env$kvm_url <- url
  list(token = paste0(session_id, ": 127.0.0.1:16000"),
       target = "127.0.0.1:16000")
}
cops_console_start_x_session_bmc <- function(session_id, bmc_ip) {
  .test_env$web_calls <- .test_env$web_calls + 1L
  stop("BMC Web launcher must never serve a KVM session")
}
ep_dell <- cops_oob_endpoint("comp340")
kvm_sess <- cops_bmc_kvm_provider_start(prov_dell, "comp340", ep_dell,
                                        "sess-kvm-1")
expect(identical(.test_env$kvm_url, "https://10.0.0.40/console") &&
       identical(.test_env$web_calls, 0L) &&
       identical(kvm_sess$provider, "dell_idrac"),
       "provider start launches the vendor console URL, never the BMC Web launcher")
unsup <- tryCatch({
  cops_bmc_kvm_provider_start(
    list(supported = FALSE, provider = "generic_web", launcher = NULL,
         note = "not a KVM provider"), "comp340", ep_dell, "sess-kvm-2")
  FALSE
}, error = function(e) grepl("KVM console unavailable", conditionMessage(e),
                             fixed = TRUE))
expect(unsup && identical(.test_env$web_calls, 0L),
       "an unsupported provider descriptor can never start a KVM session")

# Explicit declarations: bmc_provider names the adapter id (wins over
# vendor detection), bmc_kvm = true resolves the detected vendor's
# adapter, = false opts the asset out.
.test_env$inventory$bmc_provider <- ""
.test_env$inventory$bmc_kvm <- ""
.test_env$inventory <- rbind(.test_env$inventory, data.frame(
  hostname = c("decl1", "decl2", "decl3", "decl4"),
  bmc_ip = c("10.0.0.60", "10.0.0.61", "10.0.0.62", "10.0.0.63"),
  bmc_user = "",
  manufacturer = c("Supermicro", "Supermicro", "Dell Inc.", "Dell Inc."),
  bmc_check = "",
  bmc_provider = c("hpe_ilo", "", "", ""),
  bmc_kvm = c("", "true", "true", "false"),
  stringsAsFactors = FALSE))
.test_env$bmc_map <- c(.test_env$bmc_map, decl1 = "10.0.0.60",
                       decl2 = "10.0.0.61", decl3 = "10.0.0.62",
                       decl4 = "10.0.0.63")

p1 <- cops_bmc_kvm_provider("decl1")
expect(isTRUE(p1$supported) && identical(p1$provider, "hpe_ilo"),
       "explicit bmc_provider declaration wins over vendor detection")
p2 <- cops_bmc_kvm_provider("decl2")
expect(!isTRUE(p2$supported) &&
       identical(p2$reason, "kvm_provider_not_implemented") &&
       identical(p2$provider, "supermicro_bmc"),
       "bmc_kvm=true resolves the vendor adapter — honest not_implemented")
p3 <- cops_bmc_kvm_provider("decl3")
expect(isTRUE(p3$supported) && identical(p3$provider, "dell_idrac"),
       "bmc_kvm=true on a supported vendor enables the KVM provider")
p4 <- cops_bmc_kvm_provider("decl4")
expect(!isTRUE(p4$supported) && identical(p4$reason, "kvm_unsupported"),
       "bmc_kvm=false opts the asset out of KVM")

# ---------------------------------------------------------------------------
# Capability dependency split: bmc.web.open/bmc.kvm.open need
# endpoint+permission (+KVM provider) only; LANplus power/SEL/SOL
# additionally need the bound credential.  NO vendor gate anywhere.
# ---------------------------------------------------------------------------
.test_env$inventory <- rbind(.test_env$inventory, data.frame(
  hostname = "comp341", bmc_ip = "10.0.0.41", bmc_user = "",
  manufacturer = "Dell Inc.", bmc_check = "",
  bmc_provider = "", bmc_kvm = "", stringsAsFactors = FALSE))
.test_env$bmc_map <- c(.test_env$bmc_map, comp341 = "10.0.0.41")

caps <- cops_oob_capabilities("comp341", actor = "op1")
expect(is.list(caps) && isTRUE(caps$available),
       "endpoint-only Dell asset still reports the OOB surface")
expect(all(c("bmc.web.open", "bmc.kvm.open") %in% caps$caps),
       "BMC web/KVM stay available with NO LANplus credential")
expect(!any(c("power.status", "sel.list", "sol.open") %in% caps$caps),
       "LANplus power/SEL/SOL require the credential")
expect(identical(caps$caps_detail$power.status$reason, "credential_missing") &&
       identical(caps$caps_detail$sel.list$reason, "credential_missing") &&
       identical(caps$caps_detail$sol.open$reason, "credential_missing"),
       "credential-dependent caps report credential_missing")
expect(!isTRUE(caps$cred$ok) && !nzchar(cops_or_dash(caps$cred_profile, "")),
       "credential diagnostics expose state, not secrets")

# Full credential: everything an operator is permitted becomes available.
caps340 <- cops_oob_capabilities("comp340", actor = "op1")
expect(all(c("bmc.web.open", "bmc.kvm.open", "power.status", "sel.list",
             "sel.clear", "sol.open") %in% caps340$caps),
       "bound credential unlocks the LANplus caps")

# Supermicro: generic navigation stays available, but iKVM has no
# implemented standalone launcher — the adapter honestly reports
# kvm_provider_not_implemented rather than duplicating the bmc_web
# console behind the KVM button.
.test_env$inventory$manufacturer[
  .test_env$inventory$hostname == "comp340"] <- "Supermicro"
caps_nd <- cops_oob_capabilities("comp340", actor = "op1")
expect("bmc.web.open" %in% caps_nd$caps,
       "non-Dell keeps generic BMC web navigation")
expect(!"bmc.kvm.open" %in% caps_nd$caps &&
       identical(caps_nd$caps_detail$bmc.kvm.open$reason,
                 "kvm_provider_not_implemented"),
       "Supermicro iKVM reports kvm_provider_not_implemented — no fake KVM")
expect("power.status" %in% caps_nd$caps,
       "non-Dell keeps LANplus power")

# Unknown vendor: web navigation still works; KVM honestly reports
# kvm_unsupported (explicit capability, never inferred from a BMC address).
.test_env$inventory$manufacturer[
  .test_env$inventory$hostname == "comp340"] <- ""
caps_unk <- cops_oob_capabilities("comp340", actor = "op1")
expect("bmc.web.open" %in% caps_unk$caps,
       "unknown-vendor asset still gets generic BMC web")
expect(!"bmc.kvm.open" %in% caps_unk$caps &&
       identical(caps_unk$caps_detail$bmc.kvm.open$reason, "kvm_unsupported"),
       "unknown vendor reports kvm_unsupported — shown, not hidden")
.test_env$inventory$manufacturer[
  .test_env$inventory$hostname == "comp340"] <- "Dell Inc."

# Missing endpoint: every cap reports endpoint_missing.
caps_dark <- cops_oob_capabilities("nodedark", actor = "op1")
expect(is.list(caps_dark) && !isTRUE(caps_dark$available) &&
       identical(caps_dark$caps_detail$bmc.web.open$reason, "endpoint_missing"),
       "no endpoint degrades every capability with a visible reason")

# Permission denial is a first-class reason; legacy grants satisfy the
# generic permission through the alias map.
.test_env$granted <- setdiff(.test_env$allowed, "bmc.web.open")
caps_denied <- cops_oob_capabilities("comp340", actor = "op1")
expect(identical(caps_denied$caps_detail$bmc.web.open$reason,
                 "permission_denied"),
       "missing permission reports permission_denied")
.test_env$granted <- .test_env$allowed

# ---------------------------------------------------------------------------
# 6. SOL uses only SOL subcommands; the launcher carries no secret.
# ---------------------------------------------------------------------------
ep <- cops_oob_endpoint("comp340")
script <- cops_oob_sol_launcher(ep, creds_path)
expect(grepl("sol activate", script, fixed = TRUE) &&
         !grepl("s3cret", script, fixed = TRUE),
       "SOL launcher runs 'sol activate' and resolves the secret at exec time")
expect(!grepl("chassis|sel ", script), "SOL launcher invokes no power/SEL ops")

.test_env$sol_pane <- "[SOL Session operational.]"
sol <- cops_oob_sol_start("comp340", actor = "op1")
# tmux may be absent in the test sandbox — the classify path still applies.
expect(is.list(sol) && !is.null(sol$session),
       "sol start returns a session handle")
.test_env$sol_pane <- "Error: SOL payload already active"
sol2 <- cops_oob_sol_start("comp340", actor = "op1")
expect(!isTRUE(sol2$ok) &&
         identical(sol2$state %||% sol2$error_code, "already_active") ||
         identical(sol2$error_code, "sol_already_active"),
       "existing SOL payload reports the already_active state")

# ---------------------------------------------------------------------------
# 2. Agent offline never auto-invokes LANplus: the power path only reaches
# OOB when the caller explicitly staged an OOB action, and internal stat
# (fleet refresh) can never take the OOB plane.
# ---------------------------------------------------------------------------
api_src <- paste(readLines(file.path(repo, "R", "api_client.R"), warn = FALSE),
                 collapse = "\n")
expect(grepl("if (internal_stat) oob <- FALSE", api_src, fixed = TRUE),
       "fleet/internal power stat can never ride the OOB plane")
expect(grepl("cops_oob_power(key, cmd, actor = actor)", api_src, fixed = TRUE),
       "the ipmi_power OOB branch is explicit-only, behind the interlock")

# ---------------------------------------------------------------------------
# 1/14/15. Telemetry paths never reference the provider or LANplus.
# ---------------------------------------------------------------------------
scan_code <- function(path) {
  if (!file.exists(path)) path <- file.path(repo, path)
  lines <- readLines(path, warn = FALSE)
  paste(grep("^\\s*#", lines, value = TRUE, invert = TRUE), collapse = "\n")
}
telemetry_files <- c("R/collect.R", "bin/cops-collect-http",
                     "bin/cops-refresh-node", "bin/cops-refresh",
                     "R/telemetry.R", "bin/cops-sel-live",
                     "bin/cops-sel-discover", "bin/cops-sel-fanout",
                     "R/monitoring_integration.R")
for (p in telemetry_files) {
  src <- scan_code(p)
  expect(!grepl("cops_oob_|CopsOobProvider|LanplusOobProvider", src),
         sprintf("%s never calls the OOB provider", p))
  expect(!grepl("lanplus|ipmitool -H|ipmitool -I lan", src,
                ignore.case = TRUE),
         sprintf("%s contains no LANplus path", p))
}
# The LANplus execution boundary exists exactly once: oob_service.R.  The
# word "lanplus" may legitimately appear elsewhere as a *name* (site key
# oob_lanplus, audit reason labels, the historical bmc_check vocabulary,
# user-facing help text) — what must be confined is EXECUTION: spawning
# ipmitool and constructing the `-I lanplus` argv.
all_r <- list.files(file.path(repo, "R"), pattern = "\\.R$",
                    recursive = TRUE, full.names = TRUE)
spawn_hits <- vapply(all_r, function(p)
  grepl('system2\\("ipmitool"', scan_code(p)), logical(1))
expect(identical(basename(all_r[spawn_hits]), "oob_service.R"),
       "system2(ipmitool) exists only inside the oob_service provider boundary")
argv_hits <- vapply(all_r, function(p)
  grepl('"-I"\\s*,\\s*"lanplus"', scan_code(p)), logical(1))
expect(identical(basename(all_r[argv_hits]), "oob_service.R"),
       "the '-I lanplus' argv exists only inside the provider boundary")
oob_src <- scan_code(file.path(repo, "R", "services", "oob_service.R"))
expect(length(gregexpr('system2\\("ipmitool"', oob_src)[[1]]) == 1L,
       "exactly one ipmitool spawn point exists (cops_oob_exec)")
# bin/ executables may dispatch oob-* commands but never spawn ipmitool.
for (p in list.files(file.path(repo, "bin"), full.names = TRUE)) {
  if (!file.info(p)$isdir && grepl("Rscript|env bash|env python|/bin/sh",
                                   readLines(p, n = 1, warn = FALSE))) {
    src <- scan_code(p)
    expect(!grepl("ipmitool .*-I *lan|ipmitool -H", src, ignore.case = TRUE),
           sprintf("%s spawns no network ipmitool", basename(p)))
  }
}

cat("OOB provider tests: OK\n")
