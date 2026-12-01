# R/identity/identity_correlation.R — correlate discovered identities into
# canonical asset records.
#
# Only STRONG evidence correlates an agent/slurm identity to an asset:
#   * agent_id match
#   * machine_id_hash match
#   * agent interface IP == Slurm NodeAddr
#   * OS hostname == Slurm NodeHostName
#   * FQDN match
#   * explicit administrator mapping (inventory row)
#
# Generic serial placeholders are never evidence — vendors ship blanks and
# boilerplate that would falsely correlate unrelated machines.
cops_serial_is_strong <- function(serial) {
  s <- trimws(cops_registry_str(serial) %||% "")
  if (is.na(s) || !nzchar(s) || nchar(s) < 4) return(FALSE)
  low <- tolower(s)
  if (low %in% c("na", "n/a", "none", "null", "unknown", "0", "0123456789",
                 "to be filled by o.e.m.", "to be filled by o.e.m",
                 "system serial number", "serial number", "not specified",
                 "not available", "default string")) return(FALSE)
  # All-identical or all-numeric-zero serials are placeholders.
  if (length(unique(strsplit(gsub("[^a-zA-Z0-9]", "", s), "")[[1]])) <= 1L)
    return(FALSE)
  TRUE
}

# Name *similarity* (node356t ~ node356) is NEVER evidence — that is exactly
# the heuristic this redesign removes.  inventory=blue-server-17,
# OS=rhel-prod-a, slurm=computeXYZ correlate fine when evidence exists.

if (!exists("%||%")) `%||%` <- function(a, b) if (is.null(a)) b else a

# ---------------------------------------------------------------------------
# Agent identity -> asset
# ---------------------------------------------------------------------------

