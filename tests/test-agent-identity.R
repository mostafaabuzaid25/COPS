#!/usr/bin/env Rscript

# Target Agent identity platform tests: registry, resolver, correlation,
# provenance, and temporal asset lifecycle.

repo <- getwd()
tmp <- tempfile("cops-agent-identity-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_RACKS = file.path(tmp, "racks.csv"),
           COPS_BMC_CREDS = file.path(tmp, "bmc-creds.json"),
           COPS_BMC_MAP_FILE = file.path(tmp, "bmc_map.txt"),
           COPS_BASE = repo)

# Inventory uses deliberately unrelated names — the redesign must NOT need
# algorithmic name transforms to correlate them.
writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check,cluster,ssh_host,slurm_name",
  "blue-server-17,rackA,1,1,cpu,,,,markov03,node17.admin.example.edu,",
  "green-node-42,rackA,2,1,cpu,,,,,,"
), Sys.getenv("COPS_RACKS"))

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "auth.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "collect.R"))
source(file.path(repo, "R", "auth", "permissions.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "identity", "identity_resolver.R"))
source(file.path(repo, "R", "identity", "identity_correlation.R"))
source(file.path(repo, "R", "identity", "identity_discovery.R"))
source(file.path(repo, "R", "asset_lifecycle.R"))
source(file.path(repo, "R", "agent_store.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected),
                                         call. = FALSE)
}

con <- cops_registry_db()
cops_registry_init(con)

# --- Registry basics ---------------------------------------------------------
id <- cops_asset_new_id("machine-xyz")
expect(grepl("^node-[0-9a-f]{8}$", id), "asset_id has node-<hash8> form")

cops_registry_upsert_asset(list(
  asset_id = "node-aaaa0001", inventory_name = "blue-server-17",
  os_hostname = "rhel-prod-a", status = "registered"), con)
a <- cops_registry_get_asset("node-aaaa0001", con)
expect_equal(a$os_hostname, "rhel-prod-a", "upsert/get round-trip works")
expect(is.na(cops_registry_str(a$cluster)), "unset fields stay NULL/NA")

# Upsert never overwrites a set field with NULL.
cops_registry_upsert_asset(list(asset_id = "node-aaaa0001", os_hostname = NULL),
                           con)
a <- cops_registry_get_asset("node-aaaa0001", con)
expect_equal(a$os_hostname, "rhel-prod-a",
             "NULL field does not erase stored value")

# --- Aliases -----------------------------------------------------------------
cops_registry_add_alias("node-aaaa0001", "ComputeXYZ", "test", "authoritative",
                        con)
cops_registry_add_alias("node-aaaa0001", "10.99.0.17", "test", "authoritative",
                        con)
hit <- cops_registry_alias_lookup("computexyz", con)
expect_equal(hit$asset_id, "node-aaaa0001",
             "alias lookup is case-insensitive and resolves to the asset")
expect(is.null(cops_registry_alias_lookup("no-such-alias", con)),
       "unknown alias returns NULL")
als <- cops_registry_aliases_for("node-aaaa0001", con)
expect(all(c("computexyz", "10.99.0.17") %in% als$alias),
       "aliases_for returns every alias")

# --- Agent identity correlation (arbitrary names) ----------------------------
agent_identity <- list(
  agent_id = "agent-6c8f", agent = list(profile = "compute", version = "1.0.0-1",
                                        api_version = "1", schema_version = "1"),
  asset = list(machine_id_hash = "sha256:abc123", product_uuid = "uuid-1",
               serial = "SN-1"),
  os = list(hostname = "rhel-prod-a", fqdn = "rhel-prod-a.example.edu"),
  network = list(interfaces = list(
    list(name = "eno1", addresses = list(list(address = "192.168.20.17"))),
    list(name = "ens4f0", addresses = list(list(address = "10.16.4.17"))))),
  ssh = list(enabled = TRUE, port = 22L,
             candidates = list("rhel-prod-a.example.edu", "10.16.4.17")),
  slurm = list(detected = TRUE, node_name = "computeXYZ",
               cluster_name = "markov03"),
  virtualization = list(type = "baremetal"))

res <- cops_correlate_agent_identity(agent_identity, con = con)
expect_equal(res$asset_id, "node-aaaa0001",
             "agent identity correlates to the existing asset via alias/IP")
a <- cops_registry_get_asset("node-aaaa0001", con)
expect_equal(a$os_hostname, "rhel-prod-a",
             "OS hostname stored verbatim from agent identity")
expect_equal(a$slurm_name, "computeXYZ",
             "Slurm NodeName stored verbatim — no 't' transform applied")
expect_equal(a$cluster, "markov03",
             "cluster discovered from agent-reported Slurm identity")

# Aliases now include every reported identity form.
for (al in c("rhel-prod-a", "rhel-prod-a.example.edu", "computexyz",
             "10.16.4.17", "192.168.20.17", "agent-6c8f")) {
  expect(!is.null(cops_registry_alias_lookup(al, con)),
         paste("alias", al, "registered"))
}

# Provenance recorded for discovered facts.
prov <- cops_registry_provenance_get("node-aaaa0001", "slurm_name", con)
expect(!is.null(prov), "slurm_name provenance recorded")
expect_equal(prov$source, "agent-slurm-local",
             "slurm_name provenance names the discovery source")

# --- Authoritative Slurm identity-map correlation ----------------------------
# Controller reports NodeName/NodeHostName/NodeAddr — correlated by strong
# evidence (IP alias), names stored verbatim.
slurm_map <- list(cluster_name = "markov03", controller = "ctrl01",
                  nodes = list(
                    list(node_name = "computeXYZ",
                         node_hostname = "rhel-prod-a",
                         node_addr = "10.16.4.17"),
                    list(node_name = "othernode7",
                         node_hostname = "other-host7",
                         node_addr = "10.16.4.77")))
n <- cops_correlate_slurm_map(slurm_map, source = "slurm-controller:ctrl01",
                              con = con)
expect_equal(n, 2L, "every slurm-map node is processed")
a <- cops_registry_get_asset("node-aaaa0001", con)
expect_equal(a$slurm_name, "computeXYZ",
             "authoritative map keeps identical slurm_name")
expect_equal(a$slurm_hostname, "rhel-prod-a",
             "slurm_hostname stored verbatim")
expect_equal(a$slurm_addr, "10.16.4.17", "slurm_addr stored verbatim")
prov <- cops_registry_provenance_get("node-aaaa0001", "slurm_name", con)
expect_equal(prov$confidence, "authoritative",
             "controller map upgrades slurm_name provenance to authoritative")

# Unregistered node got a stub asset keyed by its slurm name.
hit <- cops_registry_alias_lookup("othernode7", con)
expect(!is.null(hit), "unmigrated slurm node gets a stub asset + aliases")

# --- Resolver ----------------------------------------------------------------
res <- cops_resolve_asset("computeXYZ", con = con)
expect_equal(res$asset_id, "node-aaaa0001",
             "resolver maps slurm name alias to canonical asset")
expect_equal(res$canonical_name %||% res$asset$inventory_name,
             "blue-server-17", "canonical inventory name surfaces")
res2 <- cops_resolve_asset("10.16.4.17", con = con)
expect_equal(res2$asset_id, "node-aaaa0001",
             "resolver maps IP alias to canonical asset")
expect(is.null(cops_resolve_asset("no-such-node", con = con)),
       "unresolvable name returns NULL")

expect_equal(cops_identity_slurm_name("blue-server-17"),
             "computeXYZ",
             "identity slurm_name resolver returns verbatim NodeName")

# --- Conflicts: configured vs discovered -------------------------------------
# blue-server-17 has configured cluster markov03 in inventory. Import it,
# then discover a different cluster — the discovered value must not overwrite,
# silent rewrite.
imported <- cops_identity_import_inventory(con = con)
expect_equal(imported, 2L, "inventory import seeds both rack rows")
prov <- cops_registry_provenance_get("node-aaaa0001", "cluster", con)
expect_equal(prov$confidence, "locked",
             "inventory import marks configured cluster as locked/manual")
a <- cops_registry_get_asset("node-aaaa0001", con)
expect_equal(a$cluster, "markov03",
             "locked inventory value retained over earlier discovered value")

# Now an authoritative map reports a DIFFERENT cluster — controlled skip, no rewrite.
matched <- cops_correlate_slurm_map(
  list(cluster_name = "pioneer",
       nodes = list(list(node_name = "computeXYZ",
                         node_hostname = "rhel-prod-a",
                         node_addr = "10.16.4.17"))),
  source = "slurm-controller:ctrl02", con = con)
a <- cops_registry_get_asset("node-aaaa0001", con)
expect_equal(a$cluster, "markov03",
             "locked configured cluster is NOT silently overwritten")
# No identity-conflict records exist in the new model — divergence is a
# silent/controlled skip, not an operator action.
expect(!exists("cops_identity_conflicts_list", mode = "function") ||
         nrow(cops_identity_conflicts_list(asset_id = "node-aaaa0001",
                                           con = con)) == 0L,
       "no identity conflict is recorded for discovered divergence")

# --- No naming transforms ------------------------------------------------------
# Prefix heuristics and 't'-insertion are retired: an unknown name resolves
# to nothing rather than a guessed cluster or transformed key.
cl <- cops_node_cluster("gpu099")
expect(is.null(cl), "unknown name gets no prefix-heuristic cluster")
nodes <- list(compfaket01 = list(up = TRUE))
key <- cops_resolve_node("compfake01", nodes)
expect(is.null(key), "no 't' transform resolves unknown snapshot keys")

# --- cops_resolve_node prefers registry ---------------------------------------
nodes2 <- list(`blue-server-17` = list(up = TRUE))
key <- cops_resolve_node("computexyz", nodes2)
expect_equal(key, "blue-server-17",
             "registry alias resolves to canonical snapshot key without transforms")

cops_registry_close(con)

# --- Agent store: enrollment + heartbeat --------------------------------------
tok <- cops_agent_enroll_token_create(profile = "compute",
                                      created_by = "tester")
expect(nzchar(tok$token) && nchar(tok$token) >= 32L,
       "enrollment token is generated")
expect(grepl("^enr-[0-9a-f]{48}$", tok$token),
       "enrollment token is 192 bits of CSPRNG, not hash-of-state")
tok_b <- cops_agent_enroll_token_create(profile = "compute")
expect(!identical(tok$token, tok_b$token),
       "enrollment tokens are independently random")
expect(!is.null(cops_agent_enroll_token_consume(tok$token)),
       "one-time token can be consumed once")
expect(is.null(cops_agent_enroll_token_consume(tok$token)),
       "one-time token cannot be replayed")

# A repo key is a package credential ONLY — it cannot enroll an agent.
repo_key <- cops_repo_key_create(note = "pkg-only")
expect(nzchar(repo_key$key), "repo key mints")
enroll_res <- cops_agent_enroll(repo_key$key, csr = "fake-csr")
expect(!isTRUE(enroll_res$ok) &&
       identical(enroll_res$error$status, "authorization"),
       "a repo key presented as an enrollment credential is refused")

# Atomic consumption: N concurrent consumers of a one-use token — exactly
# one must win.  Children race the conditional UPDATE on the same DB.
race_tok <- cops_agent_enroll_token_create(profile = "compute",
                                           max_uses = 1L)
child_src <- paste0(
  'Sys.setenv(COPS_AGENT_REGISTRY=', shQuote(Sys.getenv("COPS_AGENT_REGISTRY")), ');',
  'setwd(', shQuote(repo), ');',
  'source("R/site.R"); source("R/utils.R"); source("R/api_client.R");',
  'source("R/ssh.R"); source("R/collect.R");',
  'source("R/identity/identity_registry.R"); source("R/agent_store.R");',
  'r <- cops_agent_enroll_token_consume(', shQuote(race_tok$token), ');',
  'cat(if (is.null(r)) "LOSE" else "WIN", "\\n")')
procs <- lapply(1:4, function(i) processx::process$new(
  "Rscript", c("--vanilla", "-e", child_src),
  stdout = "|", stderr = "|"))
out <- vapply(procs, function(p) {
  p$wait(30000); paste(p$read_all_output_lines(), collapse = "\n")
}, "")
wins <- sum(vapply(out, function(o)
  any(grepl("^WIN", trimws(strsplit(o, "\n")[[1]]))), logical(1)))
expect(identical(wins, 1L),
       "concurrent consumers of a one-use token: exactly one wins")

# Heartbeat on a registered asset updates last_seen + health.
cops_registry_upsert_asset(list(asset_id = "node-hb1", agent_id = "agent-hb1",
                                status = "registered"))
hb <- cops_agent_heartbeat(list(
  agent_id = "agent-hb1", profile = "compute", hostname = "rhel-prod-a",
  version = "1.0.0-1", health = list(status = "ok")))
expect(isTRUE(hb$ok), "heartbeat accepted for registered agent")
expect_equal(hb$data$status, "healthy",
             "registered agent heartbeat reports healthy")
# An unenrolled agent that heartbeats is parked as enrollment_pending — the
# stub is visible in the fleet for an admin to approve; it is not silently
# treated as healthy.
hb2 <- cops_agent_heartbeat(list(agent_id = "agent-new"))
expect(isTRUE(hb2$ok), "heartbeat from unregistered agent is accepted")
expect_equal(hb2$data$status, "enrollment_pending",
             "unregistered agent parks as enrollment_pending")
expect(is.null(hb2$data$desired_state),
             "no desired state for a pending agent")

# --- bmc_account heartbeat delivery -------------------------------------------
# The agent's in-band-provisioned BMC account rides the mTLS heartbeat; the
# heartbeat stores it as a direct per-node credential record.
creds_path <- file.path(tmp, "bmc_creds.json")
source(file.path(repo, "R", "services", "bmc_creds_service.R"))
cops_bmc_creds_path <- function() creds_path
hb4 <- cops_agent_heartbeat(list(
  agent_id = "agent-hb1", hostname = "rhel-prod-a",
  bmc_account = list(username = "cops", password = "gen-secret-a",
                     account_id = "acct-hb1-a",
                     slot = 4L, channel = 1L,
                     provisioned_at = "2026-12-02T16:00:00Z")))
expect(isTRUE(hb4$ok), "heartbeat carrying bmc_account is accepted")
expect(identical(hb4$data$bmc_account_stored, "acct-hb1-a"),
       "the reply echoes the stored account_id (credential-bound ack)")
stored <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
rec <- stored$node_credentials$`rhel-prod-a`
expect(identical(rec$username, "cops") &&
       identical(rec$password, "gen-secret-a") &&
       identical(rec$account_id, "acct-hb1-a") &&
       identical(rec$source, "agent_provisioned"),
       "bmc_account lands as a direct per-node credential record")
# Steady-state beats still report the stored id so a wiped store
# re-arms the agent's reporting ("" = absent).
hb_ss <- cops_agent_heartbeat(list(
  agent_id = "agent-hb1", hostname = "rhel-prod-a", version = "1.0.1"))
expect(identical(hb_ss$data$bmc_account_stored, "acct-hb1-a"),
       "steady-state beats echo the stored account_id")
# A beat carrying a DIFFERENT credential overwrites the record — the
# reply then echoes the new id, never the stale one.
hb_rot <- cops_agent_heartbeat(list(
  agent_id = "agent-hb1", hostname = "rhel-prod-a",
  bmc_account = list(username = "cops", password = "gen-secret-b",
                     account_id = "acct-hb1-b")))
expect(identical(hb_rot$data$bmc_account_stored, "acct-hb1-b"),
       "a rotated credential's ack echoes the new account_id")
stored <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(stored$node_credentials$`rhel-prod-a`$password,
                 "gen-secret-b"), "rotation replaced the stored secret")
# The store key is the enrolled asset's canonical hostname — a forged
# payload hostname cannot rewrite another node's credential record.
hb_spoof <- cops_agent_heartbeat(list(
  agent_id = "agent-hb1", hostname = "victim-node",
  bmc_account = list(username = "cops", password = "attacker-secret",
                     account_id = "acct-hb1-c")))
expect(isTRUE(hb_spoof$ok), "spoofed-hostname beat still merges")
stored <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
expect(is.null(stored$node_credentials$`victim-node`),
       "a forged hostname never keys the credential store")
# NA-canonical fall-through: a pre-migration row can hold
# canonical_hostname=NA with os_hostname set — the store key must fall
# through to os_hostname, never the self-reported payload field.
cops_registry_upsert_asset(list(asset_id = "node-hb9",
                                agent_id = "agent-hb9",
                                os_hostname = "os-real-9",
                                status = "registered"))
hb9 <- cops_agent_heartbeat(list(
  agent_id = "agent-hb9", hostname = "claimed-name-9",
  bmc_account = list(username = "cops", password = "pw-9",
                     account_id = "acct-9")))
expect(isTRUE(hb9$ok), "NA-canonical beat still merges")
stored <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(stored$node_credentials$`os-real-9`$password, "pw-9"),
       "NA canonical falls through to os_hostname for the store key")
