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
if (!identical(Sys.getenv("COPS_DEV_INSTANCE"), "1"))
  stop("UI fixture seed requires COPS_DEV_INSTANCE=1")
source("R/startup_guard.R")
cops_fixture_guard(app_dir = base)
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
# Engine fixtures: the jobs engine layer is needed to seed claimable-type
# rows (job_type set) — the detail panel gates cancel/retry on it.
source("R/identity/identity_registry.R")
source("R/profile_registry.R")
source("R/rack_config.R")
source("R/inventory_validator.R")
# CSV layer first: the live-sync mutate/export path calls
# cops_racks_csv_export() + cops_csv_sync_process() from it.
source("R/inventory_csv.R")
source("R/inventory_live_sync.R")
source("R/jobs/engine.R")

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
  "node340,KH03,4,1,cpu,192.0.2.40,root,open",
  "node341,KH03,5,1,cpu,192.0.2.41,root,open",
  # DRAINED fixture node — verified BMC + bound credential below, so the
  # power interlock passes and the shared confirm modal can be exercised.
  "node342,KH03,8,1,cpu,192.0.2.42,root,open",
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
  "hpcc-pdu-KH07,KH07,1.1,1,pdu,10.0.239.28,,unknown",
  # R26 alias case: the INVENTORY name is node345 but the snapshot/registry
  # canonical form is node345t — the compNNN<->comptNNN divergence the live
  # fleet carries.  Resolution must ride the registry alias, never a name
  # transform; the node's draw lands in KH05 and it is NOT unplaced.
  "node345,KH05,30,1,cpu,,,"
)
for (rk in 4:12) {
  for (d in 1:3) {
    rack_rows <- c(rack_rows,
                   sprintf("fill%02d%d,KH%02d,%d,1,cpu,,,", rk, d, rk, 10 + d * 5))
  }
}
# Optional scaled filler fleet (COPS_SEED_NODES=N): N additional nodes spread
# 40-per-rack over FS## racks so perf runs can exercise production-scale
# snapshot parsing, rack rendering and issue tables.  The matching snapshot
# nodes are appended after node() is defined below.
seed_n <- suppressWarnings(as.integer(Sys.getenv("COPS_SEED_NODES", "0")))
if (!is.finite(seed_n)) seed_n <- 0L
scale_racks <- if (seed_n > 0L) sprintf("FS%02d", seq_len(ceiling(seed_n / 40))) else character(0)
for (i in seq_len(seed_n)) {
  rk <- scale_racks[((i - 1L) %/% 40L) + 1L]
  ru <- ((i - 1L) %% 40L) + 1L
  rack_rows <- c(rack_rows, sprintf("scale%04d,%s,%d,1,cpu,,,", i, rk, ru))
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
# Bay bindings for the production-shaped PDUs.  KH03 owns the verified
# rail: the placement model is integer-RU only, so the explicit bay lives
# here in rack_pdus.csv (source="configured") rather than in
# rack_placements.
writeLines(c(
  '"rack","slot","device","amps","voltage","phase","feed","label"',
  '"KH03","1","pdu-kh03-a","30","208","1","","pdu-kh03-a"',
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
# power_w feeds BOTH the chassis envelope (bmc$power_w — what the rack
# aggregate and /api/v1/racks read) and the modes$power wrapper the slot
# overview/draw mode renders.  NULL -> explicit not_collected envelope:
# missing telemetry is never a fake zero.
node <- function(h, power = "on", manufacturer = "", power_w = NULL,
                 rack = "KH03", ru = "4") {
  power_env <- if (is.null(power_w)) {
    list(value = NULL, status = "not_collected", unit = "W",
         source = "ipmi_sdr", collected_at = now)
  } else {
    list(value = power_w, status = "ok", unit = "W",
         label = sprintf("%g W", power_w), source = "ipmi_sdr",
         collected_at = now)
  }
  list(
    hostname = h, node = h, rack = rack, ru = ru, profile = "CPU",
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
      slurm = list(state = "collected", collected_at = now)),
    bmc = list(status = "ok", power_state = power, power_w = power_env,
               collected_at = now),
    modes = list(
      power = power_env,
      power_state = list(value = NULL, status = "ok", label = power,
                         source = "ipmi", collected_at = now)))
}
gen <- "gen-ui-fixture-0001"
# node340: Dell + verified BMC + bound credential (with VNC) -> full OOB
#          surface incl. VNC CONSOLE.
# node341: Dell + verified BMC but NO credential -> BMC web available;
#          VNC + LANplus power/SEL/SOL show 'credential missing'.
# hpe001:  HPE vendor — proves OPEN BMC is not a Dell/iDRAC product lock.
# gen001:  no vendor metadata -> vendor 'unknown'; OPEN BMC still renders
#          but VNC must show 'credential missing' (no profile, not hidden).
# Rack-power fixture (R25): KH03's five servers draw 250+300+180+220 = 950 W
# over 4 reporting nodes — node341 is OFF with no collected reading, so the
# header shows "0.95 kW" with 4/5 coverage, never "0.95 kW" over a wrong
# denominator and never a fake zero.
nodes <- list(node340 = node("node340", manufacturer = "Dell Inc.",
                             power_w = 250),
              node341 = node("node341", "off", manufacturer = "Dell Inc."),
              hpe001 = node("hpe001", manufacturer = "HPE", power_w = 300),
              gen001 = node("gen001", power_w = 220),
              # Snapshot key uses the canonical node345t form while racks.csv
              # says node345 — the registry alias bridges them (seeded below).
              node345t = node("node345t", manufacturer = "Dell Inc.",
                              power_w = 310, rack = "KH05", ru = "30"))
# node342 — DRAINED + zero jobs + fresh Slurm evidence + bound credential:
# the only fixture node that passes the power safety interlock, used to
# prove the shared confirmation modal stages OOB power correctly.
nodes[["node342"]] <- modifyList(
  node("node342", manufacturer = "Dell Inc.", power_w = 180),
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
# Source-backed synthetic interface evidence for the network read model.
# Without inventory$nics the topology fixture contains zero subnets and
# cannot exercise network-tree expansion, interface units or route fields.
network_hosts <- intersect(c("node340", "node341", "hpe001", "gen001"), names(nodes))
for (i in seq_along(network_hosts)) {
  host <- network_hosts[i]
  nd <- nodes[[host]]
  nd$inventory <- nd$inventory %||% list()
  nd$inventory$nics <- list(
    list(name = "eno1", state = "up", link_type = "ether",
      ipv4 = c(sprintf("192.168.210.%d/24", i)), ipv6 = character(0),
      gateway = "192.168.210.254", is_uplink = TRUE, speed = 10000,
      mtu = 1500, mac = sprintf("02:00:00:00:00:%02x", i),
      driver = "fixture-ethernet", duplex = "full", link_detected = TRUE,
      source = "agent"),
    list(name = "ib0", state = "up", link_type = "infiniband",
      ipv4 = c(sprintf("192.0.2.%d/24", i)), ipv6 = character(0),
      is_uplink = FALSE, speed = 100000, mtu = 2044, source = "agent"))
  nd$ssh <- modifyList(nd$ssh %||% list(),
    list(state = "collected", status = "reachable", collected_at = now))
  nd$sources$ssh <- list(state = "collected", collected_at = now)
  nodes[[host]] <- nd
}
# Scaled filler nodes for COPS_SEED_NODES — every other node carries one SEL
# event (~N/2 issue rows) so the Hardware Issues table reaches production-like
# row counts.  Nodes join a real seeded "scale" cluster with Slurm state and
# jobs so the Clusters workspace exercises production-scale aggregation.
if (seed_n > 0L) {
  jsonlite::write_json(list(
    clusters = list(
      list(name = "ui-test", public_name = "ui-test", head_node = "node340",
           scheduler = "slurm", enabled = TRUE, color = "#A6C8FF"),
      list(name = "scale", public_name = "scale", head_node = "scale0001",
           scheduler = "slurm", enabled = TRUE, color = "#FFD19A"))),
    Sys.getenv("COPS_CLUSTERS_CONFIG"), auto_unbox = TRUE, pretty = TRUE)
}
for (i in seq_len(seed_n)) {
  h <- sprintf("scale%04d", i)
  rk <- scale_racks[((i - 1L) %/% 40L) + 1L]
  ru <- ((i - 1L) %% 40L) + 1L
  nd <- node(h, manufacturer = "Dell Inc.", power_w = 200 + (i %% 150L),
             rack = rk, ru = as.character(ru))
  nd$cluster <- "scale"
  st <- if (i %% 7L == 0L) "drain" else if (i %% 5L == 0L) "alloc" else "idle"
  nd$slurm <- list(
    state = toupper(st), state_base = toupper(st),
    state_flags = if (st == "drain") list("DRAIN") else list(),
    reason = if (st == "drain") "ui-test maintenance" else "",
    cpu_total = 64L, cpu_allocated = if (st == "alloc") 48L else 0L,
    memory_total_mb = 262144L,
    memory_allocated_mb = if (st == "alloc") 131072L else 0L,
    gpu_total = 0L, gpu_allocated = 0L,
    partitions = list("cpu", "batch"),
    active_jobs = if (st == "alloc") 2L else 0L,
    status = "collected", collected_at = now)
  if (st == "alloc") {
    nd$jobs <- list(
      list(job_id = sprintf("J%06d", i), user = sprintf("user%02d", i %% 20L),
           account = "research", name = "scale-job", state = "RUNNING",
           runtime = "0:42:00", time_limit = "12:00:00", time_left = "11:18:00",
           cpus = 32L, partition = "cpu", gres = "—"))
  }
  if (i %% 2L == 0L) {
    nd$sel <- list(status = "ok", collected_at = now, events = list(
      list(severity = if (i %% 6L == 0L) "critical" else "warning",
           timestamp = now, sensor = sprintf("Sensor-%02d", i %% 40L),
           description = sprintf("fixture scale event %d", i))))
  }
  nodes[[h]] <- nd
}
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
  # One seed clock keeps cursor ordering deterministic across runs; using
  # Sys.time() per row makes a second boundary reshuffle the first page.
  seeded_at <- as.POSIXct(now_fixture, format = "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  t0 <- format(seeded_at - 300, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  t1 <- now_fixture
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
seed_job("job-sel-1", "sel", "node340", "SEL CLEAR", "failed",
         "SEL clear timed out", progress = 0.4,
         log = "ipmitool sel clear\nError: timeout")
seed_job("job-queue-1", "update", "fleet", "FLEET UPDATE", "queued",
         "Queued behind the running update", progress = 0)
seed_job("job-verify-1", "collection", "node340", "REFRESH NODE", "verifying",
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

# --- Fixture agent registry ---------------------------------------------------
# P3 pagination fixtures: a real registry with racked agents, not-placed
# live agents, a retired row, an enrollment-pending row, and enough
# volume to exercise keyset pages (limit 25 -> page 2+).
source("R/identity/identity_registry.R")
reg_con <- cops_registry_db()
cops_registry_init(reg_con)
seed_asset <- function(asset_id, agent_id = "", host = "", status = "healthy",
                       last_seen = now_fixture, profile = "cpu",
                       desired_profile = "", profile_mode = "auto",
                       detected_profile = "", cluster = "ui-test",
                       inventory_state = "", identity_state = "clear",
                       in_inventory = 0L, inventory_present = 0L,
                       rack = "", ru = "", height = "",
                       bmc_ip = "", agent_bmc_ip = "",
                       lifecycle_state = "active",
                       agent_version = "1.1.0.dev23",
                       installed_version = "1.1.0.dev23",
                       desired_version = "", update_channel = "production",
                       update_policy = "manual", last_update_result = "",
                       cert_days = 120) {
  exp <- if (is.finite(cert_days))
    format(Sys.time() + cert_days * 86400, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
    else ""
  DBI::dbExecute(reg_con, paste0(
    "INSERT OR REPLACE INTO assets (asset_id, agent_id, ",
    "canonical_hostname, os_hostname, fqdn, ssh_host, cluster, ",
    "slurm_name, profile, profile_mode, desired_profile, ",
    "detected_profile, agent_version, status, last_seen, ",
    "desired_version, installed_version, update_channel, ",
    "update_policy, last_update_result, rack, ru, height, bmc_ip, ",
    "agent_bmc_ip, lifecycle_state, in_inventory, inventory_present, ",
    "inventory_state, identity_state, certificate_expiry, ",
    "certificate_serial, created_at, updated_at) ",
    "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,",
    "?,?,?,?,?,?,?,?)"), params = list(
    asset_id, agent_id, host, host, paste0(host, ".ui.test"), host,
    cluster, host, profile, profile_mode, desired_profile,
    detected_profile, agent_version, status, last_seen,
    desired_version, installed_version, update_channel, update_policy,
    last_update_result, rack, ru, height, bmc_ip, agent_bmc_ip,
    lifecycle_state, in_inventory, inventory_present, inventory_state,
    identity_state, exp, paste0("SER-", asset_id), now_fixture,
    now_fixture))
}
now_s <- Sys.time()
ago <- function(s) format(now_s - s, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
# Racked live agents bound to real racks.csv rows (node340/341/342 +
# hpe001 + gen001 exist in the fixture CSV with bmc_ip configured).
seed_asset("as-node340", "agent-node340", "node340", status = "healthy",
           last_seen = ago(60),
           in_inventory = 1L, inventory_present = 1L,
           rack = "KH03", ru = "4", height = "1",
           bmc_ip = "192.0.2.40", agent_bmc_ip = "192.0.2.40",
           detected_profile = "cpu")
seed_asset("as-node341", "agent-node341", "node341", status = "healthy",
           last_seen = ago(120),
           in_inventory = 1L, inventory_present = 1L,
           rack = "KH03", ru = "5", height = "1",
           bmc_ip = "192.0.2.41", agent_bmc_ip = "192.0.2.41",
           detected_profile = "cpu", desired_version = "latest")
seed_asset("as-node342", "agent-node342", "node342", status = "healthy",
           last_seen = ago(90),
           in_inventory = 1L, inventory_present = 1L,
           rack = "KH03", ru = "8", height = "1",
           bmc_ip = "192.0.2.42", agent_bmc_ip = "192.0.2.42",
           detected_profile = "cpu", update_channel = "production",
           update_policy = "manual")
seed_asset("as-hpe001", "agent-hpe001", "hpe001", status = "healthy",
           last_seen = ago(45),
           in_inventory = 1L, inventory_present = 1L,
           rack = "KH03", ru = "6", height = "1",
           bmc_ip = "192.0.2.50", agent_bmc_ip = "192.0.2.50",
           detected_profile = "cpu")
# node345t: the canonical asset whose inventory row says node345 — the
# registry alias is the ONLY bridge, matching the live compNNN/comptNNN
# name-form divergence.  No naming-rule fallback exists by design.
seed_asset("as-node345t", "agent-node345t", "node345t", status = "healthy",
           last_seen = ago(75),
           in_inventory = 1L, inventory_present = 1L,
           rack = "KH05", ru = "30", height = "1",
           detected_profile = "cpu")
cops_registry_add_alias("as-node345t", "node345", "fixture", "authoritative",
                        reg_con)
cops_registry_add_alias("as-node345t", "node345t", "fixture", "authoritative",
                        reg_con)
# The authored "node345" row binds this asset through the alias and the
# mutation funnel RENAMES the asset to the authored name — but the funnel
# treats server hostnames as agent-owned and only renames infra assets.
# The fixture's canonical name divergence (authored node345 vs OS-reported
# node345t) is exactly the "unreconciled operator spelling" case, so the
# asset is seeded as asset_kind='infra': the live agent_id keeps it in
# the agents table while the funnel can reconcile the authored spelling.
DBI::dbExecute(reg_con,
  "UPDATE assets SET asset_kind = 'infra' WHERE asset_id = 'as-node345t'")
# Stale-derivative regression (cops-placement-truth): a stale
# inventory_state flag on an asset whose node341 inventory row carries
# valid rack+RU must NOT list as Not placed — placement truth outranks
# the retired derivative column.
seed_asset("as-node341", "agent-node341", "node341", status = "healthy",
           last_seen = ago(65), inventory_state = "unracked",
           detected_profile = "cpu", agent_bmc_ip = "192.0.2.41")
# Not-placed live agents — enough rows that limit=25 produces >= 2 pages.
for (i in seq_len(40)) {
  h <- sprintf("unr%03d", i)
  seed_asset(sprintf("as-%s", h), sprintf("agent-%s", h), h,
             status = "healthy", last_seen = ago(30 + i * 20),
             detected_profile = if (i %% 3 == 0) "gpu" else "cpu",
             profile = if (i %% 3 == 0) "gpu" else "cpu",
             agent_bmc_ip = sprintf("198.51.100.%d", i))
}
# A locked-profile not-placed agent (desired != detected).
seed_asset("as-unr900", "agent-unr900", "unr900", status = "healthy",
           last_seen = ago(50),
           detected_profile = "gpu", profile = "gpu",
           desired_profile = "gpu", profile_mode = "locked",
           agent_bmc_ip = "198.51.100.200")
# Extra not-placed agents (the old "identity conflict" pair — conflict
# state does not exist; they are ordinary unplaced agents now).
seed_asset("as-conflict1", "agent-conflict1", "conflict-a",
           status = "healthy", last_seen = ago(30),
           detected_profile = "cpu", agent_bmc_ip = "198.51.100.210")
seed_asset("as-conflict2", "agent-conflict2", "conflict-b",
           status = "healthy", last_seen = ago(40),
           detected_profile = "cpu", agent_bmc_ip = "198.51.100.211")
# Lifecycle variety for the Agents table filters.
seed_asset("as-stale01", "agent-stale01", "stale01", status = "healthy",
           last_seen = ago(1500),
           detected_profile = "cpu", agent_bmc_ip = "198.51.100.60")
seed_asset("as-offline01", "agent-offline01", "offline01",
           status = "healthy", last_seen = ago(20000),
           detected_profile = "cpu", agent_bmc_ip = "198.51.100.61")
seed_asset("as-upd01", "agent-upd01", "upd01", status = "healthy",
           last_seen = ago(30),
           detected_profile = "cpu", agent_bmc_ip = "198.51.100.62",
           last_update_result = "INSTALLING")
seed_asset("as-updfail01", "agent-updfail01", "updfail01",
           status = "healthy", last_seen = ago(80),
           detected_profile = "cpu",
           agent_bmc_ip = "198.51.100.63", last_update_result = "FAILED")
seed_asset("as-pending01", "", "pending01", status = "enrollment_pending",
           last_seen = "")
seed_asset("as-retired01", "agent-retired01", "retired01",
           status = "retired", last_seen = ago(50000),
           lifecycle_state = "retired",
           agent_bmc_ip = "198.51.100.70")
seed_asset("as-certexp01", "agent-certexp01", "certexp01",
           status = "healthy", last_seen = ago(70),
           detected_profile = "cpu",
           agent_bmc_ip = "198.51.100.71", cert_days = 10)

# Agent Updates workspace fixture: two wheels in the fixture package index
# (COPS_AGENT_REPO_DIR points inside $WORK) with two registered production
# releases, so the eligibility preview can show real exclusions against
# the fleet.
repo_dir <- file.path(Sys.getenv("COPS_AGENT_REPO_DIR"),
                      "pypi", "packages")
dir.create(repo_dir, recursive = TRUE, showWarnings = FALSE)
file.create(file.path(repo_dir, "cops_agent-1.2.0-py3-none-any.whl"))
file.create(file.path(repo_dir, "cops_agent-1.2.1-py3-none-any.whl"))
DBI::dbExecute(reg_con, paste0(
  "INSERT OR REPLACE INTO releases ",
  "(version, channel, notes, state, registered_by, registered_at) ",
  "VALUES (?,?,?,?,?,?)"),
  params = list("1.2.0", "production", "ui fixture", "AVAILABLE",
                "seed", now_fixture))
DBI::dbExecute(reg_con, paste0(
  "INSERT OR REPLACE INTO releases ",
  "(version, channel, notes, state, registered_by, registered_at) ",
  "VALUES (?,?,?,?,?,?)"),
  params = list("1.2.1", "production", "ui fixture", "AVAILABLE",
                "seed", now_fixture))
seed_asset("as-notify01", "agent-notify01", "notify01", status = "healthy",
           last_seen = ago(40), detected_profile = "cpu",
           update_channel = "production", update_policy = "manual",
           agent_bmc_ip = "198.51.100.72")
seed_asset("as-auto01", "agent-auto01", "auto01", status = "healthy",
           last_seen = ago(35), detected_profile = "cpu",
           update_channel = "production", update_policy = "manual",
           agent_bmc_ip = "198.51.100.73")
cops_registry_close(reg_con)

# Live-truth maintenance pass — the same pass the app's maintenance tick
# runs: refresh the inventory_rows projection and drain any pending
# csv_sync_events exports.  At this point the outbox is empty, so this is
# a no-op settle; the authoritative seed mutation below does the real work.
tryCatch(cops_inventory_live_sync(Sys.getenv("COPS_RACKS")),
         error = function(e) NULL)

# --- Extra Jobs pages ---------------------------------------------------------
# Enough rows that the default limit=50 shows page 2; one active parent
# keeps the poll-refresh path busy, and its children exercise the lazy
# detail expansion.
for (i in seq_len(70)) {
  seed_job(sprintf("job-hist-%03d", i), "collection",
           sprintf("comp%03d", 100 + (i %% 40)),
           if (i %% 4 == 0) "FETCH DATA" else "REFRESH NODE",
           if (i %% 9 == 0) "failed" else "done",
           sprintf("history row %d", i), progress = 1)
}
# A second fleet parent keeps job-fleet-1 at exactly 3 children (the
# existing driver asserts "Children (3)") while still proving the lazy
# children payload is not capped at the original fixture size.
seed_job("job-fleet-2", "update", "fleet", "FLEET UPDATE", "done",
         "Second fleet wave", progress = 1)
for (i in 4:12) {
  seed_job(sprintf("job-fleet-2-child%d", i), "update",
           sprintf("unr%03d", i), "AGENT UPDATE", "done",
           sprintf("child %d", i), progress = 1, parent = "job-fleet-2")
}

# --- Fixture engine jobs -----------------------------------------------------
# Claimable-type rows exercise the detail panel's engine controls (Cancel on
# non-terminal cancellable types, Retry on terminal rows) and the live event
# stream wiring.  No worker ever runs in the fixture, so states are stable.
seed_engine_job <- function(id, job_type, state, stage, progress = 0,
                            target = "all", command = "", message = "",
                            type = "engine") {
  con <- cops_job_db()
  on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  DBI::dbExecute(con, "BEGIN IMMEDIATE")
  ok <- tryCatch({
    cops_engine_job_insert(con, list(
      id = id, job_type = job_type, type = type, target = target,
      command = command, actor = "root", message = message))
    upd <- list(state = state, stage = stage, progress = progress,
                status = cops_job_engine_status(state),
                message = message)
    if (state %in% c("running", "waiting", "cancelling") ||
        state %in% COPS_JOB_TERMINAL_STATES)
      upd$started_at <- cops_job_now()
    if (state %in% COPS_JOB_TERMINAL_STATES)
      upd$finished_at <- cops_job_now()
    cops_engine_job_update(con, id, upd)
    TRUE
  }, error = function(e) { DBI::dbExecute(con, "ROLLBACK"); stop(e) })
  DBI::dbExecute(con, "COMMIT")
  invisible(ok)
}
seed_engine_job("job-eng-queued", "collection.full", "queued", "QUEUED",
                target = "all", command = "FETCH DATA", type = "collection",
                message = "Queued — waiting for a worker slot")
seed_engine_job("job-eng-run", "profile.batch", "running", "RUNNING",
                progress = 0.4, target = "12 assets", type = "profile",
                command = "SET PROFILE gpu",
                message = "Dispatching profile jobs (4/12)")
seed_engine_job("job-eng-failed", "profile.batch", "failed", "FAILED",
                progress = 0.7, target = "8 assets", type = "profile",
                command = "SET PROFILE cpu",
                message = "edge unreachable mid-dispatch")
for (i in 1:3) {
  cops_job_event("job-eng-run", "progress", "RUNNING",
                 sprintf("chunk %d committed", i),
                 payload = list(done = i * 4L, total = 12L))
}
cops_job_event("job-eng-failed", "error", "FAILED",
               "edge unreachable mid-sweep",
               payload = list(code = "edge_unreachable"))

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
    node_credentials = list(node340 = "dell_idrac", node342 = "dell_idrac")),
    bmc_creds, auto_unbox = TRUE)
  Sys.chmod(bmc_creds, mode = "0600")
}

# --- Workload monitoring fixtures ---------------------------------------------
# Two protected login nodes: login01 fresh/live, login02 stale.  Users,
# processes (incl. an ollama ai_candidate and a 250% CPU process), and
# findings (firing / acknowledged / resolved) drive the workloads-basic
# scenario in verify.js.
source("R/pagination.R")
source("R/workload_store.R")
# Wider poll interval so the seeded fresh sample is still LIVE when the
# driver reaches the tab minutes later; login02 stays STALE at 3 h old.
writeLines(c(
  "enabled: yes", "poll_interval_s: 1800",
  "scope:", "  protected_profiles: [cluster-login]"),
  Sys.getenv("COPS_WORKLOAD_POLICIES_CONFIG"))
wl_fresh <- ago(30)
wl_stale <- ago(10800)
# login01/login02 are registered agents on the cluster-login profile so the
# evaluator scope + node pickers resolve them.  The main registry
# connection is already closed at this point — open a scoped one.
wl_reg <- cops_registry_db(); cops_registry_init(wl_reg)
reg_con <- wl_reg
seed_asset("as-login01", "agent-login01", "login01", status = "healthy",
           last_seen = ago(60), profile = "cluster-login",
           detected_profile = "cluster-login")
seed_asset("as-login02", "agent-login02", "login02", status = "healthy",
           last_seen = ago(7200), profile = "cluster-login",
           detected_profile = "cluster-login")
cops_registry_close(wl_reg)

# --- Fixture placements through the production mutation funnel ---------------
# v15+: rack_placements is the only placement truth; racks.csv is a
# controlled 4-column export, not authoritative storage.  The authored CSV
# above is applied through cops_inventory_mutate() — the same funnel the
# operator edit path uses — so every authored row binds an asset (BMC key,
# hostname, or the node345->node345t alias), placements land in
# rack_placements, inventory_rows is refreshed, and the controlled export
# is re-written through the durable csv_sync_events outbox.  Agents seeded
# without a row (unr*, login*, stale01, ...) hit the funnel's removals pass
# and land as discovered — the live "unplaced agent" state — while the
# parked retired01 asset stays retired.
racks_path <- Sys.getenv("COPS_RACKS")
seed_result <- cops_inventory_mutate(
  racks_path,
  function(pub) {
    m <- cops_inventory_csv_read(racks_path)
    # Vertical-PDU bay cells (1.1-1.4) are zero-U claims the integer-RU
    # placement model cannot express — as.integer("1.1") would quarantine
    # them as bogus U1 placements.  rack_pdus.csv owns the bay binding,
    # so mirror the v15 migration's pdu_bay action: bind the asset,
    # place nothing.
    m$ru[grepl("^[0-9]+\\.[1-9][0-9]*$", m$ru)] <- ""
    # Register physical rack heights explicitly so empty capacity is
    # tested — the add-rack path registers a rack through the same
    # blank-hostname placeholder row (blank hostname + rack -> racks row).
    for (rack in unique(m$rack[nzchar(m$rack)])) {
      ph <- setNames(as.list(rep("", ncol(m))), names(m))
      ph$rack <- rack; ph$ru <- "42"; ph$height <- "42"
      m <- rbind(m, as.data.frame(ph, stringsAsFactors = FALSE))
    }
    m
  },
  actor = "fixture", op = "seed", create_infra = TRUE)
stopifnot(isTRUE(seed_result$ok))

# Post-seed verification — the fixture proves its own contract before the
# driver connects: authored rows produce real rack_placements, registered
# racks carry their heights, no zero-U PDU ever acquires an integer-RU
# placement, unplaced live agents land discovered with a blank placement
# in the read model, and the operator BMC assignment survives the funnel.
seed_con <- cops_registry_db()
cops_inventory_rows_refresh(con = seed_con)
stopifnot(
  DBI::dbGetQuery(seed_con,
    "SELECT COUNT(*) n FROM rack_placements")$n > 0L,
  DBI::dbGetQuery(seed_con, "SELECT COUNT(*) n FROM racks")$n >= 10L,
  DBI::dbGetQuery(seed_con, paste(
    "SELECT COUNT(*) n FROM rack_placements p JOIN assets a USING(asset_id)",
    "WHERE a.profile = 'pdu'"))$n == 0L)
tryCatch({
  for (host in c("unr001", "unr002", "unr003")) {
    asset <- DBI::dbGetQuery(seed_con,
      "SELECT asset_id FROM assets WHERE canonical_hostname = ?",
      params = list(host))
    stopifnot(nrow(asset) == 1L,
      !cops_asset_is_racked(asset$asset_id[1], con = seed_con))
    row <- DBI::dbGetQuery(seed_con,
      "SELECT rack, ru FROM inventory_rows WHERE asset_id = ?",
      params = list(asset$asset_id[1]))
    stopifnot(nrow(row) == 1L, identical(row$rack[1], ""),
      identical(row$ru[1], ""))
  }
  placed <- cops_asset_placement("as-node340", con = seed_con)
  stopifnot(identical(placed$rack, "KH03"), as.integer(placed$ru) == 4L)
  bmc <- DBI::dbGetQuery(seed_con, paste(
    "SELECT COALESCE(NULLIF(bmc_ip_assigned,''),NULLIF(agent_bmc_ip,''),",
    "NULLIF(bmc_ip,''),'') bmc FROM assets WHERE asset_id = 'as-node340'"))
  stopifnot(nrow(bmc) == 1L, identical(bmc$bmc[1], "192.0.2.40"))
}, finally = cops_registry_close(seed_con))

wl_con <- DBI::dbConnect(RSQLite::SQLite(), Sys.getenv("COPS_WORKLOAD_DB"))
cops_workload_init_db(wl_con)
DBI::dbExecute(wl_con, paste0(
  "INSERT INTO workload_samples (node, collected_at, ok, error_code, ",
  "load1, ncpu, memory_used_pct, session_count, user_count) ",
  "VALUES ('login01','", wl_fresh, "',1,'',3.2,32,62.5,4,2)"))
sid1 <- DBI::dbGetQuery(wl_con, "SELECT MAX(sample_id) s FROM workload_samples")$s
DBI::dbExecute(wl_con, paste0(
  "INSERT INTO workload_samples (node, collected_at, ok, error_code, ",
  "load1, ncpu, memory_used_pct, session_count, user_count) ",
  "VALUES ('login02','", wl_stale, "',1,'',0.4,16,31.0,1,1)"))
sid2 <- DBI::dbGetQuery(wl_con, "SELECT MAX(sample_id) s FROM workload_samples")$s
wl_users <- data.frame(
  sample_id = c(sid1, sid1, sid2), node = c("login01", "login01", "login02"),
  collected_at = c(wl_fresh, wl_fresh, wl_stale),
  user = c("alice", "bob", "carol"), uid = c(1005, 1006, 1007),
  processes = c(3, 1, 1), cpu_pct = c(250, 30, 12),
  rss_bytes = c(9 * 1024^3, 2 * 1024^3, 1 * 1024^3),
  sessions = c(3, 1, 1), stringsAsFactors = FALSE)
DBI::dbWriteTable(wl_con, "workload_users", wl_users, append = TRUE)
wl_procs <- data.frame(
  sample_id = c(sid1, sid1, sid1, sid2), node = c("login01", "login01",
    "login01", "login02"),
  collected_at = c(wl_fresh, wl_fresh, wl_fresh, wl_stale),
  user = c("alice", "bob", "root", "carol"), uid = c(1005, 1006, 0, 1007),
  pid = c(4242, 5001, 812, 9101), ppid = c(1, 1, 1, 1),
  comm = c("ollama", "python3", "sshd", "bash"),
  cpu_pct = c(250, 30, 0.1, 4), rss_bytes = c(8 * 1024^3, 2 * 1024^3,
    5e6, 2e8),
  elapsed_s = c(3600, 1200, 86400, 600),
  classification = c("ai_candidate", "compute", "system", "interactive"),
  confidence = c("high", "", "", ""), stringsAsFactors = FALSE)
DBI::dbWriteTable(wl_con, "workload_processes", wl_procs, append = TRUE)
wl_find <- function(fid, policy, ptype, state, node, user, uid, pid, comm,
                    sev, first, last, dry = 0L) {
  ev <- jsonlite::toJSON(list(
    user = user, uid = uid, pid = pid, comm = comm, measured = 250,
    threshold = 150, duration_s = 1800, label = "CPU usage",
    confidence = ""), auto_unbox = TRUE)
  DBI::dbExecute(wl_con, paste0(
    "INSERT INTO workload_findings (finding_id, policy_id, policy_type, ",
    "node, user, uid, pid, comm, state, severity, first_seen, last_seen, ",
    "occurrences, evidence_json, fingerprint, event_id, dry_run) ",
    "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,1,?,?,?,?)"),
    params = list(fid, policy, ptype, node, user, uid, pid, comm, state,
                  sev, first, last, as.character(ev),
                  paste0("fp-", fid), "", dry))
}
wl_find("wf-firing-1", "login_cpu", "cpu", "firing", "login01",
        "alice", 1005, 4242, "ollama", "HIGH", ago(1800), wl_fresh)
wl_find("wf-ack-1", "login_memory", "memory", "acknowledged", "login01",
        "alice", 1005, 4242, "ollama", "HIGH", ago(3600), wl_fresh)
wl_find("wf-res-1", "login_cpu", "cpu", "resolved", "login02",
        "carol", 1007, 9101, "bash", "WARNING", ago(10800), wl_stale)
DBI::dbDisconnect(wl_con)

# login page.  cops_setup_reopen writes only the token SHA-256 and returns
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
  # Pin the credential provider too: with no provider file the app falls back
  # to auth.mode in config/auth.yml (cas), and the CAS login page keeps the
  # local password form collapsed inside <details> — the drivers below sign
  # in through the local form, so the fixture must declare it explicitly.
  provider_file <- cops_auth_provider_file()
  dir.create(dirname(provider_file), recursive = TRUE, showWarnings = FALSE)
  writeLines('{"provider":"local"}', provider_file)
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