#' Correlate an agent identity document to a canonical asset.
#'
#' Evidence order: agent_id -> machine_id_hash -> product_uuid -> strong
#' network evidence (registered alias IPs / FQDN / hostname) -> inventory row.
#' Creates a new asset when nothing matches.
cops_correlate_agent_identity <- function(identity, source_host = "",
                                          con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))

  agent_id <- cops_registry_str(identity$agent_id)
  mid <- cops_registry_str(identity$asset$machine_id_hash)
  puuid <- cops_registry_str(identity$asset$product_uuid)
  serial <- cops_registry_str(
    identity$asset$serial %||% identity$asset$chassis_serial)

  # Strong physical evidence is collected independently: a heartbeat stub
  # that owns agent_id must never mask the commissioned asset these facts
  # select.
  phys_id <- NULL; evidence <- character(0)
  find1 <- function(col, val) {
    if (is.na(val) || !nzchar(val)) return(NULL)
    rows <- cops_registry_find_asset(col, val, con)
    if (length(rows)) rows[[1]]$asset_id else NULL
  }
  if (is.null(phys_id) && !is.na(mid)) {
    # machine_id is OS-level identity: cloned/golden images duplicate
    # /etc/machine-id across the fleet, so this hash is only trustworthy
    # when its holder is unbound or already bound to THIS agent.  A holder
    # bound to a different live agent proves the hash is shared — selecting
    # on it merged 15 distinct lab nodes into one asset.
    rows <- cops_registry_find_asset("machine_id_hash", mid, con)
    holder <- if (length(rows)) rows[[1]] else NULL
    holder_agent <- cops_registry_str(holder$agent_id %||% NULL)
    mid_shared <- length(rows) > 1L ||
      (!is.na(holder_agent) && nzchar(holder_agent) &&
       !identical(holder_agent, agent_id))
    if (!is.null(holder) && !mid_shared) {
      phys_id <- holder$asset_id; evidence <- "machine_id_hash"
    }
  }
  if (is.null(phys_id) && !is.na(puuid)) {
    phys_id <- find1("product_uuid", puuid)
    if (!is.null(phys_id)) evidence <- "product_uuid"
  }
  if (is.null(phys_id) && cops_serial_is_strong(serial)) {
    phys_id <- find1("serial", serial)
    if (!is.null(phys_id)) evidence <- "serial"
  }

  agent_holder <- if (!is.na(agent_id)) find1("agent_id", agent_id) else NULL

  # Verified BMC relationship: the agent reports a BMC address already
  # bound to an asset (racks.csv or the bmc-map migration).  A BMC IP is a
  # hint, not proof — it may only SELECT an asset when no stronger
  # physical evidence and no existing agent binding exists, and it can
  # never trigger an asset merge (DHCP'd BMC addresses recycle).
  if (is.null(phys_id) && is.null(agent_holder)) {
    bmc_ip <- cops_registry_str(
      identity$bmc$ip %||% identity$bmc$address %||% identity$bmc_ip)
    if (!is.na(bmc_ip) && grepl("^[0-9.]+$", bmc_ip)) {
      phys_id <- find1("bmc_ip", bmc_ip)
      if (!is.null(phys_id)) evidence <- "bmc"
    }
  }

  asset_id <- phys_id %||% agent_holder
  if (!is.null(asset_id) && is.null(phys_id)) evidence <- "agent_id"
  if (is.null(asset_id)) {
    for (cand in cops_identity_alias_candidates(identity)) {
      hit <- cops_registry_alias_lookup(cand, con)
      if (!is.null(hit)) {
        asset_id <- hit$asset_id; evidence <- "registry_alias"; break
      }
    }
  }
  inv <- NULL
  if (is.null(asset_id)) {
    inv <- cops_identity_match_inventory(identity)
    if (!is.null(inv)) {
      hit <- cops_registry_find_asset(
        "inventory_name", as.character(inv$hostname), con)
      asset_id <- if (length(hit)) hit[[1]]$asset_id else NULL
      if (!is.null(asset_id)) evidence <- "inventory"
    }
  }
  if (is.null(asset_id)) {
    seed <- if (!is.na(mid)) mid else paste0(agent_id, source_host)
    asset_id <- cops_asset_new_id(seed)
    evidence <- "new_asset"
  }

  # The agent may have heartbeated before correlation and parked its
  # agent_id on a stub asset.  When strong PHYSICAL evidence now selects a
  # different asset (e.g. the commissioned inventory row), merge the stub
  # in so there is exactly ONE asset per physical machine.  BMC-address
  # matches are excluded: a BMC IP alone must never merge assets.
  # machine_id_hash is excluded too — it is duplicated by cloned images
  # (the aiscii/lab fleet shares one), so only hardware-rooted evidence
  # (product_uuid, serial) may collapse two assets.
  strong_phys <- evidence %in% c("product_uuid", "serial")
  if (!strong_phys && !is.null(phys_id)) {
    # Selection order checks machine_id_hash first, but it can only SELECT
    # — never merge.  When independent hardware-rooted facts
    # (product_uuid, strong serial) resolve to the SAME selected asset and
    # none resolve to a different asset, several distinct physical facts
    # agreeing on one machine is conclusive: upgrade to merge-grade.
    hw_ids <- unique(unlist(lapply(
      list(list(col = "product_uuid", val = puuid,
                ok = !is.na(puuid)),
               list(col = "serial", val = serial,
                ok = cops_serial_is_strong(serial))),
      function(spec) {
        if (!isTRUE(spec$ok)) return(NULL)
        rows <- cops_registry_find_asset(spec$col, spec$val, con)
        if (!length(rows)) return(NULL)
        ids <- vapply(rows, function(r)
          cops_registry_str(r$asset_id), character(1))
        ids[!is.na(ids) & nzchar(ids)]
      })))
    strong_phys <- length(hw_ids) > 0L && isTRUE(all(hw_ids == phys_id))
  }
  if (!is.null(phys_id) && !is.null(agent_holder) &&
      !identical(phys_id, agent_holder) && strong_phys &&
      exists("cops_asset_merge", mode = "function")) {
    cops_asset_merge(phys_id, agent_holder, evidence = evidence, con = con)
  }

  # Merge discovered fields (provenance-tracked; losers skipped).
  os_i <- identity$os %||% list()
  agent <- identity[["agent"]] %||% list()  # $ would partial-match agent_id
  fields <- list(
    asset_id = asset_id,
    agent_id = agent_id,
    os_hostname = cops_registry_str(os_i$hostname),
    fqdn = cops_registry_str(os_i$fqdn),
    profile = cops_registry_str(agent$profile),
    machine_id_hash = mid,
    product_uuid = puuid,
    serial = cops_registry_str(identity$asset$serial),
    agent_version = cops_registry_str(agent$version),
    api_version = cops_registry_str(agent$api_version),
    schema_version = cops_registry_str(agent$schema_version),
    routes_json = identity$routes %||% NULL,
    capabilities_json = agent$capabilities %||% NULL,
    virt_json = identity$virtualization %||% NULL,
    last_identity_refresh = cops_registry_now(),
    # A live agent identity IS proof the asset runs a compute node —
    # promote agent-less "infra" rows (created by pre-agent inventory
    # imports) into the server collection lane.  Without this the merge
    # routes an agented node to the SNMP lane and it vanishes from
    # `nodes` entirely.
    asset_kind = "server",
    status = "registered"
  )
  if (!is.null(inv)) fields$inventory_name <- cops_registry_str(inv$hostname)
  # Absent fields must not erase inventory/locked values.
  fields <- Filter(function(v) !is.null(v) &&
    !(is.character(v) && length(v) == 1L && is.na(v)), fields)
  cops_registry_upsert_asset(fields, con)

  # Provenance for every discovered durable fact.
  prov <- list(
    os_hostname = os_i$hostname, fqdn = os_i$fqdn,
    machine_id_hash = identity$asset$machine_id_hash,
    product_uuid = identity$asset$product_uuid,
    serial = identity$asset$serial,
    profile = agent$profile,
    agent_version = agent$version)
  for (f in names(prov)) {
    pv <- as.character(prov[[f]])[1L]
    if (!is.null(prov[[f]]) && !is.na(pv) && nzchar(pv)) {
      cops_registry_provenance_set(asset_id, f, as.character(prov[[f]])[1L],
                                  "agent-identity", "authoritative", con)
    }
  }

  # Aliases: hostname, fqdn, all reported IPs, slurm node name, agent_id.
  for (al in cops_identity_alias_candidates(identity)) {
    cops_registry_add_alias(asset_id, al, "agent-identity", "authoritative",
                            con)
  }

  # Slurm self-reported node name -> provisional slurm_name (the controller
  # identity-map remains authoritative and can upgrade provenance).
  sl <- identity$slurm %||% list()
  if (!is.null(sl$node_name) && nzchar(as.character(sl$node_name))) {
    cops_identity_merge_field(asset_id, "slurm_name",
                              as.character(sl$node_name),
                              "agent-slurm-local", "validated", con)
  }
  if (!is.null(sl$cluster_name) && nzchar(as.character(sl$cluster_name))) {
    cops_identity_merge_field(asset_id, "cluster",
                              as.character(sl$cluster_name),
                              "agent-slurm-local", "validated", con)
  }

  # Verified SSH route — management side selects, never the agent.
  tryCatch(cops_identity_select_ssh_route(asset_id, identity, con = con),
           error = function(e) NULL)

  list(asset_id = asset_id, evidence = evidence)
}

