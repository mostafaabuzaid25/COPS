# R/ha.R — High-availability status surface for COPS.
#
# Architecture (docs/ha.md): active/standby, floating VIP, self-managed
# election (bin/cops-ha-agent), sqlite+config replication
# (bin/cops-ha-sync).  This module is read-only — it reports what the
# agent records in its state file and what the kernel shows, so a UI
# request never blocks on network probes.  The agent daemon owns all
# mutation (VIP, promotion, fencing).

#' Normalized HA configuration from site.yml.
#'
#' `members` is the ordered failover list (index 1 = preferred active)
#' sourced from `ha_members:` (vector) — `ha_peer`/`mgmt2` remains a
#' 2-node shorthand appending the peer to the local node.  `enabled`
#' requires ha_enabled + >=2 members + ha_vip; a partial HA block is
#' reported as misconfigured, never silently half-active.
cops_ha_config <- function(site = NULL) {
  site <- site %||% tryCatch(cops_site(), error = function(e) list())
  members <- as.character(unlist(site$ha_members %||% character(0)))
  members <- members[nzchar(members)]
  if (length(members) == 0L) {
    peer <- cops_or_dash(site$ha_peer %||% site$mgmt2, "")
    if (nzchar(peer)) members <- peer  # 2-node shorthand: peer only
  }
  quorum <- tolower(cops_or_dash(site$ha_quorum, ""))
  if (!nzchar(quorum)) quorum <- if (length(members) >= 3L) "majority" else "none"
  if (!quorum %in% c("majority", "none")) quorum <- "majority"
  cfg <- list(
    enabled     = isTRUE(site$ha_enabled),
    members     = members,
    vip         = cops_or_dash(site$ha_vip, ""),
    vip_cidr    = as.integer(cops_or_dash(site$ha_vip_cidr, 24L)),
    vip_iface   = cops_or_dash(site$ha_vip_iface, ""),
    witness     = cops_or_dash(site$ha_witness, ""),
    quorum      = quorum,
    fence       = isTRUE(site$ha_fence),
    probe_port  = as.integer(cops_or_dash(site$ha_probe_port, 3838L)),
    interval_s  = as.numeric(cops_or_dash(site$ha_interval_s, 3)),
    dead_after  = as.integer(cops_or_dash(site$ha_dead_after, 3L)),
    hold_down_s = as.numeric(cops_or_dash(site$ha_hold_down_s, 30)),
    sync_dir    = cops_or_dash(site$ha_sync_dir, "/var/lib/cops-ha"),
    state_file  = cops_or_dash(site$ha_state_file,
                               "/var/lib/cops-ops-state/ha.json"),
    sync_key    = cops_or_dash(site$ha_sync_key,
                               "/root/.ssh/cops-ha-sync")
  )
  if (is.na(cfg$probe_port) || cfg$probe_port < 1L) cfg$probe_port <- 3838L
  if (is.na(cfg$dead_after) || cfg$dead_after < 1L)   cfg$dead_after  <- 3L
  if (is.na(cfg$interval_s) || cfg$interval_s < 1)    cfg$interval_s  <- 3
  # Legacy single-peer shorthand counts as 2 members (self + peer).
  cfg$n_members <- if (length(members) >= 2L) length(members) else
    length(members) + 1L
  cfg$configured <- length(members) >= 1L && nzchar(cfg$vip)
  cfg$active     <- cfg$enabled && cfg$configured
  cfg
}

