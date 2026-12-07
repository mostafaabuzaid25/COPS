# =============================================================================
# services/snmp_service.R — CopsSnmpCollector
#
# The ONLY place Net-SNMP executes.  Infrastructure devices (pdu, switch,
# router, fabric, ups, environmental, cooling, rack_sensor, other_snmp)
# poll through this boundary; servers never enter it.  Credentials resolve
# server-side from the credential file by snmp_credential_ref — the secret
# never reaches argv, logs, Jobs, browser state, or URLs.
#
# Security properties:
#   * credentials travel via a 0600 temp snmp.conf (SNMPCONFPATH), never
#     command-line flags
#   * SNMP SET is not exposed — every op is a read
#   * poll failure -> quality "unavailable"/"stale", never a fake zero
# =============================================================================

#' Load the credential store.  0600-owned file; the structure is
#' {"credentials": {"<ref>": {version, community|user, auth_*|priv_*}}}.
cops_snmp_creds <- function(path = NULL) {
  path <- path %||% tryCatch(cops_site()$snmp_creds_file,
                             error = function(e) "")
  if (!nzchar(cops_or_dash(path, "")) || !file.exists(path)) {
    return(list(credentials = list(), path = path, ok = FALSE,
                error = "credential store not found"))
  }
  parsed <- tryCatch(jsonlite::fromJSON(path, simplifyVector = FALSE),
                     error = function(e) NULL)
  if (is.null(parsed) || is.null(parsed$credentials)) {
    return(list(credentials = list(), path = path, ok = FALSE,
                error = "credential store unreadable"))
  }
  list(credentials = parsed$credentials, path = path, ok = TRUE)
}

#' Resolve an asset's credential reference -> secret material (server-side
#' only).  Returns list(ok, cred, error) — a missing ref or store entry is
#' an EXPLICIT error, never an empty community.
cops_snmp_resolve_cred <- function(asset, store = NULL) {
  ref <- trimws(cops_or_dash(asset$snmp_credential_ref, ""))
  if (!nzchar(ref)) {
    return(list(ok = FALSE, error = "missing_snmp_credential_ref",
                ref = ""))
  }
  store <- store %||% cops_snmp_creds()
  if (!isTRUE(store$ok)) {
    return(list(ok = FALSE, error = cops_or_dash(store$error,
                                                 "credential store error"),
                ref = ref))
  }
  cred <- store$credentials[[ref]]
  if (is.null(cred)) {
    return(list(ok = FALSE, error = "unknown_snmp_credential_ref",
                ref = ref))
  }
  list(ok = TRUE, cred = cred, ref = ref)
}

#' TRUE when the asset is an infrastructure class COPS may poll over SNMP.
#' Server profiles (cpu/gpu/storage/cluster-login/…) are NEVER eligible —
#' the collector refuses them outright.
cops_snmp_asset_ok <- function(asset) {
  cls <- tolower(trimws(cops_or_dash(
    asset$device_class %||% asset$snmp_class, "")))
  if (!nzchar(cls)) {
    cls <- tolower(trimws(cops_or_dash(asset$profile, "")))
  }
  cls %in% COPS_SNMP_CLASSES
}


