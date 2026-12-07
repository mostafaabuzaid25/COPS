#!/usr/bin/env Rscript
# tests/test-oob-provider.R — CopsOobProvider / FreeIPMI control-plane contract.
#
# The OOB control plane exists ONLY as an explicit, operator-triggered
# surface — executed by GNU FreeIPMI over remote IPMI 2.0 LAN.  These tests
# prove:
#   * the single execution boundary (allowlist, argv construction, secret
#     hygiene) with an injected runner — no real FreeIPMI tools, no real BMC;
#   * credentials travel ONLY via a per-execution 0600 freeipmi.conf — never
#     on argv, never in env, never in logs/jobs/audit;
#   * permission/confirmation gating and clean failure normalization into
#     the OOB failure taxonomy;
#   * the telemetry plane never reaches the provider (static assertions);
#   * iDRAC/BMC-web are verified-metadata browser navigation, not IPMI;
#   * VNC is a REAL native-client console gated by explicit credential-
#     profile configuration — never inferred from vendor or BMC address,
#     never the bmc_web launcher, and the VNC secret never leaves the
#     server-side launcher.

suppressPackageStartupMessages(library(jsonlite))

`%||%` <- function(x, y) if (is.null(x)) y else x
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

repo <- getwd()

# --- Minimal harness --------------------------------------------------------
# Stub the platform surface the provider consults: site config, identity,
# permissions, audit, jobs.  Everything is in-memory; nothing touches the
# network, the filesystem outside tempdir(), or a real FreeIPMI binary.

tmp <- tempfile("cops-oob-test-")
dir.create(tmp, recursive = TRUE)

creds_path <- file.path(tmp, "bmc_creds.json")
writeLines(toJSON(list(
  profiles = list(list(id = "dell-idrac", username = "cops_oob",
                       password = "s3cret-not-in-argv",
                       vnc = list(enabled = TRUE, port = 5901L,
                                  password = "vnc-s3cret-different"))),
  node_credentials = list(node340 = "dell-idrac"),
  username = "fallback_user", password = ""
), auto_unbox = TRUE), creds_path)

