#!/usr/bin/env Rscript
# tests/test-collection-architecture.R — managed-node collection transport
# retirement contract.
#
# Invariants under test:
#   * bin/cops-refresh can never schedule a management-side IPMI/SSH sweep.
#   * bin/cops-collect refuses --ipmi/--ssh/--ipmi-only/--ssh-only and --all
#     can never re-enable a legacy transport.
#   * The node sweep is the Target Agent HTTP(S) fan-out — unreachable agents
#     produce honest offline records, never an SSH/IPMI fallback.
#   * Explicit operator console SSH and Slurm head-node SSH remain, but are
#     not reachable from the collection path.
#   * PDU/switch/UPS (non-server) monitoring is untouched.
#   * The agent.install Jobs workflow is intact.

repo <- getwd()

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

read_src <- function(path) paste(readLines(file.path(repo, path), warn = FALSE),
                                 collapse = "\n")

# ---------------------------------------------------------------------------
# 1. bin/cops-refresh cannot invoke a retired transport or a network sweep.
# ---------------------------------------------------------------------------
refresh <- read_src("bin/cops-refresh")
# Comments/doc text may name the retired model; executable lines may not.
refresh_code <- paste(grep("^\\s*#", readLines(file.path(repo, "bin", "cops-refresh"),
                                              warn = FALSE),
                           value = TRUE, invert = TRUE), collapse = "\n")
expect(!grepl("cops-collect\"? +--ipmi", refresh_code),
       "cops-refresh never invokes cops-collect --ipmi")
expect(!grepl("cops-collect\"? +--ssh", refresh_code),
       "cops-refresh never invokes cops-collect --ssh")
expect(!grepl("ipmitool|pdsh|redfish|lanplus", refresh_code, ignore.case = TRUE),
       "cops-refresh contains no network-BMC/pdsh invocation")
expect(!grepl("\\bssh +\\$|ssh +[\"']", refresh_code),
       "cops-refresh contains no compute-node ssh invocation")
expect(grepl("--nodes", refresh, fixed = TRUE),
       "cops-refresh schedules the agent node sweep")
expect(grepl("--slurm", refresh, fixed = TRUE),
       "cops-refresh keeps the independent Slurm cycle")
expect(grepl("rollout-tick", refresh, fixed = TRUE),
       "cops-refresh keeps rollout housekeeping")
expect(!grepl("FULL_INTERVAL|LAST_FULL|IPMI/SSH|IPMI-gated", refresh),
       "no full IPMI/SSH cycle concept remains in cops-refresh")

# ---------------------------------------------------------------------------
# 2. bin/cops-collect refuses retired transports; --all is nodes+slurm only.
# ---------------------------------------------------------------------------
collect <- read_src("bin/cops-collect")
expect(grepl("retired:", collect, fixed = TRUE),
       "cops-collect refuses retired transport flags with a clear message")
expect(grepl('"--ipmi"', collect, fixed = TRUE) &&
         grepl('"--ssh"', collect, fixed = TRUE),
       "--ipmi/--ssh are in the retired refuse-list")

run_collect <- function(flags) {
  out <- system2("Rscript", c(file.path(repo, "bin", "cops-collect"), flags),
                 stdout = TRUE, stderr = TRUE, timeout = 180)
  list(rc = attr(out, "status") %||% 0L, out = paste(out, collapse = "\n"))
}
for (flag in c("--ipmi", "--ssh", "--ipmi-only", "--ssh-only")) {
  r <- run_collect(flag)
  expect(r$rc != 0L, sprintf("cops-collect %s exits nonzero", flag))
  expect(grepl("retired:", r$out, fixed = TRUE),
         sprintf("cops-collect %s reports the retirement", flag))
}

# Dispatch shape: sources vocabulary is nodes+slurm, legacy names normalize
# to the agent sweep inside cops_collect_all.
expect(grepl('sources <- c(sources, "nodes")', collect, fixed = TRUE),
       "--all/--nodes select the agent node sweep")
expect(!grepl('sources <- c(sources, "ipmi")', collect, fixed = TRUE),
       "no CLI path still selects the ipmi transport source")

