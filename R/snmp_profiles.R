# =============================================================================
# snmp_profiles.R — vendor/MIB profile loading for the infrastructure collector
#
# Profiles map normalized COPS metric names to vendor OIDs + scale/units.
# They live under config/snmp_profiles/*.yml and are DATA, not code — adding
# support for a new vendor never requires touching the collector service.
# =============================================================================

COPS_SNMP_CLASSES <- c("pdu", "switch", "router", "fabric", "ups",
                       "environmental", "cooling", "rack_sensor",
                       "other_snmp")

#' Directory holding SNMP profile YAMLs.
cops_snmp_profiles_dir <- function() {
  cfg <- tryCatch(cops_site()$config_dir, error = function(e) "")
  if (nzchar(cops_or_dash(cfg, ""))) {
    return(file.path(cfg, "snmp_profiles"))
  }
  file.path(getwd(), "config", "snmp_profiles")
}

#' Load every profile YAML.  Returns a named list; invalid files are
#' skipped with their parse error recorded on $errors.
cops_snmp_load_profiles <- function(dir = cops_snmp_profiles_dir()) {
  files <- list.files(dir, pattern = "\\.ya?ml$", full.names = TRUE)
  out <- list(); errors <- list()
  for (f in sort(files)) {
    p <- tryCatch(yaml::read_yaml(f), error = function(e) {
      errors[[basename(f)]] <<- conditionMessage(e); NULL })
    if (is.null(p) || is.null(p$name)) next
    p$file <- basename(f)
    out[[p$name]] <- p
  }
  attr(out, "errors") <- errors
  out
}

#' Resolve the profile for an infrastructure asset record.
#' `snmp_profile` on the asset wins; otherwise the first profile whose
#' `match` hints agree with discovery facts is used; `generic` is the
#' final fallback.
#'
#' Match semantics are deliberately unambiguous:
#'   match.sysObjectID    — glob: `*` wildcard, `|` alternation, anchored
#'   match.sysDescr       — literal case-insensitive substring
#'   match.sysDescr_regex — regular expression (PCRE, case-insensitive)
cops_snmp_profile <- function(asset, discovery = NULL,
                              profiles = NULL) {
  if (is.null(profiles)) profiles <- cops_snmp_load_profiles()
  want <- tolower(trimws(cops_or_dash(
    asset$snmp_profile %||% asset$profile, "")))
  if (nzchar(want) && want %in% names(profiles)) {
    return(profiles[[want]])
  }
  if (!is.null(discovery)) {
    sys_oid <- cops_or_dash(discovery$sysObjectID, "")
    sys_descr_raw <- cops_or_dash(discovery$sysDescr, "")
    sys_descr <- tolower(sys_descr_raw)
    # sysObjectID is authoritative — the MOST SPECIFIC matching arm wins
    # (longest literal prefix), so a broad catch-all glob can never shadow
    # a vendor-specific subtree regardless of filename sort order.
    best <- NULL; best_score <- -1
    if (nzchar(sys_oid)) {
      for (p in profiles) {
        mo <- cops_or_dash((p$match %||% list())$sysObjectID, "")
        if (!nzchar(mo)) next
        for (arm in strsplit(mo, "|", fixed = TRUE)[[1L]]) {
          arm <- trimws(arm)
          pat <- paste0("^", gsub(".", "\\.", arm, fixed = TRUE))
          pat <- gsub("\\*", ".*", pat)
          if (grepl(pat, sys_oid)) {
            score <- nchar(gsub("*", "", arm, fixed = TRUE))
            if (score > best_score) { best <- p; best_score <- score }
          }
        }
      }
      if (!is.null(best)) return(best)
    }
    # sysDescr literal first, then regex — first match in file order.
    for (p in profiles) {
      m <- p$match %||% list()
      md <- tolower(cops_or_dash(m$sysDescr, ""))
      if (nzchar(md) && grepl(md, sys_descr, fixed = TRUE)) return(p)
      mr <- cops_or_dash(m$sysDescr_regex, "")
      if (nzchar(mr) && nzchar(sys_descr_raw) &&
          isTRUE(tryCatch(
            grepl(mr, sys_descr_raw, ignore.case = TRUE, perl = TRUE),
            error = function(e) FALSE))) return(p)
    }
  }
  if ("generic" %in% names(profiles)) return(profiles[["generic"]])
  NULL
}

#' OID map for one cadence class — `fast|normal|slow|all`.
cops_snmp_oids <- function(profile, cadence = "fast") {
  oids <- profile$oids %||% list()
  keep <- vapply(oids, function(o) {
    cad <- tolower(cops_or_dash(o$cadence, "normal"))
    identical(cadence, "all") || identical(cad, cadence)
  }, logical(1))
  oids[keep]
}
