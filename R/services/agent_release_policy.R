# =============================================================================
# R/services/agent_release_policy.R — the ONE update eligibility authority for
# Target Agent releases.  Single-asset update, fleet Update-All, and the
# update preview all resolve through cops_update_eligibility(); no caller keeps
# its own skip list.  Source BEFORE agent_update_service.R.
#
# Channel model: ONE update channel — "production".  Development happens on
# the Development git branch; published wheels are registered production
# releases.  There are no other channels, no channel pickers, and no
# channel-override path — the registered release is the only update route.
#
# Channel pins: every normalized channel token resolves to production, but
# an asset's STORED update_channel can still carry a foreign token from a
# legacy import or a manual pin.  The fleet sweep (Update-All) honors that
# pin: a stored channel that is set and differs from the release channel
# excludes the asset with reason "channel_mismatch" — the sweep never
# pushes a production release onto a node an operator pinned elsewhere.
# Unset/blank/"auto" stored channels follow the release channel.  The
# single-asset service path never reads the pin — an explicit operator
# dispatch is itself the override.
# =============================================================================

COPS_UPDATE_CHANNELS <- "production"

#' Channel token: the fleet has exactly one channel — every spelling
#' resolves to production.
cops_update_channel_normalize <- function(x) {
  "production"
}

#' Per-asset update policy: updates are operator-driven only — every
#' stored value resolves to manual.  Kept as a call-site shim; the
#' column is inert.
cops_update_policy_normalize <- function(x) {
  "manual"
}

#' Kept for call-site compatibility — one channel means every registered
#' release may reach every asset.
cops_update_channel_allows <- function(release_channel, asset_channel) {
  TRUE
}

#' Stored channel pin (vectorized): the RAW stored `update_channel`
#' lowercased/trimmed.  "" means the asset follows the release channel —
#' blank, NA, and the "auto" policy token are all followers.  Anything else
#' is an operator pin the fleet sweep must not cross.
.cops_update_channel_pin <- function(x) {
  v <- tolower(trimws(as.character(x %||% "")))
  v[is.na(v) | v %in% c("", "auto")] <- ""
  v
}

#' Registered channel for an exact version — always production.
cops_update_release_channel <- function(version, con = NULL) {
  "production"
}

#' One eligibility verdict for every update surface.  Updates are
#' always operator-driven ("manual") — an explicit command is itself
#' the policy: only classes a dispatch physically cannot reach are
#' excluded — no enrolled agent (no_agent) or a status with no live
#' updater (status_ineligible).  A node already at the target still
#' dispatches (Update-All is a clean reprovision; the node-side stager
#' is the same-version authority: healthy -> ALREADY_CURRENT, corrupt
#' -> REPAIRING).
#'
#' `mode` is accepted for call-site compatibility — the retired
#' "fleet"/"rollout" tokens fold to "manual"; there is one semantics.
#'
#' Returns list(eligible, reason, detail) with reason one of "ok",
#' "no_agent", "status_ineligible".
cops_update_eligibility <- function(asset, version, release_channel,
                                    mode = c("manual", "fleet",
                                             "rollout")) {
  mode <- .cops_update_mode_normalize(mode)
  v <- .cops_update_eligibility_vec(
    agent_id = asset$agent_id %||% "",
    status = asset$status %||% "",
    installed_version = asset$installed_version %||% "",
    version = version)
  detail <- switch(v$reason[1L],
    no_agent = "asset has no enrolled agent",
    status_ineligible = sprintf("status %s is not agent-updateable",
                                cops_or_dash(asset$status, "")),
    "")
  list(eligible = v$eligible[1L], reason = v$reason[1L], detail = detail)
}

#' Mode normalization — one semantics remains (operator dispatch); the
#' retired "fleet"/"rollout" tokens fold to "manual".
.cops_update_mode_normalize <- function(mode) {
  "manual"
}