# ---------------------------------------------------------------------------
# 3. The node sweep fans out over the Agent API only.
# ---------------------------------------------------------------------------
collect_r <- read_src(file.path("R", "collect.R"))
expect(grepl("cops-collect-http", collect_r, fixed = TRUE),
       "cops_collect_nodes invokes the agent HTTP collector")
expect(!grepl("cops-collect-one-node|cops-collect-parallel", collect_r),
       "no legacy SSH worker references remain in collect.R")
expect(!grepl("COPS_USE_HTTP_COLLECTOR|COPS_NODE_COLLECTOR|COPS_LEGACY_SSH_FALLBACK|COPS_SSH_PROBE",
              collect_r),
       "no legacy transport opt-in survives in collect.R")
expect(!file.exists(file.path(repo, "bin", "cops-collect-one-node")) &&
         !file.exists(file.path(repo, "bin", "cops-collect-parallel")),
       "legacy SSH/pdsh worker scripts are deleted")

http <- read_src("bin/cops-collect-http")
http_code <- grep("^\\s*#", readLines(file.path(repo, "bin", "cops-collect-http"),
                                     warn = FALSE), value = TRUE, invert = TRUE)
doc_bounds <- grep('^\\s*"""', http_code)
if (length(doc_bounds) >= 2L) http_code <- http_code[-seq(doc_bounds[1L], doc_bounds[2L])]
expect(!any(grepl("ipmitool|redfish|lanplus|pdsh|paramiko|subprocess.*ssh",
                  http_code, ignore.case = TRUE)),
       "agent collector opens no SSH/BMC/network-IPMI connection")
# Fail-closed transport contract: verified HTTPS only, no scheme fallback.
expect(!any(grepl('"[h]ttp"|http://', http_code)),
       "collector never constructs an http:// agent URL")
expect(!any(grepl("ssh_target", http_code, fixed = TRUE)),
       "no ssh_target parameter survives in agent requests")
expect(any(grepl("agent_ca_unavailable", http_code, fixed = TRUE)) &&
         any(grepl("management_identity_unavailable", http_code, fixed = TRUE)),
       "missing trust material fails closed with explicit codes")

rn <- read_src("bin/cops-refresh-node")
expect(!grepl("http://", rn, fixed = TRUE) &&
         !grepl('"http"', rn, fixed = TRUE),
       "single-node refresh never builds an http:// agent URL")
expect(!grepl("ssh_target|cops_legacy_name|ssh_head", rn),
       "single-node refresh uses registry/canonical routes only")

# The in-band SEL helpers are deleted — no managed-node IPMI fan-out
# exists anywhere in the repo.
for (p in c("bin/cops-sel-discover", "bin/cops-sel-fanout")) {
  expect(!file.exists(file.path(repo, p)),
         sprintf("%s is purged (in-band SEL retired)", p))
}
has <- read_src("R/services/host_action_service.R")
expect(!any(grepl("http://", has, fixed = TRUE)),
       "host-action dispatch never builds an http:// agent URL")
expect(any(grepl("identity_unresolved", has, fixed = TRUE)),
       "host-action dispatch fails closed on missing agent identity")

tel <- paste(grep("^\\s*#",
                  readLines(file.path(repo, "R/telemetry.R"), warn = FALSE),
                  value = TRUE, invert = TRUE), collapse = "\n")
expect(!any(grepl("http://|ssh_host|ssh_connect", tel)),
       "drawer telemetry has no plaintext URL or ssh routing")
expect(any(grepl("cops_agent_scheme", tel, fixed = TRUE)) &&
         any(grepl("cops_agent_tls", tel, fixed = TRUE)),
       "drawer telemetry gates on enrolled https identity + TLS material")

# ---------------------------------------------------------------------------
# 4-5. Dispatch + offline honesty + provenance (functional, mocked collectors)
# ---------------------------------------------------------------------------
tmp <- tempfile("cops-arch-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_RACKS = file.path(tmp, "racks.csv"),
           COPS_BMC_MAP_FILE = file.path(tmp, "bmc_map.txt"),
           COPS_BASE = repo)
writeLines(character(0), Sys.getenv("COPS_BMC_MAP_FILE"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "collect.R"))

inventory <- data.frame(
  hostname = "node_off", rack = "T", ru = "1", height = "1", cluster = "",
  ssh_host = "node-off-target", profile = "cpu",
  bmc_ip = "10.0.0.2", bmc_user = "root", bmc_check = "",
  stringsAsFactors = FALSE)
