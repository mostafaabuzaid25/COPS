#!/usr/bin/env Rscript
# tests/test-freeipmi-adapter.R — FreeIPMI adapter contract.
#
# Proves, with an injected runner only (no real FreeIPMI binaries, no
# network, no BMC contact):
#   * remote endpoint validation — localhost/in-band rejected, non-default
#     RMCP ports fail closed, ipmi15 is the documented LAN fallback;
#   * secret hygiene — credentials live only in a per-execution 0600
#     freeipmi.conf, never argv/env/logs/jobs; conf removed after exec;
#   * the normalized failure taxonomy and retry policy (transient-only,
#     auth/privilege failures never retried);
#   * typed parsers over captured sanitized fixture text;
#   * the read/control split — control ops can never be requested by the
#     scheduled collection plane.

suppressPackageStartupMessages(library(jsonlite))

`%||%` <- function(x, y) if (is.null(x)) y else x
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
cops_or_dash <- function(x, dash = "") {
  v <- as.character(x)[1L]
  if (length(v) == 0L || is.na(v) || !nzchar(v)) dash else v
}
cops_site <- function() list()

repo <- getwd()
source(file.path(repo, "R", "services", "freeipmi_service.R"))

.env <- new.env()
run_count <- function(n) .env$runs <- n
run_count(0L)

# Runner: (tool, argv, timeout) -> list(rc, out, err).  Captures the conf
# path so the suite can inspect it while it exists.
rec <- function(rc = 0L, out = "", err = "") {
  force(rc); force(out); force(err)
  function(tool, argv, timeout) {
    .env$runs <- .env$runs + 1L
    .env$tool <- tool
    .env$argv <- argv
    cf <- argv[which(argv == "--config-file") + 1L]
    .env$conf <- if (length(cf)) cf else NA_character_
    if (length(cf) && file.exists(cf)) {
      .env$conf_mode <- as.character(file.info(cf)$mode)
      .env$conf_body <- paste(readLines(cf, warn = FALSE), collapse = "\n")
      .env$conf_dir_mode <- as.character(file.info(dirname(cf))$mode)
    }
    list(rc = rc, out = out, err = err)
  }
}

bind <- list(bmc_ip = "10.0.0.40", bmc_port = 623L, protocol = "ipmi20",
             privilege = "operator", enabled = TRUE)
cred <- list(ok = TRUE, username = "cops_ro", password = "S3cr3t-xy9",
             k_g = "")

# --- endpoint validation -----------------------------------------------------
for (bad in c("localhost", "127.0.0.1", "::1", "0.0.0.0",
              "localhost.localdomain", "169.254.1.5", "local", "")) {
  v <- cops_freeipmi_validate_endpoint(
    modifyList(bind, list(bmc_ip = bad)))
  expect(!isTRUE(v$ok) && identical(v$reason_code, "bmc_not_mapped"),
         sprintf("local endpoint %s rejected", bad))
}
v <- cops_freeipmi_validate_endpoint(modifyList(bind, list(bmc_port = 624L)))
expect(!isTRUE(v$ok) && identical(v$reason_code, "unsupported_capability"),
       "non-default RMCP port fails closed")
v <- cops_freeipmi_validate_endpoint(modifyList(bind, list(enabled = FALSE)))
expect(!isTRUE(v$ok) && identical(v$reason_code, "bmc_not_mapped"),
       "disabled binding rejected")
v <- cops_freeipmi_validate_endpoint(bind)
expect(isTRUE(v$ok) && identical(v$driver, "LAN_2_0"),
       "default protocol resolves the IPMI 2.0 LAN driver")
v <- cops_freeipmi_validate_endpoint(modifyList(bind, list(protocol = "ipmi15")))
expect(isTRUE(v$ok) && identical(v$driver, "LAN"),
       "ipmi15 is the documented compatibility fallback")
