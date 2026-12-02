# =============================================================================
# services/switch_fdb_service.R — switch forwarding-table (FDB) collector
#
# The zero-agent path to server<->switch link evidence: the bridge MAC table
# each managed switch already maintains.  One bulkwalk per enrolled SNMP
# asset (device_class switch/fabric/router in snmp_assets.csv) resolves
#   learned MAC  -> bridge port -> ifIndex -> ifName
# through BRIDGE-MIB/Q-BRIDGE-MIB, and the fabric model joins each MAC back
# to the node interface that reported it.  Everything flows through
# cops_snmp_exec — the single Net-SNMP boundary — so credentials stay in
# the 0600 temp conf and every operation is a read.
#
# Honesty contract: an unreachable switch records error + empty entries;
# MACs with no owner in the collected interface inventory are counted as
# unresolved, never turned into fabricated host links.
#
# Note on scope: v2c on classic Cisco exposes FDB per-VLAN only via
# community@vlan indexing; this collector walks the base context and
# reports empty honestly when the platform keeps no global table.
# =============================================================================

COPS_FDB_OID_SYSNAME   <- ".1.3.6.1.2.1.1.5.0"
COPS_FDB_OID_BASEPORT  <- ".1.3.6.1.2.1.17.1.4.1.2"   # dot1dBasePortIfIndex
COPS_FDB_OID_IFNAME    <- ".1.3.6.1.2.1.31.1.1.1.1"   # ifName
COPS_FDB_OID_QFDBPORT  <- ".1.3.6.1.2.1.17.7.1.2.2.1.2" # dot1qTpFdbPort
COPS_FDB_OID_DFDBPORT  <- ".1.3.6.1.2.1.17.4.3.1.2"   # dot1dTpFdbPort (fallback)
COPS_FDB_OID_DFDBADDR  <- ".1.3.6.1.2.1.17.4.3.1.1"   # dot1dTpFdbAddress (fallback)
COPS_FDB_OID_BRIDGEMAC <- ".1.3.6.1.2.1.17.1.1.0"     # dot1dBaseBridgeAddress

COPS_FDB_WALK_OIDS <- c(COPS_FDB_OID_SYSNAME, COPS_FDB_OID_BASEPORT,
                        COPS_FDB_OID_IFNAME, COPS_FDB_OID_QFDBPORT,
                        COPS_FDB_OID_DFDBADDR, COPS_FDB_OID_DFDBPORT,
                        COPS_FDB_OID_BRIDGEMAC)

cops_fdb_suffix <- function(full_oid, base) {
  if (!startsWith(full_oid, base)) return("")
  sub(paste0("^", gsub("\\.", "\\\\.", base), "\\.?"), "", full_oid)
}

cops_fdb_mac_from_suffix <- function(suffix, want_parts) {
  parts <- strsplit(suffix, ".", fixed = TRUE)[[1L]]
  parts <- parts[nzchar(parts)]
  if (length(parts) < want_parts) return("")
  mac <- suppressWarnings(as.integer(parts[(length(parts) - 5L):length(parts)]))
  if (any(is.na(mac)) || any(mac < 0) || any(mac > 255)) return("")
  sprintf("%02x:%02x:%02x:%02x:%02x:%02x", mac[1], mac[2], mac[3], mac[4], mac[5], mac[6])
}

cops_fdb_vlan_from_suffix <- function(suffix) {
  parts <- strsplit(suffix, ".", fixed = TRUE)[[1L]]
  parts <- parts[nzchar(parts)]
  if (length(parts) != 7L) return("")
  vlan <- suppressWarnings(as.integer(parts[1L]))
  if (is.na(vlan) || vlan < 1 || vlan > 4094) "" else as.character(vlan)
}