write.csv(inventory, Sys.getenv("COPS_RACKS"), row.names = FALSE, quote = FALSE)

# (4) An unreachable agent produces explicit OS failure evidence without
# rewriting the independent OOB BMC record.
cops_ensure_collection_dirs()
oob_before <- list(hostname = "node_off", state = "collected", power = "on",
                   bmc_ip = "10.0.0.2", bmc_user = "root",
                   collected_at = cops_timestamp())
cops_write_json_atomic(oob_before,
  file.path(COPS_IPMI_DIR, "node_off.json"))
cops_write_missing_node_records("node_off", reason = "agent_unreachable",
                                collected_at = cops_timestamp())
ipmi_rec <- jsonlite::fromJSON(file.path(COPS_IPMI_DIR, "node_off.json"),
                               simplifyVector = FALSE)
ssh_rec <- jsonlite::fromJSON(file.path(COPS_SSH_DIR, "node_off.json"),
                              simplifyVector = FALSE)
expect_equal(ipmi_rec$state, "collected",
             "offline agent does not mark OOB BMC data failed")
expect_equal(ipmi_rec$power, "on",
             "offline agent does not replace current OOB power")
expect_equal(ssh_rec$state, "failed", "offline agent -> explicit failed OS record")

# (5) Provenance: BMC power comes from OOB and OS state from the agent.
src <- source
cops_merge_collection()
merged <- jsonlite::fromJSON(file.path(COPS_MERGED_DIR, "all.json"),
                             simplifyVector = FALSE)
expect_equal(merged$nodes$node_off$modes$power_state$source, "ipmi",
             "BMC power provenance names the OOB IPMI domain")
expect_equal(merged$nodes$node_off$health$state, "AGENT UNAVAILABLE",
             "OOB power-on plus offline agent reports agent unavailability")

# (6) OOB SDR parsing still supplies a server power reading.
expect_equal(cops_parse_ipmi_server_power("Pwr Consumption | 4312 Watts | ok"), 4312,
             "OOB SDR power parser still works on hardware records")
expect(is.na(cops_parse_ipmi_server_power("Pwr Consumption | 0 Watts | ok")),
       "bogus 0 W is rejected so DCMI fallback can win")

# (8) Slurm collection remains an independent source.
expect(exists("cops_collect_slurm", mode = "function"),
       "Slurm collector exists")
expect(grepl('"--slurm"', collect, fixed = TRUE),
       "--slurm remains a supported mode")

# ---------------------------------------------------------------------------
# 7. Explicit operator console SSH exists but is unreachable from collection.
# ---------------------------------------------------------------------------
expect(exists("cops_ssh_hostspec", mode = "function") ||
         file.exists(file.path(repo, "bin", "cops-console")),
       "operator console channel still exists")
expect(!grepl("cops_ssh_hostspec|ssh_connect", collect_r),
       "collection path never calls the SSH session layer")

# ---------------------------------------------------------------------------
# 9. PDU/switch/UPS monitoring is untouched.
# ---------------------------------------------------------------------------
expect(file.exists(file.path(repo, "R", "rack_pdu.R")),
       "PDU monitoring module intact")
expect(file.exists(file.path(repo, "R", "network.R")),
       "switch/network monitoring module intact")
pdu_src <- read_src(file.path("R", "rack_pdu.R"))
expect(grepl("cops_rack_pdu", pdu_src), "rack PDU surface is still present")
net_src <- read_src(file.path("R", "network.R"))
expect(grepl("function", net_src), "network monitoring functions still present")

# ---------------------------------------------------------------------------
# 10. The agent.install Jobs workflow is intact.
# ---------------------------------------------------------------------------
agent_store <- read_src(file.path("R", "agent_store.R"))
expect(grepl("cops_agent_bootstrap_claim", agent_store, fixed = TRUE),
       "bst-* bootstrap claim still exists")
expect(grepl("agent.install", agent_store, fixed = TRUE),
       "agent.install job type still exists")
expect(grepl("agent-bootstrap-claim", collect, fixed = TRUE),
       "cops-collect still dispatches the bootstrap claim command")

cat("collection architecture retirement tests: OK\n")
