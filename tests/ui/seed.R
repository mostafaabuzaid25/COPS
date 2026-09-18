#!/usr/bin/env Rscript
# cops-ui-verify seed — builds a deterministic fixture environment and prints
#   TOKEN=<raw session token>
# Requires the harness env vars already exported by bin/cops-ui-verify
# (COPS_AUTH_DB, COPS_AUTH_MODE_FILE, COPS_COLLECTION_DIR, COPS_RACKS,
#  COPS_CONFIG_DIR, COPS_CACHE_DIR, COPS_AGENT_REGISTRY, COPS_DEV_INSTANCE=1,
#  COPS_SUPERUSERS=root).

args <- commandArgs(trailingOnly = TRUE)
base <- Sys.getenv("COPS_APP_DIR", "/opt/COPS")
setwd(base)

source("R/site.R")
source("R/utils.R")
source("R/auth.R")
source("R/auth_audit.R")
source("R/auth_storage.R")
source("R/auth_identity.R")
source("R/auth_config.R")
source("R/auth_sessions.R")
source("R/auth_access.R")
source("R/auth_password.R")
source("R/auth_rate_limit.R")
source("R/auth_mode.R")
source("R/auth_permissions.R")
source("R/auth_core.R")
source("R/job_store.R")

coll <- Sys.getenv("COPS_COLLECTION_DIR")
dir.create(file.path(coll, "merged"), recursive = TRUE, showWarnings = FALSE)
dir.create(file.path(coll, "state"), recursive = TRUE, showWarnings = FALSE)
dir.create(file.path(coll, "nodes"), recursive = TRUE, showWarnings = FALSE)
dir.create(file.path(coll, "slurm"), recursive = TRUE, showWarnings = FALSE)
dir.create(file.path(coll, "ipmi"), recursive = TRUE, showWarnings = FALSE)
dir.create(file.path(coll, "ssh"), recursive = TRUE, showWarnings = FALSE)
dir.create(Sys.getenv("COPS_CONFIG_DIR"), recursive = TRUE, showWarnings = FALSE)
dir.create(Sys.getenv("COPS_CACHE_DIR"), recursive = TRUE, showWarnings = FALSE)

# --- Fixture inventory -------------------------------------------------------
# The filler racks make the page-1 rack strip wider than the .cops-rack-view-wrap
# scroller so the no-horizontal-overflow check exercises the intended
# in-panel scroll instead of passing vacuously on a tiny fleet.
rack_rows <- c(
  "comp340,KH03,4,1,cpu,192.0.2.40,root,open",
  "comp341,KH03,5,1,cpu,192.0.2.41,root,open",
  # DRAINED fixture node — verified BMC + bound credential below, so the
  # power interlock passes and the shared confirm modal can be exercised.
  "comp342,KH03,8,1,cpu,192.0.2.42,root,open",
  # Vendor-neutral BMC coverage: an HPE iLO asset and an unknown-vendor
  # asset — generic OPEN BMC must render for both; VNC is profile-gated.
  "hpe001,KH03,6,1,cpu,192.0.2.50,root,open",
  # gen001 keeps bmc_check empty — the row must stay 'unknown' so VNC
  # resolves to the explicit credential_missing reason (no bound profile
  # → no VNC configuration; never vendor-inferred).
  "gen001,KH03,7,1,cpu,192.0.2.51,root,",
  "gpu001,KH01,10,2,gpu,,,",
  # One verified vertical PDU (explicit bay) + one unverified (blank ru ->
  # PDU_BAY_REQUIRED notice) so the rack view exercises both placements.
  "pdu-kh03-a,KH03,1.1,0,pdu,,,",
  "pdu-kh03-b,KH03,,0,pdu,,,",
  # Production regression: hpcc-pdu-KH06 has a racks row (profile=pdu) AND
  # a stale merged node entry, but no SNMP asset -> not-configured drawer.
  # hpcc-pdu-KH07 has an SNMP asset row but no snapshot -> first-poll state.
  "hpcc-pdu-KH06,KH06,1.1,1,pdu,10.0.239.27,,unknown",
  "hpcc-pdu-KH07,KH07,1.1,1,pdu,10.0.239.28,,unknown"
)
for (rk in 4:12) {
  for (d in 1:3) {
    rack_rows <- c(rack_rows,
                   sprintf("fill%02d%d,KH%02d,%d,1,cpu,,,", rk, d, rk, 10 + d * 5))
  }
}
writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  rack_rows
), Sys.getenv("COPS_RACKS"))

now_fixture <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