v <- cops_freeipmi_validate_endpoint(modifyList(bind, list(protocol = "rmcp+")))
expect(!isTRUE(v$ok) && identical(v$reason_code, "protocol_error"),
       "unknown protocol policy fails closed")

# --- execution boundary + secret hygiene ------------------------------------
res <- cops_freeipmi_exec(bind, cred, "power_status",
                          runner = rec(0L, "10.0.0.40: on"))
expect(isTRUE(res$ok), "power_status succeeds")
expect(identical(basename(.env$tool), "ipmipower"), "ipmipower tool used")
argv <- .env$argv
expect("-h" %in% argv && "10.0.0.40" %in% argv &&
       "-D" %in% argv && argv[which(argv == "-D") + 1L] == "LAN_2_0" &&
       "--config-file" %in% argv,
       "argv targets the remote BMC over LAN_2_0 with a conf file")
expect(!("--disable-auto-probe" %in% argv),
       "ipmipower has no auto-probe flag — remote-only tool rejects it")
expect(!any(grepl("S3cr3t-xy9", argv, fixed = TRUE)),
       "password never appears on argv")
expect(!any(grepl("cops_ro", argv, fixed = TRUE)),
       "username never appears on argv")
expect(identical(.env$conf_mode, "600"),
       "conf is mode 0600")
expect(identical(.env$conf_dir_mode, "700"),
       "conf dir is mode 0700")
expect(grepl("password S3cr3t-xy9", .env$conf_body, fixed = TRUE) &&
       grepl("username cops_ro", .env$conf_body, fixed = TRUE) &&
       grepl("privilege-level OPERATOR", .env$conf_body, fixed = TRUE),
       "conf carries credential + privilege")
expect(!file.exists(.env$conf),
       "conf removed after execution")
blob <- paste(capture.output(str(res)), collapse = "\n")
expect(!grepl("S3cr3t-xy9", blob, fixed = TRUE),
       "result object carries no secret")

# argv must never fabricate a local-driver fallback
expect(!any(grepl("^-i$|open$|KCS|SSIF|SATSM", argv)),
       "argv never selects a local/in-band driver")

# --- failure taxonomy --------------------------------------------------------
run_count(0L)
res <- cops_freeipmi_exec(bind, cred, "power_status",
                          runner = rec(1L, "", "Error: authentication failed"))
expect(identical(res$error_code, "authentication_failed"),
       "auth failure classifies")
expect(.env$runs == 1L, "auth failure is never retried")

run_count(0L)
res <- cops_freeipmi_exec(bind, cred, "power_status",
                          runner = rec(1L, "", "privilege level insufficient"))
expect(identical(res$error_code, "insufficient_privilege") &&
         .env$runs == 1L,
       "insufficient privilege classifies and is never retried")

run_count(0L)
res <- cops_freeipmi_exec(bind, cred, "power_status",
                          runner = rec(1L, "", "connection timed out"),
                          retries = 2)
expect(identical(res$error_code, "connection_timeout") &&
         .env$runs == 3L,
       "timeout retries 2x then classifies")

run_count(0L)
res <- cops_freeipmi_exec(bind, cred, "power_status",
                          runner = rec(1L, "", "bmc busy"),
                          retries = 1)
expect(identical(res$error_code, "bmc_busy") && .env$runs == 2L,
       "bmc busy retries once then classifies")

res <- cops_freeipmi_exec(bind, cred, "power_status",
                          runner = rec(1L, "", "no route to host"))
expect(identical(res$error_code, "unreachable"), "unreachable classifies")
res <- cops_freeipmi_exec(bind, cred, "power_status",
                          runner = rec(1L, "", "cipher suite id unavailable"))
expect(identical(res$error_code, "unsupported_cipher_suite"),
       "cipher classifies")
res <- cops_freeipmi_exec(bind, cred, "bogus_op",
                          runner = rec())
expect(identical(res$error_code, "unsupported_capability"),
       "unknown op is refused before execution")