# Vector form of cops_update_eligibility — fleet sweeps and the preview
# call it per asset, so the plan builds it once over column vectors
# instead of materializing a data.frame per row.  Same reason order as
# the scalar contract.
.cops_update_eligibility_vec <- function(agent_id, status,
                                         installed_version, version,
                                         last_seen = NULL) {
  n <- max(length(agent_id), length(status),
           length(installed_version), 1L)
  take <- function(x) rep_len(as.character(x %||% ""), n)
  agid <- take(agent_id); agid[is.na(agid) | agid == "NA"] <- ""
  st <- tolower(take(status)); st[is.na(st) | st == "na"] <- ""
  iv <- take(installed_version); iv[is.na(iv) | iv == "NA"] <- ""
  seen <- take(last_seen); seen[is.na(seen) | seen == "NA"] <- ""
  reason <- rep("ok", n)
  set <- function(mask, value) {
    pending <- reason == "ok"
    reason[pending & mask] <<- value
  }
  set(is.na(agid) | !nzchar(agid), "no_agent")
  # A row that never enrolled — no installed build AND never heartbeated
  # — can never accept an update whatever its status label says (ghost
  # records land here: status 'stale' with an agent_id that names a
  # cluster-level identity, not a node agent).
  set(!nzchar(iv) & !nzchar(seen), "never_enrolled")
  set(st %in% c("enrollment_pending", "inventory_only", "slurm_only"),
      "status_ineligible")
  list(eligible = reason == "ok", reason = reason)
}

#' Fleet-wide plan for one version — the single enumeration behind
#' Update-All, the release-adoption view, and the update preview.
#' Returns the eligible/excluded split with per-reason counts; `mode` is
#' accepted for call-site compatibility ("fleet"/"rollout" fold to
#' "manual" — there is one semantics).  `counts$current` is
#' informational — assets already at the target still dispatch (clean
#' reprovision).
#'
#' Channel pins are honored: an asset whose STORED `update_channel` is set
#' to a token other than `release_channel` is excluded with reason
#' "channel_mismatch" (counted as `skipped_channel_mismatch`) — the fleet
#' sweep never pushes a release across an operator pin.  Blank/NA/"auto"
#' stored channels follow the release channel.  `override_channel` is
#' accepted for call-site compatibility and ignored.
cops_update_fleet_plan <- function(version, release_channel = NULL,
                                   mode = "manual", override_channel = NULL,
                                   fleet = NULL) {
  version <- cops_or_dash(as.character(version %||% "")[1L], "")
  mode <- .cops_update_mode_normalize(mode)
  release_channel <- tolower(cops_or_dash(
    as.character(release_channel %||% "")[1L], "production"))
  if (is.null(fleet)) fleet <- cops_agent_fleet()
  cols <- c("asset_id", "hostname", "profile", "update_channel",
            "installed_version", "reason")
  empty <- as.data.frame(stats::setNames(
    rep(list(character(0)), length(cols)), cols),
    stringsAsFactors = FALSE)
  eligible <- empty
  excluded <- empty
  if (is.data.frame(fleet) && nrow(fleet)) {
    n <- nrow(fleet)
    col <- function(nm) as.character(
      if (nm %in% names(fleet)) fleet[[nm]] else rep("", n))
    aid <- col("asset_id")
    iname <- col("inventory_name")
    hostname <- ifelse(nzchar(iname) & !is.na(iname), iname,
                       col("os_hostname"))
    hostname[!nzchar(hostname) | is.na(hostname)] <-
      aid[!nzchar(hostname) | is.na(hostname)]
    el <- .cops_update_eligibility_vec(
      agent_id = col("agent_id"), status = col("status"),
      installed_version = col("installed_version"),
      version = version, last_seen = col("last_seen"))
    # Channel pin: a stored channel that is set and != release_channel
    # excludes the row from the sweep.  Reachability reasons
    # (no_agent/status_ineligible) win — a row already excluded keeps its
    # first reason; only rows still "ok" can flip to channel_mismatch.
    pin <- .cops_update_channel_pin(col("update_channel"))
    mismatch <- nzchar(pin) & pin != release_channel
    eligible_flag <- el$eligible
    reason <- el$reason
    flip <- eligible_flag & mismatch
    eligible_flag[flip] <- FALSE
    reason[flip] <- "channel_mismatch"
    all <- data.frame(
      asset_id = aid, hostname = hostname,
      profile = ifelse(nzchar(col("profile")), col("profile"), "auto"),
      update_channel = ifelse(nzchar(pin), pin, release_channel),
      installed_version = col("installed_version"),
      reason = reason,
      stringsAsFactors = FALSE)
    eligible <- all[eligible_flag, , drop = FALSE]
    excluded <- all[!eligible_flag, , drop = FALSE]
  }
  by_reason <- if (nrow(excluded)) {
    as.list(table(excluded$reason))
  } else list()
  # Informational already-at-target count — independent of eligibility
  # (an operator sweep dispatches these for a clean reprovision).
  current <- 0L
  if (is.data.frame(fleet) && nrow(fleet) && nzchar(version)) {
    iv <- as.character(
      if ("installed_version" %in% names(fleet)) fleet$installed_version
      else rep("", nrow(fleet)))
    current <- sum(nzchar(iv) & !is.na(iv) &
      vapply(iv, cops_agent_version_eq, logical(1), b = version,
             USE.NAMES = FALSE))
  }
  list(version = version, channel = release_channel, mode = mode,
       eligible = eligible, excluded = excluded,
       counts = list(total = nrow(eligible) + nrow(excluded),
                     eligible = nrow(eligible),
                     excluded = nrow(excluded),
                     current = as.integer(current),
                     skipped_channel_mismatch =
                       as.integer(by_reason$channel_mismatch %||% 0L),
                     by_reason = lapply(by_reason, as.integer)))
}