# --- Fixture SNMP inventory + snapshot ---------------------------------------
# The rack PDU above (pdu-kh03-a, bay 1.1) resolves through the SNMP asset
# inventory — the drawer renders live normalized metrics, phases, outlets
# and provenance from this snapshot.
writeLines(c(
  paste0("asset_id,hostname,management_ip,device_class,vendor,model,serial,",
         "firmware,snmp_profile,snmp_version,snmp_credential_ref,enabled,",
         "rack,bay"),
  "pdu-kh03-a,pdu-kh03-a,10.0.0.11,pdu,Vertiv,MPX,SN12345,1.0.4,vertiv_liebert,2c,liebert_ro,1,KH03,1.1",
  # Configured but never polled — the drawer must show awaiting_first_poll
  # and REFRESH PDU, never server fields.
  "hpcc-pdu-KH07,hpcc-pdu-KH07,10.0.239.28,pdu,Vertiv,MPX,,,vertiv_liebert,2c,liebert_ro,1,KH07,1"
), file.path(dirname(Sys.getenv("COPS_RACKS")), "snmp_assets.csv"))
# Bay bindings for the production-shaped PDUs.
writeLines(c(
  '"rack","slot","device","amps","voltage","phase","feed","label"',
  '"KH06","1","hpcc-pdu-KH06","60","240","3","","hpcc-pdu-KH06"',
  '"KH07","1","hpcc-pdu-KH07","60","240","3","","hpcc-pdu-KH07"'),
  file.path(dirname(Sys.getenv("COPS_RACKS")), "rack_pdus.csv"))
dir.create(file.path(coll, "snmp"), recursive = TRUE, showWarnings = FALSE)
mk_metric <- function(metric, value, unit, oid, quality = "good") list(
  asset_id = "pdu-kh03-a", source_type = "snmp", collector = "cops-snmp",
  metric = metric, value = value, unit = unit,
  collected_at = now_fixture, received_at = now_fixture, quality = quality,
  profile = "vertiv_liebert", vendor_oid = oid)
pdu_snap <- list(
  asset_id = "pdu-kh03-a", device_class = "pdu", source = "SNMP",
  collector = "cops-snmp", profile = "vertiv_liebert", quality = "good",
  metrics = list(
    "power.output_watts" = mk_metric("power.output_watts", 1520, "W",
      ".1.3.6.1.4.1.476.1.42.3.9.30.20.1.35.1"),
    "electrical.voltage_volts" = mk_metric("electrical.voltage_volts", 208, "V",
      ".1.3.6.1.4.1.476.1.42.3.9.30.20.1.20.1"),
    "electrical.current_amps" = mk_metric("electrical.current_amps", 7.4, "A",
      ".1.3.6.1.4.1.476.1.42.3.9.30.20.1.25.1"),
    "electrical.apparent_power_va" = mk_metric("electrical.apparent_power_va",
      1700, "VA", ".1.3.6.1.4.1.476.1.42.3.9.30.20.1.30.1"),
    "electrical.power_factor" = mk_metric("electrical.power_factor", 0.89, "",
      ".1.3.6.1.4.1.476.1.42.3.9.30.20.1.45.1"),
    "electrical.frequency_hz" = mk_metric("electrical.frequency_hz", 60, "Hz",
      ".1.3.6.1.4.1.476.1.42.3.9.30.20.1.15.1"),
    "energy.kwh" = mk_metric("energy.kwh", 1452.1, "kWh",
      ".1.3.6.1.4.1.476.1.42.3.9.30.20.1.50.1"),
    "power.capacity_used_pct" = mk_metric("power.capacity_used_pct", 61, "%",
      ".1.3.6.1.4.1.476.1.42.3.9.30.20.1.60.1"),
    "temperature.celsius" = mk_metric("temperature.celsius", 23.4, "°C",
      ".1.3.6.1.4.1.476.1.42.3.9.20.1.20.1"),
    # Deliberately absent: humidity, all health.* — the drawer must render
    # the missing families as unavailable, not fake zeros.
    "health.status" = mk_metric("health.status", "normal", "",
      ".1.3.6.1.4.1.476.1.42.3.9.10.1.10.1")),
  tables = list(
    phases = list(
      "1" = list(voltage = 208, current = 3.1, power = 640,
                 updated = now_fixture),
      "2" = list(voltage = 208, current = 4.3, power = 880,
                 updated = now_fixture)),
    outlets = list(
      "1" = list(name = "Outlet-1", state = "on", current = 1.2,
                 power = 240, updated = now_fixture))),
  events = list(list(
    asset_id = "pdu-kh03-a", severity = "warning", kind = "threshold",
    metric = "power.capacity_used_pct",
    message = "power.capacity_used_pct 61% exceeds 60%",
    source_type = "snmp", collector = "cops-snmp", at = now_fixture)),
  diagnostics = list(provider = "SNMP", version = "2c",
                     credential = "configured", latency_ms = 42,
                     last_poll = now_fixture),
  collected_at = now_fixture)