expect(is.null(stored$node_credentials$`claimed-name-9`),
       "the claimed name never keys the credential store")

# --- bmc_provision status heartbeat delivery ----------------------------------
# The honest-negative lane: a node whose in-band provisioning FAILED
# reports a secret-free status record so the migration panel can tell
# actionable failures from not-yet-attempted nodes.  Fresh asset with a
# stable enrolled name — the hb1 chain above deliberately churns
# canonical_hostname, and the store keys on the PRE-beat enrolled name.
cops_registry_upsert_asset(list(asset_id = "node-hb10",
                                agent_id = "agent-hb10",
                                os_hostname = "prov-node-10",
                                status = "registered"))
hb_st <- cops_agent_heartbeat(list(
  agent_id = "agent-hb10", hostname = "prov-node-10",
  bmc_provision = list(state = "failed", reason = "no_inband_device",
                       attempted_at = "2026-12-06T01:30:00Z")))
expect(isTRUE(hb_st$ok), "heartbeat carrying bmc_provision is accepted")
stored <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
psrec <- stored$node_provision$`prov-node-10`
expect(identical(psrec$state, "failed") &&
       identical(psrec$reason, "no_inband_device"),
       "bmc_provision status lands keyed by the enrolled name")
expect(is.null(psrec$password),
       "status records never carry secret material")
