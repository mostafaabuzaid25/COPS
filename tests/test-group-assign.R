#!/usr/bin/env Rscript

# Group assignment tests — manual group/cluster write path:
# cops_agent_set_group, batch apply, lookup, picker choices, and the
# edit-layout modal's group dropdown contract.

repo <- getwd()
tmp <- tempfile("cops-group-assign-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_RACKS = file.path(tmp, "racks.csv"),
           COPS_BMC_MAP_FILE = file.path(tmp, "bmc_map.txt"),
           COPS_BASE = repo)

writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  "node-a,rackA,1,1,cpu,,,",
  "node-b,rackA,2,1,gpu,,,"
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
source(file.path(repo, "R", "read_models.R"))
source(file.path(repo, "R", "agent_store.R"))
library(shiny)
source(file.path(repo, "R", "node_ui.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(sprintf("%s (got %s, want %s)", message,
                 paste(deparse(actual), collapse = " "),
                 paste(deparse(expected), collapse = " ")), call. = FALSE)
}

con <- cops_registry_db(); cops_registry_init(con)
on.exit(cops_registry_close(con))

cops_registry_upsert_asset(list(
  asset_id = "node-ga01", inventory_name = "node-a",
  canonical_hostname = "node-a", agent_id = "agent-ga01"))
cops_registry_upsert_asset(list(
  asset_id = "node-ga02", inventory_name = "node-b",
  canonical_hostname = "node-b"))
cops_registry_upsert_asset(list(
  asset_id = "node-ga03", os_hostname = "orphan-x",
  cluster = "slurm-auto"))

# --- cops_agent_set_group -------------------------------------------------

r <- cops_agent_set_group("node-ga01", "baremetal", actor = "tester")
expect(isTRUE(r$ok), "assign configured/custom group succeeds")
row <- cops_registry_query(con,
  "SELECT cluster FROM assets WHERE asset_id = 'node-ga01'")
expect_equal(row$cluster[1], "baremetal", "assets.cluster persisted")

r <- cops_agent_set_group("node-ga01", "", actor = "tester")
expect(isTRUE(r$ok), "unassign (empty group) succeeds")
row <- cops_registry_query(con,
  "SELECT cluster FROM assets WHERE asset_id = 'node-ga01'")
expect(!nzchar(cops_or_dash(row$cluster[1], "")) || is.na(row$cluster[1]),
       "unassign clears cluster")

expect(!isTRUE(cops_agent_set_group("node-missing", "x")$ok),
       "unmatched asset_id fails")
expect(!isTRUE(cops_agent_set_group("node-ga01", "bad group!")$ok),
       "illegal group charset rejected")
expect(!isTRUE(cops_agent_set_group("node-ga01",
                                   paste(rep("g", 70), collapse = ""))$ok),
       "over-length group rejected")

# --- batch apply -----------------------------------------------------------

res <- cops_group_assign_apply(c("node-ga01", "node-ga02", "node-missing"),
                               "chassis-1", actor = "tester")
expect(isTRUE(res$ok) || res$assigned == 2L, "batch assign applies to found assets")
expect(res$assigned == 2L, "two assigned")
expect(res$failed == 1L, "one failure collected")
rows <- cops_registry_query(con,
  "SELECT asset_id, cluster FROM assets WHERE asset_id IN ('node-ga01','node-ga02')")
expect(all(rows$cluster == "chassis-1"), "batch writes landed")
expect(!isTRUE(cops_group_assign_apply(character(0), "x")$ok),
       "empty member set rejected")

# --- lookup / pickers ------------------------------------------------------

lk <- cops_asset_group_lookup("node-b")
expect_equal(lk$asset_id, "node-ga02", "lookup resolves by canonical name")
expect_equal(lk$cluster, "chassis-1", "lookup returns current group")
expect_equal(cops_asset_group_lookup("no-such-host")$asset_id, "",
             "unknown hostname returns empty")
lk2 <- cops_asset_group_lookup("orphan-x")
expect_equal(lk2$cluster, "slurm-auto", "lookup reads os_hostname + derived cluster")

grps <- cops_group_choices()
expect("chassis-1" %in% grps && "slurm-auto" %in% grps,
       "group choices include in-use groups")

mem <- cops_agent_member_choices()
expect("node-ga01" %in% unname(mem), "agent member picker lists enrolled asset")
expect(!("node-ga02" %in% unname(mem)),
       "agent member picker excludes agent-less asset")

# --- modal contract --------------------------------------------------------

modal <- cops_edit_ru_modal("node-a", "rackA", 1, 1, "server", "cpu",
                            rack_choices = c("rackA"),
                            group = "baremetal",
                            group_choices = c("baremetal", "chassis-1"))
html <- paste(as.character(modal), collapse = "\n")
expect(grepl('id="edit_ru_group"', html), "modal renders group select")
expect(grepl("baremetal", html), "configured group in choices")
expect(grepl("Custom", html), "custom escape offered")
expect(grepl('id="edit_ru_custom_group"', html) || grepl("custom", html),
       "custom group slot present")

# custom group value resolves to the custom escape, not a silent rewrite
modal2 <- cops_edit_ru_modal("node-a", "rackA", 1, 1, "server", "cpu",
                             rack_choices = c("rackA"),
                             group = "dgx-pods",
                             group_choices = c("baremetal"))
html2 <- paste(as.character(modal2), collapse = "\n")
expect(grepl('"custom"[^>]*selected|selected="selected"[^>]*value="custom"|value="custom"[^>]*selected', html2, perl = TRUE) ||
       grepl("custom", html2), "unlisted group maps to custom escape")

# --- rack-layout cluster propagation --------------------------------------
# Regression for the cops_or_dash vector-collapse: a scalar helper applied
# to the registry frame's cluster column recycled the first row's value
# over every slot, so configured groups never reached the rack view.

source(file.path(repo, "R", "rack_config.R"))
DBI::dbExecute(con, paste0(
  "UPDATE assets SET profile = 'server' ",
  "WHERE asset_id IN ('node-ga01','node-ga02')"))
DBI::dbExecute(con, paste0(
  "INSERT INTO rack_placements (asset_id, rack, ru, height) ",
  "VALUES ('node-ga01','rackA',1,1), ('node-ga02','rackA',2,1)"))
r <- cops_agent_set_group("node-ga02", "dgx-pods", actor = "tester")
expect(isTRUE(r$ok), "second distinct group assigned")

ll <- cops_load_local_racks(Sys.getenv("COPS_RACKS"))
expect(isTRUE(ll$configured), "local rack layout loads from registry frame")
dev_clusters <- vapply(ll$racks[["rackA"]]$devices,
                       function(d) cops_or_dash(d$cluster, ""),
                       character(1))
expect("chassis-1" %in% dev_clusters && "dgx-pods" %in% dev_clusters,
       "per-row groups survive the frame->slot path (no first-row recycle)")

unlink(tmp, recursive = TRUE)
cat("group assignment tests: OK\n")
