# =============================================================================
# R/services/agent_release_policy.R — the ONE update eligibility authority for
# Target Agent releases.  Single-asset update, fleet Update-All, and the
# rollout engine all resolve through cops_update_eligibility(); no caller keeps
# its own skip list.  Source BEFORE agent_update_service.R.
#
# Channel model: ONE update channel — "production".  Development happens on
# the Development git branch; published wheels are registered production
# releases.  There are no dev/canary channels, no channel pickers, and no
# channel-override path — the registered release is the only update route.
# =============================================================================

COPS_UPDATE_CHANNELS <- "production"
COPS_UPDATE_POLICIES <- c("manual", "notify", "automatic", "pinned")
COPS_UPDATE_RINGS <- paste0("ring", 0:5)

#' Channel token: the fleet has exactly one channel — every spelling
#' (legacy canary/development included) resolves to production.
cops_update_channel_normalize <- function(x) {
  "production"
}

#' Per-asset update policy token: trim/lower; blank or unknown is manual —
#' the most conservative policy is the failure default.  A legacy "canary"
#' policy folds to automatic: early-wave semantics died with the channel.
cops_update_policy_normalize <- function(x) {
  p <- tolower(trimws(cops_or_dash(as.character(x %||% "")[1L], "")))
  if (identical(p, "canary")) return("automatic")
  if (p %in% COPS_UPDATE_POLICIES) p else "manual"
}

#' Kept for call-site compatibility — one channel means every registered
#' release may reach every asset.
cops_update_channel_allows <- function(release_channel, asset_channel) {
  TRUE
}

#' Registered channel for an exact version — always production.
cops_update_release_channel <- function(version, con = NULL) {
  "production"
}

#' Rollout ring for an asset: profile through the canonical registry
#' (never a local alias map).  ring0 is the generic sacrificial ring;
#' infra/head profiles land in the high rings so they update last.
#' `asset_channel` is accepted and ignored — one channel, one route.
cops_update_ring_for <- function(profile, asset_channel = "production") {
  p <- cops_profile_normalize(profile)
  if (identical(p, "auto")) "ring0"
  else if (p %in% c("cpu", "gpu", "smp", "storage", "dtn")) "ring2"
  else if (p %in% c("cluster-login", "management")) "ring4"
  else if (p %in% c("cluster-head", "controller")) "ring5"
  else "ring2"
}

#' One eligibility verdict for every update surface.  `mode` selects the
#' caller's semantics:
#'
#'   * "manual" — OPERATOR dispatch: the per-asset Update button and the
#'     fleet Update-All sweep.  An explicit operator command is itself
#'     the policy — manual/notify/pinned never exclude, and a node
#'     already at the target still dispatches (Update-All is a clean
#'     reprovision; the node-side stager is the same-version authority:
#'     healthy -> ALREADY_CURRENT, corrupt -> REPAIRING).  Only classes
#'     a dispatch physically cannot reach are excluded: no enrolled
#'     agent (no_agent) or a status with no live updater
#'     (status_ineligible).
#'   * "rollout" — the UNATTENDED ring sweep the collector tick drives.
#'     Operator policies govern it: pinned/manual/notify assets and
#'     already-current nodes are excluded so the engine never updates a
#'     node the operator did not explicitly ask it to.
#'
#' The legacy "fleet" token is accepted as "manual" — Update-All runs on
#' operator semantics, so fleet-vs-manual is no longer a distinction.
#'
#' Returns list(eligible, reason, detail) with reason one of "ok",
#' "no_agent", "status_ineligible", "policy_pinned", "policy_manual",
#' "policy_notify", "already_current".
cops_update_eligibility <- function(asset, version, release_channel,
                                    mode = c("manual", "fleet",
                                             "rollout")) {
  mode <- .cops_update_mode_normalize(mode)
  v <- .cops_update_eligibility_vec(
    agent_id = asset$agent_id %||% "",
    status = asset$status %||% "",
    update_policy = asset$update_policy %||% "",
    installed_version = asset$installed_version %||% "",
    version = version, mode = mode)
  detail <- switch(v$reason[1L],
    no_agent = "asset has no enrolled agent",
    status_ineligible = sprintf("status %s is not agent-updateable",
                                cops_or_dash(asset$status, "")),
    policy_pinned = "asset update policy is pinned",
    policy_manual = "asset update policy is manual",
    policy_notify = "asset update policy is notify",
    already_current = "installed version already matches",
    "")
  list(eligible = v$eligible[1L], reason = v$reason[1L], detail = detail)
}

#' Mode normalization — two semantics exist (operator vs unattended);
#' the retired "fleet" mode folds to "manual" because Update-All is an
#' operator dispatch now, not a policy-gated sweep.
.cops_update_mode_normalize <- function(mode) {
  mode <- tolower(cops_or_dash(as.character(mode %||% "manual")[1L],
                               "manual"))
  if (identical(mode, "fleet")) mode <- "manual"
  if (!(mode %in% c("manual", "rollout"))) mode <- "manual"
  mode
}

