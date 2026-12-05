#!/usr/bin/env Rscript

# Opt-in telemetry push ingestion: edge-spooled raw node records must land
# in collection/ssh/<host>.json through the same splitter the pull
# sweep uses — delete-on-success only, publish under the merge lease as
# scheduled work. The ipmi/ per-domain file and power state are owned
# exclusively by the management-side OOB FreeIPMI collector.

repo <- getwd()
tmp <- tempfile("cops-telemetry-drain-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_RACKS = file.path(tmp, "racks.csv"),
           COPS_BMC_CREDS = file.path(tmp, "bmc_creds.json"),
           COPS_BMC_MAP_FILE = file.path(tmp, "bmc_map.txt"),
           COPS_BASE = repo,
           COPS_AGENT_TELEMETRY_PUSH = "1")

writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check,cluster,ssh_host,slurm_name",
  "node-a,rackA,1,1,cpu,,,,,,"
), Sys.getenv("COPS_RACKS"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "collect.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "agent_store.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected),
                                         call. = FALSE)
}

# --- Feature flag ------------------------------------------------------------
expect(isTRUE(cops_telemetry_push_enabled()),
       "COPS_AGENT_TELEMETRY_PUSH=1 enables the push path")
withr_unset <- Sys.getenv("COPS_AGENT_TELEMETRY_PUSH")
Sys.setenv(COPS_AGENT_TELEMETRY_PUSH = "0")
expect(!isTRUE(cops_telemetry_push_enabled()),
       "COPS_AGENT_TELEMETRY_PUSH=0 disables the push path")
Sys.setenv(COPS_AGENT_TELEMETRY_PUSH = withr_unset)

# --- Spool + drain ------------------------------------------------------------
con <- cops_registry_db()
cops_registry_init(con)

NOW <- "2026-10-22T12:00:00Z"
raw_record <- list(
  hostname = "node-a",
  collected_at = NOW,
  profile = "cpu",
  ipmi = list(bmc_ip = "local", credential_profile = "open",
              power = "off",
              power_stdout_b64 = jsonlite::base64_enc(charToRaw("Chassis Power is off")),
              power_stderr_b64 = "",
              sdr_status = 0L,
              sdr_stdout_b64 = jsonlite::base64_enc(charToRaw(
                "Temp             | 42 degrees C      | ok")),
              sensors_status = 0L, sensors_stdout_b64 = "",
              fru_status = 0L, fru_stdout_b64 = "",
              sel_status = 0L, sel_stdout_b64 = "",
              mc_info_status = 0L, mc_info_stdout_b64 = "",
              dcmi_power_status = 0L, dcmi_power_stdout_b64 = "",
              psu_status = 0L, psu_stdout_b64 = ""),
  ssh = list(status = 1L, stdout_b64 = "",
             stderr_b64 = jsonlite::base64_enc(charToRaw("boom")),
             skipped = FALSE, ssh_status = "not_attempted",
             target = "node-a"),
  utilization = list(cpu_utilization_pct = 12.5, cpu_status = "ok",
                     collected_at = NOW),
  cpu_status = "ok")

push <- function(rec) {
  cops_registry_exec(con,
    "INSERT INTO telemetry_queue (payload, queued_at) VALUES (?, ?)",
    params = list(jsonlite::toJSON(rec, auto_unbox = TRUE, null = "null"),
                  NOW))
}
push(raw_record)
cops_ensure_collection_dirs()
cops_write_json_atomic(raw_record,
  file.path(COPS_NODES_DIR, "node-a.json"))
# Malformed payload — poison, must be dropped (never wedges the queue).
cops_registry_exec(con,
  "INSERT INTO telemetry_queue (payload, queued_at) VALUES ('{not json', ?)",
  params = list(NOW))
# Valid JSON but missing collected_at — also poison.
push(list(hostname = "node-b"))
# A record whose processing raises must STAY queued (delete-on-success
# only — the heartbeat-drain bug contract), with attempts bumped.  It is
# a full valid record so the retry succeeds once the fault clears.
err_record <- raw_record
err_record$hostname <- "node-err"
err_record$ssh$target <- "node-err"
push(err_record)

n <- cops_registry_query(con, "SELECT COUNT(*) c FROM telemetry_queue")$c
expect_equal(n, 4L, "four spooled telemetry payloads")

# Force one payload to raise: wrap the splitter so node-err fails while
# every other record flows through the real implementation.
real_process <- cops_process_raw_node_file
cops_process_raw_node_file <- function(path, inventory_users = NULL) {
  raw <- jsonlite::fromJSON(path, simplifyVector = FALSE)
  if (identical(raw$hostname, "node-err"))
    stop("simulated collector fault")
  real_process(path, inventory_users)
}

applied <- cops_agent_telemetry_drain(con = con)
expect_equal(applied, 1L, "one pushed record lands through the splitter")

left <- cops_registry_query(con,
  "SELECT id, payload, attempts FROM telemetry_queue ORDER BY id")
expect_equal(nrow(left), 1L, "only the failed payload stays queued")
expect_equal(left$attempts, 1L, "failed payload attempts counter bumped")
expect(grepl("node-err", left$payload), "failed payload is the node-err record")

# The applied record wrote the agent-owned ssh/ domain file via
# cops_process_raw_node_file — and ONLY that domain: ipmi/<host>.json is
# the OOB collector's exclusive surface, so the push path must not create
# it even when an older agent payload carries an ipmi block.
expect(!file.exists(file.path(COPS_IPMI_DIR, "node-a.json")),
       "agent push never writes ipmi/<host>.json — OOB collector owns it")