jsonlite::write_json(pdu_snap, file.path(coll, "snmp", "pdu-kh03-a.json"),
                     auto_unbox = TRUE, digits = NA)

# --- Fixture merged snapshot + generation marker -----------------------------
now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
node <- function(h, power = "on", manufacturer = "") list(
  hostname = h, node = h, rack = "KH03", ru = "4", profile = "CPU",
  cluster = "ui-test", power = power,
  # The drawer reads node$ssh$status — a bare ssh_status string would
  # partial-match node$ssh and crash the overview tab.  Production nodes
  # carry both the structured ssh object and the flat ssh_status field.
  ssh = list(state = "collected", status = "reachable", collected_at = now),
  ssh_status = "reachable", state = "collected",
  hardware = if (nzchar(manufacturer)) list(manufacturer = manufacturer) else NULL,
  collected_at = now,
  sources = list(
    ipmi = list(state = "collected", collected_at = now),
    ssh = list(state = "collected", collected_at = now),
    slurm = list(state = "collected", collected_at = now)))
gen <- "gen-ui-fixture-0001"
# comp340: Dell + verified BMC + bound credential (with VNC) -> full OOB
#          surface incl. VNC CONSOLE.
# comp341: Dell + verified BMC but NO credential -> BMC web available;
#          VNC + LANplus power/SEL/SOL show 'credential missing'.
# hpe001:  HPE vendor — proves OPEN BMC is not a Dell/iDRAC product lock.
# gen001:  no vendor metadata -> vendor 'unknown'; OPEN BMC still renders
#          but VNC must show 'credential missing' (no profile, not hidden).
nodes <- list(comp340 = node("comp340", manufacturer = "Dell Inc."),
              comp341 = node("comp341", "off", manufacturer = "Dell Inc."),
              hpe001 = node("hpe001", manufacturer = "HPE"),
              gen001 = node("gen001"))
# comp342 — DRAINED + zero jobs + fresh Slurm evidence + bound credential:
# the only fixture node that passes the power safety interlock, used to
# prove the shared confirmation modal stages OOB power correctly.
nodes[["comp342"]] <- modifyList(
  node("comp342", manufacturer = "Dell Inc."),
  list(slurm = list(status = "collected", collected_at = now,
                    source_state = "collected",
                    active_jobs = 0, safe_for_maintenance = TRUE,
                    state = "DRAINED", reason = "ui-test")))
# Stale legacy agent rows for the PDUs — the exact production condition
# that made hpcc-pdu-KH06 open the server drawer.  The infra resolver must
# still win.
nodes[["hpcc-pdu-KH06"]] <- modifyList(node("hpcc-pdu-KH06", "off"),
                                     list(profile = "PDU"))
nodes[["hpcc-pdu-KH07"]] <- modifyList(node("hpcc-pdu-KH07", "off"),
                                     list(profile = "PDU"))
snapshot <- list(nodes = nodes, generated_at = now, generation_id = gen,
                 meta = list(node_count = length(nodes), generated_at = now,
                             generation_id = gen,
                             sources = list(
                               slurm = list(status = "done", collected_at = now,
                                            generation_id = "slurm-1"),
                               ssh = list(status = "done", collected_at = now,
                                          generation_id = "ssh-1"),
                               ipmi = list(status = "done", collected_at = now,
                                           generation_id = "ipmi-1"),
                               merge = list(status = "done", collected_at = now,
                                            generation_id = "merge-1"))))
jsonlite::write_json(snapshot, file.path(coll, "merged", "all.json"),
                     auto_unbox = TRUE, digits = NA)
saveRDS(snapshot, file.path(coll, "merged", "all.rds"))
jsonlite::write_json(snapshot[c("generation_id", "generated_at", "meta")],
                     file.path(coll, "merged", "generation.json"), auto_unbox = TRUE)