#' Production releases that are both registered AVAILABLE and backed by
#' an indexed wheel, newest first. This is the shared source for the
#' picker and the "latest" resolver.
cops_agent_release_catalog <- function(con = NULL) {
  empty <- data.frame(version = character(0), channel = character(0),
                      state = character(0), stringsAsFactors = FALSE)
  pkg_dir <- file.path(
    Sys.getenv("COPS_AGENT_REPO_DIR", "/var/lib/cops/agent-repo"),
    "pypi", "packages")
  whl <- basename(Sys.glob(file.path(pkg_dir, "cops_agent-*.whl")))
  wheel_versions <- unique(sub("^cops_agent-([^-]+)-.*$", "\\1", whl))
  wheel_versions <- wheel_versions[grepl("^[0-9]", wheel_versions)]
  if (!length(wheel_versions)) return(empty)

  rel <- tryCatch(cops_agent_releases(con), error = function(e) data.frame())
  required <- c("version", "channel", "state")
  if (!is.data.frame(rel) || !nrow(rel) ||
      !all(required %in% names(rel))) return(empty)

  version <- as.character(rel$version)
  channel <- tolower(trimws(as.character(rel$channel)))
  state <- toupper(trimws(as.character(rel$state)))
  approved <- !is.na(version) & nzchar(version) &
    !is.na(channel) & channel == "production" &
    !is.na(state) & state == "AVAILABLE" &
    version %in% wheel_versions
  versions <- unique(version[approved])
  if (!length(versions)) return(empty)
  versions <- versions[order(
    numeric_version(sub("\\.dev(\\d+)$", ".0.\\1", versions)),
    decreasing = TRUE)]
  data.frame(version = versions, channel = "production",
             state = "AVAILABLE", stringsAsFactors = FALSE)
}

#' Select release choices that match the production deploy gate, plus
#' a leading "latest" sentinel that resolves from the same catalog.
cops_agent_release_choices <- function() {
  catalog <- cops_agent_release_catalog()
  versions <- as.character(catalog$version)
  labels <- sprintf("%s · AVAILABLE", versions)
  c("Latest release" = "latest", stats::setNames(versions, labels))
}