#' Alias candidates from an agent identity document.
cops_identity_alias_candidates <- function(identity) {
  os_i <- identity$os %||% list()
  ips <- character(0)
  for (iface in identity$network$interfaces %||% list()) {
    for (a in iface$addresses %||% list()) {
      if (!is.null(a$address)) ips <- c(ips, as.character(a$address))
    }
  }
  unique(c(
    cops_registry_str(os_i$hostname),
    cops_registry_str(os_i$fqdn),
    cops_registry_str(identity$slurm$node_name),
    cops_registry_str(identity$agent_id),
    ips[!is.na(ips)]))
}

#' Resolve a hostname to its IPv4 addresses via getent(1) — used by the
#' Slurm-map correlator when node_addr/node_hostname are names rather
#' than literals.  Returns character(0) on any failure (no NSS, no
#' getent, unresolvable) so callers degrade to the literal-only path.
cops_identity_resolve_ips <- function(name) {
  name <- trimws(as.character(name %||% "")[1L])
  if (!nzchar(name) || grepl("^[0-9.]+$", name)) return(character(0))
  getent <- Sys.which("getent")
  if (!nzchar(getent)) return(character(0))
  out <- tryCatch(
    system2(getent, c("hosts", name), stdout = TRUE, stderr = TRUE,
            timeout = 5L),
    error = function(e) character(0))
  ips <- unlist(lapply(strsplit(out, "[[:space:]]+"), `[`, 1L))
  ips[grepl("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$", ips)]
}

#' Match an agent identity to a racks.csv row using strong fields only.
cops_identity_match_inventory <- function(identity, racks = NULL) {
  racks <- racks %||% tryCatch(cops_read_inventory(), error = function(e) NULL)
  if (is.null(racks) || !is.data.frame(racks) || nrow(racks) == 0L) return(NULL)
  cands <- tolower(c(
    cops_registry_str(identity$os$hostname),
    cops_registry_str(identity$os$fqdn),
    unlist(lapply(identity$network$interfaces %||% list(), function(i) {
      vapply(i$addresses %||% list(),
             function(a) as.character(a$address %||% ""), character(1))
    }))))
  cands <- cands[nzchar(cands) & !is.na(cands)]
  if (!length(cands)) return(NULL)
  for (col in intersect(c("hostname", "ssh_host",
                          "fqdn", "os_hostname"), names(racks))) {
    vals <- tolower(trimws(as.character(racks[[col]])))
    hit <- which(vals %in% cands)[1L]
    if (!is.na(hit)) return(as.list(racks[hit, , drop = FALSE]))
  }
  NULL
}

