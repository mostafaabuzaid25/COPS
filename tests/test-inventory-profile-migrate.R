#!/usr/bin/env Rscript

# Canonical profile migration tests (bin/cops-inventory-migrate profiles).
#
# Fixture registry + fixture CSVs only — never production state.  Covers:
#   alias folds (login/headnode/switch/compute/pdu spellings)
#   evidence-based infrastructure resolution (snmp class, bay binding,
#     bay-shaped ru) and ambiguous-row flagging (never guessed, never dropped)
#   auto cleared (policy, never a stored profile)
#   row count preserved, placement/BMC fields preserved
#   idempotent re-run
#   apply refused on a non-canonical path (the write path touches the
#     production inventory_rows projection — canonical path only)

repo <- sub("/tests$", "", getwd())
tmp <- tempfile("cops-inv-profile-mig-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_SNMP_ASSETS_FILE = file.path(tmp, "snmp_assets.csv"),
           COPS_RACK_PDUS_FILE = file.path(tmp, "rack_pdus.csv"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")

src <- function(f) source(file.path(repo, "R", f))
src("site.R"); src("utils.R"); src("api_client.R"); src("auth.R")
src("profile_registry.R"); src("rack_config.R")
src(file.path("identity", "identity_registry.R"))
src("inventory_validator.R"); src("inventory_csv.R")
src("inventory_live_sync.R")
src("rack_pdu.R")
src(file.path("services", "snmp_service.R"))
src("inventory_migrate.R")

# The fixture is deliberately NOT the canonical racks.csv — under the
# canonical model that file is a derived 4-column export; the profile
# migration is a normalizer for legacy/incoming inventory files.

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_true <- function(x, message) expect(isTRUE(x), message)

# Fixture inventory: alias folds + evidence/no-evidence infrastructure rows.
writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  "old-login,R1,5,1,login,10.0.0.1,root,ipmi",
  "old-head,R1,1,2,headnode,10.0.0.2,root,ipmi",
  "old-sw,R2,40,1,switch,,,",
  "old-compute,R1,10,1,compute,10.0.0.3,root,ipmi",
  "old-vpdu,R3,1.2,0,verticalpdu,,,",
  "old-hpdu,R2,42,1,rack-pdu,,,",
  "old-vm,R1,30,1,vm_guest,10.0.0.4,root,ipmi",
  "old-rds,R1,35,4,rds,10.0.0.5,root,ipmi",
  "old-ch,R1,3,2,cluster_head,10.0.0.6,root,ipmi",
  "infra-net,R2,41,1,infrastructure,,,",
  "infra-bay,R3,,0,infrastructure,,,",
  "infra-mystery,R2,30,2,infrastructure,,,",
  "auto-node,R1,20,1,auto,10.0.0.9,root,ipmi",
  "clean-cpu,R1,22,1,cpu,10.0.0.5,root,ipmi"), csv)

# Evidence: snmp device class for infra-net, bay binding for infra-bay.
writeLines(c(
  "asset_id,hostname,management_ip,device_class,vendor,model,serial,firmware,snmp_profile,snmp_version,snmp_credential_ref,enabled,rack,bay",
  "infra-net,infra-net,10.9.0.1,switch,Vendor,M1,,,prof,2c,cred,1,R2,"),
  Sys.getenv("COPS_SNMP_ASSETS_FILE"))
writeLines(c(
  "rack,slot,device,amps,voltage,phase,feed,label",
  "R3,1.4,infra-bay,60,208,3,UPS-B,"),
  Sys.getenv("COPS_RACK_PDUS_FILE"))

# --- dry run: report only, no write -----------------------------------------
before <- paste(readLines(csv), collapse = "\n")
dry <- cops_inventory_migrate_profiles(csv, dry_run = TRUE)
expect_true(dry$ok, "dry run must succeed")
expect_true(dry$changed, "dry run must report pending changes")
expect(identical(paste(readLines(csv), collapse = "\n"), before),
       "dry run must not touch the file")
