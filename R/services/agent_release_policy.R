# =============================================================================
# R/services/agent_release_policy.R — the ONE update channel/ring/eligibility
# authority for Target Agent releases.  Single-asset update, fleet Update-All,
# and the rollout engine all resolve through cops_update_eligibility(); no
# caller keeps its own skip list.  Source BEFORE agent_update_service.R.
# =============================================================================

COPS_UPDATE_CHANNELS <- c("production", "canary", "development")
COPS_UPDATE_POLICIES <- c("manual", "notify", "canary", "automatic", "pinned")
COPS_UPDATE_RINGS <- paste0("ring", 0:5)

# Audience lattice: a release on channel C may reach assets whose channel is at
# or below C's stability.  A development release never reaches production.
COPS_UPDATE_CHANNEL_AUDIENCE <- list(
  production  = c("production", "canary", "development"),
  canary      = c("canary", "development"),
  development = "development")

#' Channel token: trim/lower; blank or unknown collapses to production.
cops_update_channel_normalize <- function(x) {
  ch <- tolower(trimws(cops_or_dash(as.character(x %||% "")[1L], "")))
  if (ch %in% COPS_UPDATE_CHANNELS) ch else "production"
}

#' Per-asset update policy token: trim/lower; blank or unknown is manual —
#' the most conservative policy is the failure default.
cops_update_policy_normalize <- function(x) {
  p <- tolower(trimws(cops_or_dash(as.character(x %||% "")[1L], "")))
  if (p %in% COPS_UPDATE_POLICIES) p else "manual"
}

#' TRUE when a release on release_channel may reach an asset on asset_channel.
cops_update_channel_allows <- function(release_channel, asset_channel) {
  rc <- cops_update_channel_normalize(release_channel)
  cops_update_channel_normalize(asset_channel) %in%
    (COPS_UPDATE_CHANNEL_AUDIENCE[[rc]] %||% character(0))
}

#' Registered channel for an exact version; an unregistered wheel is a
#' development build by definition.
cops_update_release_channel <- function(version, con = NULL) {
  v <- cops_or_dash(as.character(version %||% "")[1L], "")
  if (!nzchar(v)) return("development")
  own <- is.null(con)
  if (own) {
    con <- tryCatch(cops_registry_db(), error = function(e) NULL)
    if (is.null(con)) return("development")
    tryCatch(cops_registry_init(con), error = function(e) NULL)
    on.exit(tryCatch(cops_registry_close(con), error = function(e) NULL))
  }
  rel <- tryCatch(cops_registry_query(
    con, "SELECT channel FROM releases WHERE version = ?", list(v)),
    error = function(e) data.frame())
  if (!is.data.frame(rel) || !nrow(rel)) return("development")
  cops_update_channel_normalize(rel$channel[1L])
}

#' Rollout ring for an asset: profile through the canonical registry
#' (never a local alias map) plus the canary early-wave slot.  ring0 is
#' the generic sacrificial ring; ring1 is the canary-channel server wave;
#' infra/head profiles land in the high rings so they update last.
cops_update_ring_for <- function(profile, asset_channel = "production") {
  p <- cops_profile_normalize(profile)
  ring <- if (identical(p, "generic")) "ring0"
    else if (p %in% c("cpu", "gpu", "smp", "storage", "dtn")) "ring2"
    else if (identical(p, "vm-guest")) "ring3"
    else if (p %in% c("cluster-login", "hypervisor",
                      "management")) "ring4"
    else if (p %in% c("cluster-head", "controller")) "ring5"
    else "ring2"
  if (identical(ring, "ring2") &&
      identical(cops_update_channel_normalize(asset_channel), "canary"))
    return("ring1")
  ring
}

#' One eligibility verdict for every update surface.  `mode` selects the
#' caller's strictness: "manual" (single-asset, operator-driven) allows
#' manual/notify policies and honors override_channel; "fleet" (Update-All)
#' drops manual/notify but still honors an explicit override; "rollout"
#' (engine) never honors an override — a canary/dev release can never ride
#' the automatic rings onto a production asset.
#'
#' Returns list(eligible, reason, detail) with reason one of "ok",
#' "no_agent", "status_ineligible", "policy_pinned", "policy_manual",
#' "policy_notify", "channel_mismatch", "already_current".
cops_update_eligibility <- function(asset, version, release_channel,
                                    mode = c("manual", "fleet", "rollout"),
                                    override_channel = FALSE) {
  mode <- match.arg(mode)
  v <- .cops_update_eligibility_vec(
    agent_id = asset$agent_id %||% "",
    status = asset$status %||% "",
    update_policy = asset$update_policy %||% "",
    update_channel = asset$update_channel %||% "",
    installed_version = asset$installed_version %||% "",
    version = version, release_channel = release_channel,
    mode = mode, override_channel = override_channel)
  ac <- cops_update_channel_normalize(asset$update_channel)
  rc <- cops_update_channel_normalize(release_channel)
  detail <- switch(v$reason[1L],
    no_agent = "asset has no enrolled agent",
    status_ineligible = sprintf("status %s is not agent-updateable",
                                cops_or_dash(asset$status, "")),
    policy_pinned = "asset update policy is pinned",
    policy_manual = "asset update policy is manual",
    policy_notify = "asset update policy is notify",
    channel_mismatch = sprintf(
      "release channel %s cannot reach asset channel %s", rc, ac),
    already_current = "installed version already matches",
    "")
  list(eligible = v$eligible[1L], reason = v$reason[1L], detail = detail)
}