#' Resolve an infrastructure asset for the drawer/dispatch by EXACT name
#' match only — never hostname transformations or fuzzy guessing.
#' Combines, in order:
#'   1. snmp_assets.csv            (asset_id / hostname — the SNMP config)
#'   2. racks.csv physical profile (hostname — the physical truth)
#'   3. rack_pdus.csv bay bindings (device — the bay binding)
#'   4. identity registry          (asset physical_profile)
#' Returns a normalized asset list, or NULL when nothing recognizes the
#' name as infrastructure.  `snmp_configured` is TRUE only when an
#' snmp_assets.csv row exists — configuration state is reported
#' separately from classification.
cops_infra_resolve_asset <- function(name) {
  want <- tolower(trimws(cops_or_dash(name, "")))
  if (!nzchar(want)) return(NULL)

  snmp_row <- NULL
  assets <- tryCatch(cops_snmp_load_assets(), error = function(e) NULL)
  if (!is.null(assets) && nrow(assets)) {
    hit <- assets[tolower(assets$asset_id) == want |
                  tolower(assets$hostname) == want, , drop = FALSE]
    if (nrow(hit)) snmp_row <- as.list(hit[1L, , drop = FALSE])
  }

  rack_row <- NULL
  racks_path <- tryCatch(cops_site()$racks_file, error = function(e) "")
  if (!nzchar(cops_or_dash(racks_path, "")) &&
      exists("COPS_CONFIG", inherits = TRUE)) {
    racks_path <- cops_or_dash(COPS_CONFIG$racks_file, "")
  }
  if (!nzchar(cops_or_dash(racks_path, "")))
    racks_path <- tryCatch(cops_config_file("racks.csv"),
                           error = function(e) "")
  if (nzchar(cops_or_dash(racks_path, "")) && file.exists(racks_path)) {
    inv <- tryCatch(
      if (exists("cops_read_inventory", mode = "function"))
        cops_read_inventory(racks_path)
      else read.csv(racks_path, stringsAsFactors = FALSE,
                    colClasses = "character", check.names = FALSE,
                    strip.white = TRUE),
      error = function(e) NULL)
    if (!is.null(inv) && nrow(inv) && "hostname" %in% names(inv)) {
      inv[is.na(inv)] <- ""
      hit <- inv[tolower(trimws(inv$hostname)) == want, , drop = FALSE]
      if (nrow(hit)) rack_row <- as.list(hit[1L, , drop = FALSE])
    }
  }
  phys_class <- if (!is.null(rack_row))
    COPS_INFRA_CLASS_MAP[cops_profile_normalize(
      cops_or_dash(rack_row$profile, ""))]
  else NA_character_
  if (!is.null(rack_row) && (is.na(phys_class) || !nzchar(phys_class)))
    rack_row <- NULL   # a rack row exists but its class is not infra

  bay_row <- NULL
  if (exists("cops_load_rack_pdu_config", mode = "function")) {
    bays <- tryCatch(cops_load_rack_pdu_config(), error = function(e) NULL)
    if (!is.null(bays) && nrow(bays)) {
      hit <- bays[tolower(bays$device) == want, , drop = FALSE]
      if (nrow(hit)) bay_row <- as.list(hit[1L, , drop = FALSE])
    }
  }

  reg_row <- NULL
  if (is.null(snmp_row) && is.null(rack_row) && is.null(bay_row) &&
      exists("cops_registry_db", mode = "function")) {
    reg_row <- tryCatch({
      con <- cops_registry_db()
      on.exit(cops_registry_close(con))
      cops_registry_init(con)
      tbl <- cops_registry_list_assets(con = con)
      if (!is.null(tbl) && nrow(tbl)) {
        tbl[is.na(tbl)] <- ""
        m <- tolower(trimws(tbl$inventory_name)) == want |
             tolower(trimws(tbl$asset_id)) == want
        if ("os_hostname" %in% names(tbl))
          m <- m | tolower(trimws(tbl$os_hostname)) == want
        hit <- tbl[m, , drop = FALSE]
        phys <- vapply(seq_len(nrow(hit)), function(i) {
          p <- cops_profile_normalize(cops_or_dash(
            if ("physical_profile" %in% names(hit))
              hit$physical_profile[i] else "", ""))
          if (!nzchar(p)) p <- cops_profile_normalize(
            cops_or_dash(hit$profile[i], ""))
          p
        }, character(1))
        hit <- hit[phys %in% names(COPS_INFRA_CLASS_MAP), , drop = FALSE]
        if (nrow(hit)) as.list(hit[1L, , drop = FALSE]) else NULL
      } else NULL
    }, error = function(e) NULL)
  }

  if (is.null(snmp_row) && is.null(rack_row) && is.null(bay_row) &&
      is.null(reg_row)) return(NULL)

  asset <- snmp_row %||% list()
  asset$asset_id <- cops_or_dash(asset$asset_id,
    cops_or_dash(rack_row$hostname, cops_or_dash(bay_row$device,
      cops_or_dash(reg_row$asset_id, name))))
  asset$hostname <- cops_or_dash(asset$hostname,
    cops_or_dash(rack_row$hostname, cops_or_dash(bay_row$device,
      cops_or_dash(reg_row$inventory_name, name))))
  asset$physical_profile <- cops_profile_normalize(cops_or_dash(
    rack_row$profile, cops_or_dash(reg_row$physical_profile, "")))
  asset$device_class <- tolower(cops_or_dash(asset$device_class,
    unname(cops_or_dash(phys_class,
      if (!is.null(bay_row)) "pdu" else
        COPS_INFRA_CLASS_MAP[asset$physical_profile] %||% "pdu"))))
  asset$management_ip <- cops_or_dash(asset$management_ip,
    cops_or_dash(rack_row$bmc_ip, ""))
  asset$rack <- cops_or_dash(asset$rack,
    cops_or_dash(rack_row$rack, cops_or_dash(bay_row$rack, "")))
  # Bay = explicit rack_pdus slot binding first; a racks.csv `ru` like
  # "1.1" is itself the vertical bay coordinate for zero-U PDUs.
  ru_bay <- cops_or_dash(rack_row$ru, "")
  asset$bay <- cops_or_dash(asset$bay,
    cops_or_dash(bay_row$slot,
      if (grepl("^[0-9]+\\.[0-9]+$", ru_bay)) ru_bay else ""))
  asset$snmp_profile <- cops_or_dash(asset$snmp_profile, "")
  asset$snmp_version <- cops_or_dash(asset$snmp_version, "")
  asset$snmp_credential_ref <- cops_or_dash(asset$snmp_credential_ref, "")
  asset$enabled <- cops_or_dash(asset$enabled, "")
  asset$snmp_configured <- !is.null(snmp_row)
  asset$resolution_source <- paste(c(
    if (!is.null(snmp_row)) "snmp_assets",
    if (!is.null(rack_row)) "racks",
    if (!is.null(bay_row)) "rack_pdus",
    if (!is.null(reg_row)) "registry"), collapse = "+")
  asset
}