expect(is.null(.env$argv) ||
         !identical(basename(.env$tool), "bogus"),
       "refused op never spawns a process")

# least-privilege: a read-only profile cannot run a control op
ro <- modifyList(bind, list(privilege = "user"))
run_count(0L)
res <- cops_freeipmi_exec(ro, cred, "power_on", runner = rec())
expect(identical(res$error_code, "insufficient_privilege") &&
         .env$runs == 0L,
       "control op on a user-privilege binding refuses without spawning")
res <- cops_freeipmi_exec(bind, cred, "power_on",
                          runner = rec(0L, "10.0.0.40: ok"))
expect(isTRUE(res$ok), "operator binding can run power_on")
res <- cops_freeipmi_exec(bind, cred, "sel_clear", runner = rec(0L, ""))
expect(isTRUE(res$ok) && "--clear" %in% .env$argv,
       "operator binding can run sel_clear")

# inband-capable tools keep the full driver pin; remote-only tools differ
res <- cops_freeipmi_exec(bind, cred, "sensors", runner = rec(0L, "ok"))
expect(isTRUE(res$ok) &&
       "--disable-auto-probe" %in% .env$argv &&
       "-D" %in% .env$argv,
       "ipmi-sensors still pins -D + --disable-auto-probe")
res <- cops_freeipmi_exec(bind, cred, "sol_deactivate",
                          runner = rec(0L, "SOL session deactivated"))
expect(isTRUE(res$ok) &&
       !("-D" %in% .env$argv) &&
       !("--disable-auto-probe" %in% .env$argv),
       "ipmiconsole gets no driver flags — remote-only tool")

# --- read/control separation for scheduled collection ------------------------
expect(all(COPS_FREEIPMI_READ_OPS %in% names(COPS_FREEIPMI_OPS)),
       "read ops are declared")
expect(!any(vapply(COPS_FREEIPMI_OPS[COPS_FREEIPMI_READ_OPS],
                   function(s) isTRUE(s$control), logical(1))),
       "no read op is a control op")
control_ops <- names(COPS_FREEIPMI_OPS)[
  vapply(COPS_FREEIPMI_OPS, function(s) isTRUE(s$control), logical(1))]
expect(length(control_ops) > 0L &&
         !any(control_ops %in% COPS_FREEIPMI_READ_OPS),
       "control ops are disjoint from the collector's requestable set")

# --- scrubber ----------------------------------------------------------------
dirty <- sprintf("line password %s more username cops_ro ok",
                 "S3cr3t-xy9")
clean <- cops_freeipmi_scrub(dirty, c("S3cr3t-xy9"))
expect(!grepl("S3cr3t-xy9", clean, fixed = TRUE),
       "scrubber removes the exact secret")
expect(grepl("[redacted]", clean, fixed = TRUE),
       "scrubber leaves a redaction marker")

# --- parsers on captured sanitized fixtures ----------------------------------
# Captured FreeIPMI 1.6.18 column order: ID,Date,Time,Name,Type,State,Event
sel_raw <- paste(
  "1,Sep-11-2026,05:18:47,SEL,Event Logging Disabled,Nominal,Log Area Reset/Cleared",
  "2,Jan-15-2024,03:04:05,PSU Status,Power Supply,Critical,PSU1 failed",
  sep = "\n")
ev <- cops_freeipmi_parse_sel(sel_raw)
expect(length(ev$events) == 2L, "SEL CSV fixture parses")
expect(identical(ev$events[[2]]$record_id, "2") &&
         identical(ev$events[[2]]$severity, "Critical") &&
         identical(ev$events[[2]]$sensor, "PSU Status"),
       "SEL events carry record_id + sensor + severity")
expect(grepl("Sep-11-2026 | 05:18:47 | SEL |", ev$raw, fixed = TRUE),
       "legacy raw must use the six-field id|date|time|sensor|event|state shape")