#' Prerequisite check — hard blockers vs recommended items.
#' Hard: enabled + >=2 members + VIP.  Recommended (never blocking):
#' witness, fence, sync key.
cops_ha_prereqs <- function(cfg = NULL) {
  cfg <- cfg %||% cops_ha_config()
  hard <- character(0)
  recommended <- character(0)
  if (!cfg$enabled)
    hard <- c(hard, "ha_enabled is not true in site.yml.")
  if (cfg$n_members < 2L)
    hard <- c(hard,
      "Only one management host is configured — HA needs >=2 members (site.yml ha_members / ha_peer).")
  if (!nzchar(cfg$vip))
    hard <- c(hard,
      "No floating service address configured (site.yml ha_vip).")
  if (cfg$n_members == 2L && !nzchar(cfg$witness) && !cfg$fence)
    recommended <- c(recommended,
      "2-member cluster without witness or fencing — a partition cannot be distinguished from a peer failure; add site.yml ha_witness or ha_fence.")
  if (!cfg$fence)
    recommended <- c(recommended,
      "BMC fencing disabled (site.yml ha_fence) — a partitioned member may come back fighting for the VIP.")
  if (!file.exists(cfg$sync_key))
    recommended <- c(recommended,
      sprintf("Replication key %s not found — run bin/cops-ha-bootstrap to generate and authorize it on the peers.", cfg$sync_key))
  list(ok = length(hard) == 0L, blockers = hard, recommended = recommended)
}

#' Does THIS host currently own the VIP?  Role = VIP ownership, the only
#' authority — a standby that somehow holds the VIP is still 'active'.
cops_ha_owns_vip <- function(cfg = NULL) {
  cfg <- cfg %||% cops_ha_config()
  if (!nzchar(cfg$vip)) return(FALSE)
  out <- tryCatch(
    system2("ip", c("-o", "-4", "addr", "show"), stdout = TRUE, stderr = FALSE),
    error = function(e) character(0))
  any(grepl(sprintf("\\b%s/", gsub("\\.", "\\\\.", cfg$vip)), out))
}

#' Agent-recorded state (bin/cops-ha-agent).  Missing file = agent not
#' running / never ran — reported honestly, never synthesized.
cops_ha_read_state <- function(cfg = NULL) {
  cfg <- cfg %||% cops_ha_config()
  f <- cfg$state_file
  if (!file.exists(f)) return(NULL)
  st <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE),
                 error = function(e) NULL)
  if (!is.list(st)) return(NULL)
  st$.file <- f
  st$.age_s <- max(0, as.numeric(difftime(Sys.time(),
                   as.POSIXct(file.info(f)$mtime), units = "secs")))
  st
}

#' Full HA status for API/UI.  Shape is stable; absent pieces are NULL,
#' never fabricated.  `available` = configured AND agent heartbeating.
cops_ha_status <- function() {
  cfg  <- cops_ha_config()
  pre  <- cops_ha_prereqs(cfg)
  st   <- cops_ha_read_state(cfg)
  owns <- cops_ha_owns_vip(cfg)
  agent_fresh <- !is.null(st) && is.finite(st$.age_s) && st$.age_s < 60
  role <- if (!cfg$active) "disabled"
          else if (is.null(st) || !nzchar(cops_or_dash(st$role, ""))) {
            if (owns) "active" else "unknown"
          } else cops_or_dash(st$role, "unknown")
  self_idx <- st$self_index %||% NULL
  self_name <- if (is.numeric(self_idx) &&
                   self_idx >= 0 && self_idx < length(cfg$members))
    cfg$members[self_idx + 1L] else NULL
  list(
    enabled    = cfg$active,
    configured = cfg$configured,
    available  = cfg$active && agent_fresh,
    role       = role,
    self       = self_name,
    self_index = self_idx,
    owns_vip   = owns,
    vip        = if (nzchar(cfg$vip)) cfg$vip else NULL,
    members    = cfg$members,
    n_members  = cfg$n_members,
    quorum     = cfg$quorum,
    quorum_ok  = st$quorum_ok %||% NULL,
    members_health = st$members %||% NULL,
    witness    = list(enabled = nzchar(cfg$witness),
                      reachable = st$witness$reachable %||% NULL),
    fence      = list(enabled = cfg$fence,
                      performed = isTRUE(st$fence$performed)),
    sync       = list(last_push = st$sync$last_push %||% NULL,
                      last_push_ok = st$sync$last_push_ok %||% NULL,
                      pending_apply = st$sync$pending_apply %||% NULL),
    edge       = list(serves = st$edge$serves %||% NULL,
                      tunnel = st$edge$tunnel %||% NULL),
    prereqs    = pre,
    agent_running = agent_fresh,
    state_age_s = if (is.null(st)) NULL else round(st$.age_s, 1)
  )
}