#' Load the SNMP asset inventory — config/snmp_assets.csv next to
#' racks.csv unless COPS_SNMP_ASSETS_FILE overrides.  Columns:
#' asset_id,hostname,management_ip,device_class,vendor,model,serial,
#' firmware,snmp_profile,snmp_version,snmp_credential_ref,enabled,rack,bay
COPS_SNMP_ASSET_COLUMNS <- c(
  "asset_id", "hostname", "management_ip", "device_class", "vendor",
  "model", "serial", "firmware", "snmp_profile", "snmp_version",
  "snmp_credential_ref", "enabled", "rack", "bay")

cops_snmp_assets_path <- function() {
  configured <- Sys.getenv("COPS_SNMP_ASSETS_FILE", "")
  if (nzchar(configured)) return(configured)
  racks <- tryCatch(cops_site()$racks_file, error = function(e) "")
  if (!nzchar(racks)) racks <- cops_config_file("racks.csv")
  file.path(dirname(racks), "snmp_assets.csv")
}

cops_snmp_load_assets <- function(path = cops_snmp_assets_path()) {
  if (!file.exists(path)) {
    return(as.data.frame(setNames(
      replicate(length(COPS_SNMP_ASSET_COLUMNS), character(0),
                simplify = FALSE), COPS_SNMP_ASSET_COLUMNS),
      stringsAsFactors = FALSE))
  }
  frame <- tryCatch(read.csv(path, stringsAsFactors = FALSE,
                             colClasses = "character", check.names = FALSE,
                             na.strings = character(0),
                             comment.char = "#"),
                    error = function(e) NULL)
  if (is.null(frame)) return(cops_snmp_load_assets("/nonexistent"))
  for (col in COPS_SNMP_ASSET_COLUMNS)
    if (!(col %in% names(frame))) frame[[col]] <- ""
  frame <- frame[, COPS_SNMP_ASSET_COLUMNS, drop = FALSE]
  frame[is.na(frame)] <- ""
  frame <- frame[tolower(frame$enabled) %in% c("", "1", "true", "yes"), ,
                 drop = FALSE]
  frame
}

