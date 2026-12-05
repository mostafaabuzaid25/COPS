#!/usr/bin/env Rscript

repo <- getwd()
tmp <- tempfile("cops-collection-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_RACKS = file.path(tmp, "racks.csv"),
           COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_BMC_CREDS = "/etc/cops-hpc/bmc_creds.json",
           COPS_BMC_MAP_FILE = file.path(tmp, "bmc_map.txt"),
           COPS_CLUSTERS_CONFIG = file.path(tmp, "clusters.json"),
           COPS_BASE = repo)
writeLines(c("gpu075:192.168.180.84", "comp293:192.168.177.194"),
           Sys.getenv("COPS_BMC_MAP_FILE"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "collect.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

expect(exists("cops_parse_service_discovery", mode = "function"),
       "standalone collect.R load must install the service discovery parser")
service_fixture <- cops_parse_service_discovery(paste(
  "___UNITS___",
  "slurmd.service loaded active running Slurm node daemon",
  "___UNIT_FILES___",
  "slurmd.service enabled enabled",
  sep = "\n"))
expect_equal(service_fixture$services[[1L]]$normalized_state, "RUNNING",
             "standalone collector parses service discovery results")

# Chassis power labels differ by vendor. Prefer the system total even when
# component-level GPU and PSU wattage sensors appear earlier in the SDR.
dgx_power_sdr <- paste(
  "PWR_GB_GPU0      | 60 Watts          | ok",
  "PWR_PSU0         | 260 Watts         | ok",
  "PWR_SYSTEM       | 1560 Watts        | ok",
  sep = "\n")
expect_equal(cops_parse_ipmi_server_power(dgx_power_sdr), 1560,
             "NVIDIA DGX PWR_SYSTEM sensor is parsed as chassis power")
expect_equal(cops_parse_ipmi_server_power("Pwr Consumption | 4312 Watts | ok"), 4312,
             "Dell Pwr Consumption sensor remains supported")
expect(is.na(cops_parse_ipmi_server_power("PWR_GPU0 | 400 Watts | ok")),
       "component power is not mistaken for chassis power")
expect(is.na(cops_parse_ipmi_server_power("Pwr Consumption | 0 Watts | ok")),
       "a literal 0 W sensor reading is bogus on a powered node — DCMI must win")
expect_equal(cops_parse_dcmi_power(
  "Instantaneous power reading: 0 Watts\nAverage power reading over sample period: 179 Watts"),
  179, "DCMI instantaneous 0 falls back to the sample-period average")

# Progress snapshots are compact, deduplicated, and include the timing fields
# consumed by the in-place browser renderer.
progress_root <- file.path(tmp, "fetch-progress")
dir.create(progress_root, recursive = TRUE)
cops_fetch_progress_init(c("node1", "node2", "node3"), dir = progress_root,
                         source = "all", phase = "Preparing nodes")
cops_fetch_progress_update("node1", state = "connecting", message = "Collector started", force = TRUE)
cops_fetch_progress_update("node1", state = "connecting", message = "Collector started", force = TRUE)
cops_fetch_progress_update("node1", state = "completed", message = "BMC + SSH complete", force = TRUE)
cops_fetch_progress_update("node2", state = "timeout", message = "SSH timeout", force = TRUE)
cops_fetch_progress_set_phase("Collecting scheduler data", source = "slurm", phase_key = "scheduler")
progress <- cops_fetch_progress_snapshot(.cops_fetch_progress$started_epoch + 10)
expect_equal(progress$version, 2L, "stream progress schema version")
expect_equal(progress$finished, 2L, "terminal node count")
expect_equal(progress$pending, 1L, "remaining node count excludes terminal and active nodes")
expect_equal(progress$phase_index, 3L, "scheduler phase index")
expect_equal(length(progress$events), 4L, "duplicate worker events are suppressed")
expect_equal(length(progress$failed_workers), 1L, "failed workers remain available outside the event tail")
expect_equal(progress$failed_workers[[1L]]$node, "node2", "failed worker identity is preserved")
expect_equal(progress$failed_workers[[1L]]$state, "timeout", "failed worker reason is preserved")
expect(progress$rate_per_second > 0, "progress snapshot exposes throughput")
expect(!is.null(progress$eta_seconds), "progress snapshot exposes ETA after completions")
expect(file.exists(file.path(progress_root, "config", "fetch_progress_summary.json")),
       "progress summary uses the configured application root")

# A service restart must not leave a 100% fetch permanently stuck at Snapshot.
stale_root <- file.path(tmp, "stale-fetch")
dir.create(file.path(stale_root, "config"), recursive = TRUE)
stale_snapshot <- file.path(stale_root, "snapshot.json")
cops_write_json_atomic(list(nodes = list(node1 = list(), node2 = list())), stale_snapshot)
stale_lock <- file.path(stale_root, "fetch.lock")
dir.create(stale_lock)
writeLines("99999999", file.path(stale_lock, "pid"))
stale <- list(
  version = 2L, run_id = "stale-run", state = "running", phase = "Building snapshot",
  phase_key = "merge", phase_index = 4L, phase_total = 5L,
  total = 2L, finished = 2L,
  counts = list(completed = 2L, failed = 0L, timeout = 0L, unreachable = 0L,
                active = 0L, pending = 0L),
  active = list(), pending = 0L, events = list(), message = "",
  started_at = "2020-01-01T00:00:00Z", updated_at = "2020-01-01T00:00:10Z",
  updated_epoch = 10)
reconciled <- cops_fetch_progress_reconcile(
  stale,
  progress_path = file.path(stale_root, "config", "fetch_progress_summary.json"),
  status_path = file.path(stale_root, "config", "fetch_status.json"),
  snapshot_path = stale_snapshot,
  lock_dir = stale_lock,
  stale_after = 15,
  now = as.POSIXct("2020-01-01T00:01:00Z", tz = "UTC"),
  persist = TRUE)
expect_equal(reconciled$state, "done", "stale completed fetch reconciles to done")
expect_equal(reconciled$phase_index, 5L, "stale completed fetch advances to Complete")
expect(!dir.exists(stale_lock), "stale fetch lock is removed")
expect_equal(jsonlite::fromJSON(file.path(stale_root, "config", "fetch_status.json"))$state,
             "done", "legacy fetch status is reconciled too")

expect_equal(cops_ipmi_power_state("Chassis Power is on", ""), "on", "IPMI on parser")
expect_equal(cops_ipmi_power_state("Chassis Power is off", ""), "off", "IPMI off parser")
# Legacy normalized in-band availability states (pre-migration records).
expect_equal(cops_ipmi_power_state("", "tool_missing"), "tool_missing",
             "in-band tool-missing state passes through")
expect_equal(cops_ipmi_power_state("", "device_missing"), "device_missing",
             "in-band device-missing state passes through")
expect_equal(cops_ipmi_power_state("", "permission_denied"), "permission_denied",
             "in-band permission state passes through")
expect_equal(cops_ipmi_power_state("", "unsupported"), "unsupported",
             "in-band unsupported state passes through")
expect_equal(cops_ipmi_power_state("", "agent_offline"), "agent_offline",
             "agent-offline is its own honest state")
expect_equal(cops_ipmi_power_state("", "oob_not_configured"), "oob_not_configured",
             "no out-of-band provider is an explicit state, not a failure")
# Historical stored states remain valid labels — a record written before the
# transport retirement keeps its value (validators accept the vocabulary).
expect(all(c("bmc_unreachable", "redfish_unavailable") %in% COPS_POWER_STATES),
       "historical network-BMC states stay valid for stored records")
# Legacy network-IPMI error text is re-normalized into the in-band
# vocabulary — it can no longer be produced at runtime.
expect_equal(cops_ipmi_power_state("", "Unable to establish IPMI v2 / RMCP+ session"),
             "command_failed", "legacy unreachable text maps to an in-band failure state")
expect_equal(cops_ipmi_power_state("", "REDFISH_UNAVAILABLE: transport:timed out"),
             "timeout", "retired transport text maps to an in-band failure state")
last_known <- cops_ipmi_with_last_known(
  list(power = "bmc_unreachable", state = "failed", collected_at = "2026-08-31T12:10:00Z"),
  list(power = "off", state = "collected", collected_at = "2026-08-31T12:00:00Z"))
expect_equal(last_known$last_known_power_state, "off",
             "failed BMC attempt preserves separately labeled last-known power")
expect_equal(last_known$last_known_power_at, "2026-08-31T12:00:00Z",
             "failed BMC attempt never relabels old evidence as current")
current_power <- cops_ipmi_with_last_known(
  list(power = "on", state = "collected", collected_at = "2026-08-31T12:20:00Z"),
  last_known)
expect(is.null(current_power$last_known_power_state) &&
         is.null(current_power$last_known_power_at),
       "successful current BMC evidence does not duplicate a historical label")
fans <- cops_ipmi_fans("Fan1A | 19800 RPM | ok\nFan1A Status | 0x00 | ok\nInlet Temp | 24 C | ok")
expect_equal(length(fans), 1L, "SDR fan parser must ignore non-RPM status records")
expect_equal(fans[[1]]$rpm, 19800, "SDR fan RPM parser")
temps_sensor <- cops_ipmi_temperatures("Inlet Temp       | 24.000     | degrees C  | ok    | ...")
expect_equal(temps_sensor[[1]]$value, 24, "sensor-list temperature format")
temps_sdr <- cops_ipmi_temperatures(paste(
  "Inlet Temp       | 04h | ok  |  7.1 | 23 degrees C",
  "Temp             | 0Eh | ok  |  3.1 | 70 degrees C",
  "Exhaust Temp     | 01h | ns  |  7.1 | No Reading", sep = "\n"))
expect_equal(length(temps_sdr), 2L, "sdr-type temperature parser skips no-reading rows")
expect_equal(temps_sdr[[1]]$value, 23, "sdr-type inlet reading is the degrees field, not the hex ID")
expect_equal(temps_sdr[[2]]$value, 70, "sdr-type CPU temp reading")
gpu_probe <- paste(
  "| NVIDIA-SMI 570.211.01 Driver Version: 570.211.01 CUDA Version: 12.8 |",
  "0, NVIDIA H200, GPU-test, 00000000:19:00.0, 570.211.01, 73, 94, 32, 143771, 53037, 552.64, 700.00, [N/A], 1980, 3201, P0",
  sep = "\n")
gpu_parsed <- cops_parse_nvidia_smi(gpu_probe)
expect(isTRUE(gpu_parsed$present), "full NVIDIA telemetry parser must detect GPU")
expect_equal(gpu_parsed$driver_version, "570.211.01", "NVIDIA driver parser")
expect_equal(gpu_parsed$cuda_version, "12.8", "CUDA version parser")
expect_equal(gpu_parsed$gpus[[1]]$index, 0L, "GPU index parser")
expect_equal(gpu_parsed$gpus[[1]]$memory_used_mb, 53037, "GPU memory parser")
expect_equal(gpu_parsed$gpus[[1]]$power_limit_w, 700, "GPU power limit parser")
expect_equal(gpu_parsed$gpus[[1]]$clock_gr_mhz, 1980, "GPU clock parser")
expect_equal(gpu_parsed$gpus[[1]]$pstate, "P0", "GPU pstate parser")
# Retired transports: no management-side ipmitool client remains.  Hardware
# data arrives through the OOB FreeIPMI lane (bin/cops-oob-collect ->
# cops_oob_collect_fleet() -> CopsFreeIpmiAdapter), so the old management-side
# command builder and credential-profile reader must not exist.
expect(!exists("cops_ipmi_cmd", mode = "function"),
       "management-side BMC command builder is retired")
expect(!exists("cops_bmc_profile_reader", mode = "function"),
       "management-side BMC credential profiles are retired")
expect(!file.exists(file.path(repo, "bin", "cops-bmc-redfish")),
       "the Redfish helper is deleted")
expect(!file.exists(file.path(repo, "bin", "cops-sel-oob")),
       "the OOB SEL fan-out is deleted")
expect_equal(cops_classify_agent_error(255, "Permission denied (publickey)"),
             "authentication_failed", "SSH auth classification must precede generic 255")
expect_equal(cops_classify_agent_error(255, "Host key verification failed"),
             "host_key_error", "SSH host-key classification")
expect_equal(cops_classify_agent_error(255, "Connection timed out"), "timeout",
             "SSH timeout classification")
expect_equal(cops_classify_agent_error(255, "Connection refused"), "connection_refused",
             "SSH connection refused classification")
expect_equal(cops_classify_agent_error(255, "No route to host"), "network_unreachable",
             "SSH network unreachable classification")
expect_equal(cops_classify_agent_error(255, "Could not resolve hostname"), "dns_failure",
             "SSH DNS failure classification")
expect_equal(cops_classify_agent_error(1, "some other ssh error"), "service_error",
             "SSH generic service error classification")
expect(!is.na(cops_parse_timestamp("2026-08-19T04:57:45Z")), "ISO timestamp parser")
# Naming transforms are retired: names pass through verbatim.
expect(!exists("cops_legacy_name", mode = "function"),
       "cops_legacy_name removed — no infix/trailing 't' conversion")
expect(!exists("cops_slurm_name", mode = "function"),
       "cops_slurm_name removed")
expect(cops_validate_bmc_ipv4("192.168.180.84") && !cops_validate_bmc_ipv4("0.0.0.0") &&
         !cops_validate_bmc_ipv4("root"),
       "BMC address validation rejects placeholders and malformed inventory values")
mapped_inventory <- data.frame(
  hostname = c("gpu075", "comp293", "furniture"),
  profile = c("gpu", "cpu", "infrastructure"), bmc_ip = c("", "root", ""),
  stringsAsFactors = FALSE)
mapped_servers <- cops_inventory_servers(mapped_inventory)
expect_equal(mapped_servers$hostname, c("gpu075", "comp293"),
             "BMC map restores managed nodes missing valid denormalized addresses")
expect_equal(mapped_servers$bmc_ip, c("192.168.180.84", "192.168.177.194"),
             "collector fans out to canonical BMC map addresses")
# Agent-bound rows with a display-blanked `auto` profile stay collectable:
# the sweep must not starve enrolled/heartbeating servers over a display
# decision (prod: cops/hpc-ww1/lab*t showed NOT COLLECTED with AGENT OK).
bound_inventory <- data.frame(
  hostname = c("cops", "ipkvm-kh10-u14", "ghost1", "", "bad/name"),
  profile = c("", "", "", "", ""),
  agent_asset_id = c("node-a1", "node-a2", "", "node-empty", "node-invalid"),
  asset_kind = c("server", "infra", "server", "server", "server"),
  stringsAsFactors = FALSE)
bound_servers <- cops_inventory_servers(bound_inventory, require_bmc = FALSE)
expect_equal(bound_servers$hostname, "cops",
             "agent-bound blank-profile server collected; infra, unbound, and invalid-name rows excluded")
expect_equal(cops_slurm_display_state("IDLE+DYNAMIC_NORM"), "IDLE",
             "dynamic registration metadata must not pollute displayed Slurm state")
os <- cops_parse_os_release('NAME="Red Hat Enterprise Linux"\nID="rhel"\nVERSION_ID="8.10"')
expect_equal(os$name, "rhel", "OS ID parser must find non-leading ID")
expect_equal(os$version, "8.10", "OS version parser must find non-leading VERSION_ID")
source(file.path(repo, "R", "rack_config.R"))
expect_equal(cops_kind_from_profile("cpu", "cable-management-kh10-u39"),
             "device", "rack furniture classification")
helper_path <- file.path(tmp, "inventory-helper.csv")
helper <- data.frame(hostname = "node1", rack = "T", ru = "1", height = "1",
  profile = "cpu",
  bmc_ip = "10.0.0.1", bmc_user = "root", bmc_check = "ipmi_inband",
  stringsAsFactors = FALSE)
expect(cops_inventory_write(helper, helper_path), "canonical inventory atomic write")
helper_read <- cops_inventory_frame(helper_path)
# No fabricated routes: ssh_host stays empty until a verified route exists,
# and matching is exact/alias-driven — 'node1t' does NOT match 'comp1'.
expect_equal(which(cops_inventory_match(helper_read, "node1")), 1L,
             "inventory match resolves the canonical row verbatim")
expect_equal(length(which(cops_inventory_match(helper_read, "node1t"))), 0L,
             "no naming-convention match without a real alias")
expect(!nzchar(helper_read$ssh_host[1]) || is.na(helper_read$ssh_host[1]),
       "ssh_host is not fabricated by a naming convention")

# Runtime facts NEVER write back to racks.csv — it is version-controlled
# desired state.  Observed BMC identity/check facts land in the registry
# (asset fields + provenance) via cops_inventory_runtime_facts(); with no
# registry asset resolved the function must leave the file byte-identical.
cache_facts <- list(node1 = list(
  cluster = "test-live", ssh_host = "node1t",
  bmc_ip = "10.0.0.9", bmc_user = "admin", bmc_check = "ipmi_inband"))
expect(!exists("cops_update_inventory_facts", mode = "function"),
       "cops_update_inventory_facts removed — no CSV write-back remains")
before_bytes <- readLines(helper_path, warn = FALSE)
cops_inventory_runtime_facts(cache_facts)
expect_identical <- function(a, b, msg) expect(identical(a, b), msg)
expect_identical(readLines(helper_path, warn = FALSE), before_bytes,
             "runtime facts must not rewrite the inventory file")
helper_updated <- cops_inventory_frame(helper_path)
expect_equal(helper_updated$bmc_ip[1], "10.0.0.1",
             "BMC IP stays the operator-committed value, not an observed fact")
expect(is.na(helper_updated$ssh_host[1]) || !nzchar(helper_updated$ssh_host[1]),
       "ssh_host is a live registry route, not a persisted file fact")
expect(!"password" %in% names(helper_updated), "inventory must never contain BMC passwords")

inventory <- data.frame(
  hostname = c("node_on", "node_off", "node_bmc", "node_unknown"),
  rack = "T", ru = as.character(4:1), height = "1", cluster = "",
  ssh_host = c("node-on-target", "node-off-target", "node-bmc-target", "node-unknown-target"),
  profile = "cpu", bmc_ip = c("10.0.0.1", "10.0.0.2", "10.0.0.3", "10.0.0.4"),
  bmc_user = "root", bmc_check = "", stringsAsFactors = FALSE)

cops_ensure_collection_dirs()
for (i in seq_len(nrow(inventory))) {
  power <- c("on", "off", "bmc_unreachable", "unknown")[i]
  state <- if (power %in% c("on", "off")) "collected" else "failed"
  cops_write_json_atomic(list(hostname = inventory$hostname[i], power = power,
                             state = state, collected_at = cops_timestamp()),
                        file.path(COPS_IPMI_DIR, paste0(inventory$hostname[i], ".json")))
}

commands <- character(0)
exec_local_bash <- function(script, timeout = NULL, env = NULL) {
  commands <<- c(commands, script)
  stop("Local command was attempted for a node outside the SSH-eligible set: ", script)
}

# Node OS telemetry now arrives over the agent HTTP(S) API — the retired
# in-band SSH collector is gone.  "ssh" records are what the node collector
# writes from each raw agent response; fixtures stand in for them here.
# node_on: powered on but exporter failed.  node_bmc: BMC unreachable yet
# the agent answers — a broken BMC must not hide a running node.
ssh_fixtures <- list(
  node_on = list(ssh_status = "authentication_failed", state = "failed",
                 reachable = FALSE, ssh_error = "Permission denied (publickey)"),
  node_off = list(ssh_status = "not_attempted_powered_off", state = "collected"),
  node_bmc = list(ssh_status = "reachable", state = "collected",
                  reachable = TRUE, hostname_reported = "node_bmc",
                  os = list(name = "rhel", version = "9.6")),
  node_unknown = list(ssh_status = "not_attempted_power_unknown", state = "missing"))
for (i in seq_len(nrow(inventory))) {
  hn <- inventory$hostname[i]
  rec <- c(list(hostname = hn, collected_at = cops_timestamp()),
           ssh_fixtures[[hn]])
  power <- c("on", "off", "bmc_unreachable", "unknown")[i]
  rec$power <- power
  cops_write_json_atomic(rec, file.path(COPS_SSH_DIR, paste0(hn, ".json")))
}
records <- lapply(inventory$hostname, cops_read_ssh)
names(records) <- inventory$hostname
expect_equal(records$node_on$ssh_status, "authentication_failed", "powered-on agent failure")
expect_equal(records$node_on$power, "on", "agent failure must not overwrite power")
expect_equal(records$node_off$ssh_status, "not_attempted_powered_off", "powered-off agent gate")
expect_equal(records$node_bmc$ssh_status, "reachable", "BMC-unreachable node with answering agent is collected")
expect_equal(records$node_bmc$power, "bmc_unreachable", "agent data must not overwrite BMC power state")
expect_equal(records$node_bmc$state, "collected", "BMC-unreachable + agent-reachable node is collected")
expect_equal(records$node_unknown$ssh_status, "not_attempted_power_unknown", "unknown power without agent stays not_attempted")

# Transport contract: the "nodes" source dispatches to the Target Agent API
# collector only — never an SSH/IPMI fan-out.  Legacy source names normalize
# to "nodes" for stale internal callers; the CLI refuses them outright.
# Stubs are restored afterwards — the merge assertions below need the real
# cops_merge_collection.
called <- character(0)
.real_nodes <- cops_collect_nodes
.real_merge <- cops_merge_collection
cops_collect_nodes <- function(racks = NULL) {
  called <<- c(called, "nodes")
  invisible(list(state = "done", processed = character(0), missing = character(0)))
}
cops_merge_collection <- function() called <<- c(called, "merge")
cops_collect_all(sources = "nodes", force = TRUE)
cops_collect_all(sources = "ssh", force = TRUE)   # legacy name -> nodes
cops_collect_all(sources = "ipmi", force = TRUE)  # legacy name -> nodes
cops_collect_nodes <- .real_nodes
cops_merge_collection <- .real_merge
expect_equal(called, c("nodes", "merge", "nodes", "merge", "nodes", "merge"),
             "node collection uses only the agent API collector")
expect(!any(grepl("ssh ", commands)), "no SSH fan-out may run for node telemetry")

# Verify merge preserves independent source states and emits the frontend shape.
write.csv(inventory, Sys.getenv("COPS_RACKS"), row.names = FALSE, quote = FALSE)
cops_merge_collection()
merged <- jsonlite::fromJSON(file.path(COPS_MERGED_DIR, "all.json"), simplifyVector = FALSE)
expect_equal(merged$nodes$node_off$bmc$power_state, "off", "merged power-off state")
expect_equal(merged$nodes$node_off$ssh$status, "not_attempted_powered_off", "merged powered-off SSH state")
expect_equal(merged$nodes$node_bmc$bmc$power_state, "bmc_unreachable", "merged BMC failure")
expect_equal(merged$nodes$node_bmc$health$state, "HEALTHY", "BMC unreachable but SSH reachable is healthy")
expect_equal(merged$nodes$node_bmc$ssh$status, "reachable", "BMC unreachable does not override SSH reachable")
expect_equal(merged$nodes$node_on$health$state, "AGENT UNAVAILABLE", "power-on plus agent failure")
expect_equal(merged$nodes$node_off$modes$power_state$label, "off", "Rack View power label")

# --- Single-pass SSH probe -------------------------------------------------
# Reachability and telemetry now arrive from one SSH session per node, so the
# parsed probe must cover every section without a second round trip.
probe_out <- paste(
  "Warning! This is a private system.",   # login banner must be ignored
  "__COPS_HOST__", "node900t",
  "__COPS_OS__", 'ID="rhel"', 'VERSION_ID="8.10"', " 10:11:12 up 5 days,  3:02,  1 user",
  "__COPS_HW__", "40", "---",
  "              total        used        free      shared  buff/cache   available",
  "Mem:         191996        8123      175000         912        8873      181000",
  "---", "0.15 0.10 0.05 1/900 12345",
  "__COPS_FS__",
  "Filesystem      Size  Used Avail Use% Mounted on",
  "/dev/sda2        50G   12G   38G  24% /",
  "__COPS_GPU__",
  "__COPS_DETAIL__", "sys_vendor=Dell Inc.", "product_name=PowerEdge R640",
  "SERVICES", "NETWORK", "lo   UNKNOWN   127.0.0.1/8",
  sep = "\n")
parts <- cops_parse_probe_sections(probe_out)
expect_equal(trimws(parts$host), "node900t", "probe host section")
expect_equal(cops_parse_os_release(parts$os)$name, "rhel", "probe OS id")
expect_equal(cops_parse_os_release(parts$os)$version, "8.10", "probe OS version")
expect_equal(cops_parse_ssh_hardware(parts$hw)$cpu_cores, 40L, "probe CPU cores")
expect_equal(length(cops_parse_filesystems(parts$fs)), 1L, "probe filesystem rows")
expect_equal(cops_parse_nvidia_smi(parts$gpu)$present, FALSE, "probe reports no GPU on CPU node")
expect_equal(grepl("PowerEdge R640", parts$detail), TRUE, "probe detail section")

# A banner-only response must not be mistaken for telemetry.
empty <- cops_parse_probe_sections("Warning! banner only, no markers")
expect_equal(empty$host, "", "probe without markers yields no host")
expect_equal(cops_parse_os_release(empty$os)$name, "unknown", "probe without markers yields unknown OS")

# Kernel version is collected via the DETAIL section (uname -r) and must
# surface as hardware$kernel for the UI.
detail_hw <- cops_parse_node_detail("sys_vendor=Dell Inc.\nproduct_name=PowerEdge R640\nkernel=4.18.0-553.el8_10.x86_64")
expect_equal(detail_hw$kernel, "4.18.0-553.el8_10.x86_64", "kernel parsed from detail section")
expect_equal(detail_hw$manufacturer, "Dell Inc.", "manufacturer parsed from detail section")

# Agent probe error classification (the agent runs the probe locally and
# reports a status; management never opens a remote shell).
expect_equal(cops_classify_agent_error(255L, "Permission denied (publickey)"),
             "authentication_failed", "agent-reported auth failure classifies")
expect_equal(cops_classify_agent_error(255L, "connect: No route to host"),
             "network_unreachable", "agent-reported network failure classifies")

# --- Slurm effective display state -------------------------------------------
# The rack/node UI shows ONE effective state; precedence is DOWN/FAIL over
# drain variants over RESERVED/PLANNED over base state.
suppressMessages({
  library(shiny)
  source(file.path(repo, "R", "color_scheme.R"))
  source(file.path(repo, "R", "rack_ui.R"))
})
expect_equal(cops_slurm_lookup("MIXED+DRAIN"), "DRAIN", "MIXED+DRAIN shows DRAIN")
expect_equal(cops_slurm_lookup("DOWN+DRAIN"), "DOWN", "DOWN wins over DRAIN")
expect_equal(cops_slurm_lookup("IDLE+DRAINED"), "DRAINED", "IDLE+DRAINED shows DRAINED")
expect_equal(cops_slurm_lookup("MIXED+RESERVED"), "RESERVED", "MIXED+RESERVED shows RESERVED")
expect_equal(cops_slurm_lookup("MIXED"), "MIXED", "MIXED passes through")
expect_equal(cops_slurm_lookup("MIXED+PLANNED"), "PLANNED", "MIXED+PLANNED shows PLANNED")
expect_equal(cops_slurm_lookup("MIXED-"), "PLANNED", "MIXED- planned state is PLANNED")
expect_equal(cops_slurm_abbreviate("MIXED"), "MXD", "MIXED abbreviates to MXD")
expect_equal(cops_slurm_abbreviate("PLANNED"), "PLN", "PLANNED abbreviates to PLN")
expect_equal(cops_slurm_lookup("ALLOCATED"), "ALLOCATED", "simple state passes through")
expect_equal(cops_slurm_lookup(""), "UNKNOWN", "empty state maps to UNKNOWN")
expect_equal(cops_slurm_lookup("FAILING"), "FAILING", "FAILING is distinct from FAIL")
expect(nzchar(cops_slurm_color("DOWN+DRAIN")), "effective state colour resolves")

# --- Collector fan-out tuning ----------------------------------------------
# One knob: the agent API fan-out (cfg$ipmi$max_workers, UI "Parallel
# workers").  Unset/invalid values fall back to a safe default.
expect_equal(cops_worker_count(list(ipmi = list(max_workers = 40))), 40L,
             "configured agent workers honoured")
expect_equal(cops_worker_count(list()), 24L, "agent worker default")
expect_equal(cops_worker_count(list(ipmi = list(max_workers = "bogus"))), 24L,
             "invalid worker value falls back to default")
expect_equal(cops_worker_count(list(ipmi = list(max_workers = 9999))), 128L,
             "worker count is capped")

# Only scheduler-backed groups belong in the Slurm fan-out. Bare-metal
# hardware groups have no login node and previously consumed avoidable SSH/DNS
# timeout slots during every fetch.
slurm_groups <- cops_slurm_collection_groups(list(clusters = list(
  list(name = "alpha", kind = "slurm", login_node = "alpha-head"),
  list(name = "legacy", head_node = "legacy-head"),
  list(name = "bare", kind = "none", login_node = ""),
  list(name = "bare2", kind = "Bare Metal", head_node = "unused")
)))
expect_equal(length(slurm_groups), 2L, "scheduler fan-out excludes bare-metal groups")
expect_equal(vapply(slurm_groups, function(x) x$name, character(1)), c("alpha", "legacy"),
             "scheduler fan-out preserves configured scheduler groups")

# Exporter/display resolution must ignore the names attribute that snapshot
# data (e.g. data$nodes[[n]]$cluster) can carry — a named "alpha" compared
# via identical() missed the configured cluster and surfaced as the
# "Cluster 'x' has no exporter host" drawer banner.
fixture_cfg <- list(clusters = list(
  list(name = "alpha", public_name = "ALPHA", login_node = "alpha-head",
       aliases = list("alpha-slurm")),
  list(name = "legacy", head_node = "legacy-head")))
old_cfg <- if (exists("COPS_CLUSTERS_CFG")) COPS_CLUSTERS_CFG else NULL
assign("COPS_CLUSTERS_CFG", fixture_cfg, envir = .GlobalEnv)
# cops_cluster_internal reads cops_load_clusters() — stub it to the same
# fixture so name/display/alias resolution is tested end to end.
old_loader <- cops_load_clusters
assign("cops_load_clusters", function() fixture_cfg, envir = .GlobalEnv)
ep <- cops_cluster_exporter(c(cluster = "alpha"))
expect_equal(ep$host, "alpha-head", "named cluster arg must resolve its login node")
ep <- cops_cluster_exporter(" alpha ")
expect_equal(ep$host, "alpha-head", "whitespace-padded cluster arg must resolve")
ep <- cops_cluster_exporter("legacy")
expect_equal(ep$host, "legacy-head", "plain cluster arg still resolves")
ep <- cops_cluster_exporter("alpha-slurm")
expect_equal(ep$host, "alpha-head",
             "slurm-side ClusterName alias must resolve to the configured cluster")
ep <- cops_cluster_exporter("ALPHA")
expect_equal(ep$host, "alpha-head", "display name must resolve to its cluster")
ep <- cops_cluster_exporter(c(x = "nope"))
expect(!nzchar(ep$host), "unknown cluster resolves empty, not misattributed")
expect_equal(cops_cluster_display(c(cluster = "alpha")), "ALPHA",
             "named cluster arg resolves its display name")
if (is.null(old_cfg)) rm(COPS_CLUSTERS_CFG, envir = .GlobalEnv) else
  assign("COPS_CLUSTERS_CFG", old_cfg, envir = .GlobalEnv)
assign("cops_load_clusters", old_loader, envir = .GlobalEnv)

# The managed-node collector is bin/cops-collect-http — a pure Agent API
# fan-out.  The legacy SSH/pdsh workers are deleted, and the collector must
# never open an SSH, BMC, or network-IPMI connection itself.
expect(!file.exists(file.path(repo, "bin", "cops-collect-one-node")),
       "legacy SSH worker is deleted")
expect(!file.exists(file.path(repo, "bin", "cops-collect-parallel")),
       "legacy pdsh fan-out driver is deleted")
collector_lines <- readLines(file.path(repo, "bin", "cops-collect-http"),
                             warn = FALSE)
collector_code <- grep("^\\s*#", collector_lines, value = TRUE, invert = TRUE)
doc_bounds <- grep('^\\s*"""', collector_code)
if (length(doc_bounds) >= 2L) {
  collector_code <- collector_code[-seq(doc_bounds[1L], doc_bounds[2L])]
}
expect(!any(grepl("ipmitool|redfish|lanplus|pdsh|\bssh\b|paramiko",
                  collector_code, ignore.case = TRUE)),
       "agent API collector never opens SSH/BMC/network-IPMI connections")
expect(any(grepl("did not answer", collector_lines)),
       "unreachable agents get an honest missing record, not a fallback")
old_parse_workers <- Sys.getenv("COPS_RAW_PARSE_WORKERS", unset = NA_character_)
Sys.setenv(COPS_RAW_PARSE_WORKERS = "4")
expect_equal(length(cops_process_raw_node_batch(character(0))), 0L,
             "empty raw result batches return immediately")
if (is.na(old_parse_workers)) Sys.unsetenv("COPS_RAW_PARSE_WORKERS") else
  Sys.setenv(COPS_RAW_PARSE_WORKERS = old_parse_workers)

# --- Progress throttling ---------------------------------------------------
# Per-node loops must not perform one atomic file write per node, but a forced
# write (loop end) must always land.
cops_write_source_progress("throttletest", "running", current = 1, total = 10, force = TRUE)
wrote_second <- cops_write_source_progress("throttletest", "running", current = 2, total = 10)
expect_equal(wrote_second, FALSE, "rapid progress updates are throttled")
wrote_forced <- cops_write_source_progress("throttletest", "done", current = 10, total = 10, force = TRUE)
expect_equal(wrote_forced, TRUE, "forced progress update always writes")
expect_equal(cops_read_source_states()$throttletest$state, "done", "final progress state persisted")

# --- Network address / route parsing -----------------------------------------
ip_txt <- '[{"ifname":"eno1","address":"00:11:22:33:44:55","operstate":"UP","flags":["UP"],"mtu":1500,"addr_info":[{"family":"inet","local":"10.0.0.10","prefixlen":24}]},{"ifname":"ens2f0np0","address":"00:11:22:33:44:66","operstate":"UP","flags":["UP"],"mtu":9000,"addr_info":[{"family":"inet","local":"10.0.0.5","prefixlen":24}]}]'
rt_txt <- '[{"dst":"default","gateway":"10.0.0.1","dev":"eno1","metric":100},{"dst":"10.0.0.0/24","dev":"ens2f0np0","prefsrc":"10.0.0.5"}]'
ip <- cops_parse_net_ip(ip_txt)
expect_equal(length(ip), 2L, "ip -j addr parsed two interfaces")
expect_equal(ip$eno1$ipv4[1], "10.0.0.10/24", "eno1 IPv4 with prefix")
expect_equal(ip$ens2f0np0$mtu, 9000, "ens2f0np0 MTU parsed")
rt <- cops_parse_net_route(rt_txt)
expect_equal(rt$default_dev, "eno1", "default route device")
expect_equal(rt$default_gateway, "10.0.0.1", "default gateway")
expect_equal(rt$routes$ens2f0np0[[1]]$dst, "10.0.0.0/24", "per-device subnet route")

bridge_txt <- paste(
  '[{"ifindex":6,"ifname":"enp5s0f0","mtu":9000}]',
  '[{"ifname":"virbr0","vlans":[{"vlan":1,"flags":["PVID"]},{"vlan":42}]}]',
  sep = "\n---\n")
bridge <- cops_parse_net_bridge(bridge_txt)
expect_equal(bridge$vlans$virbr0$vlan, c(1, 42),
             "nested bridge VLAN records parse without partial matching")
expect_equal(cops_or_num(list(values = list(1)), 99), 99,
             "numeric helper rejects unrelated nested list values")

# --- LLDP neighbor parsing -----------------------------------------------------
# `lldpcli show neighbors -f json` -> per-NIC switch name/port evidence.
lldp_txt <- paste0(
  '{"lldp":{',
  '"eno1":{"age":12,',
  '"chassis":{"sw-core-01":{"id":{"type":"mac","value":"aa:bb:cc:dd:ee:ff"},',
  '"name":{"value":"sw-core-01"},"descr":{"value":"Dell S5248F-ON"}}},',
  '"port":{"id":{"type":"ifname","value":"Eth1/24"},',
  '"descr":{"value":"Ethernet1/24"},"ttl":{"value":"120"}}},',
  '"eno2":{"age":9,',
  '"chassis":{"sw-tor-07":{"id":{"type":"mac","value":"11:22:33:44:55:66"}}},',
  '"port":{"id":{"type":"ifname","value":"Eth1/9"}}}}}')
lldp <- cops_parse_net_lldp(lldp_txt)
expect_equal(length(lldp), 2L, "lldp parsed two interfaces")
expect_equal(lldp$eno1[[1]]$remote_system, "sw-core-01",
             "lldp remote_system is the switch name")
expect_equal(lldp$eno1[[1]]$port_id, "Eth1/24",
             "lldp port_id is the switch port")
expect_equal(lldp$eno1[[1]]$local_if, "eno1", "lldp local_if pinned")
expect_equal(lldp$eno2[[1]]$remote_system, "sw-tor-07",
             "second interface maps to its own switch")
expect_equal(lldp$eno2[[1]]$port_id, "Eth1/9",
             "second interface maps to its own port")
expect_equal(length(cops_parse_net_lldp("")), 0L,
             "empty lldp payload yields no neighbors")
expect_equal(length(cops_parse_net_lldp("not json")), 0L,
             "garbage lldp payload yields no neighbors")
expect_equal(length(cops_parse_net_lldp('{"lldp":{}}')), 0L,
             "lldp payload with no interfaces yields no neighbors")

# Real `lldpcli -f json` (lldpd 1.0.x) nests records under "interface" —
# a single neighbor-bearing NIC collapses to a named object...
lldp_one <- paste0(
  '{"lldp":{"interface":{"enp5s0f0":{"via":"LLDP","age":"0 day, 00:00:03",',
  '"chassis":{"hpcc-leaf-kh05":{"id":{"type":"mac","value":"24:8a:07:56:c7:e4"},',
  '"descr":"Cumulus Linux","mgmt-ip":["192.168.190.15"]}},',
  '"port":{"id":{"type":"ifname","value":"swp8s1"},"ttl":"120"}}}}}')
lldp1 <- cops_parse_net_lldp(lldp_one)
expect_equal(length(lldp1), 1L, "lldp interface-dict shape parses")
expect_equal(lldp1$enp5s0f0[[1]]$remote_system, "hpcc-leaf-kh05",
             "lldp dict-shape chassis name is the switch")
expect_equal(lldp1$enp5s0f0[[1]]$port_id, "swp8s1",
             "lldp dict-shape port id")
# ...while multiple NICs emit "interface" as an array of one-key objects.
lldp_multi <- paste0(
  '{"lldp":{"interface":[',
  '{"enp226s0":{"via":"LLDP","age":"0 day, 00:02:21",',
  '"chassis":{"hpcc-kh08-msn2201":{"id":{"type":"mac","value":"04:c5:cd:5c:6e:28"}}},',
  '"port":{"id":{"type":"ifname","value":"swp4"},"ttl":"120"}}},',
  '{"eno1":{"via":"LLDP","age":"0 day, 00:00:11",',
  '"chassis":{"hpcc-kh05-msn2201":{"id":{"type":"mac","value":"aa:bb:cc:dd:ee:ff"}}},',
  '"port":{"id":{"type":"ifname","value":"swp1"},"ttl":"120"}}}]}}')
lldp2 <- cops_parse_net_lldp(lldp_multi)
expect_equal(length(lldp2), 2L, "lldp interface-array shape parses both NICs")
expect_equal(lldp2$enp226s0[[1]]$remote_system, "hpcc-kh08-msn2201",
             "lldp array-shape first chassis")
expect_equal(lldp2$eno1[[1]]$remote_system, "hpcc-kh05-msn2201",
             "lldp array-shape second chassis")
expect_equal(lldp2$enp226s0[[1]]$port_id, "swp4",
             "lldp array-shape port id")

# --- InfiniBand sysfs dump parsing ----------------------------------------------
# Agent ___NET_IB___ section -> per-netdev IB port records.
ib_txt <- paste(
  "=== mlx5_0 ===",
  "node_guid=ec0d9a03009eaf5e",
  "net=ibp156s0",
  "port=1 guid=ec0d9a03009eaf5e lid=0x12 sm_lid=0x1 state=ACTIVE phys_state=LinkUp rate=400 link_layer=InfiniBand",
  "=== mlx5_1 ===",
  "node_guid=ec0d9a03009eaf5f",
  "net=ibp188s0",
  "port=1 guid=ec0d9a03009eaf5f lid=0x0 sm_lid=0x0 state=DOWN phys_state=Disabled rate=400 link_layer=InfiniBand",
  sep = "\n")
ib <- cops_parse_net_ib(ib_txt)
expect_equal(length(ib), 2L, "ib parsed two netdev-mapped ports")
expect_equal(ib$ibp156s0$guid, "ec0d9a03009eaf5e", "ib port guid extracted")
expect_equal(ib$ibp156s0$lid, "12", "ib lid hex prefix stripped")
expect_equal(ib$ibp156s0$sm_lid, "1", "ib sm_lid hex prefix stripped")
expect_equal(ib$ibp156s0$state, "ACTIVE", "ib state normalized")
expect_equal(ib$ibp156s0$rate, "400", "ib rate extracted")
expect_equal(ib$ibp188s0$state, "DOWN", "second port state parsed")
expect_equal(length(cops_parse_net_ib("")), 0L, "empty ib payload yields nothing")
expect_equal(length(cops_parse_net_ib("garbage")), 0L,
             "garbage ib payload yields nothing")

# --- ibnetdiscover fabric map parsing + peer resolution -------------------------
disc_txt <- paste(
  'Switch  36 "S-0002c90300abcd"         # "ibsw01 core" base port 0 lid 3 lmc 0',
  '[22]    "H-ec0d9a03009eaf5e"[1](ec0d9a03009eaf5e)         # "node37 mlx5_0" lid=18 4xNDR',
  '[7]     "H-0011223344556600"[2](0011223344556600)         # "node42 mlx5_0" lid=19 4xNDR',
  'Ca      1 "H-ec0d9a03009eaf5e"         # "node37 mlx5_0"',
  '[1]     "S-0002c90300abcd"[22](0002c90300abcd)   # "ibsw01 core" lid=18 4xNDR',
  sep = "\n")
fabric <- cops_parse_ib_discover(disc_txt)
expect_equal(length(fabric$switches), 1L, "fabric map found the switch")
expect_equal(fabric$switches[["0002c90300abcd"]]$name, "ibsw01 core",
             "switch name parsed")
expect_equal(length(fabric$links), 3L, "three directed links parsed")
dir.create(file.path(tmp, "collection", "ib"), recursive = TRUE,
           showWarnings = FALSE)
cops_write_json_atomic(list(links = fabric$links, switches = fabric$switches),
                       file.path(tmp, "collection", "ib", "fabric.json"))
.cops_ib_fabric_cache$map <- NULL
peer <- cops_ib_fabric_peer("ec0d9a03009eaf5e")
expect_equal(peer$switch, "ibsw01 core",
             "port guid resolves to switch name")
expect_equal(peer$port, 22L, "port guid resolves to switch port")
expect(is.null(cops_ib_fabric_peer("")),
       "empty guid yields no peer")
expect(is.null(cops_ib_fabric_peer("deadbeef")),
       "unknown guid yields no peer")

ethtool_txt <- paste(
  "=== eno1 ===", "driver: e1000e", "firmware-version: 0.6-4", "bus-info: 0000:00:1f.6", "---",
  "Settings for eno1:", "\tSpeed: 1000Mb/s", "\tDuplex: Full", "\tLink detected: yes",
  "=== ens2f0np0 ===", "driver: mlx5_core", "firmware-version: 16.26.4012", "bus-info: 0000:18:00.0", "---",
  "Settings for ens2f0np0:", "\tSpeed: 25000Mb/s", "\tDuplex: Full", "\tLink detected: yes",
  sep = "\n")
probe <- paste(
  "__COPS_HOST__", "host",
  "___NET_ADDR___", "eno1=00:11:22:33:44:55", "ens2f0np0=00:11:22:33:44:66",
  "___NET_LINK___", "eno1               UP", "ens2f0np0          UP",
  "___NET_IP___", ip_txt,
  "___NET_ROUTE___", rt_txt,
  "___NET_ETHTOOL___", ethtool_txt,
  "__COPS_DETAIL__", sep = "\n")
inv <- cops_parse_ssh_inventory(probe)
expect_equal(length(inv$nics), 2L, "probe yields two nics")
expect_equal(inv$nics[[1]]$name, "eno1", "first nic name")
expect_equal(inv$nics[[1]]$ipv4, "10.0.0.10/24", "first nic IPv4")
expect_equal(inv$nics[[1]]$gateway, "10.0.0.1", "first nic gateway")
expect_equal(inv$nics[[1]]$is_uplink, TRUE, "eno1 is uplink")
expect_equal(inv$nics[[2]]$is_uplink, FALSE, "ens2f0np0 is not uplink")
expect_equal(inv$nics[[2]]$speed, 25000, "ethtool speed parsed as Mbps")
expect_equal(inv$nics[[2]]$driver, "mlx5_core", "ethtool driver parsed")
expect_equal(inv$nics[[2]]$duplex, "Full", "ethtool duplex parsed")

# --- Color scheme registry / persistence -------------------------------------
test_cfg_file <- file.path(tmp, "color-scheme.json")
# COPS_CONFIG is read-only (delayedAssign): assigning $clusters_file does
# NOT redirect the path, and cops_site() caches in .GlobalEnv$COPS_SITE —
# point the env override at the fixture and bust the cache so the save
# never lands in /etc/cops-hpc/clusters/clusters.json.
Sys.setenv(COPS_CLUSTERS_CONFIG = test_cfg_file)
if (exists("COPS_SITE", envir = .GlobalEnv)) rm(COPS_SITE, envir = .GlobalEnv)
base <- cops_load_clusters()
scheme <- cops_default_color_scheme()
scheme$slurm$theme <- "dark3"
scheme$slurm$colors <- as.list(cops_categorical_palette("slurm", "dark3", scheme$slurm$colors))
scheme$metrics$cpu$theme <- "plasma"
base <- cops_save_color_scheme(base, scheme)
cops_save_clusters(base)
reloaded <- cops_load_clusters()
expect_equal(reloaded$color_scheme$metrics$cpu$theme, "plasma", "metric theme persisted")
expect_equal(reloaded$color_scheme$slurm$theme, "dark3", "categorical theme persisted")

# Default slurm colour lookup still resolves compound states.
expect_equal(cops_slurm_color("MIXED+DRAIN"), COPS_SLURM_COLOURS[["DRAIN"]],
             "compound Slurm state uses effective state colour")

# Continuous metric palette returns a valid hex for each mode.
for (m in COPS_METRIC_MODES) {
  expect_equal(grepl("^#[0-9A-F]{6}$", cops_metric_color(m, 0.5)), TRUE,
               paste("metric color for", m, "is a hex"))
}

# Power-state colours remain readable hex values across themes.
for (theme in c("batlow", "viridis", "plasma", "lajolla", "sequential_blue")) {
  COPS_CLUSTERS_CFG$color_scheme$metrics$power$theme <- theme
  expect_equal(grepl("^#[0-9A-F]{6}$", cops_power_state_color("on")), TRUE,
               paste("power on colour for", theme, "is a hex"))
}

# --- Per-node SEL helpers ---------------------------------------------------
info <- cops_node_bmc_info("node_on")
expect(!is.null(info), "cops_node_bmc_info resolves a node from inventory")
expect_equal(info$hostname, "node_on", "cops_node_bmc_info hostname")
expect_equal(info$bmc_ip, "10.0.0.1", "cops_node_bmc_info bmc_ip")
expect(is.null(cops_node_bmc_info("nonexistent")),
       "cops_node_bmc_info returns NULL for unknown node")

csv <- cops_sel_events_csv(list(
  list(record_id = "1", severity = "Info", timestamp = "01/01/2020 00:00:00",
       sensor = "Temp", description = "x,y", state = "Asserted")))
expect(grepl('Info,01/01/2020 00:00:00,Temp,"x,y",Asserted,1', csv, fixed = TRUE),
       "cops_sel_events_csv escapes commas and quotes")

cops_write_json_atomic(list(nodes = list(node_on = list(sel = list(
  status = "ok", entries = 1, events = list(list(
    record_id = "1", severity = "Info", timestamp = "2020-01-01 00:00:00",
    sensor = "Temp", description = "ok", state = "Asserted")),
  source = "snapshot", collected_at = "2020-01-01T00:00:00Z")))),
  file.path(COPS_MERGED_DIR, "all.json"))

cached <- cops_cached_sel("node_on")
expect(isTRUE(cached$ok), "cops_cached_sel returns cached SEL")
expect_equal(length(cached$data$events), 1L, "cached SEL has one event")

missing <- cops_cached_sel("notthere")
expect(is.null(missing), "cops_cached_sel returns NULL for missing node")

# --- Cross-source inventory consistency (Stage 2.1) ------------------------
source(file.path(repo, "R", "inventory.R"))

con_mismatch <- cops_check_inventory_consistency(list(
  gpu = list(count = 2),
  slurm = list(gpu_total = 4, cpu_total = 32, memory_total_mb = 100000),
  os = list(memory_total_mb = 100000),
  inventory = list(
    processors = list(list(physical_cores = 16)),
    memory = list(list(size = 16384))
  )
))
expect(!isTRUE(con_mismatch$ok), "mismatched node is not consistent")
expect(any(grepl("GPU count mismatch", con_mismatch$warnings)), "GPU mismatch warning emitted")
expect(any(grepl("CPU count mismatch", con_mismatch$warnings)), "CPU mismatch warning emitted")
expect(any(grepl("Memory total mismatch", con_mismatch$warnings)), "Memory mismatch warning emitted")

con_match <- cops_check_inventory_consistency(list(
  gpu = list(count = 2),
  slurm = list(gpu_total = 2, cpu_total = 16, memory_total_mb = 32768),
  os = list(memory_total_mb = 32768),
  inventory = list(
    processors = list(list(physical_cores = 16)),
    memory = list(list(size = 16384), list(size = 16384))
  )
))
expect(isTRUE(con_match$ok), "consistent node has ok=TRUE")
expect_equal(length(con_match$warnings), 0L, "consistent node has no warnings")

# --- FreeIPMI OOB typed record -> merged metrics --------------------------------
# OOB records carry typed sensor lists (sdr$sensors, sensors$temperatures,
# dcmi_power$current_power_w) with empty raw fields — the derive path must
# surface power/temps/utilization from them, not only from raw stdout.
oob_merged <- list(
  sources = list(
    ipmi = list(state = "collected",
                collected_at = cops_timestamp()),
    ssh = list(state = "missing", collected_at = ""),
    slurm = list(state = "missing")),
  sdr = list(status = 0L, raw = "",
             sensors = list(
               list(name = "Pwr Consumption", reading = 240, units = "Watts",
                    state = "ok", type = "other", record_id = "91",
                    event = ""),
               list(name = "CPU Usage", reading = 17, units = "percent",
                    state = "ok", type = "other", record_id = "f0",
                    event = ""),
               list(name = "MEM Usage", reading = 42, units = "percent",
                    state = "ok", type = "other", record_id = "f1",
                    event = ""))),
  sensors = list(status = 0L, raw = "",
                 temperatures = list(
                   list(name = "Inlet Temp", value = 22, unit = "C",
                        status = "ok"),
                   list(name = "Temp", value = 61, unit = "C",
                        status = "ok"))),
  dcmi_power = list(status = 0L, current_power_w = NA_real_,
                    min_power_w = NA_real_, max_power_w = NA_real_,
                    average_power_w = NA_real_),
  gpu = list(devices = list()),
  utilization = NULL,
  hardware = list(),
  os = NULL)
oob_out <- cops_derive_node_metrics(oob_merged, slurm = list(),
                                    ipmi_current = TRUE, ssh_current = FALSE,
                                    slurm_current = FALSE)
expect(is.finite(oob_out$bmc$power_w$value) &&
         oob_out$bmc$power_w$value == 240,
       "typed OOB SDR power sensor feeds merged power_w")
expect(identical(oob_out$modes$power$source, "ipmi_sdr"),
       "typed sensor power keeps ipmi_sdr provenance")
oob_merged$sdr$sensors[[1]]$reading <- NA_real_
oob_merged$dcmi_power$current_power_w <- 333
oob_out <- cops_derive_node_metrics(oob_merged, slurm = list(),
                                    ipmi_current = TRUE, ssh_current = FALSE,
                                    slurm_current = FALSE)
expect(is.finite(oob_out$bmc$power_w$value) &&
         oob_out$bmc$power_w$value == 333 &&
         identical(oob_out$modes$power$source, "ipmi_dcmi"),
       "typed DCMI current_power_w is the OOB power fallback")
expect(is.finite(oob_out$bmc$inlet_temp_c$value) &&
         oob_out$bmc$inlet_temp_c$value == 22,
       "typed temperature list feeds inlet temp")

unlink(tmp, recursive = TRUE)
cat("collection architecture tests: OK\n")