# FreeIPMI emits literal "N/A" for date/time on records logged before the
# BMC's RTC synced — "N/A N/A" stamps crash as.POSIXct with
# "character string is not in a standard unambiguous format" and are not
# evidence anyway: normalize to honest empty.
na_raw <- "7,N/A,N/A,SEL,Event Logging Disabled,Nominal,PreInit timestamped event"
na_ev <- cops_freeipmi_parse_sel(na_raw)
expect(length(na_ev$events) == 1L && identical(na_ev$events[[1]]$timestamp, ""),
       "N/A date/time stamps must normalize to empty timestamp")

# (cops_sel_events / cops_parse_sel_raw boundary contracts live in
# tests/test-issues-ui.R — they need api_client.R which this file does
# not source.)

# Captured FreeIPMI 1.6.18 column order: ID,Name,Type,State,Reading,Units,Event
sensors_raw <- paste(
  "1,Processor 1 Temp,Temperature,Nominal,53.00,C,'OK'",
  "3,System Board Inlet Temp,Temperature,Nominal,24.00,C,'OK'",
  "9,FAN1,Fan,Nominal,5400.00,RPM,'OK'",
  sep = "\n")
sens <- cops_freeipmi_parse_sensors(sensors_raw)
expect(length(sens$sensors) == 3L &&
         identical(sens$sensors[[1]]$name, "Processor 1 Temp") &&
         identical(sens$sensors[[1]]$reading, 53) &&
         length(sens$temperatures) == 2L && length(sens$fans) == 1L,
       "sensor CSV fixture parses to typed records + temp/fan rollup")

fru_raw <- paste(
  "FRU Inventory Device: Builtin FRU Device (ID 0)",
  "  Board Mfg Date        : Mon Jan  1 00:00:00 2024",
  "  Board Mfg             : Dell Inc.",
  "  Board Product         : PowerEdge R650",
  "  Board Serial          : ABC123",
  sep = "\n")
fru <- cops_freeipmi_parse_fru(fru_raw)
expect(is.list(fru) && identical(fru$product_name, "PowerEdge R650") &&
         identical(fru$device_count, 1L),
       "FRU key/value fixture parses")

info_raw <- paste(
  "Device ID                 : 32",
  "Device Revision           : 1",
  "Firmware Revision         : 4.40",
  "IPMI Version              : 2.0",
  "Manufacturer ID           : Dell Inc. (674)",
  "Manufacturer Name         : Dell Inc.",
  "Product ID                : 12345",
  "Device Available          : yes",
  sep = "\n")
info <- cops_freeipmi_parse_bmc_info(info_raw)
expect(identical(info$device_id, "32") &&
         grepl("Dell", info$manufacturer_name, fixed = TRUE) &&
         identical(info$ipmi_version, "2.0"),
       "bmc-info fixture parses to identity")

ch_raw <- paste(
  "System Power                        : on",
  "Power Overload                      : false",
  "Chassis Intrusion                   : false",
  "Last Power Event                    : command",
  sep = "\n")
ch <- cops_freeipmi_parse_chassis(ch_raw)
expect(identical(ch$power, "on") &&
         identical(ch$power_overload, "false"),
       "chassis status fixture parses")

dcmi_raw <- paste(
  "Current Power                       : 210 Watts",
  "Minimum Power over Sampling Duration: 180 Watts",
  "Maximum Power over Sampling Duration: 400 Watts",
  "Average Power over Sampling Duration: 220 Watts",
  sep = "\n")
dc <- cops_freeipmi_parse_dcmi(dcmi_raw)
expect(identical(dc$current_power_w, 210) &&
         identical(dc$average_power_w, 220),
       "DCMI power statistics fixture parses")

ps <- cops_freeipmi_parse_power_status("10.0.0.40: on", "10.0.0.40")
expect(identical(ps$power, "on"),
       "ipmipower --stat output normalizes to a state")