#' Build the Net-SNMP option vector for a credential.  Auth material is
#' written to a private temp snmp.conf — never argv — and referenced via
#' SNMPCONFPATH at exec time.
cops_snmp_cred_conf <- function(cred, version = "2c") {
  # The protocol version belongs to the device (firmware), not the
  # credential — an explicit per-asset snmp_version wins; the cred's
  # version is the fallback when the asset leaves it blank.
  ver <- tolower(cops_or_dash(version, cred$version))
  lines <- character(0)
  if (ver %in% c("1", "2", "2c")) {
    comm <- cops_or_dash(cred$community, "")
    if (!nzchar(comm)) return(NULL)
    lines <- c(lines, sprintf("defCommunity %s", comm))
    list(lines = lines, args = c("-v", if (ver == "1") "1" else "2c"))
  } else if (ver == "3") {
    user <- cops_or_dash(cred$user, "")
    if (!nzchar(user)) return(NULL)
    lines <- c(lines,
      sprintf("defSecurityName %s", user),
      sprintf("defSecurityLevel %s",
              cops_or_dash(cred$sec_level, "authPriv")))
    auth_key <- cops_or_dash(cred$auth_key %||% cred$auth_passphrase, "")
    if (nzchar(auth_key)) {
      lines <- c(lines,
        sprintf("defAuthType %s", cops_or_dash(cred$auth_proto, "SHA")),
        sprintf("defAuthPassphrase %s", auth_key))
    }
    priv_key <- cops_or_dash(cred$priv_key %||% cred$priv_passphrase, "")
    if (nzchar(priv_key)) {
      lines <- c(lines,
        sprintf("defPrivType %s", cops_or_dash(cred$priv_proto, "AES")),
        sprintf("defPrivPassphrase %s", priv_key))
    }
    list(lines = lines, args = c("-v", "3"))
  } else NULL
}

#' Secret values carried by a credential — used to scrub freeform text
#' (Net-SNMP stderr/stdout) before it enters results, diagnostics, events,
#' or logs.  Key-based redaction cannot help once a secret is embedded in
#' a tool's error string, so the literal values are stripped at the exec
#' boundary where they are still known.
cops_snmp_secret_values <- function(cred) {
  c <- if (is.list(cred) && !is.null(cred$cred)) cred$cred else cred
  if (!is.list(c)) return(character(0))
  vals <- vapply(COPS_SECRET_KEYS, function(k)
    cops_or_dash(c[[k]], ""), character(1))
  unique(vals[nzchar(vals)])
}

#' Replace every known secret value in `text` with "[REDACTED]".  Called
#' on Net-SNMP stdout/stderr inside cops_snmp_exec so a config-parse error
#' echoing `defCommunity <secret>` can never reach logs/Jobs/API/UI.
cops_snmp_scrub <- function(text, cred) {
  text <- cops_or_dash(text, "")
  for (v in cops_snmp_secret_values(cred)) {
    text <- gsub(v, "[REDACTED]", text, fixed = TRUE)
  }
  text
}

#' Drop Net-SNMP MIB-loader diagnostics — "MIB search path:",
#' "Cannot find module (X-MIB)", "Cannot adopt OID in X-MIB",
#' "Unlinked OID in X-MIB" — from captured tool output.  Hosts without
#' installed MIB files emit this chatter on every exec (the tools attempt
#' their compiled-in default module list at startup); exec_local_bash
#' merges it into stdout where it otherwise becomes bogus OID keys or,
#' worse, the surfaced failure `detail` instead of the real reason.
#' These lines are library noise, never transaction output — real poll
#' errors ("Timeout: No Response", "Unknown user name", …) survive.
cops_snmp_clean_noise <- function(text) {
  lines <- strsplit(cops_or_dash(text, ""), "\n", fixed = TRUE)[[1L]]
  noise <- grepl(
    "^MIB search path:|^Cannot find module \\(|^Cannot adopt OID in |^Unlinked OID in ",
    lines)
  paste(lines[!noise], collapse = "\n")
}