# Vector form of cops_update_eligibility — fleet sweeps and the preview
# call it per asset, so the plan builds it once over column vectors
# instead of materializing a data.frame per row.  Same reason order as
# the scalar contract.
.cops_update_eligibility_vec <- function(agent_id, status, update_policy,
                                         installed_version, version, mode) {
  mode <- .cops_update_mode_normalize(mode)
  n <- max(length(agent_id), length(status), length(update_policy),
           length(installed_version), 1L)
  take <- function(x) rep_len(as.character(x %||% ""), n)
  agid <- take(agent_id)
  st <- tolower(take(status))
  pol <- vapply(take(update_policy), cops_update_policy_normalize,
                character(1), USE.NAMES = FALSE)
  iv <- take(installed_version)
  reason <- rep("ok", n)
  set <- function(mask, value) {
    pending <- reason == "ok"
    reason[pending & mask] <<- value
  }
  set(is.na(agid) | !nzchar(agid), "no_agent")
  set(st %in% c("enrollment_pending", "inventory_only", "slurm_only"),
      "status_ineligible")
  current <- !is.na(iv) & nzchar(iv) &
    vapply(iv, cops_agent_version_eq, logical(1), b = version,
           USE.NAMES = FALSE)
  if (identical(mode, "rollout")) {
    # Unattended sweep: operator policies and no-op version matches gate
    # it.  The operator path never sets these — an explicit dispatch is
    # the policy, and same-version is the node-side repair decision.
    set(pol == "pinned", "policy_pinned")
    set(pol == "manual", "policy_manual")
    set(pol == "notify", "policy_notify")
    set(current, "already_current")
  }
  list(eligible = reason == "ok", reason = reason)
}

#' Fleet-wide plan for one version — the single enumeration behind
#' Update-All, rollout rings, and the update preview.  Returns the
#' eligible/excluded split with per-reason and per-ring counts; `mode`
#' carries the same operator/unattended semantics as
#' cops_update_eligibility ("fleet" folds to "manual").  `counts$current`
#' is informational — assets already at the target — because an operator
#' sweep still dispatches them (clean reprovision) while the rollout
#' excludes them.
#' `release_channel`/`override_channel` arguments are accepted and
#' ignored — there is one channel and nothing to override.
cops_update_fleet_plan <- function(version, release_channel = NULL,
                                   mode = "manual", override_channel = NULL,
                                   fleet = NULL) {
  version <- cops_or_dash(as.character(version %||% "")[1L], "")
  mode <- .cops_update_mode_normalize(mode)
  if (is.null(fleet)) fleet <- cops_agent_fleet()
  cols <- c("asset_id", "hostname", "profile", "update_channel",
            "update_policy", "installed_version", "ring", "reason")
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
      update_policy = col("update_policy"),
      installed_version = col("installed_version"),
      version = version, mode = mode)
    all <- data.frame(
      asset_id = aid, hostname = hostname,
      profile = ifelse(nzchar(col("profile")), col("profile"), "auto"),
      update_channel = "production",
      update_policy = vapply(col("update_policy"),
                             cops_update_policy_normalize,
                             character(1), USE.NAMES = FALSE),
      installed_version = col("installed_version"),
      ring = vapply(col("profile"), cops_update_ring_for,
                    character(1), USE.NAMES = FALSE),
      reason = el$reason,
      stringsAsFactors = FALSE)
    eligible <- all[el$eligible, , drop = FALSE]
    excluded <- all[!el$eligible, , drop = FALSE]
  }
  by_reason <- if (nrow(excluded)) {
    as.list(table(excluded$reason))
  } else list()
  by_ring <- as.list(stats::setNames(integer(length(COPS_UPDATE_RINGS)),
                                     COPS_UPDATE_RINGS))
  if (nrow(eligible)) {
    rt <- table(eligible$ring)
    by_ring[names(rt)] <- as.integer(rt)
  }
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
  list(version = version, channel = "production", mode = mode,
       eligible = eligible, excluded = excluded,
       counts = list(total = nrow(eligible) + nrow(excluded),
                     eligible = nrow(eligible),
                     excluded = nrow(excluded),
                     current = as.integer(current),
                     by_reason = lapply(by_reason, as.integer),
                     by_ring = by_ring))
}

#' Select choices for the Agent Updates release picker: one entry per
#' published wheel, newest first, labelled "<version> · <state>" from
#' the releases registry (unregistered wheels are unregistered builds)
#' — plus a leading "latest" sentinel that resolves to the newest
#' AVAILABLE production release at dispatch time.
cops_agent_release_choices <- function() {
  pkg_dir <- file.path(
    Sys.getenv("COPS_AGENT_REPO_DIR", "/var/lib/cops/agent-repo"),
    "pypi", "packages")
  whl <- basename(Sys.glob(file.path(pkg_dir, "cops_agent-*.whl")))
  vers <- unique(sub("^cops_agent-([^-]+)-.*$", "\\1", whl))
  vers <- vers[grepl("^[0-9]", vers)]
  vers <- vers[order(numeric_version(sub("\\.dev(\\d+)$", ".0.\\1", vers)),
                     decreasing = TRUE)]
  rel <- tryCatch(cops_agent_releases(), error = function(e) data.frame())
  lbl <- vapply(vers, function(v) {
    if (is.data.frame(rel) && nrow(rel) && v %in% rel$version) {
      i <- match(v, rel$version)
      sprintf("%s · %s", v, cops_or_dash(rel$state[i], "AVAILABLE"))
    } else {
      sprintf("%s · unregistered", v)
    }
  }, character(1))
  c("Latest release" = "latest", stats::setNames(vers, lbl))
}