# Vector form of cops_update_eligibility — fleet sweeps and the preview
# call it per asset, so the plan builds it once over column vectors
# instead of materializing a data.frame per row.  Same reason order as
# the scalar contract.
.cops_update_eligibility_vec <- function(agent_id, status, update_policy,
                                         update_channel, installed_version,
                                         version, release_channel,
                                         mode, override_channel) {
  n <- max(length(agent_id), length(status), length(update_policy),
           length(update_channel), length(installed_version), 1L)
  take <- function(x) rep_len(as.character(x %||% ""), n)
  agid <- take(agent_id)
  st <- tolower(take(status))
  pol <- vapply(take(update_policy), cops_update_policy_normalize,
                character(1), USE.NAMES = FALSE)
  ac <- vapply(take(update_channel), cops_update_channel_normalize,
               character(1), USE.NAMES = FALSE)
  iv <- take(installed_version)
  rc <- cops_update_channel_normalize(release_channel)
  reason <- rep("ok", n)
  set <- function(mask, value) {
    pending <- reason == "ok"
    reason[pending & mask] <<- value
  }
  set(is.na(agid) | !nzchar(agid), "no_agent")
  set(st %in% c("enrollment_pending", "inventory_only", "slurm_only"),
      "status_ineligible")
  set(pol == "pinned", "policy_pinned")
  if (mode %in% c("fleet", "rollout")) {
    set(pol == "manual", "policy_manual")
    set(pol == "notify", "policy_notify")
  }
  mismatch <- !vapply(ac, function(x) cops_update_channel_allows(rc, x),
                      logical(1), USE.NAMES = FALSE)
  if (!(mode != "rollout" && isTRUE(override_channel)))
    set(mismatch, "channel_mismatch")
  current <- !is.na(iv) & nzchar(iv) &
    vapply(iv, cops_agent_version_eq, logical(1), b = version,
           USE.NAMES = FALSE)
  set(current, "already_current")
  eligible <- reason == "ok" |
    (reason == "already_current" & rep(mode == "manual", n))
  list(eligible = eligible, reason = reason)
}

#' Fleet-wide plan for one version — the single enumeration behind
#' Update-All, rollout rings, and the update preview.  Returns the
#' eligible/excluded split with per-reason and per-ring counts.
cops_update_fleet_plan <- function(version, release_channel = NULL,
                                   mode = "fleet", override_channel = FALSE,
                                   fleet = NULL) {
  version <- cops_or_dash(as.character(version %||% "")[1L], "")
  release_channel <- cops_update_channel_normalize(
    release_channel %||% cops_update_release_channel(version))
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
    chn <- col("update_channel")
    el <- .cops_update_eligibility_vec(
      agent_id = col("agent_id"), status = col("status"),
      update_policy = col("update_policy"), update_channel = chn,
      installed_version = col("installed_version"),
      version = version, release_channel = release_channel,
      mode = mode, override_channel = override_channel)
    all <- data.frame(
      asset_id = aid, hostname = hostname,
      profile = ifelse(nzchar(col("profile")), col("profile"), "generic"),
      update_channel = vapply(chn, cops_update_channel_normalize,
                              character(1), USE.NAMES = FALSE),
      update_policy = vapply(col("update_policy"),
                             cops_update_policy_normalize,
                             character(1), USE.NAMES = FALSE),
      installed_version = col("installed_version"),
      ring = mapply(cops_update_ring_for, col("profile"), chn,
                    USE.NAMES = FALSE),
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
  list(version = version, channel = release_channel, mode = mode,
       override_channel = isTRUE(override_channel),
       eligible = eligible, excluded = excluded,
       counts = list(total = nrow(eligible) + nrow(excluded),
                     eligible = nrow(eligible),
                     excluded = nrow(excluded),
                     by_reason = lapply(by_reason, as.integer),
                     by_ring = by_ring))
}

#' Select choices for the Agent Updates release picker: one entry per
#' published wheel, newest first, labelled "<version> · <channel> ·
#' <state>" from the releases registry (unregistered wheels are
#' development releases) — plus a leading "latest" sentinel that resolves
#' on the selected channel at dispatch time.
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
      sprintf("%s · %s · %s", v,
              cops_update_channel_normalize(rel$channel[i]),
              cops_or_dash(rel$state[i], "AVAILABLE"))
    } else {
      sprintf("%s · development · unregistered", v)
    }
  }, character(1))
  c("Latest on channel" = "latest", stats::setNames(vers, lbl))
}