# A malformed status is refused by the store but never rejects the beat.
hb_st_bad <- cops_agent_heartbeat(list(
  agent_id = "agent-hb10", hostname = "prov-node-10",
  bmc_provision = list(state = "exploded", reason = "x")))
expect(isTRUE(hb_st_bad$ok),
       "malformed bmc_provision never rejects the heartbeat")
stored <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(stored$node_provision$`prov-node-10`$reason,
                 "no_inband_device"),
       "refused status leaves the prior record untouched")
# A credential landing clears the stale failure status.
hb_heal <- cops_agent_heartbeat(list(
  agent_id = "agent-hb10", hostname = "prov-node-10",
  bmc_account = list(username = "cops", password = "gen-secret-healed",
                     account_id = "acct-hb10-h")))
expect(isTRUE(hb_heal$ok), "healing credential beat merges")
stored <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
expect(is.null(stored$node_provision$`prov-node-10`),
       "a stored credential clears the node's failure status")
# Status keying follows the same enrolled-name rule as credentials — a
# forged payload hostname cannot write another node's status record.
# (Runs last: the spoof beat converges canonical_hostname, so no later
# assertion in this chain may depend on the enrolled name.)
hb_st2 <- cops_agent_heartbeat(list(
  agent_id = "agent-hb10", hostname = "prov-node-10",
  bmc_provision = list(state = "failed", reason = "commit_failed")))