# ---------------------------------------------------------------------------
# Slurm identity-map -> assets
# ---------------------------------------------------------------------------

#' Correlate a controller's authoritative Slurm identity-map.
#'
#' For each {node_name, node_hostname, node_addr}: find the asset by
#' node_addr IP alias, node_hostname match, or fqdn; then write
#' slurm_name/slurm_hostname/slurm_addr/cluster with authoritative
#' provenance.  Never transforms names.
cops_correlate_slurm_map <- function(map, source = "slurm-controller",
                                     con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  cluster <- cops_registry_str(map$cluster_name)
  matched <- 0L
  for (node in map$nodes %||% list()) {
    nn <- cops_registry_str(node$node_name)
    nh <- cops_registry_str(node$node_hostname)
    na <- cops_registry_str(node$node_addr)
    if (is.na(nn)) next

    asset_id <- NULL
    for (cand in c(na, nh, nn)) {
      if (is.na(cand)) next
      hit <- cops_registry_alias_lookup(cand, con)
      if (!is.null(hit)) { asset_id <- hit$asset_id; break }
    }
    if (is.null(asset_id) && !is.na(nh)) {
      rows <- cops_registry_find_asset("os_hostname", nh, con)
      if (!length(rows) && !is.na(na)) {
        rows <- cops_registry_find_asset("slurm_addr", na, con)
      }
      if (length(rows)) asset_id <- rows[[1]]$asset_id
    }
    if (is.null(asset_id)) {
      # Slurm NodeNames are scheduler labels, not inventory names: when
      # the literal lookups miss, resolve the node address/hostname and
      # match each resulting IP against the agent-published route/ip
      # aliases.  This binds e.g. Slurm "aisciit01" to the live asset
      # whose agent reports 192.168.214.13 while its OS hostname is
      # "aiscii01t" — the live agent's identity stays canonical.
      for (cand in c(na, nh)) {
        if (!is.null(asset_id) || is.na(cand) ||
            grepl("^[0-9.]+$", cand)) next
        for (ip in cops_identity_resolve_ips(cand)) {
          hit <- tryCatch(cops_registry_alias_lookup(ip, con),
                          error = function(e) NULL)
          if (!is.null(hit) &&
              nzchar(cops_registry_str(hit$asset_id) %||% "")) {
            asset_id <- hit$asset_id; break
          }
        }
      }
    }
    if (is.null(asset_id)) {
      # Unmigrated node — create a stub asset keyed by the slurm node name
      # so the mapping exists for correlation when its agent registers.
      asset_id <- cops_asset_new_id(paste0("slurm:", nn))
      cops_registry_upsert_asset(
        list(asset_id = asset_id, status = "slurm_only"), con)
    }

    cops_identity_merge_field(asset_id, "slurm_name", nn, source,
                              "authoritative", con)
    if (!is.na(nh)) {
      cops_identity_merge_field(asset_id, "slurm_hostname", nh, source,
                                "authoritative", con)
      cops_registry_add_alias(asset_id, nh, source, "authoritative", con)
    }
    if (!is.na(na)) {
      cops_identity_merge_field(asset_id, "slurm_addr", na, source,
                                "authoritative", con)
      cops_registry_add_alias(asset_id, na, source, "authoritative", con)
    }
    if (!is.na(cluster)) {
      cops_identity_merge_field(asset_id, "cluster", cluster, source,
                                "authoritative", con)
    }
    cops_registry_add_alias(asset_id, nn, source, "authoritative", con)
    matched <- matched + 1L
  }
  matched
}