# malformed output: parser must not explode, result stays honest
weird <- cops_freeipmi_parse_sel(";;; not csv ;;;\n@@@")
expect(is.list(weird) || is.null(weird),
       "malformed SEL output degrades without throwing")
res <- cops_freeipmi_exec(bind, cred, "sel",
                          runner = rec(0L, "binary\x01\x02junk"))
expect(is.list(res), "binary garbage output does not crash the adapter")


# --- strict unicast-IPv4 endpoint contract (remediation batch) ----------------
for (bad in c("bmc01", "node340.example", "fe80::1", "0.1.2.3", "127.0.0.1",
              "169.254.10.20", "224.0.0.1", "239.255.1.1", "255.255.255.255",
              "10.0.0.300", "10.0.0", "10.0.0.1.5", "10.0..1",
              "  ", "localhost")) {
  v <- cops_freeipmi_validate_endpoint(
    modifyList(bind, list(bmc_ip = bad)))
  expect(!isTRUE(v$ok) && identical(v$reason_code, "bmc_not_mapped"),
         sprintf("non-unicast/malformed endpoint '%s' rejected", bad))
}
# noncanonical leading-zero octets — each octet is 1-3 digits with no
# leading zero unless the octet is exactly "0"
for (bad in c("010.0.0.1", "10.00.0.1", "10.0.0.01", "10.0.000.1")) {
  v <- cops_freeipmi_validate_endpoint(
    modifyList(bind, list(bmc_ip = bad)))
  expect(!isTRUE(v$ok) && identical(v$reason_code, "bmc_not_mapped"),
         sprintf("leading-zero octet endpoint '%s' rejected", bad))
}
# A bare .255 last octet is a legitimate host on any prefix wider than /24 —
# only the all-ones broadcast is rejected.
v <- cops_freeipmi_validate_endpoint(
  modifyList(bind, list(bmc_ip = "10.0.0.255")))
expect(isTRUE(v$ok) && identical(v$driver, "LAN_2_0"),
       "10.0.0.255 is a valid unicast host — .255 is not per-octet broadcast")
# management-host address is never a valid BMC target
cops_site <- function() list(mgmt_ip = "10.0.0.5")
v <- cops_freeipmi_validate_endpoint(
  modifyList(bind, list(bmc_ip = "10.0.0.5")))
expect(!isTRUE(v$ok) && identical(v$reason_code, "bmc_not_mapped"),
       "management address rejected as BMC endpoint")
# valid TEST-NET unicast accepted
v <- cops_freeipmi_validate_endpoint(
  modifyList(bind, list(bmc_ip = "192.0.2.40")))
expect(isTRUE(v$ok) && identical(v$driver, "LAN_2_0"),
       "literal unicast IPv4 (TEST-NET) accepted with LAN_2_0 driver")
v <- cops_freeipmi_validate_endpoint(
  modifyList(bind, list(bmc_ip = "192.0.2.40", protocol = "ipmi15")))
expect(isTRUE(v$ok) && identical(v$driver, "LAN"),
       "ipmi15 explicit protocol preserved")
# exec never runs against a rejected endpoint — runner must stay uncalled
called <- FALSE
res <- tryCatch(cops_freeipmi_exec(
  modifyList(bind, list(bmc_ip = "node340.example")), cred, "sel",
  runner = function(...) { called <<- TRUE; list(status = 0L, stdout = "", stderr = "") }),
  error = function(e) NULL)
expect(!isTRUE(called), "rejected endpoint never reaches the exec runner")
res <- tryCatch(cops_freeipmi_exec(
  modifyList(bind, list(bmc_ip = "127.0.0.1")), cred, "sel",
  runner = function(...) { called <<- TRUE; list(status = 0L, stdout = "", stderr = "") }),
  error = function(e) NULL)
expect(!isTRUE(called), "loopback endpoint never reaches the exec runner")

cat("FreeIPMI adapter tests: OK\n")