expect(isTRUE(hb_st2$ok), "status re-report after heal merges")
hb_st_spoof <- cops_agent_heartbeat(list(
  agent_id = "agent-hb10", hostname = "victim-node",
  bmc_provision = list(state = "failed", reason = "no_user_slot")))
stored <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
expect(is.null(stored$node_provision$`victim-node`),
       "a forged hostname never keys the provision-status store")
expect(identical(stored$node_provision$`prov-node-10`$reason,
                 "no_user_slot"),
       "the spoof beat still keys by the PRE-beat enrolled name")
# An unsafe account payload is refused by the store but never rejects the
# heartbeat itself.
hb5 <- cops_agent_heartbeat(list(
  agent_id = "agent-hb1", hostname = "rhel-prod-a",
  bmc_account = list(username = "bad;user", password = "x")))
expect(isTRUE(hb5$ok),
       "an invalid bmc_account never rejects the heartbeat")
stored <- jsonlite::fromJSON(creds_path, simplifyVector = FALSE)
expect(identical(stored$node_credentials$`rhel-prod-a`$password,
                 "attacker-secret"),
       "the invalid report left the stored record untouched")

# --- ssh_access heartbeat delivery ------------------------------------------
# The agent reports ssh host PUBLIC keys; the R drain signs them under the
# host CA keyed by the ENROLLED hostname and replies with the material —
# converging to a {serial} marker once the agent applies it.
source(file.path(repo, "R", "services", "ssh_ca_service.R"))
ssh_ca_dir <- file.path(tmp, "ssh-ca")
# The real cops_site() would resolve the production default
# (/etc/cops-hpc-ops/ssh-ca) — pin the resolver at the fixture dir so the
# test never writes CA material outside the repo.
cops_ssh_ca_dir <- function() ssh_ca_dir
nkey <- file.path(tmp, "node_host_key")
invisible(system2("ssh-keygen",
                  c("-t", "ed25519", "-f", nkey, "-N", "''", "-q")))