#' Execute a Net-SNMP read through the provider boundary.
#' `op` is one of get/getnext/bulkwalk; `oids` are profile-supplied.
#' Returns list(ok, values{named by oid}, latency_ms, error) — the
#' community/secret is confined to the temp conf and never logged.
#'
#' `exec_fn` is the explicit dependency-injection seam for tests: a
#' function(cmd_string) -> list(ok, stdout, stderr) replacing the local
#' exec helper.  Production callers never pass it — there is no
#' environment-controlled mock path.  Test doubles live under
#' tests/fixtures/ (see cops_test_snmp_exec()).
cops_snmp_exec <- function(asset, op = c("get", "getnext", "bulkwalk"),
                           oids = character(0), cred = NULL,
                           timeout_sec = 10L, exec_fn = NULL) {
  op <- match.arg(op)
  host <- trimws(cops_or_dash(asset$management_ip %||%
                              asset$ip %||% asset$hostname, ""))
  if (!nzchar(host) || grepl("[^A-Za-z0-9.:-]", host)) {
    return(list(ok = FALSE, error = "invalid_management_address"))
  }
  if (!length(oids)) return(list(ok = FALSE, error = "no_oids"))
  cred_ok <- isTRUE(cred$ok)
  conf_dir <- tempfile("cops-snmp-")
  dir_ok <- tryCatch(
    dir.create(conf_dir, mode = "0700", showWarnings = FALSE),
    error = function(e) FALSE)
  if (!isTRUE(dir_ok) || !dir.exists(conf_dir)) {
    return(list(ok = FALSE, error = "credential_file_unavailable",
                credential = "configured"))
  }
  created_dir <- conf_dir
  on.exit(unlink(created_dir, recursive = TRUE), add = TRUE)
  args <- c()
  env_prefix <- ""
  if (cred_ok) {
    built <- cops_snmp_cred_conf(cred$cred,
                                 version = asset$snmp_version %||% "2c")
    if (is.null(built)) {
      return(list(ok = FALSE, error = "credential_incomplete",
                  credential = "configured"))
    }
    conf_file <- file.path(conf_dir, "snmp.conf")
    write_ok <- tryCatch({
      writeLines(built$lines, conf_file)
      Sys.chmod(conf_file, mode = "0600")
      file.exists(conf_file) &&
        identical(file.info(conf_file)$mode, as.octmode("600"))
    }, error = function(e) FALSE)
    if (!isTRUE(write_ok)) {
      return(list(ok = FALSE, error = "credential_file_unavailable",
                  credential = "configured"))
    }
    # MIBS= (empty) suppresses net-snmp's compiled-in default MIB module
    # list at startup — every OID COPS polls is numeric (-Oqn), so no MIB
    # translation is ever needed, and on hosts without installed MIB files
    # the attempt only floods stderr with "Cannot find module" chatter
    # that merges into the parsed output stream.
    env_prefix <- sprintf("SNMPCONFPATH=%s MIBS=", shQuote(conf_dir))
    args <- c(args, built$args)
  } else {
    return(list(ok = FALSE, error = cred$error %||%
                  "missing_snmp_credential", credential = "missing"))
  }
  bin <- switch(op, get = "snmpget", getnext = "snmpgetnext",
                bulkwalk = "snmpbulkwalk")
  # Preflight the real binary only when the real exec will run — an
  # injected exec_fn replaces the shell-out entirely and must not depend
  # on host Net-SNMP being installed.
  if (is.null(exec_fn) && !nzchar(Sys.which(bin))) {
    return(list(ok = FALSE, error = sprintf("%s_not_found", bin)))
  }
  args <- c(args, "-Oqn", "-r", "1", "-t",
            as.character(as.integer(timeout_sec)), host, oids)
  t0 <- proc.time()[3]
  run <- exec_fn %||% exec_local_bash
  res <- run(sprintf("%s %s %s", env_prefix, bin,
                     paste(shQuote(args), collapse = " ")))
  latency <- round((proc.time()[3] - t0) * 1000)
  out <- cops_snmp_clean_noise(cops_snmp_scrub(res$stdout, cred))
  err <- cops_snmp_clean_noise(cops_snmp_scrub(res$stderr, cred))
  # exec_local_bash returns `status` (0 = success); test doubles return
  # `ok`.  Accept either shape — without this, a real Net-SNMP success
  # read as a failure because $ok was NULL.
  res_ok <- isTRUE(res$ok) || identical(res$status %||% -1L, 0L)
  if (!res_ok || (!nzchar(out) && nzchar(err))) {
    # exec_local_bash merges stderr into stdout (2>&1) — the real Net-SNMP
    # reason ("Timeout: No Response", "Unknown user name", …) may be in
    # `out`.  Surface it (scrubbed) so failures are diagnosable; truncate
    # to keep Jobs/log lines bounded.
    detail <- trimws(cops_or_dash(err, ""))
    if (!nzchar(detail)) {
      tail_lines <- tail(strsplit(out, "\n", fixed = TRUE)[[1L]], 3L)
      detail <- trimws(paste(tail_lines, collapse = " | "))
    }
    if (!nzchar(detail)) detail <- "poll_failed"
    if (nchar(detail) > 200) detail <- substr(detail, 1, 200)
    return(list(ok = FALSE, error = detail, latency_ms = latency,
                credential = "configured"))
  }
  values <- list()
  for (line in strsplit(out, "\n", fixed = TRUE)[[1L]]) {
    line <- trimws(line)
    if (!nzchar(line)) next
    kv <- strsplit(line, "\\s+", perl = TRUE)[[1L]]
    oid <- kv[1L]
    # -Oqn output keys are numeric OIDs — anything else is tool chatter
    if (!grepl("^\\.?[0-9]+(\\.[0-9]+)*$", oid)) next
    val <- paste(kv[-1L], collapse = " ")
    values[[oid]] <- val
  }
  list(ok = TRUE, values = values, latency_ms = latency,
       credential = "configured")
}