ssh <- jsonlite::fromJSON(file.path(COPS_SSH_DIR, "node-a.json"),
                          simplifyVector = FALSE)
expect_equal(ssh$hostname, "node-a", "pushed record lands in ssh/<host>.json")
expect_equal(ssh$collected_at, NOW,
             "staleness stamps from agent collected_at, not write time")
expect_equal(ssh$power, "unknown",
             "legacy agent ipmi power does not propagate into the ssh record")
expect(!identical(ssh$ssh_status, "not_attempted_powered_off"),
       "legacy agent power-off claim cannot suppress OS telemetry")
expect_equal(ssh$utilization$cpu_utilization_pct, 12.5,
             "agent utilization block survives the push path")

# Merge ran under the lease as scheduled-origin work and published.
expect(file.exists(file.path(COPS_COLLECTION_DIR, "merged", "all.json")),
       "drain publishes merged snapshot after applying pushed records")
merged <- jsonlite::fromJSON(
  file.path(COPS_COLLECTION_DIR, "merged", "all.json"),
  simplifyVector = FALSE)
expect("node-a" %in% names(merged$nodes %||% merged),
       "pushed node appears in the merged generation")
expect(!identical(merged$nodes[["node-a"]]$bmc$power_state, "off"),
       "legacy agent IPMI cannot supply merged BMC power state")
expect_equal(Sys.getenv("COPS_COLLECTION_ORIGIN"), "",
             "drain restores the caller's collection origin")

# A second drain keeps the failed record queued and does not republish a
# broken record.
cops_process_raw_node_file <- real_process
applied2 <- cops_agent_telemetry_drain(con = con)
expect_equal(applied2, 1L,
             "retried payload drains once the collector fault clears")
left2 <- cops_registry_query(con, "SELECT COUNT(*) c FROM telemetry_queue")$c
expect_equal(left2, 0L, "queue is empty after the retry succeeds")

# --- Sparse record: optional fields absent -----------------------------------
# A pushed record missing every *_b64 payload and scalar status field must
# still drain — degraded to the same empty/unknown state a present-but-empty
# record produces, never crashing the drain loop (nzchar(NULL) wedged the
# live queue with "argument is of length zero").
sparse_record <- list(
  hostname = "node-sparse",
  collected_at = NOW,
  ipmi = list(bmc_ip = "local", credential_profile = "open",
              power = "on"),
  ssh = list(status = 1L, skipped = FALSE,
             ssh_status = "not_attempted",
             target = "node-sparse"))
push(sparse_record)

applied3 <- cops_agent_telemetry_drain(con = con)
expect_equal(applied3, 1L, "sparse pushed record drains without crashing")
left3 <- cops_registry_query(con, "SELECT COUNT(*) c FROM telemetry_queue")$c
expect_equal(left3, 0L, "queue is empty after the sparse record drains")

expect(!file.exists(file.path(COPS_IPMI_DIR, "node-sparse.json")),
       "sparse agent record never writes ipmi/<host>.json either")
sparse_ssh <- jsonlite::fromJSON(
  file.path(COPS_SSH_DIR, "node-sparse.json"), simplifyVector = FALSE)
expect_equal(sparse_ssh$hostname, "node-sparse",
             "sparse record lands in ssh/<host>.json")
expect_equal(sparse_ssh$power, "unknown",
             "sparse legacy IPMI power is ignored by the ssh record")
expect_equal(sparse_ssh$state, "failed",
             "sparse ssh probe degrades to a failed state, not a crash")
expect(nzchar(cops_or_dash(sparse_ssh$ssh_status, "")),
       "sparse ssh record carries classified ssh_status evidence")

# A near-empty record (hostname + collected_at only) also drains: every
# ipmi/ssh subtree absent — must not wedge the queue.
push(list(hostname = "node-bare", collected_at = NOW))
applied4 <- cops_agent_telemetry_drain(con = con)
expect_equal(applied4, 1L, "record with no ipmi/ssh blocks drains")
expect(!file.exists(file.path(COPS_IPMI_DIR, "node-bare.json")),
       "absent ipmi block never creates an ipmi domain file")
bare_ssh <- jsonlite::fromJSON(
  file.path(COPS_SSH_DIR, "node-bare.json"), simplifyVector = FALSE)
expect_equal(bare_ssh$state, "failed",
             "absent ssh block degrades to a failed agent record, not a crash")

# --- Empty queue: no-op that never reaches the merge lease --------------------
# The fast refresh loop drains every INTERVAL tick — an empty spool must be
# cheap: the drain returns 0 before cops_merge_collection() is consulted, so
# the merge lease is never acquired or even attempted.
merge_touched <- FALSE
real_merge <- if (exists("cops_merge_collection", mode = "function"))
  cops_merge_collection else NULL
cops_merge_collection <- function() {
  merge_touched <<- TRUE
  stop("merge must not run on an empty queue", call. = FALSE)
}
applied5 <- cops_agent_telemetry_drain(con = con)
expect_equal(applied5, 0L, "empty telemetry_queue drains to zero applied")
expect(!isTRUE(merge_touched),
       "empty-queue drain never reaches cops_merge_collection")
if (!is.null(real_merge)) cops_merge_collection <- real_merge

cops_registry_close(con)
cat("telemetry drain tests: OK\n")