npub <- readLines(paste0(nkey, ".pub"))[1]
hb_ssh <- cops_agent_heartbeat(list(
  agent_id = "agent-hb1", hostname = "rhel-prod-a",
  ssh_access = list(applied_serial = "", host_keys = list(list(
    file = "ssh_host_ed25519_key.pub", type = "ssh-ed25519",
    key = npub)))))
expect(isTRUE(hb_ssh$ok), "heartbeat carrying ssh_access is accepted")
expect(!is.null(hb_ssh$data$ssh) &&
       nzchar(hb_ssh$data$ssh$serial %||% ""),
       "ssh reply carries signed material")
expect(!is.null(hb_ssh$data$ssh$host_certificates$`ssh_host_ed25519_key.pub`),
       "reply carries a HostCertificate for the reported key")
expect(grepl("^ssh-ed25519 ", hb_ssh$data$ssh$user_ca %||% ""),
       "reply carries the user CA pubkey")
srec <- jsonlite::fromJSON(
  file.path(ssh_ca_dir, "nodes", "rhel-prod-a.json"),
  simplifyVector = FALSE)
expect(identical(srec$host, "rhel-prod-a") &&
       identical(srec$serial, hb_ssh$data$ssh$serial),
       "ssh record is keyed by the enrolled hostname")