#' Walk an indexed table declared by the profile (`tables:` — each table
#' has a `base` OID walked with bulkwalk and `columns` appended to it;
#' the trailing index suffix keys the rows).  Only data the MIB actually
#' exposes is produced — an unreachable table yields an empty list, never
#' invented rows.
cops_snmp_poll_tables <- function(asset, profile, cred = NULL,
                                  exec_fn = NULL) {
  out <- list()
  for (tname in names(profile$tables %||% list())) {
    tdef <- profile$tables[[tname]]
    base <- cops_or_dash(tdef$base, "")
    cols <- tdef$columns %||% list()
    if (!nzchar(base) || !length(cols)) next
    res <- cops_snmp_exec(asset, "bulkwalk", base, cred = cred,
                          exec_fn = exec_fn)
    if (!isTRUE(res$ok)) next
    rows <- list()
    # A column is either a bare ".NN" suffix or a map {sfx, scale}.
    col_oids <- vapply(cols, function(c)
      paste0(base, cops_or_dash(if (is.list(c)) c$sfx else c, "")),
      character(1))
    col_scale <- vapply(cols, function(c)
      suppressWarnings(as.numeric(
        if (is.list(c)) cops_or_dash(c$scale, "1") else "1")),
      numeric(1))
    col_scale[!is.finite(col_scale)] <- 1
    for (full_oid in names(res$values)) {
      raw <- res$values[[full_oid]]
      if (cops_snmp_is_bad_value(raw)) next
      for (ci in seq_along(col_oids)) {
        col_oid <- col_oids[ci]
        if (!startsWith(full_oid, col_oid)) next
        idx <- substring(full_oid, nchar(col_oid) + 1L)
        idx <- sub("^\\.", "", idx)
        if (!nzchar(idx)) next
        clean <- cops_snmp_clean_value(raw)
        num <- suppressWarnings(as.numeric(clean))
        val <- if (is.finite(num)) num * col_scale[ci] else clean
        rows[[idx]] <- modifyList(rows[[idx]] %||% list(),
          setNames(list(val), names(col_oids)[ci]))
        rows[[idx]]$updated <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ",
                                      tz = "UTC")
      }
    }
    if (length(rows)) out[[tname]] <- rows
  }
  out
}

#' Failure snapshot — a poll error still produces an honest record:
#' quality=unavailable, a communication-failure event, and diagnostics
#' carrying the error + last_failed_poll.  Never a fabricated zero.
cops_snmp_failure_snapshot <- function(asset, profile, error,
                                       latency_ms = NULL, cred_state =
                                       "configured") {
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  list(
    asset_id = cops_or_dash(asset$asset_id %||% asset$hostname, ""),
    device_class = cops_or_dash(asset$device_class, "other_snmp"),
    source = "SNMP", collector = "cops-snmp",
    profile = cops_or_dash(if (is.list(profile)) profile$name else
                           profile, "generic"),
    quality = "unavailable",
    metrics = list(), tables = list(),
    events = list(list(
      asset_id = cops_or_dash(asset$asset_id %||% asset$hostname, ""),
      severity = "warning", kind = "communication",
      metric = "snmp.poll",
      message = sprintf("SNMP poll failed: %s", cops_or_dash(error, "?")),
      source_type = "snmp", collector = "cops-snmp", at = now)),
    diagnostics = list(
      provider = "SNMP", version = cops_or_dash(asset$snmp_version, "2c"),
      credential = cred_state, latency_ms = latency_ms,
      last_failed_poll = now, error = cops_or_dash(error, "poll_failed")),
    collected_at = now)
}