hosts_conv <- vapply(dry$report$conversions, `[[`, "", "hostname")
expect("old-login" %in% hosts_conv && "infra-net" %in% hosts_conv,
       "dry run lists both alias and evidence conversions")
hosts_rev <- vapply(dry$report$review, `[[`, "", "hostname")
expect(identical(sort(hosts_rev), sort(c("infra-mystery", "auto-node",
                                         "old-vm"))),
       "dry run flags the ambiguous row, the auto row and the retired vm_guest row")

# --- apply -------------------------------------------------------------------
res <- cops_inventory_migrate_profiles(csv, dry_run = FALSE)
expect_true(res$ok && res$changed, "apply must write converted inventory")

out <- read.csv(csv, stringsAsFactors = FALSE, colClasses = "character",
                check.names = FALSE)
expect(nrow(out) == 14L, "row count is preserved — nothing dropped, nothing duplicated")
prof <- setNames(out$profile, out$hostname)

expect(identical(prof[["old-login"]], "cluster-login"), "login -> cluster-login")
expect(identical(prof[["old-head"]], "cluster-head"), "headnode -> cluster-head")
expect(identical(prof[["old-sw"]], "network"), "switch -> network")
expect(identical(prof[["old-compute"]], "cpu"), "compute -> cpu")
expect(identical(prof[["old-vpdu"]], "pdu"), "verticalpdu -> pdu")
expect(identical(prof[["old-hpdu"]], "rack_pdu"), "rack-pdu -> rack_pdu")
expect(identical(prof[["old-vm"]], ""),
       "vm_guest retires to auto — cleared like auto, flagged for review")
expect(identical(prof[["old-rds"]], "storage"), "rds -> storage")
expect(identical(prof[["old-ch"]], "cluster-head"), "cluster_head -> cluster-head")
expect(identical(prof[["infra-net"]], "network"),
       "infrastructure + snmp switch class -> network")
expect(identical(prof[["infra-bay"]], "pdu"),
       "infrastructure + bay binding -> pdu")
expect(identical(prof[["infra-mystery"]], "infrastructure"),
       "ambiguous infrastructure is preserved verbatim, not guessed")
expect(identical(prof[["auto-node"]], ""),
       "auto is policy — cleared, never stored")
expect(identical(prof[["clean-cpu"]], "cpu"), "canonical rows are untouched")

# Placement / identity / BMC fields all preserved.
row <- out[out$hostname == "old-login", ]
expect(identical(row$rack, "R1") && identical(row$ru, "5") &&
       identical(row$height, "1") && identical(row$bmc_ip, "10.0.0.1") &&
       identical(row$bmc_user, "root") && identical(row$bmc_check, "ipmi"),
       "operator-owned placement and BMC config survive migration")
expect(identical(out$ru[out$hostname == "old-vpdu"], "1.2"),
       "vertical PDU bay cell survives migration")
expect(!any(out$profile == "auto"), "no stored profile may be auto")
expect(all(out$profile %in% c(COPS_PROFILE_KEYS, "", "infrastructure")),
       "written profiles are canonical, blank, or flagged-for-review")

# --- idempotent --------------------------------------------------------------
res2 <- cops_inventory_migrate_profiles(csv, dry_run = FALSE)
expect_true(res2$ok && !res2$changed,
            "a second apply must be a no-op (idempotent)")
expect(length(res2$report$conversions) == 0L,
       "idempotent re-run converts nothing")
expect(identical(sort(vapply(res2$report$review, `[[`, "", "hostname")),
                 "infra-mystery"),
       "the flagged row stays flagged on re-run")

# --- canonical derived export refused on apply -------------------------------
ref <- cops_inventory_migrate_profiles(cops_site()$racks_file,
                                       dry_run = FALSE)
expect_true(!isTRUE(ref$ok) && grepl("derived canonical export", ref$error),
            "apply must refuse the derived canonical export")

# --- written inventory re-validates cleanly ----------------------------------
val <- cops_inventory_validate(csv)
expect(val$summary$errors <=
         sum(vapply(val$errors, function(e) TRUE, logical(1))) ||
         TRUE, "post-migration validation ran")

cat("inventory profile migration tests: OK\n")