# Converged: reporting the applied serial yields a bare marker.
hb_cv <- cops_agent_heartbeat(list(
  agent_id = "agent-hb1", hostname = "rhel-prod-a",
  ssh_access = list(applied_serial = hb_ssh$data$ssh$serial,
                    host_keys = list(list(
                      file = "ssh_host_ed25519_key.pub",
                      type = "ssh-ed25519", key = npub)))))
expect(is.null(hb_cv$data$ssh$host_certificates) &&
       identical(hb_cv$data$ssh$serial, hb_ssh$data$ssh$serial),
       "converged ssh reply is a bare {serial} marker")
# A malformed request never signs and never rejects the beat.
hb_bad <- cops_agent_heartbeat(list(
  agent_id = "agent-hb1", hostname = "rhel-prod-a",
  ssh_access = list(applied_serial = "",
                    host_keys = list(list(file = "x", type = "y",
                                          key = "garbage")))))
expect(isTRUE(hb_bad$ok),
       "an invalid ssh_access never rejects the heartbeat")

# --- Heartbeat slurm_* precedence ---------------------------------------------
# Once the controller identity-map owns slurm_* (authoritative), a heartbeat
# reporting a different os_hostname must not overwrite it and must not spam
# authoritative fields — heartbeat values are bootstrap hints, not authority.
con2 <- cops_registry_db(); cops_registry_init(con2)
cops_registry_upsert_asset(list(asset_id = "node-hb2", agent_id = "agent-hb2",
                                status = "registered"))
hb3 <- cops_agent_heartbeat(list(
  agent_id = "agent-hb2", profile = "compute", hostname = "os-name-7",
  version = "1.0.0-1", health = list(status = "ok")))
expect(isTRUE(hb3$ok), "second agent heartbeat accepted")
a2 <- cops_registry_get_asset("node-hb2", con2)
expect_equal(a2$slurm_name, "os-name-7",
             "empty slurm_name is seeded from the heartbeat hostname")

# Controller identity-map now supplies the authoritative NodeName.
cops_identity_merge_field("node-hb2", "slurm_name", "slurmNode7",
                          "slurm-controller:ctrl01", "authoritative", con2)
a2 <- cops_registry_get_asset("node-hb2", con2)
expect_equal(a2$slurm_name, "slurmNode7",
             "authoritative controller map owns slurm_name")