#' Poll one infrastructure asset for a cadence class and normalize into a
#' COPS snapshot.  Poll failure -> quality unavailable + honest error —
#' never a fabricated zero.
cops_snmp_poll_asset <- function(asset, cadence = "fast",
                                 profiles = NULL, exec_fn = NULL) {
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  if (!cops_snmp_asset_ok(asset)) {
    return(list(ok = FALSE, error = "not_infrastructure",
                asset_id = cops_or_dash(
                  asset$asset_id %||% asset$hostname, ""),
                quality = "unavailable"))
  }
  profile <- cops_snmp_profile(asset, profiles = profiles)
  if (is.null(profile)) {
    return(list(ok = FALSE, error = "no_snmp_profile",
                asset_id = cops_or_dash(
                  asset$asset_id %||% asset$hostname, ""),
                quality = "unavailable"))
  }
  cred <- cops_snmp_resolve_cred(asset)
  if (!isTRUE(cred$ok)) {
    return(list(ok = FALSE, error = cred$error,
                asset_id = cops_or_dash(
                  asset$asset_id %||% asset$hostname, ""),
                quality = "unavailable", credential = "missing",
                profile = profile$name,
                snapshot = cops_snmp_failure_snapshot(
                  asset, profile, cred$error, cred_state = "missing")))
  }
  oids <- cops_snmp_oids(profile, cadence)
  oid_vec <- vapply(oids, function(o) cops_or_dash(o$oid, ""),
                    character(1))
  oid_vec <- oid_vec[nzchar(oid_vec)]
  res <- cops_snmp_exec(asset, "get", oid_vec, cred = cred,
                        exec_fn = exec_fn)
  if (!isTRUE(res$ok)) {
    return(list(ok = FALSE, error = res$error,
                asset_id = cops_or_dash(
                  asset$asset_id %||% asset$hostname, ""),
                quality = "unavailable", credential = "configured",
                latency_ms = res$latency_ms, profile = profile$name,
                snapshot = cops_snmp_failure_snapshot(
                  asset, profile, res$error,
                  latency_ms = res$latency_ms)))
  }
  # Map raw OID values back onto their normalized metric names.
  results <- list()
  for (metric in names(oids)) {
    oid <- cops_or_dash(oids[[metric]]$oid, "")
    results[[metric]] <- res$values[[oid]] %||% ""
  }
  snap <- cops_snmp_snapshot(asset, profile, results,
    poll_meta = list(latency_ms = res$latency_ms,
                     last_poll = now, credential_ok = TRUE))
  # Indexed tables (phases/banks/outlets) are walked on the heavier
  # cadences — never on every fast tick.
  if (cadence %in% c("normal", "slow", "all") &&
      length(profile$tables %||% list())) {
    snap$tables <- cops_snmp_poll_tables(asset, profile, cred = cred,
                                         exec_fn = exec_fn)
  }
  snap$ok <- TRUE
  snap
}

#' Explicit discovery — bulkwalk a subtree.  For initial discovery,
#' profile development, and troubleshooting only; routine polling uses
#' targeted GETs.
cops_snmp_discover <- function(asset, subtree = "",
                               cred = NULL, exec_fn = NULL) {
  cred <- cred %||% cops_snmp_resolve_cred(asset)
  if (!isTRUE(cred$ok)) {
    return(list(ok = FALSE, error = cred$error, credential = "missing"))
  }
  oid <- if (nzchar(cops_or_dash(subtree, ""))) subtree else
    ".1.3.6.1.4.1"   # vendor enterprise tree by default
  cops_snmp_exec(asset, "bulkwalk", oid, cred = cred, timeout_sec = 30L,
                 exec_fn = exec_fn)
}

#' Snapshot store — one JSON per asset under collection/snmp/.
cops_snmp_snapshot_path <- function(asset_id) {
  dir <- file.path(
    Sys.getenv("COPS_COLLECTION_DIR",
               tryCatch(cops_site()$collection_dir,
                        error = function(e) "")),
    "snmp")
  if (!dir.exists(dir)) dir.create(dir, recursive = TRUE, mode = "0750")
  file.path(dir, paste0(gsub("[^A-Za-z0-9._-]", "_", asset_id), ".json"))
}

cops_snmp_write_snapshot <- function(snap) {
  path <- cops_snmp_snapshot_path(snap$asset_id)
  jsonlite::write_json(snap, path, auto_unbox = TRUE, pretty = TRUE)
  path
}

#' Read the latest SNMP snapshot for a drawer/diagnostic — stale results
#' remain visible with their honest quality label.
cops_snmp_read_snapshot <- function(asset_id) {
  path <- cops_snmp_snapshot_path(asset_id)
  if (!file.exists(path)) return(NULL)
  tryCatch(jsonlite::read_json(path, simplifyVector = FALSE),
           error = function(e) NULL)
}