# --- Fixture Jobs journal ----------------------------------------------------
seed_job <- function(id, type, target, command, status, message,
                     progress = 0, parent = "", log = "") {
  t0 <- format(Sys.time() - 300, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  t1 <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  cops_job_journal_write(list(
    id = id, job_id = id, parent_job_id = parent,
    type = type, target = target, command = command, actor = "root",
    status = status, progress = progress, message = message,
    created_at = t0, started_at = t0, updated_at = t1,
    finished_at = if (status %in% c("done", "failed", "cancelled", "timeout")) t1 else "",
    log = log))
}
seed_job("job-fetch-1", "fetch", "all", "FETCH DATA", "done",
         "Updated 533 nodes in 1.1 minutes", progress = 1,
         log = "collection complete")
seed_job("job-sel-1", "sel", "comp340", "SEL CLEAR", "failed",
         "SEL clear timed out", progress = 0.4,
         log = "ipmitool sel clear\nError: timeout")
seed_job("job-queue-1", "update", "fleet", "FLEET UPDATE", "queued",
         "Queued behind the running update", progress = 0)
seed_job("job-verify-1", "collection", "comp340", "REFRESH NODE", "verifying",
         "Verifying refreshed node state", progress = 0.9,
         log = "collector finished\nverifying merged snapshot")
seed_job("job-fleet-1", "update", "fleet", "FLEET UPDATE", "running",
         "Updating agents", progress = 0.5)
for (i in 1:3) {
  seed_job(sprintf("job-fleet-1-child%d", i), "update", sprintf("comp%03d", 340 + i),
           "AGENT UPDATE", if (i < 3) "done" else "running",
           sprintf("child %d", i), progress = if (i < 3) 1 else 0.4,
           parent = "job-fleet-1")
}

# --- Fixture edge CA + cert ---------------------------------------------------
# The install command renders --pinnedpubkey from the edge cert's SPKI,
# --cacert carrying the CA PEM (base64) so the served leaf+CA chain
# verifies on any curl, and gates direct-IP mode on its IP SANs.  The
# fixture cert carries DNS SANs only, so direct-IP deterministically
# shows the TLS-unavailable message.
ca_dir <- Sys.getenv("COPS_AGENT_CA_DIR")
dir.create(ca_dir, recursive = TRUE, showWarnings = FALSE)
system2("openssl", c("req", "-x509", "-newkey", "rsa:2048", "-nodes",
  "-days", "3650", "-keyout", shQuote(file.path(ca_dir, "ca.key")),
  "-out", shQuote(file.path(ca_dir, "ca.crt")),
  "-subj", shQuote("/CN=COPS Agent CA/O=COPS")),
  stdout = FALSE, stderr = FALSE)
system2("openssl", c("req", "-x509", "-newkey", "rsa:2048", "-nodes",
  "-days", "365", "-keyout", shQuote(file.path(ca_dir, "edge.key")),
  "-out", shQuote(file.path(ca_dir, "edge.crt")),
  "-subj", "/CN=cops-mgmt",
  "-addext", "subjectAltName=DNS:cops-mgmt,DNS:cops-mgmt.local"),
  stdout = FALSE, stderr = FALSE)

# --- Fixture BMC credential store -------------------------------------------
# Runtime-only shape: node_credentials binds the asset name to a profile id;
# the profile carries the fake test secret.  This is a fixture value — the
# production store lives at the site bmc_creds_file (root-only, 0600).
bmc_creds <- Sys.getenv("COPS_BMC_CREDS_FILE")
if (nzchar(bmc_creds)) {
  jsonlite::write_json(list(
    profiles = list(list(id = "dell_idrac", username = "fixture_oob",
                         password = "fixture-bmc-pass-do-not-use",
                         vnc = list(enabled = TRUE, port = 5901L,
                                    password = "fixture-vnc-pass-do-not-use"))),
    node_credentials = list(comp340 = "dell_idrac", comp342 = "dell_idrac")),
    bmc_creds, auto_unbox = TRUE)
  Sys.chmod(bmc_creds, mode = "0600")
}

# --- Optional: incomplete setup state ----------------------------------------
# With COPS_SEED_SETUP=1 (bin/cops-ui-verify --setup) the fixture marks the
# deployment incomplete so the app renders the setup wizard instead of the
# login page.  cops_setup_reopen writes only the token SHA-256 and returns
# the one-time token — the driver enters it through the wizard UI.
setup_token <- ""
if (identical(Sys.getenv("COPS_SEED_SETUP"), "1")) {
  source("R/setup_state.R")
  setup_token <- cops_setup_reopen("ui-seed")
}

# --- Auth: real session for the harness user --------------------------------
# Explicit NORMAL mode — production fails closed on a missing control file;
# the harness writes one into its isolated tree instead of an env bypass.
mode_file <- Sys.getenv("COPS_AUTH_MODE_FILE")
if (nzchar(mode_file)) {
  dir.create(dirname(mode_file), recursive = TRUE, showWarnings = FALSE)
  writeLines('{"version":1,"mode":"NORMAL"}', mode_file)
}

cops_auth_init_db()
cops_user_allow("root", actor = "ui-seed", reason = "ui verification")
con <- cops_auth_db()
now_s <- cops_ts()
DBI::dbExecute(con, paste(
  "INSERT INTO password_credentials",
  "(username, password_hash, status, created_at, updated_at, password_changed_at)",
  "VALUES (:u, :p, 'ACTIVE', :t, :t, :t)"
), list(u = "root", p = cops_password_hash("UiVerify!23456"), t = now_s))
cops_auth_db_close(con)
tok <- cops_session_create("root", source_ip = "127.0.0.1", user_agent = "cops-ui-verify")
cat("TOKEN=", tok, "\n", sep = "")
if (nzchar(setup_token)) cat("SETUP_TOKEN=", setup_token, "\n", sep = "")