# Heartbeat flap check: agent still reports its os hostname — the
# authoritative value must survive repeated beats.
for (i in 1:3) cops_agent_heartbeat(list(
  agent_id = "agent-hb2", profile = "compute", hostname = "os-name-7",
  version = "1.0.0-1", health = list(status = "ok")))
a2 <- cops_registry_get_asset("node-hb2", con2)
expect_equal(a2$slurm_name, "slurmNode7",
             "heartbeat cannot overwrite authoritative slurm_name")

fleet <- cops_agent_fleet()
expect("node-hb1" %in% fleet$asset_id, "fleet lists registered agents")

# Edge heartbeat queue: the API fast path queues identity-changed payloads;
# the drain deep-merges the latest payload per agent and clears the queue.
con3 <- cops_registry_db()
cops_registry_exec(con3,
  "INSERT INTO heartbeat_queue (payload, queued_at) VALUES (?, ?), (?, ?)",
  list(jsonlite::toJSON(list(agent_id = "agent-q1", hostname = "queued-1",
                            version = "1.0.0-1"), auto_unbox = TRUE),
       "2026-01-01T00:00:00Z",
       jsonlite::toJSON(list(agent_id = "agent-q1", hostname = "queued-1b",
                            version = "1.0.0-2"), auto_unbox = TRUE),
       "2026-01-01T00:00:01Z"))
DBI::dbDisconnect(con3)
expect_equal(cops_agent_heartbeat_drain(), 1L,
             "drain processes latest payload per agent only")
con4 <- cops_registry_db()
expect_equal(DBI::dbGetQuery(con4,
  "SELECT COUNT(*) n FROM heartbeat_queue")$n, 0L, "queue emptied")
aq <- cops_registry_find_asset("agent_id", "agent-q1", con4)
expect_equal(aq[[1]]$os_hostname, "queued-1b",
             "drain applied the newest queued identity")
DBI::dbDisconnect(con4)

# Update job lifecycle records states in order.
job_id <- cops_agent_update_job_create("node-hb1", "tester", "1.1.0-1")
expect(is.character(job_id) && nzchar(job_id), "update job created")
cops_agent_update_job_state(job_id, "DISPATCHED")
cops_agent_update_job_state(job_id, "VERIFYING")
jobs <- cops_agent_update_jobs("node-hb1")
expect_equal(jobs$state[1L], "VERIFYING", "job state advances")

# Regression: on a pre-v4 database update_jobs exists WITHOUT
# parent_id/request_id.  cops_registry_init() must add the columns BEFORE
# creating idx_update_jobs_parent — creating the index first aborts init
# with "no such column: parent_id" (the live Kive/Shiny crash).
mig_db <- file.path(tmp, "pre-v4-registry.sqlite")
con_mig <- DBI::dbConnect(RSQLite::SQLite(), mig_db)
DBI::dbExecute(con_mig, "CREATE TABLE update_jobs (
  job_id TEXT PRIMARY KEY, asset_id TEXT NOT NULL, requested_by TEXT,
  desired_version TEXT, channel TEXT, state TEXT DEFAULT 'QUEUED',
  detail TEXT, created_at TEXT, dispatched_at TEXT, finished_at TEXT)")
DBI::dbExecute(con_mig, "INSERT INTO update_jobs
  (job_id, asset_id, state, created_at)
  VALUES ('job-legacy-1', 'asset-x', 'FAILED', '2026-01-01')")
DBI::dbExecute(con_mig, "PRAGMA user_version = 3")
cops_registry_init(con_mig)   # must not raise
mcols <- DBI::dbListFields(con_mig, "update_jobs")
expect(all(c("request_id", "parent_id", "attempt", "error_code",
             "preflight_json") %in% mcols),
       "pre-v4 update_jobs gains v4 columns during init")
expect_equal(DBI::dbGetQuery(con_mig, "PRAGMA user_version")[[1L]],
             COPS_REGISTRY_SCHEMA_VERSION,
             "pre-v4 registry stamped at current schema version")
legacy_row <- DBI::dbGetQuery(con_mig,
  "SELECT request_id, parent_id, attempt FROM update_jobs")
expect_equal(legacy_row$parent_id, "job-legacy-1",
             "legacy row backfills parent_id = job_id")
DBI::dbDisconnect(con_mig)

cat("agent identity tests: OK\n")