.test_env <- new.env()
.test_env$inventory <- data.frame(
  hostname = "node340", bmc_ip = "10.0.0.40", bmc_user = "",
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
# Use the real legacy parser as well as the real FreeIPMI parser. The former
# requires six pipe columns and must not consume compact typed-SEL diagnostics.
api_helpers <- new.env(parent = globalenv())
sys.source(file.path(repo, "R", "api_client.R"), envir = api_helpers)
cops_parse_sel_raw <- api_helpers$cops_parse_sel_raw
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
.test_env$bmc_map <- c(node340 = "10.0.0.40")
cops_bmc_map_entries <- function(path = NULL) .test_env$bmc_map

# Permissions: the test actor set is explicit — generic BMC capability names
# plus the legacy aliases (kept grant-compatible).
.test_env$allowed <- c("oob.power.on", "oob.power.off", "oob.power.reset",
                       "oob.power.cycle", "oob.power.status", "oob.sel.read",
                       "oob.sel.clear", "oob.sol.open", "oob.idrac.open",
                       "oob.kvm.open", "oob.view", "console.open",
                       "bmc.web.open", "bmc.vnc.open", "bmc.kvm.open",
                       "bmc.creds.manage")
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
# cops_tmux stub: records spawned sessions so has-session/kill-session are
# answered without a real tmux server in the test sandbox.
.test_env$tmux_sessions <- character(0)
cops_tmux <- function(args, stdout = FALSE, stderr = FALSE, wait = TRUE) {
  pick <- function(flag) args[which(args == flag) + 1L]
  if (identical(args[1L], "new-session")) {
    .test_env$tmux_sessions <- c(.test_env$tmux_sessions, pick("-s"))
  } else if (identical(args[1L], "has-session")) {
    if (!pick("-t") %in% .test_env$tmux_sessions) return(invisible(1L))
  } else if (identical(args[1L], "kill-session")) {
    .test_env$tmux_sessions <- setdiff(.test_env$tmux_sessions, pick("-t"))
  }
  invisible(0L)
}

source(file.path(repo, "R", "services", "freeipmi_service.R"))
source(file.path(repo, "R", "services", "oob_collect_service.R"))
source(file.path(repo, "R", "services", "oob_service.R"))
# The real VNC console entry point — its launchers (x session, token file)
# are stubbed below; the endpoint/credential/config resolution is real.
source(file.path(repo, "R", "zz_console.R"))

# Runner that records argv instead of spawning FreeIPMI.  The adapter
# signature is (tool, argv, timeout) -> list(rc, out, err) — secrets are
# delivered via the --config-file conf, never argv/env.  The runner also
# captures the conf path so tests can prove it was 0600 + removed after.
record_runner <- function(rc = 0L, out = "") {
  force(rc); force(out)
  function(tool, argv, timeout) {
    .test_env$last_tool <- tool
    .test_env$last_argv <- argv
    cf <- argv[which(argv == "--config-file") + 1L]
    .test_env$last_conf <- if (length(cf)) cf else NA_character_
    if (length(cf) && file.exists(cf)) {
      .test_env$last_conf_mode <- as.character(file.info(cf)$mode)
      .test_env$last_conf_body <- paste(readLines(cf, warn = FALSE),
                                        collapse = "\n")
    }
    list(rc = rc, out = out, err = if (rc == 0L) "" else out)
  }
}

# ---------------------------------------------------------------------------
# 3. An explicit power request invokes ONLY the allowlisted power command.
# ---------------------------------------------------------------------------
res <- cops_oob_power("node340", "on", actor = "op1",
                      runner = record_runner(0L, "10.0.0.40: ok"))
expect(isTRUE(res$ok), "explicit power on succeeds via provider")
argv <- .test_env$last_argv
expect(identical(basename(.test_env$last_tool), "ipmipower"),
       "power on uses the ipmipower tool")
expect("--on" %in% argv && tail(argv, 1) == "--on",
       "power on emits exactly 'ipmipower --on'")
expect("-D" %in% argv && argv[which(argv == "-D") + 1L] == "LAN_2_0",
       "argv uses the IPMI 2.0 LAN driver")

# ---------------------------------------------------------------------------
# 7/8. No injection; argv carries -h + -D but NEVER the password; the secret
# travels only inside the per-execution 0600 freeipmi.conf, deleted after.
# ---------------------------------------------------------------------------
expect("-h" %in% argv && "10.0.0.40" %in% argv &&
       "--config-file" %in% argv,
       "BMC host + conf file shape the argv")
expect(!("--disable-auto-probe" %in% argv),
       "ipmipower rejects --disable-auto-probe — remote-only tool")
expect(!any(grepl("s3cret", .test_env$last_argv, fixed = TRUE)),
       "password never appears on argv")
expect(!is.na(.test_env$last_conf) &&
         grepl("s3cret-not-in-argv", .test_env$last_conf_body, fixed = TRUE),
       "password travels inside the per-execution freeipmi.conf")
expect(identical(.test_env$last_conf_mode, "600"),
       "conf file is mode 0600")
expect(!file.exists(.test_env$last_conf),
       "per-execution conf is deleted after the run")

bad <- cops_oob_exec(list(ok = TRUE, bmc_ip = "10.0.0.40", bmc_user = "u",
                          cred = list(ok = TRUE, password = "x")),
                     "raw; rm -rf /", runner = record_runner())
expect(!isTRUE(bad$ok) && identical(bad$error_code, "unsupported_capability"),
       "non-allowlisted subcommands cannot be injected")

# ---------------------------------------------------------------------------
# 4. SEL list invokes only SEL commands.
# ---------------------------------------------------------------------------
sel_csv <- paste(
  "1,Sep-11-2026,05:18:47,PSU1,Power Supply,Asserted,Power supply failed",
  "2,Sep-11-2026,05:19:47,Inlet,Temperature,Asserted,Upper non-critical threshold",
  "3,Sep-11-2026,05:20:47,PSU1,Power Supply,Deasserted,Power supply failed",
  sep = "\n")
res <- cops_oob_sel_list("node340", actor = "op1",
                         runner = record_runner(0L, sel_csv))
expect(isTRUE(res$ok), "OOB SEL list succeeds")
expect(basename(.test_env$last_tool) == "ipmi-sel" &&
       "--comma-separated-output" %in% .test_env$last_argv,
       "SEL list uses ipmi-sel CSV output")
expect(identical(res$data$source, "freeipmi_oob"),
       "OOB SEL records are labelled freeipmi_oob, not agent")
expect(length(res$data$events) == 3L && !is.null(res$data$raw) &&
       identical(vapply(res$data$events, `[[`, "", "record_id"), c("1", "2", "3")) &&
       identical(res$data$events[[2]]$severity, "Warning") &&
       identical(res$data$events[[3]]$direction, "Deasserted") &&
       identical(res$data$events[[3]]$state, res$data$events[[3]]$direction) &&
       identical(res$data$events[[1]]$timestamp, "Sep-11-2026 05:18:47") &&
       identical(res$data$partial, FALSE),
       "real FreeIPMI rows preserve identity, severity, timestamp and direction")
partial_sel <- cops_oob_sel_list("node340", actor = "op1",
  runner = record_runner(0L, paste(sel_csv, "malformed row", sep = "\n")))
expect(length(partial_sel$data$events) == 3L && isTRUE(partial_sel$data$partial),
       "malformed CSV rows remain marked partial alongside usable evidence")
empty_sel <- cops_oob_sel_list("node340", actor = "op1", runner = record_runner(0L, ""))
expect(isTRUE(empty_sel$ok) && length(empty_sel$data$events) == 0L &&
       identical(empty_sel$data$partial, FALSE),
       "successful empty SEL is complete evidence")
notification_helpers <- new.env(parent = globalenv())
sys.source(file.path(repo, "R", "notification_engine.R"), envir = notification_helpers)
observation <- notification_helpers$cops_notify_sel_observation(list(sel = res$data))
expect(length(observation$records) == 3L &&
       identical(vapply(observation$records, `[[`, "", "severity"),
                 setNames(c("CRITICAL", "WARNING", "INFO"), names(observation$records))),
       "real OOB records reach notifications with deassertions retained as INFO")
expect(is.null(notification_helpers$cops_notify_sel_observation(list(sel = partial_sel$data))),
       "partial OOB records cannot establish a complete notification baseline")

# ---------------------------------------------------------------------------
# 5. SEL clear requires the permission; denied actors never spawn a process.
# ---------------------------------------------------------------------------
.test_env$granted <- setdiff(.test_env$allowed, "oob.sel.clear")
.test_env$last_argv <- NULL
denied <- cops_oob_sel_clear("node340", actor = "op1",
                             runner = record_runner())
expect(!isTRUE(denied$ok) &&
         identical(denied$error$status, "permission_denied"),
       "SEL clear without oob.sel.clear is denied")
expect(is.null(.test_env$last_argv),
       "denied SEL clear spawns no ipmitool process")
.test_env$granted <- .test_env$allowed

res <- cops_oob_sel_clear("node340", actor = "op1",
                          runner = record_runner(0L, ""))
expect(isTRUE(res$ok) &&
       basename(.test_env$last_tool) == "ipmi-sel" &&
       "--clear" %in% .test_env$last_argv,
       "authorized SEL clear emits exactly 'ipmi-sel --clear'")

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
expect(any(grepl("freeipmi ipmi-sel sel.clear", job_cmds, fixed = TRUE)),
       "jobs record the allowlisted op, not argv or secrets")

# ---------------------------------------------------------------------------
# 10/11. Missing credential and unreachable BMC fail cleanly.
# ---------------------------------------------------------------------------
.test_env$bmc_map <- c(other = "10.0.0.99")  # no binding for nodedark
dark <- cops_oob_endpoint("nodedark")
expect(!isTRUE(dark$ok) && identical(dark$error_code, "bmc_address_missing"),
       "unbound asset fails with bmc_address_missing")

no_cred <- cops_oob_credential_lookup("node340",
                                      creds_path = file.path(tmp, "absent.json"))
expect(!isTRUE(no_cred$ok) &&
         identical(no_cred$error_code, "credential_missing"),
       "missing credential store fails cleanly")

# Agent-provisioned per-node record — node_credentials[host] may be a
# direct {username,password,...} list instead of a profile-id string.
creds_direct <- fromJSON(creds_path, simplifyVector = FALSE)
creds_direct$node_credentials$nodeprov <- list(
  username = "cops", password = "gen-secret-np",
  source = "agent_provisioned", slot = 4L, channel = 1L,
  provisioned_at = "2026-12-02T16:00:00Z",
  vnc = list(enabled = TRUE, port = 5901L, password = "vnc-secret-np"))
writeLines(toJSON(creds_direct, auto_unbox = TRUE), creds_path)
direct <- cops_oob_credential_lookup("nodeprov", creds_path = creds_path)
expect(isTRUE(direct$ok) && identical(direct$username, "cops") &&
         identical(direct$password, "gen-secret-np") &&
         identical(direct$profile, "agent_provisioned"),
       "a direct per-node credential record resolves")
vd <- cops_oob_vnc_lookup("nodeprov", creds_path = creds_path)
expect(isTRUE(vd$ok) && isTRUE(vd$enabled) &&
         identical(vd$port, 5901L) &&
         identical(vd$password, "vnc-secret-np"),
       "a vnc block on the node record resolves")

res <- cops_oob_power("node340", "status", actor = "op1",
                      runner = record_runner(1L, "Error: Unable to establish IPMI v2 / RMCP+ session"))
expect(!isTRUE(res$ok) &&
         identical(res$error$status, "unreachable"),
       "unreachable BMC normalizes to unreachable")

res <- cops_oob_power("node340", "status", actor = "op1",
                      runner = record_runner(1L, "Error: authentication failed"))
expect(identical(res$error$status, "authentication_failed"),
       "auth failure normalizes to authentication_failed")

res <- cops_oob_power("node340", "status", actor = "op1",
                      runner = record_runner(1L, "SOL payload already active"))
expect(identical(res$error$status, "bmc_busy"),
       "already-active payload normalizes to bmc_busy")

# ---------------------------------------------------------------------------
# 12. BMC web URL comes from verified asset BMC metadata — pure navigation.
#     Vendor never gates it: the same verified endpoint serves Dell, HPE,
#     Supermicro, generic and unknown vendors alike.
# ---------------------------------------------------------------------------
res <- cops_oob_bmc_web_url("node340", actor = "op1")
expect(isTRUE(res$ok) && identical(res$data$url, "https://10.0.0.40/"),
       "OPEN BMC opens https://<verified-bmc>/ with no credentials in the URL")

# The deprecated alias resolves identically for out-of-tree callers.
alias_res <- cops_oob_idrac_url("node340", actor = "op1")
expect(isTRUE(alias_res$ok) &&
         identical(alias_res$data$url, res$data$url),
       "deprecated cops_oob_idrac_url alias still resolves the BMC web URL")

.test_env$inventory$manufacturer <- "Supermicro"
nondell <- cops_oob_bmc_web_url("node340", actor = "op1")
expect(isTRUE(nondell$ok) &&
         identical(nondell$data$url, "https://10.0.0.40/"),
       "non-Dell asset gets generic BMC web navigation — no vendor gate")
.test_env$inventory$manufacturer <- "Dell Inc."

# ---------------------------------------------------------------------------
# 13. VNC is not a LANplus command and not a BMC-web alias — it resolves
#     through the explicit VncConsoleProvider model (credential-profile
#     configuration), never the BMC address or vendor alone.
# ---------------------------------------------------------------------------
expect(!any(grepl("vnc|kvm", names(COPS_OOB_LANPLUS_OPS), ignore.case = TRUE)),
       "the LANplus allowlist contains no VNC/KVM operation")
cops_bmc_console_runtime_available <- function(which_fn = NULL) TRUE
cops_vnc_client_available <- function(which_fn = NULL) TRUE
cops_vnc_pipeline_available <- function(which_fn = NULL) TRUE

# The bound profile carries vnc{enabled,port,password} — the console
# descriptor reports endpoint/port/provider, never the secret.
vnc <- cops_oob_vnc_console("node340", actor = "op1")
expect(isTRUE(vnc$ok) && identical(vnc$data$provider, "vnc") &&
         identical(vnc$data$mode, "native_vnc") &&
         identical(vnc$data$launcher, "vnc_client") &&
         identical(vnc$data$endpoint, "10.0.0.40:5901") &&
         identical(vnc$data$port, 5901L),
       "VNC console resolves the configured endpoint — no invented URL")
expect(!grepl("vnc-s3cret", paste(capture.output(str(vnc)), collapse = "\n"),
              fixed = TRUE),
       "the console descriptor never carries the VNC password")

# The VNC availability descriptor — explicit config only.
cfg <- cops_oob_vnc_config("node340")
expect(isTRUE(cfg$available) && isTRUE(cfg$enabled) &&
         identical(cfg$port, 5901L) && isTRUE(cfg$password_configured) &&
         identical(cfg$endpoint, "10.0.0.40:5901"),
       "VNC config reports available with endpoint + port + secret flag")
expect(!"password" %in% names(cfg),
       "the config descriptor never carries the VNC password field")

# Diagnostics are metadata only.
diag <- cops_oob_vnc_diagnostics("node340")
expect(identical(diag$provider, "vnc") && isTRUE(diag$available) &&
         identical(diag$port, 5901L) && isTRUE(diag$password_configured) &&
         !nzchar(diag$reason),
       "VNC diagnostics expose provider/port/enabled/reason — metadata only")
expect(!grepl("vnc-s3cret", paste(capture.output(str(diag)), collapse = "\n"),
              fixed = TRUE),
       "VNC diagnostics never expose the secret")

# Deprecated KVM shims resolve through the SAME VNC configuration —
# never a separate provider, never bmc_web.
kvm_alias <- cops_oob_kvm_console("node340", actor = "op1")
expect(isTRUE(kvm_alias$ok) && identical(kvm_alias$data$provider, "vnc"),
       "deprecated oob.kvm alias resolves the VNC console descriptor")
prov <- cops_bmc_kvm_provider("node340")
expect(isTRUE(prov$supported) && identical(prov$provider, "vnc") &&
         identical(prov$launcher, "vnc_client"),
       "deprecated cops_bmc_kvm_provider maps to the VNC descriptor")
diag_kvm <- cops_bmc_kvm_diagnostics("node340")
expect(isTRUE(diag_kvm$available) && identical(diag_kvm$provider, "vnc"),
       "deprecated KVM diagnostics alias resolves the VNC diagnostics")

# VncConsoleProvider.start dispatches the VNC X-session launcher — never
# the BMC Web (Chromium) launcher.  Stub both to prove which path runs.
.test_env$vnc_args <- NULL; .test_env$web_calls <- 0L
cops_console_start_x_session_vnc <- function(session_id, host, port,
                                             credential, ...) {
  .test_env$vnc_args <- list(session_id = session_id, host = host,
                             port = port, credential = credential)
  list(token = paste0(session_id, ": 127.0.0.1:16000"),
       target = "127.0.0.1:16000")
}
cops_console_start_x_session_bmc <- function(session_id, bmc_ip) {
  .test_env$web_calls <- .test_env$web_calls + 1L
  stop("BMC Web launcher must never serve a VNC session")
}
vnc_sess <- cops_console_start_vnc("node340", "sess-vnc-1")
expect(identical(.test_env$vnc_args$host, "10.0.0.40") &&
       identical(.test_env$vnc_args$port, 5901L) &&
       identical(.test_env$vnc_args$session_id, "sess-vnc-1") &&
       identical(.test_env$web_calls, 0L),
       "cops_console_start_vnc targets the BMC VNC endpoint, never Chromium")
expect(identical(.test_env$vnc_args$credential, "vnc-s3cret-different"),
       "the VNC secret resolves server-side for the launcher only")
# The deprecated shim reaches the same VNC launcher.
.test_env$vnc_args <- NULL
ep_dell <- cops_oob_endpoint("node340")
invisible(cops_bmc_kvm_provider_start(prov, "node340", ep_dell, "sess-kvm-1"))
expect(identical(.test_env$vnc_args$session_id, "sess-kvm-1") &&
       identical(.test_env$web_calls, 0L),
       "legacy KVM start dispatches the VNC launcher, never bmc_web")

# Vendor never implies VNC: unconfigured/disabled/incomplete profiles each
# report their own honest reason — shown in the UI, never hidden.
.test_env$inventory <- rbind(.test_env$inventory, data.frame(
  hostname = c("novnc1", "novnc2", "novnc3", "novnc4"),
  bmc_ip = c("10.0.0.60", "10.0.0.61", "10.0.0.62", "10.0.0.63"),
  bmc_user = "", manufacturer = "Dell Inc.", bmc_check = "",
  stringsAsFactors = FALSE))
.test_env$bmc_map <- c(.test_env$bmc_map, novnc1 = "10.0.0.60",
                       novnc2 = "10.0.0.61", novnc3 = "10.0.0.62",
                       novnc4 = "10.0.0.63")
creds_extra <- fromJSON(creds_path, simplifyVector = FALSE)
creds_extra$profiles <- c(creds_extra$profiles, list(
  list(id = "vnc-none", username = "u", password = "x"),
  list(id = "vnc-disabled", username = "u", password = "x",
       vnc = list(enabled = FALSE, port = 5901L, password = "vnc-s3cret")),
  list(id = "vnc-noport", username = "u", password = "x",
       vnc = list(enabled = TRUE, password = "vnc-s3cret")),
  list(id = "vnc-nopass", username = "u", password = "x",
       vnc = list(enabled = TRUE, port = 5901L))))
creds_extra$node_credentials$novnc1 <- "vnc-none"
creds_extra$node_credentials$novnc2 <- "vnc-disabled"
creds_extra$node_credentials$novnc3 <- "vnc-noport"
creds_extra$node_credentials$novnc4 <- "vnc-nopass"
writeLines(toJSON(creds_extra, auto_unbox = TRUE), creds_path)

c1 <- cops_oob_vnc_config("novnc1")
expect(!isTRUE(c1$available) && identical(c1$reason, "vnc_not_configured"),
       "profile without a vnc block reports vnc_not_configured — no vendor inference")
c2 <- cops_oob_vnc_config("novnc2")
expect(!isTRUE(c2$available) && identical(c2$reason, "vnc_disabled"),
       "disabled VNC reports vnc_disabled")
c3 <- cops_oob_vnc_config("novnc3")
expect(!isTRUE(c3$available) && identical(c3$reason, "vnc_port_missing"),
       "missing VNC port reports vnc_port_missing")
c4 <- cops_oob_vnc_config("novnc4")
expect(!isTRUE(c4$available) && identical(c4$reason, "vnc_password_missing"),
       "missing VNC password reports vnc_password_missing")
c5 <- cops_oob_vnc_config("node340", client_ok = FALSE)
expect(!isTRUE(c5$available) && identical(c5$reason, "vnc_client_missing"),
       "missing native client reports vnc_client_missing")
c6 <- cops_oob_vnc_config("node340", runtime_ok = FALSE)
expect(!isTRUE(c6$available) && identical(c6$reason, "provider_missing"),
       "missing Xvfb/x11vnc pipeline reports provider_missing")
bad <- cops_oob_vnc_console("novnc1", actor = "op1")
expect(!isTRUE(bad$ok) && identical(bad$error$status, "vnc_not_configured"),
       "the console endpoint returns vnc_not_configured for unconfigured assets")

# ---------------------------------------------------------------------------
# Capability dependency split: bmc.web.open needs endpoint+permission only;
# bmc.vnc.open additionally needs explicit VNC configuration; LANplus
# power/SEL/SOL need the bound credential.  NO vendor gate anywhere.
# ---------------------------------------------------------------------------
.test_env$inventory <- rbind(.test_env$inventory, data.frame(
  hostname = "node341", bmc_ip = "10.0.0.41", bmc_user = "",
  manufacturer = "Dell Inc.", bmc_check = "", stringsAsFactors = FALSE))
.test_env$bmc_map <- c(.test_env$bmc_map, node341 = "10.0.0.41")

caps <- cops_oob_capabilities("node341", actor = "op1")
expect(is.list(caps) && isTRUE(caps$available),
       "endpoint-only Dell asset still reports the OOB surface")
expect("bmc.web.open" %in% caps$caps,
       "BMC web stays available with NO LANplus credential")
expect(!"bmc.vnc.open" %in% caps$caps &&
       identical(caps$caps_detail$bmc.vnc.open$reason, "credential_missing"),
       "VNC without a bound profile reports credential_missing — not hidden")
expect(!any(c("power.status", "sel.list", "sol.open") %in% caps$caps),
       "LANplus power/SEL/SOL require the credential")
expect(identical(caps$caps_detail$power.status$reason, "credential_missing") &&
       identical(caps$caps_detail$sel.list$reason, "credential_missing") &&
       identical(caps$caps_detail$sol.open$reason, "credential_missing"),
       "credential-dependent caps report credential_missing")
expect(!isTRUE(caps$cred$ok) && !nzchar(cops_or_dash(caps$cred_profile, "")),
       "credential diagnostics expose state, not secrets")

# Full credential + VNC profile: everything an operator is permitted
# becomes available, and the VNC descriptor rides the capability list.
caps340 <- cops_oob_capabilities("node340", actor = "op1")
expect(all(c("bmc.web.open", "bmc.vnc.open", "power.status", "sel.list",
             "sel.clear", "sol.open") %in% caps340$caps),
       "bound credential + VNC profile unlocks the LANplus and VNC caps")
expect(isTRUE(caps340$vnc$available) &&
         identical(caps340$vnc$endpoint, "10.0.0.40:5901"),
       "the capability surface carries the VNC endpoint descriptor")
expect(!grepl("vnc-s3cret",
              paste(capture.output(str(caps340)), collapse = "\n"),
              fixed = TRUE),
       "the capability surface never exposes the VNC secret")

# Vendor never implies VNC: a Supermicro asset with a configured VNC
# profile gets VNC; a Dell without one does not.
.test_env$inventory$manufacturer[
  .test_env$inventory$hostname == "node340"] <- "Supermicro"
caps_nd <- cops_oob_capabilities("node340", actor = "op1")
expect("bmc.web.open" %in% caps_nd$caps,
       "non-Dell keeps generic BMC web navigation")
expect("bmc.vnc.open" %in% caps_nd$caps,
       "non-Dell with a configured VNC profile still gets VNC — no vendor gate")
expect("power.status" %in% caps_nd$caps,
       "non-Dell keeps LANplus power")

# Unknown vendor: web navigation still works; an unconfigured asset reports
# vnc_not_configured (explicit capability, never inferred from an address).
.test_env$inventory$manufacturer[
  .test_env$inventory$hostname == "node340"] <- ""
.test_env$bmc_map2 <- .test_env$bmc_map
creds_x <- fromJSON(creds_path, simplifyVector = FALSE)
creds_x$node_credentials$node340 <- NULL
writeLines(toJSON(creds_x, auto_unbox = TRUE), creds_path)
caps_unk <- cops_oob_capabilities("node340", actor = "op1")
expect("bmc.web.open" %in% caps_unk$caps,
       "unknown-vendor asset still gets generic BMC web")
expect(!"bmc.vnc.open" %in% caps_unk$caps &&
       identical(caps_unk$caps_detail$bmc.vnc.open$reason,
                 "credential_missing"),
       "unbound asset reports credential_missing — shown, not hidden")
# restore the bound VNC profile
writeLines(toJSON(creds_extra, auto_unbox = TRUE), creds_path)
.test_env$inventory$manufacturer[
  .test_env$inventory$hostname == "node340"] <- "Dell Inc."

# Missing endpoint: every cap reports endpoint_missing.
caps_dark <- cops_oob_capabilities("nodedark", actor = "op1")
expect(is.list(caps_dark) && !isTRUE(caps_dark$available) &&
       identical(caps_dark$caps_detail$bmc.web.open$reason, "endpoint_missing"),
       "no endpoint degrades every capability with a visible reason")

# Permission denial is a first-class reason; legacy grants satisfy the
# generic permission through the alias map.
.test_env$granted <- setdiff(.test_env$allowed, "bmc.web.open")
caps_denied <- cops_oob_capabilities("node340", actor = "op1")
expect(identical(caps_denied$caps_detail$bmc.web.open$reason,
                 "permission_denied"),
       "missing permission reports permission_denied")
.test_env$granted <- .test_env$allowed

# ---------------------------------------------------------------------------
# 6. SOL uses only SOL subcommands; the launcher carries no secret.
# ---------------------------------------------------------------------------
ep <- cops_oob_endpoint("node340")
script <- cops_oob_sol_launcher(ep, creds_path)
expect(grepl("ipmiconsole", script, fixed = TRUE) &&
         grepl("--config-file", script, fixed = TRUE) &&
         !grepl("s3cret", script, fixed = TRUE),
       "SOL launcher runs ipmiconsole and resolves the secret at exec time via a per-execution conf")
expect(!grepl("-D |disable-auto-probe", script),
       "ipmiconsole is remote-only — no driver flags exist for it")
expect(grepl("chmod 700", script, fixed = TRUE) &&
         grepl("0o600", script, fixed = TRUE) &&
         grepl("trap 'rm -rf", script, fixed = TRUE),
       "SOL launcher confines the conf to a 0700 dir, 0600 file, removed on exit")
expect(!grepl("chassis |ipmi-sel|ipmipower", script),
       "SOL launcher invokes no power/SEL ops")

.test_env$sol_pane <- "[SOL Session operational.]"
sol <- cops_oob_sol_start("node340", actor = "op1")
# tmux may be absent in the test sandbox — the classify path still applies.
expect(is.list(sol) && !is.null(sol$session),
       "sol start returns a session handle")
.test_env$sol_pane <- "Error: SOL payload already active"
sol2 <- cops_oob_sol_start("node340", actor = "op1")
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
expect(grepl('internal_stat <- isTRUE(skip_auth) && identical(cmd, "stat")',
            api_src, fixed = TRUE) &&
       grepl('if (cmd != "stat")', api_src, fixed = TRUE),
       "internal stat is read-only and can never reach OOB power ops")
expect(grepl("cops_oob_power(key, cmd, actor = actor)", api_src, fixed = TRUE),
       "the ipmi_power OOB branch is explicit-only, behind the interlock")

# ---------------------------------------------------------------------------
# 1/14/15. Telemetry/collection paths may consult the OOB collection
# service (the authoritative out-of-band telemetry plane) but must never
# invoke the CONTROL plane: power, sel-clear, sol, or raw cops_oob_exec.
# ---------------------------------------------------------------------------
scan_code <- function(path) {
  if (!file.exists(path)) path <- file.path(repo, path)
  lines <- readLines(path, warn = FALSE)
  paste(grep("^\\s*#", lines, value = TRUE, invert = TRUE), collapse = "\n")
}
telemetry_files <- c("R/collect.R", "bin/cops-collect-http",
                     "bin/cops-refresh-node", "bin/cops-refresh",
                     "R/telemetry.R", "bin/cops-sel-live",
                     "R/monitoring_integration.R")
for (p in telemetry_files) {
  src <- scan_code(p)
  expect(!grepl("cops_oob_power|cops_oob_sel_clear|cops_oob_sol|cops_oob_exec\\(|CopsOobProvider|LanplusOobProvider", src),
         sprintf("%s never invokes the OOB control plane", p))
  expect(!grepl("lanplus|ipmitool -H|ipmitool -I lan", src,
                ignore.case = TRUE),
         sprintf("%s contains no LANplus path", p))
}
# The FreeIPMI execution boundary exists exactly once: freeipmi_service.R.
# Legacy LANplus/ipmitool argv construction must be gone from every R
# source — the adapter owns all BMC execution now.
all_r <- list.files(file.path(repo, "R"), pattern = "\\.R$",
                    recursive = TRUE, full.names = TRUE)
spawn_hits <- vapply(all_r, function(p)
  grepl('system2\\("ipmitool"', scan_code(p)), logical(1))
expect(!any(spawn_hits),
       "no R source spawns ipmitool — the FreeIPMI adapter owns BMC execution")
argv_hits <- vapply(all_r, function(p)
  grepl('"-I"\\s*,\\s*"lanplus"', scan_code(p)), logical(1))
expect(!any(argv_hits),
       "the '-I lanplus' argv is retired — FreeIPMI -D LAN_2_0 replaces it")
# bin/ executables may dispatch oob-* commands but never spawn ipmitool.
for (p in list.files(file.path(repo, "bin"), full.names = TRUE)) {
  if (!file.info(p)$isdir && grepl("Rscript|env bash|env python|/bin/sh",
                                   readLines(p, n = 1, warn = FALSE))) {
    src <- scan_code(p)
    expect(!grepl("ipmitool .*-I *lan|ipmitool -H", src, ignore.case = TRUE),
           sprintf("%s spawns no network ipmitool", basename(p)))
  }
}


# --- binding authority: assignment/inventory/map only, never agent (batch) ---
.test_env$asset <- NULL
cops_resolve_asset <- function(name, ...) {
  if (identical(name, "node340")) return(list(asset = .test_env$asset))
  list(asset = NULL)
}
cops_identity_inventory_lookup <- function(name, ...) {
  if (identical(name, "node340"))
    return(.test_env$inventory[.test_env$inventory$hostname == name, ,
           drop = FALSE][1L, ])
  NULL
}
cops_asset_bmc_conflicts <- function(nb, exclude_asset_id = NULL, ...) {
  data.frame(asset_id = character(0), hostname = character(0),
             via = character(0), stringsAsFactors = FALSE)
}
# 1. agent-reported BMC only -> missing, never executable discovery
.test_env$asset <- data.frame(asset_id = "a1", inventory_name = "node340",
  bmc_ip_assigned = "", bmc_ip = "", agent_bmc_ip = "192.0.2.99",
  bmc_user = "", stringsAsFactors = FALSE)
.test_env$inventory$bmc_ip <- ""
.test_env$bmc_map <- character(0)
ep <- cops_oob_endpoint("node340")
expect(!isTRUE(ep$ok) && identical(ep$error_code, "bmc_address_missing"),
       "agent_bmc_ip alone is never binding authority")
# 2. bare registry bmc_ip only -> missing (not authority without assignment)
.test_env$asset$agent_bmc_ip <- ""
.test_env$asset$bmc_ip <- "192.0.2.98"
ep <- cops_oob_endpoint("node340")
expect(!isTRUE(ep$ok) && identical(ep$error_code, "bmc_address_missing"),
       "bare registry bmc_ip is not binding authority")
# 3. valid assignment wins over a divergent agent hint
.test_env$asset$bmc_ip_assigned <- "192.0.2.40"
.test_env$asset$agent_bmc_ip <- "192.0.2.99"
ep <- cops_oob_endpoint("node340")
expect(isTRUE(ep$ok) && identical(ep$bmc_ip, "192.0.2.40") &&
       identical(ep$binding_source, "assigned"),
       "explicit assignment wins with assigned provenance")
# 4. exact inventory binding when no assignment
.test_env$asset$bmc_ip_assigned <- ""
.test_env$inventory$bmc_ip <- "192.0.2.41"
ep <- cops_oob_endpoint("node340")
expect(isTRUE(ep$ok) && identical(ep$bmc_ip, "192.0.2.41") &&
       identical(ep$binding_source, "inventory"),
       "exact inventory bmc_ip binds with inventory provenance")
# 4b. an effective inventory bmc_ip that merely echoes the agent's own
#     report is diagnostic metadata, never binding authority — the frame
#     coalesce (assigned -> agent -> mirror) must not leak the agent
#     value through this tier.
.test_env$inventory$agent_bmc_ip <- "192.0.2.99"
.test_env$inventory$bmc_ip_assigned <- ""
.test_env$inventory$bmc_ip_mirror <- ""
.test_env$inventory$bmc_ip <- "192.0.2.99"
ep <- cops_oob_endpoint("node340")
expect(!isTRUE(ep$ok) && identical(ep$error_code, "bmc_address_missing"),
       "agent-echoed effective inventory bmc_ip is not binding authority")
# 4c. an operator-authored mirror binds even when it equals the agent
#     report — authored intent beats echo suspicion.
.test_env$inventory$bmc_ip_mirror <- "192.0.2.99"
ep <- cops_oob_endpoint("node340")
expect(isTRUE(ep$ok) && identical(ep$binding_source, "inventory") &&
       identical(ep$bmc_ip, "192.0.2.99"),
       "authored inventory mirror binds even when it equals the agent report")
.test_env$inventory$bmc_ip_assigned <- NULL
.test_env$inventory$bmc_ip_mirror <- NULL
.test_env$inventory$agent_bmc_ip <- NULL
# 5. exact operator bmc_map over recorded aliases
.test_env$inventory$bmc_ip <- ""
.test_env$bmc_map <- c(node340 = "192.0.2.42")
ep <- cops_oob_endpoint("node340")
expect(isTRUE(ep$ok) && identical(ep$bmc_ip, "192.0.2.42") &&
       identical(ep$binding_source, "bmc_map"),
       "exact bmc_map key binds with map provenance")
# 6. differing aliases -> ambiguous, never first-wins
cops_asset_name_candidates <- function(node) c("node340", "node340alt")
.test_env$bmc_map <- c(node340 = "192.0.2.42", node340alt = "192.0.2.43")
ep <- cops_oob_endpoint("node340")
expect(!isTRUE(ep$ok) && identical(ep$error_code, "bmc_binding_ambiguous"),
       "distinct configured addresses across aliases fail ambiguous")
cops_asset_name_candidates <- function(node) node
# 7. nonempty invalid assignment fails, no fall-through
.test_env$asset$bmc_ip_assigned <- "not-an-ip"
ep <- cops_oob_endpoint("node340")
expect(!isTRUE(ep$ok) && identical(ep$error_code, "bmc_binding_invalid"),
       "invalid assignment fails loudly, never retargets")
# 8. duplicate canonical claim -> ambiguous
.test_env$asset$bmc_ip_assigned <- "192.0.2.40"
cops_asset_bmc_conflicts <- function(nb, exclude_asset_id = NULL, ...) {
  data.frame(asset_id = "a2", hostname = "node341", via = "assigned",
             stringsAsFactors = FALSE)
}
ep <- cops_oob_endpoint("node340")
expect(!isTRUE(ep$ok) && identical(ep$error_code, "bmc_binding_ambiguous"),
       "cross-asset claim fails ambiguous")
# 9. conflict-check error fails closed as binding_unavailable
cops_asset_bmc_conflicts <- function(nb, exclude_asset_id = NULL, ...) {
  stop("registry unavailable")
}
ep <- cops_oob_endpoint("node340")
expect(!isTRUE(ep$ok) && identical(ep$error_code, "binding_unavailable"),
       "conflict-check failure fails closed binding_unavailable")
cops_asset_bmc_conflicts <- function(nb, exclude_asset_id = NULL, ...) {
  data.frame(asset_id = character(0), hostname = character(0),
             via = character(0), stringsAsFactors = FALSE)
}
# 10. malformed (non-data.frame) conflict result fails closed — the claim
#     space is unverified, never silently clean
cops_asset_bmc_conflicts <- function(nb, exclude_asset_id = NULL, ...) {
  list(asset_id = "a2", hostname = "node341", via = "assigned")
}
ep <- cops_oob_endpoint("node340")
expect(!isTRUE(ep$ok) && identical(ep$error_code, "binding_unavailable"),
       "malformed conflict-check result fails closed binding_unavailable")
cops_asset_bmc_conflicts <- function(nb, exclude_asset_id = NULL, ...) {
  data.frame(asset_id = character(0), hostname = character(0),
             via = character(0), stringsAsFactors = FALSE)
}
# 11. resolver exception fails closed — never falls through to the
#     inventory/map tiers to bind a different authority
cops_resolve_asset <- function(name, ...) stop("resolver backend unavailable")
ep <- cops_oob_endpoint("node340")
expect(!isTRUE(ep$ok) && identical(ep$error_code, "binding_unavailable") &&
       grepl("resolver backend unavailable", ep$message, fixed = TRUE),
       "resolver exception fails closed binding_unavailable — no fall-through")
cops_resolve_asset <- function(name, ...) {
  if (identical(name, "node340")) return(list(asset = .test_env$asset))
  list(asset = NULL)
}
# 12. assigned route authority still reads inventory metadata — the
#     inventory bmc_user fallback survives when the assignment supplies
#     the address
.test_env$asset$bmc_ip_assigned <- "192.0.2.40"
.test_env$asset$bmc_user <- ""
.test_env$inventory$bmc_user[
  .test_env$inventory$hostname == "node340"] <- "inv_bmc_user"
ep <- cops_oob_endpoint("node340")
expect(isTRUE(ep$ok) && identical(ep$binding_source, "assigned") &&
       identical(ep$bmc_ip, "192.0.2.40") &&
       identical(ep$bmc_user, "inv_bmc_user"),
       "assigned binding keeps the inventory bmc_user metadata fallback")
.test_env$inventory$bmc_user[
  .test_env$inventory$hostname == "node340"] <- ""

# 13. automatic protocol fallback: ipmi20 protocol-class failure retries
#     once over the ipmi15 (LAN) compatibility path and succeeds; the LAN
#     driver is tried only after LAN_2_0 has failed.
proto_fallback_runner <- function(tool, argv, timeout) {
  drv <- argv[which(argv == "-D") + 1L]
  .test_env$drivers_seen <- c(.test_env$drivers_seen, drv)
  cf <- argv[which(argv == "--config-file") + 1L]
  if (length(cf) && file.exists(cf)) {
    .test_env$last_conf_body <- paste(readLines(cf, warn = FALSE),
                                      collapse = "\n")
  }
  if (identical(drv, "LAN_2_0")) {
    list(rc = 1L, out = "", err = "bad rmcp plus packet checksum error")
  } else {
    list(rc = 0L, out = "10.0.0.40: ok", err = "")
  }
}
.test_env$drivers_seen <- character(0)
res <- cops_oob_power("node340", "on", actor = "op1",
                      runner = proto_fallback_runner)
expect(isTRUE(res$ok) &&
       identical(.test_env$drivers_seen[1], "LAN_2_0") &&
       "LAN" %in% .test_env$drivers_seen,
       "ipmi20 protocol-class failure falls back to ipmi15 and succeeds")

# 14. authentication failure NEVER falls back — the credential verdict does
#     not change with the wire protocol, and retrying would hammer the
#     account against BMC lockout policy.
authfail_runner <- function(tool, argv, timeout) {
  drv <- argv[which(argv == "-D") + 1L]
  .test_env$drivers_seen <- c(.test_env$drivers_seen, drv)
  list(rc = 1L, out = "", err = "authentication failed")
}
.test_env$drivers_seen <- character(0)
res <- cops_oob_power("node340", "on", actor = "op1",
                      runner = authfail_runner)
expect(!isTRUE(res$ok) &&
       identical(.test_env$drivers_seen, "LAN_2_0"),
       "authentication failure never falls back — LAN driver never attempted")

cat("OOB provider tests: OK\n")