#' Seed/refresh assets from racks.csv (administrator-maintained inventory).
#'
#' Inventory values are written with confidence "locked": they are the
#' explicit manual tier of the priority model, so later authoritative
#' discoveries that disagree are skipped (provenance kept) instead of silently
#' rewriting the configured value.
cops_identity_import_inventory <- function(racks = NULL, con = NULL) {
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))
  racks <- racks %||% tryCatch(cops_read_inventory(), error = function(e) NULL)
  if (is.null(racks) || !is.data.frame(racks) || nrow(racks) == 0L) {
    return(0L)
  }
  imported <- 0L
  for (i in seq_len(nrow(racks))) {
    row <- as.list(racks[i, , drop = FALSE])
    host <- cops_registry_str(row$hostname)
    if (is.na(host)) next
    asset <- cops_registry_alias_lookup(host, con)
    asset_id <- asset$asset_id %||% NULL
    created <- FALSE
    if (is.null(asset_id) || (length(asset_id) == 1L && is.na(asset_id))) {
      hit <- cops_registry_find_asset("inventory_name", host, con)
      asset_id <- if (length(hit)) hit[[1]]$asset_id else {
        created <- TRUE
        cops_asset_new_id(paste0("inventory:", host))
      }
      # An NA lookup result or a failed id mint must never reach the
      # upsert ("asset_id is required") — skip the row honestly.
      if (is.null(asset_id) ||
          (length(asset_id) == 1L && is.na(asset_id))) next
    }
    fields <- list(asset_id = asset_id, inventory_name = host)
    # Inventory-only stubs are not agents awaiting enrollment — keep them
    # out of the "Enrollment Pending" lifecycle bucket.  Status is set on
    # create, and heals on re-import for stubs created before this split
    # (enrollment_pending + no agent ever registered = still just a row).
    if (created) {
      fields$status <- "inventory_only"
    } else {
      prev <- tryCatch(cops_registry_get_asset(asset_id, con),
                       error = function(e) NULL)
      if (!is.null(prev) &&
          identical(as.character(prev$status %||% ""), "enrollment_pending") &&
          is.na(cops_registry_str(prev$agent_id))) {
        fields$status <- "inventory_only"
      }
    }
    cops_registry_upsert_asset(fields, con)
    # Inventory-configured facts are the locked/manual tier — merged (not
    # blindly upserted) so a disagreement with a discovered value still
    # does not silently overwrite.
    for (f in c("cluster", "slurm_name", "ssh_host")) {
      v <- cops_registry_str(row[[f]])
      if (!is.na(v)) {
        cops_identity_merge_field(asset_id, f, v, "inventory", "locked", con)
      }
    }
    # Every resolvable inventory column becomes an alias for this asset.
    for (f in intersect(c("hostname", "ssh_host",
                          "slurm_name", "fqdn", "os_hostname"), names(row))) {
      v <- cops_registry_str(row[[f]])
      if (!is.na(v)) {
        cops_registry_add_alias(asset_id, v, "inventory", "locked", con)
      }
    }
    imported <- imported + 1L
  }
  imported
}

# ---------------------------------------------------------------------------
# Field merge with controlled-skip semantics
# ---------------------------------------------------------------------------

#' Merge one durable identity field.
#'
#' Priority: agent-reported (heartbeat/enrollment) > locked/manual >
#' authoritative discovered > validated discovered > heuristic.
#' The agent is the primary source of truth: an agent-reported value always
#' wins and overwrites silently.  A lower-confidence disagreement is simply
#' skipped — there is no conflict concept; operators never adjudicate
#' hostname disagreement.
cops_identity_merge_field <- function(asset_id, field, value, source,
                                      confidence = "discovered", con = NULL) {
  value <- cops_registry_str(value)
  if (is.na(value)) return(invisible(FALSE))
  own <- is.null(con)
  if (own) { con <- cops_registry_db(); cops_registry_init(con) }
  on.exit(if (own) cops_registry_close(con))

  asset <- cops_registry_get_asset(asset_id, con)
  if (is.null(asset)) return(invisible(FALSE))
  current <- cops_registry_str(asset[[field]])
  prov <- cops_registry_provenance_get(asset_id, field, con)
  agent_sourced <- source %in% c("heartbeat", "enrollment", "agent")

  if (!is.na(current) && !identical(current, value) && !agent_sourced) {
    cur_conf <- prov$confidence %||% "discovered"
    rank <- c(locked = 4, authoritative = 3, verified = 2,
              validated = 1, discovered = 0, heuristic = -1)
    if ((rank[[confidence]] %||% 0) < (rank[[cur_conf]] %||% 0))
      return(invisible(FALSE))
    # Higher-confidence value wins — written silently.
  }

  upd <- list(asset_id = asset_id)
  upd[[field]] <- value
  cops_registry_upsert_asset(upd, con)
  cops_registry_provenance_set(asset_id, field, value, source, confidence,
                              con)
  invisible(TRUE)
}