#' Parse a bulkwalk result into FDB entries.
#' values: named list {full_oid -> value} as returned by cops_snmp_exec.
#' Returns list(entries=[{mac,bridge_port,if_index,if_name,vlan}],
#'              sysname, bridge_mac).
cops_switch_fdb_parse <- function(values) {
  if (!is.list(values) || !length(values))
    return(list(entries = list(), sysname = "", bridge_mac = ""))

  sysname <- cops_or_dash(values[[COPS_FDB_OID_SYSNAME]], "")
  bridge_raw <- cops_or_dash(values[[COPS_FDB_OID_BRIDGEMAC]], "")
  # normalize "0xAABBCCDDEEFF" / "aa:bb:.." / "aa bb" to colon form
  bm <- tolower(gsub("[^0-9a-f]", "", bridge_raw))
  bridge_mac <- if (nchar(bm) == 12L)
    paste0(substr(bm, 1, 2), ":", substr(bm, 3, 4), ":", substr(bm, 5, 6),
           ":", substr(bm, 7, 8), ":", substr(bm, 9, 10), ":",
           substr(bm, 11, 12)) else ""

  # bridge port -> ifIndex; ifIndex -> ifName
  bp2if <- list()
  for (oid in names(values)) {
    sfx <- cops_fdb_suffix(oid, COPS_FDB_OID_BASEPORT)
    if (!nzchar(sfx)) next
    ifx <- suppressWarnings(as.integer(values[[oid]]))
    if (!is.na(ifx)) bp2if[[sfx]] <- ifx
  }
  if2name <- list()
  for (oid in names(values)) {
    sfx <- cops_fdb_suffix(oid, COPS_FDB_OID_IFNAME)
    if (!nzchar(sfx)) next
    v <- trimws(cops_or_dash(values[[oid]], ""))
    if (nzchar(v)) if2name[[sfx]] <- v
  }

  entries <- list()
  seen <- new.env(parent = emptyenv())
  add_entry <- function(mac, bridge_port, vlan) {
    if (!nzchar(mac) || !nzchar(bridge_port)) return()
    key <- paste(mac, bridge_port, vlan)
    if (exists(key, envir = seen, inherits = FALSE)) return()
    assign(key, TRUE, envir = seen)
    if_index <- bp2if[[bridge_port]]
    if_name <- if (!is.null(if_index))
      cops_or_dash(if2name[[as.character(if_index)]], "") else ""
    entries[[length(entries) + 1L]] <<- list(
      mac = mac, bridge_port = bridge_port,
      if_index = if (!is.null(if_index)) as.character(if_index) else "",
      if_name = if_name, vlan = vlan)
  }

  for (oid in names(values)) {
    sfx <- cops_fdb_suffix(oid, COPS_FDB_OID_QFDBPORT)
    if (!nzchar(sfx)) next
    # dot1q index: <vlan>.<m1..m6> — value is the bridge port number.
    mac <- cops_fdb_mac_from_suffix(suffix = sfx, want_parts = 7L)
    port <- trimws(cops_or_dash(values[[oid]], ""))
    if (nzchar(mac) && nzchar(port))
      add_entry(mac, port, cops_fdb_vlan_from_suffix(sfx))
  }
  # dot1d fallback only when the Q-BRIDGE table yielded nothing —
  # running both on a dual-stack agent would double-report.
  if (!length(entries)) {
    mac_by_idx <- list()
    for (oid in names(values)) {
      sfx <- cops_fdb_suffix(oid, COPS_FDB_OID_DFDBADDR)
      if (nzchar(sfx)) mac_by_idx[[sfx]] <-
          trimws(cops_or_dash(values[[oid]], ""))
    }
    for (oid in names(values)) {
      sfx <- cops_fdb_suffix(oid, COPS_FDB_OID_DFDBPORT)
      if (!nzchar(sfx)) next
      mac <- cops_or_dash(mac_by_idx[[sfx]], "")
      if (!nzchar(mac)) mac <- cops_fdb_mac_from_suffix(sfx, 6L)
      port <- trimws(cops_or_dash(values[[oid]], ""))
      # Normalize "0xAABBCCDDEEFF"-style values to colon form.
      mac <- tolower(gsub("0x|[^0-9a-f]", "",
                          gsub(":", "", mac, fixed = TRUE)))
      if (nchar(mac) == 12L)
        mac <- paste0(substr(mac, 1, 2), ":", substr(mac, 3, 4), ":",
                      substr(mac, 5, 6), ":", substr(mac, 7, 8), ":",
                      substr(mac, 9, 10), ":", substr(mac, 11, 12))
      if (nchar(gsub(":", "", mac, fixed = TRUE)) == 12L && nzchar(port))
        add_entry(mac, port, "")
    }
  }

  list(entries = entries, sysname = sysname, bridge_mac = bridge_mac)
}

#' Collect the FDB of one enrolled SNMP asset.  Returns
#' list(ok, entries, sysname, latency_ms, error) — error + empty entries
#' on any failure; never a fabricated table.
cops_switch_fdb_collect <- function(asset, cred = NULL,
                                    timeout_sec = 20L, exec_fn = NULL) {
  if (is.null(cred))
    cred <- cops_snmp_resolve_cred(asset)
  if (!isTRUE(cred$ok))
    return(list(ok = FALSE, entries = list(), sysname = "",
                error = cred$error %||% "missing_snmp_credential"))

  res <- cops_snmp_exec(asset, op = "bulkwalk", oids = COPS_FDB_WALK_OIDS,
                        cred = cred, timeout_sec = timeout_sec,
                        exec_fn = exec_fn)
  if (!isTRUE(res$ok))
    return(list(ok = FALSE, entries = list(), sysname = "",
                error = res$error %||% "poll_failed",
                latency_ms = res$latency_ms))

  parsed <- cops_switch_fdb_parse(res$values)
  list(ok = TRUE, entries = parsed$entries, sysname = parsed$sysname,
       bridge_mac = parsed$bridge_mac,
       latency_ms = res$latency_ms, error = "")
}
