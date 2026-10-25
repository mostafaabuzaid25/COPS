# =============================================================================
# inventory_validator.R — canonical rack/inventory CSV validation
# =============================================================================
#
# Implements the COPS 11-column inventory schema and validation rules.
# This is static configuration validation; it does not require SSH, IPMI,
# Slurm, or network access.
#
# Canonical header:
#   HOSTNAME,RACK,RU,HEIGHT,PROFILE,BMC IP,BMC USER,BMC CHECK
# =============================================================================

# --- constants ---------------------------------------------------------------

COPS_INVENTORY_CANONICAL_HEADER <- "HOSTNAME,RACK,RU,HEIGHT,PROFILE,BMC IP,BMC USER,BMC CHECK"
COPS_INVENTORY_LEGACY_HEADER <- "hostname,rack,ru,height,type,profile,bmc_ip,bmc_user,bmc_check"
# v16 export/import contract (derived artifact of the registry's
# rack_placements) — four columns, case-sensitive header.  The retired
# five-column form (…,bmc_ip) is recognized and rejected, never parsed.
COPS_INVENTORY_EXPORT_HEADER <- "hostname,KH,RU,H"

COPS_INVENTORY_VALIDATOR_COLUMNS <- c(
  "hostname", "rack", "ru", "height", "profile",
  "bmc_ip", "bmc_user", "bmc_check"
)

COPS_INVENTORY_VALIDATOR_DISPLAY <- c(
  "HOSTNAME", "RACK", "RU", "HEIGHT", "PROFILE",
  "BMC IP", "BMC USER", "BMC CHECK"
)

# Valid profile values come from the registry: canonical keys resolve
# through cops_profile_normalize(); `auto` is a policy token, not a
# profile (accepted in the column, never a classification).

# BMC CHECK is a provenance/availability label, not a transport choice.
# Active values describe the FreeIPMI out-of-band collector and OS-native
# agent telemetry; retired transports (in-band ipmi/lanplus/redfish) remain
# listed so historical inventory rows still validate, but nothing in the
# runtime produces them anymore.
COPS_BMC_STATES <- c("ipmi_inband", "os_native", "open", "unsupported",
                     "not_supported", "device_missing", "tool_missing",
                     "permission_denied", "agent_offline",
                     "hardware_unavailable", "oob_not_configured",
                     "command_failed", "timeout", "unknown",
                     # out-of-band FreeIPMI states (current production)
                     "freeipmi_oob", "bmc_not_mapped", "credential_missing",
                     "authentication_failed", "insufficient_privilege",
                     "connection_timeout", "bmc_busy", "ipmi_2_0_unavailable",
                     "unsupported_cipher_suite", "unsupported_capability",
                     "partial_response", "protocol_error", "rate_limited",
                     "collection_cancelled", "stale", "bmc_disabled",
                     "circuit_open", "ready", "reachable", "collecting",
                     # retired transports — historical rows only
                     "lanplus", "redfish", "redfish_unavailable",
                     "bmc_unreachable", "-")
COPS_DEFAULT_RACK_HEIGHT <- 42L

COPS_BMC_IPV4_RE <- paste0(
  "^(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\\.",
  "(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\\.",
  "(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\\.",
  "(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$"
)

# --- small helpers -----------------------------------------------------------

# --- header detection --------------------------------------------------------

#' Normalize a CSV header token for comparison.
#' Removes spaces, hyphens and underscores and lower-cases.
cops_inventory_token <- function(x) {
  x <- tolower(trimws(as.character(x)))
  x <- gsub("[[:space:]_-]+", "", x)
  x
}

cops_inventory_canonical_tokens <- function() {
  cops_inventory_token(COPS_INVENTORY_VALIDATOR_DISPLAY)
}

cops_inventory_legacy_tokens <- function() {
  cops_inventory_token(strsplit(COPS_INVENTORY_LEGACY_HEADER, ",")[[1]])
}

cops_inventory_export_tokens <- function() {
  cops_inventory_token(strsplit(COPS_INVENTORY_EXPORT_HEADER, ",")[[1]])
}

#' Detect whether a line is an inventory header.
#'
#' Returns:
#'   TRUE  - line matches the canonical or legacy header exactly
#'   FALSE - line is a data row (or empty/comment)
#'   NA    - line looks header-like but has wrong columns/order
cops_inventory_header_detect <- function(line) {
  if (!is.character(line) || length(line) != 1) return(NA)
  line <- trimws(line)
  if (!nzchar(line) || startsWith(line, "#")) return(NA)
  parts <- strsplit(line, ",")[[1]]
  if (length(parts) == 4L &&
      all(cops_inventory_token(parts) == cops_inventory_export_tokens()))
    return(TRUE)
  # Retired 5-column export header (…,bmc_ip) — recognized explicitly so
  # it lands a "malformed header" error instead of parsing as data.
  if (length(parts) == 5L &&
      all(cops_inventory_token(parts) ==
          c(cops_inventory_export_tokens(), "bmcip")))
    return(NA)
  # Legacy headers carry one extra column (`type` at position 5).
  if (length(parts) != length(COPS_INVENTORY_VALIDATOR_COLUMNS) &&
      length(parts) != length(COPS_INVENTORY_VALIDATOR_COLUMNS) + 1L) {
    # A data row with != expected column count is not a header; let validation catch it.
    return(FALSE)
  }
  tokens <- cops_inventory_token(parts)
  canonical <- cops_inventory_canonical_tokens()
  legacy <- cops_inventory_legacy_tokens()
  # Legacy used `device` instead of `hostname`.
  tokens[tokens == "device"] <- "hostname"
  if ((length(parts) == length(canonical) && all(tokens == canonical)) ||
      (length(parts) == length(legacy) && all(tokens == legacy)))
    return(TRUE)
  # Heuristic: if the first token is clearly a header word and the second is
  # rack/ru, the file probably has a malformed header.
  if ((tokens[1] %in% c("hostname", "host", "name", "device")) &&
      (tokens[2] %in% c("rack", "ru"))) return(NA)
  FALSE
}

#' Return the kind of an inventory header line.
cops_inventory_header_kind <- function(line) {
  if (!is.character(line) || length(line) != 1) return("none")
  line <- trimws(line)
  if (!nzchar(line) || startsWith(line, "#")) return("none")
  parts <- strsplit(line, ",")[[1]]
  if (length(parts) == 4L &&
      all(cops_inventory_token(parts) == cops_inventory_export_tokens()))
    return("export")
  if (length(parts) == 5L &&
      all(cops_inventory_token(parts) ==
          c(cops_inventory_export_tokens(), "bmcip")))
    return("malformed")
  if (length(parts) != length(COPS_INVENTORY_VALIDATOR_COLUMNS) &&
      length(parts) != length(COPS_INVENTORY_VALIDATOR_COLUMNS) + 1L)
    return("none")
  tokens <- cops_inventory_token(parts)
  canonical <- cops_inventory_canonical_tokens()
  legacy <- cops_inventory_legacy_tokens()
  tokens[tokens == "device"] <- "hostname"
  if (length(parts) == length(canonical) && all(tokens == canonical))
    return("canonical")
  if (length(parts) == length(legacy) && all(tokens == legacy))
    return("legacy")
  "malformed"
}

# --- low-level helpers -------------------------------------------------------

#' Agent-managed compute-ish asset (server/head/storage kinds +
#' `auto`) — resolved through the registry, never a parallel list.
cops_inventory_is_managed <- function(profile) {
  cops_profile_is_managed(profile)
}

#' Infrastructure device class — resolved through the registry `infra`
#' attribute.
cops_inventory_is_infra <- function(profile) {
  cops_profile_is_infra(profile)
}

#' Normalize readable/legacy spellings to the canonical profile name.
#' Loose file spellings resolve through the registry's import-tolerance
#' table (both stripped and hyphenated token forms); everything else
#' goes through the single normalizer.
cops_inventory_profile_normalize <- function(profile) {
  if (is.null(profile) || !length(profile) || is.na(profile[[1L]])) return("")
  value <- tolower(trimws(as.character(profile[[1L]])))
  for (token in c(gsub("[[:space:]_-]+", "", value),
                  gsub("[[:space:]_]+", "-", value))) {
    if (token %in% names(COPS_PROFILE_IMPORT_SYNONYMS)) {
      return(unname(COPS_PROFILE_IMPORT_SYNONYMS[[token]]))
    }
  }
  cops_profile_normalize(value)
}

cops_validate_ipv4 <- function(ip) {
  if (is.null(ip) || length(ip) != 1 || !nzchar(as.character(ip))) return(FALSE)
  grepl(COPS_BMC_IPV4_RE, as.character(ip))
}

#' Canonicalise a cluster name: lowercase, keep unassigned, preserve empty.
cops_canonical_cluster <- function(cluster) {
  if (is.null(cluster) || length(cluster) == 0) return("")
  c <- tolower(trimws(as.character(cluster[1])))
  if (is.na(c) || c %in% c("na", "null", "none", "unknown", "unassigned")) {
    if (c == "unassigned") return("unassigned")
    return("")
  }
  c
}

#' Validate a single RU/height pair and convert top-down legacy data.
#'
#' Returns a list with:
#'   ru_low   - lowest occupied RU
#'   ru_high  - highest occupied RU
#'   error    - character string or NULL
#'   warning  - character string or NULL
cops_inventory_ru_validate <- function(ru, height, rack_height = COPS_DEFAULT_RACK_HEIGHT, ru_is_top = FALSE) {
  out <- list(ru_low = NA_integer_, ru_high = NA_integer_, error = NULL, warning = NULL)
  if (is.null(ru) || length(ru) == 0) {
    out$error <- "missing RU"
    return(out)
  }
  if (is.null(height) || length(height) == 0) height <- 1L
  ru_i <- suppressWarnings(as.integer(ru))
  h_i <- suppressWarnings(as.integer(height))
  if (length(ru_i) != 1 || is.na(ru_i)) {
    out$error <- sprintf("invalid RU '%s'", as.character(ru))
    return(out)
  }
  if (length(h_i) != 1 || is.na(h_i) || h_i < 1) {
    h_i <- 1L
    out$warning <- "invalid or missing HEIGHT; using 1"
  }
  if (ru_i < 1) {
    out$error <- sprintf("RU must be >= 1 (got %d)", ru_i)
    return(out)
  }

  # Two possible interpretations of the CSV RU field:
  #   canonical: RU = lowest occupied unit (upward)
  #   legacy:    RU = top occupied unit (height extends downward in RU number)
  # The file header tells us which convention to trust.
  low_as_low  <- ru_i
  high_as_low <- ru_i + h_i - 1L
  low_as_top  <- ru_i - h_i + 1L
  high_as_top <- ru_i

  fits_low  <- (low_as_low >= 1 && high_as_low <= rack_height)
  fits_top  <- (high_as_top <= rack_height && high_as_top >= 1)

  if (isTRUE(ru_is_top)) {
    # Legacy/headerless file: assume the CSV RU is the top unit.
    if (fits_top) {
      out$ru_low <- low_as_top
      out$ru_high <- high_as_top
      if (low_as_top < 1) {
        out$warning <- sprintf(
          "RU %d with height %d extends above the top of the %dU rack (lowest U%d)",
          ru_i, h_i, rack_height, low_as_top)
      }
      return(out)
    }
    if (fits_low) {
      # Top interpretation does not fit; fall back to low.
      out$ru_low <- low_as_low
      out$ru_high <- high_as_low
      out$warning <- sprintf(
        "RU %d with height %d exceeds %dU rack as top RU; interpreted as lowest U",
        ru_i, h_i, rack_height)
      return(out)
    }
  } else {
    # Canonical file: RU is the lowest unit.
    if (fits_low) {
      out$ru_low <- low_as_low
      out$ru_high <- high_as_low
      return(out)
    }
    if (fits_top) {
      # Low interpretation does not fit; fall back to top.
      out$ru_low <- low_as_top
      out$ru_high <- high_as_top
      out$warning <- sprintf(
        "RU %d with height %d exceeds %dU rack as lowest U; interpreted as top RU (lowest U%d)",
        ru_i, h_i, rack_height, low_as_top)
      return(out)
    }
  }

  # Neither interpretation fits.
  out$error <- sprintf(
    "rack boundary violation: RU %d height %d does not fit in %dU rack",
    ru_i, h_i, rack_height)
  return(out)
}

# The historical high-BW/low-BW hostname-consistency check was removed with
# the low_bw/high_bw columns — agent registry aliases own name resolution now.

# --- parsing -----------------------------------------------------------------

#' Read raw inventory rows from a file.
#'
#' Returns a list:
#'   has_header    - logical/NA
#'   header_line   - character or NULL
#'   header_line_no- integer or NULL
#'   rows          - data.frame of character columns (snake_case names)
#'   raw_lines     - the kept (non-empty, non-comment) lines
#'   line_numbers  - original line numbers for raw_lines
#'   issues        - list of validation issues found while parsing
cops_inventory_read_raw <- function(path) {
  issues <- list()
  if (!nzchar(path) || !file.exists(path)) {
    return(list(has_header = FALSE, header_kind = "none",
                header_line = NULL, header_line_no = NULL,
                rows = data.frame(), raw_lines = character(0),
                line_numbers = integer(0), issues = issues))
  }

  all_lines <- tryCatch(readLines(path, warn = FALSE), error = function(e) character(0))
  all_lines <- trimws(all_lines)
  kept <- nzchar(all_lines) & !startsWith(all_lines, "#")
  line_numbers <- which(kept)
  lines <- all_lines[kept]

  if (length(lines) == 0) {
    return(list(has_header = FALSE, header_kind = "none",
                header_line = NULL, header_line_no = NULL,
                rows = data.frame(), raw_lines = character(0),
                line_numbers = integer(0), issues = issues))
  }

  # Skip one or more leading header lines.  Some historical files contain
  # both a legacy and a canonical header; treat both as header material.
  header_idx <- 0L
  header_line <- NULL
  header_line_no <- NULL
  header_kind <- "none"
  has_header <- FALSE
  for (i in seq_along(lines)) {
    check <- cops_inventory_header_detect(lines[i])
    if (isTRUE(check) || is.na(check)) {
      header_idx <- i
      header_line <- lines[i]
      header_line_no <- line_numbers[i]
      kind <- cops_inventory_header_kind(lines[i])
      if (is.na(check)) {
        header_kind <- "malformed"
        issues[[length(issues) + 1L]] <- list(
          severity = "error",
          line = header_line_no,
          hostname = "",
          field = "header",
          message = paste("malformed header:", header_line)
        )
      } else if (kind %in% c("canonical", "legacy", "export")) {
        # The first header line sets the file convention; later matching lines
        # are simply duplicate headers to skip.
        if (header_kind == "none") header_kind <- kind
      }
      has_header <- TRUE
    } else {
      break
    }
  }

  # seq_len() guards the header-only file: `(header_idx + 1):length(lines)`
  # counts DOWN when the header is the last kept line, re-reading the
  # header as a data row plus an NA row (the duplicated-lines bug).
  idx <- seq_len(length(lines) - header_idx) + header_idx
  data_lines <- lines[idx]
  data_line_numbers <- line_numbers[idx]

  n <- length(data_lines)
  rows <- if (n > 0L) {
    matrix("", nrow = n, ncol = length(COPS_INVENTORY_VALIDATOR_COLUMNS))
  } else {
    matrix(character(0), nrow = 0, ncol = length(COPS_INVENTORY_VALIDATOR_COLUMNS))
  }
  colnames(rows) <- COPS_INVENTORY_VALIDATOR_COLUMNS

  if (n > 0L) {
    for (i in seq_len(n)) {
      ln <- data_line_numbers[i]
      line <- data_lines[i]
      fields <- strsplit(line, ",")[[1]]
      fields <- trimws(fields)
      # Legacy rows carry the removed `type` column at position 5 — drop it
      # silently rather than flagging a width error during migration.
      if (length(fields) == length(COPS_INVENTORY_VALIDATOR_COLUMNS) + 1L &&
          !identical(header_kind, "export"))
        fields <- fields[-5L]
      # v16 export contract (hostname,KH,RU,H) maps onto the canonical
      # field positions; profile/bmc_ip/bmc_user/bmc_check are not file
      # fields and are skipped during validation.  A 5-field row in an
      # export-kind file is now a width error (extra-column input is
      # rejected, never silently truncated).
      if (identical(header_kind, "export") && length(fields) == 4L)
        fields <- c(fields[1:4], "", "", "", "")
      # Remove leading/trailing empty strings? No: empty fields are meaningful.
      if (length(fields) != length(COPS_INVENTORY_VALIDATOR_COLUMNS)) {
        issues[[length(issues) + 1L]] <- list(
          severity = "error",
          line = ln,
          hostname = if (length(fields) >= 1) fields[1] else "",
          field = "columns",
          message = sprintf(
            "expected %d columns, got %d (line %d, hostname '%s')",
            length(COPS_INVENTORY_VALIDATOR_COLUMNS), length(fields), ln,
            if (length(fields) >= 1) fields[1] else ""
          )
        )
        # Pad or truncate so the rest of validation can continue.
        if (length(fields) < length(COPS_INVENTORY_VALIDATOR_COLUMNS))
          fields <- c(fields, rep("", length(COPS_INVENTORY_VALIDATOR_COLUMNS) - length(fields)))
        if (length(fields) > length(COPS_INVENTORY_VALIDATOR_COLUMNS))
          fields <- fields[seq_len(length(COPS_INVENTORY_VALIDATOR_COLUMNS))]
      }
      rows[i, ] <- fields
    }
  }

  rows <- as.data.frame(rows, stringsAsFactors = FALSE, check.names = FALSE)
  rows$line_no <- data_line_numbers
  rows$raw <- data_lines

  list(
    has_header = has_header,
    header_kind = header_kind,
    header_line = header_line,
    header_line_no = header_line_no,
    rows = rows,
    raw_lines = data_lines,
    line_numbers = data_line_numbers,
    issues = issues
  )
}

# --- validation --------------------------------------------------------------

#' Add a structured issue.
cops_issue <- function(issues, severity, line, hostname, field, message) {
  issues[[length(issues) + 1L]] <- list(
    severity = severity,
    line = line,
    hostname = if (is.null(hostname)) "" else as.character(hostname),
    field = if (is.null(field)) "" else as.character(field),
    message = message
  )
  issues
}

#' Validate a parsed inventory and return rows + issues.
#'
#' @param path  Path to the CSV file.
#' @param rack_heights  Named list of rack heights (default 42 for unspecified racks).
cops_inventory_validate <- function(path, rack_heights = list(), ru_is_top = NULL) {
  parsed <- cops_inventory_read_raw(path)
  issues <- parsed$issues
  rows <- parsed$rows
  # Legacy and headerless files used top RU; canonical files use lowest RU.
  if (is.null(ru_is_top)) {
    ru_is_top <- parsed$header_kind %in% c("legacy", "none")
  }
  # The 4-column export contract carries no profile/bmc_user/bmc_check —
  # those checks are skipped for export-kind files.
  export_contract <- identical(parsed$header_kind, "export")

  if (nrow(rows) == 0L) {
    summary <- list(
      total = 0L, errors = 0L, warnings = 0L, info = 0L,
      rack_count = 0L, profile_counts = integer(0), cluster_count = 0L,
      missing_bmc = 0L, unknown_bmc = 0L, unreachable_bmc = 0L,
      duplicate_hostnames = character(0), duplicate_bmc_ips = character(0),
      invalid_ru = 0L, overlaps = 0L
    )
    return(list(
      rows = rows,
      has_header = parsed$has_header,
      errors = issues,
      warnings = list(),
      info = list(),
      summary = summary
    ))
  }

  # Trackers
  seen_managers <- list()   # hostname -> list of rack+ru
  seen_infras <- list()     # hostname -> list of rack+ru
  seen_bmc_ips <- list()    # ip -> list of hostname
  occupancy <- list()       # rack -> RU -> list(hostname, ru_low, ru_high)
  ru_issues <- 0L
  overlap_count <- 0L

  # Normalised rows
  out_rows <- list()

  for (i in seq_len(nrow(rows))) {
    row <- as.list(rows[i, COPS_INVENTORY_VALIDATOR_COLUMNS, drop = FALSE])
    row$line_no <- rows$line_no[i]
    row$raw <- as.character(rows$raw[i])

    # --- HOSTNAME ---
    hostname <- trimws(as.character(row$hostname))
    if (!nzchar(hostname)) {
      issues <- cops_issue(issues, "error", row$line_no, "", "hostname",
                          sprintf("line %d: missing HOSTNAME", row$line_no))
    }
    row$hostname <- hostname

    # --- RACK ---
    rack <- cops_or_dash(row$rack, "")
    ru_blank <- !nzchar(trimws(cops_or_dash(row$ru, "")))
    if (!nzchar(rack)) {
      if (ru_blank) {
        # Blank rack AND ru = explicitly unplaced inventory (not-yet-racked
        # assets, VM guests) — the rack view renders them in the not-placed
        # list.  A warning keeps them visible in the report without
        # blocking validation.
        issues <- cops_issue(issues, "warning", row$line_no, hostname,
                            "rack", "unplaced — no rack/RU assigned")
      } else {
        issues <- cops_issue(issues, "error", row$line_no, hostname, "rack",
                            "missing RACK (RU is set)")
      }
    }
    row$rack <- rack

    # --- PROFILE (pre-pass) — needed early: `pdu` rows validate RU as a
    # bay (1.1-1.4), not as a rack unit.  The authoritative normalize +
    # issue pass below reuses this value.
    profile <- cops_inventory_profile_normalize(row$profile)

    # --- RU / HEIGHT ---
    if (identical(profile, "pdu")) {
      place <- if (exists("cops_parse_placement", mode = "function"))
        cops_parse_placement(row$ru, "pdu") else
        list(ok = nzchar(trimws(cops_or_dash(row$ru, ""))), bay = "",
             status = "INVALID", error = "missing RU")
      if (!isTRUE(place$ok)) {
        issues <- cops_issue(issues, "error", row$line_no, hostname, "ru",
                            sprintf("line %d: %s", row$line_no, place$error))
        ru_issues <- ru_issues + 1L
      } else if (identical(place$status, "PDU_BAY_REQUIRED")) {
        # Unverified bay is not an error — but it is never silent: the
        # report names every vertical PDU awaiting an explicit 1.1-1.4
        # assignment so operators can physically confirm and set it.
        issues <- cops_issue(issues, "warning", row$line_no, hostname, "ru",
          sprintf(paste0("line %d: vertical PDU '%s' has no verified bay ",
                         "(PDU_BAY_REQUIRED — set 1.1/1.2/1.3/1.4 after ",
                         "physical confirmation)"), row$line_no, hostname))
      }
      row$ru_low <- NA_integer_
      row$ru_high <- NA_integer_
      row$ru <- if (isTRUE(place$ok)) place$bay else
        trimws(cops_or_dash(row$ru, ""))
      row$height <- "0"
    } else if (!nzchar(rack) && ru_blank) {
      # Explicitly unplaced row — no RU to validate.
      row$ru_low <- NA_integer_
      row$ru_high <- NA_integer_
      row$ru <- ""
      row$height <- trimws(cops_or_dash(row$height, ""))
    } else {
      rack_height <- as.integer(cops_or_dash(rack_heights[[rack]], COPS_DEFAULT_RACK_HEIGHT))
      if (is.na(rack_height) || rack_height < 1) rack_height <- COPS_DEFAULT_RACK_HEIGHT
      ru_val <- cops_inventory_ru_validate(row$ru, row$height, rack_height, ru_is_top)
      if (!is.null(ru_val$error)) {
        issues <- cops_issue(issues, "error", row$line_no, hostname, "ru",
                            sprintf("line %d: %s", row$line_no, ru_val$error))
        ru_issues <- ru_issues + 1L
      }
      if (!is.null(ru_val$warning)) {
        issues <- cops_issue(issues, "warning", row$line_no, hostname, "ru", ru_val$warning)
      }
      row$ru_low <- ru_val$ru_low
      row$ru_high <- ru_val$ru_high
      row$ru <- as.character(row$ru_low)
      row$height <- as.character(ru_val$ru_high - ru_val$ru_low + 1L)
    }

    # Cluster and routes are agent-populated — no longer file fields.
    row$cluster <- ""

    # --- PROFILE --- the single classification field (normalized in the
    # RU pre-pass above; `profile` already holds the normalized value).
    # The 4-column export contract has no profile column — profile is an
    # asset attribute in the registry, not a file field.
    if (export_contract) {
      profile <- ""
    } else if (!nzchar(profile)) {
      issues <- cops_issue(issues, "error", row$line_no, hostname, "profile",
                          "missing PROFILE")
      profile <- ""
    } else if (!cops_profile_is_known(profile) &&
               !identical(profile, "auto")) {
      issues <- cops_issue(issues, "warning", row$line_no, hostname, "profile",
                          sprintf("unknown PROFILE '%s'", row$profile))
    }
    row$profile <- profile

    # --- BMC fields ---
    bmc_ip <- cops_or_dash(row$bmc_ip, "")
    bmc_user <- cops_or_dash(row$bmc_user, "")
    bmc_check <- tolower(trimws(cops_or_dash(row$bmc_check, "")))

    # Normalise empty BMC with no credentials to '-'.
    if (!nzchar(bmc_ip) && !nzchar(bmc_user) &&
        (!nzchar(bmc_check) || bmc_check %in% c("unknown", "-"))) {
      if (bmc_check == "unknown") {
        issues <- cops_issue(issues, "warning", row$line_no, hostname, "bmc_check",
                            "BMC CHECK 'unknown' with no IP/user; should be '-'")
      }
      bmc_check <- "-"
    }

    # Validate state.  The export contract carries no CHECK column —
    # its absence is schema, not a stale row.
    if (export_contract) {
      bmc_check <- ""
    } else if (!nzchar(bmc_check) || bmc_check == "-") {
      if (nzchar(bmc_ip) || nzchar(bmc_user)) {
        issues <- cops_issue(issues, "warning", row$line_no, hostname, "bmc_check",
                            "BMC IP/user present but CHECK is '-'/empty")
      }
    } else if (!(bmc_check %in% COPS_BMC_STATES)) {
      issues <- cops_issue(issues, "warning", row$line_no, hostname, "bmc_check",
                          sprintf("unknown BMC CHECK value '%s'", row$bmc_check))
    } else if (bmc_check %in% c("lanplus", "redfish", "redfish_unavailable")) {
      # Retired transports: a live check value can no longer be produced —
      # flag so operators normalize the row to an OOB/OS-native label.
      issues <- cops_issue(issues, "warning", row$line_no, hostname, "bmc_check",
                          sprintf("BMC CHECK '%s' is a retired transport label; use freeipmi_oob/os_native or an availability state", bmc_check))
    } else if (bmc_check %in% c("ipmi_inband", "os_native", "bmc_unreachable")) {
      if (!nzchar(bmc_ip)) {
        issues <- cops_issue(issues, "info", row$line_no, hostname, "bmc_ip",
                            sprintf("BMC CHECK '%s' — BMC IP is optional metadata under this collection mode", bmc_check))
      }
    }

    # Validate IPv4.
    if (nzchar(bmc_ip) && !cops_validate_ipv4(bmc_ip)) {
      issues <- cops_issue(issues, "error", row$line_no, hostname, "bmc_ip",
                          sprintf("malformed BMC IP '%s'", bmc_ip))
    }

    row$bmc_ip <- bmc_ip
    row$bmc_user <- bmc_user
    row$bmc_check <- bmc_check

    # --- duplicates and overlaps ---
    if (nzchar(hostname) && nzchar(rack) && !is.na(row$ru_low)) {
      if (cops_inventory_is_managed(profile)) {
        seen_managers[[hostname]] <- c(
          seen_managers[[hostname]],
          list(list(rack = rack, ru_low = row$ru_low)))
      } else {
        seen_infras[[hostname]] <- c(
          seen_infras[[hostname]],
          list(list(rack = rack, ru_low = row$ru_low)))
      }
    }

    if (nzchar(bmc_ip)) {
      seen_bmc_ips[[bmc_ip]] <- c(seen_bmc_ips[[bmc_ip]], hostname)
    }

    # Horizontal overlap detection uses the lowest..highest RU range. Only
    # profile `pdu` is zero-U; `rack_pdu` is normal RU-mounted equipment.
    if (!identical(profile, "pdu") && nzchar(rack) && !is.na(row$ru_low) && !is.na(row$ru_high)) {
      if (is.null(occupancy[[rack]])) occupancy[[rack]] <- list()
      overlap <- FALSE
      for (ru in seq(row$ru_low, row$ru_high)) {
        existing <- occupancy[[rack]][[as.character(ru)]]
        if (!is.null(existing)) {
          overlap <- TRUE
          overlap_count <- overlap_count + 1L
          issues <- cops_issue(issues, "error", row$line_no, hostname, "ru",
                              sprintf(
                                "Rack %s U%d overlap: '%s' (U%d-U%d) already occupied by '%s' (U%d-U%d)",
                                rack, ru, hostname, row$ru_low, row$ru_high,
                                existing$hostname, existing$ru_low, existing$ru_high))
          break
        }
      }
      if (!overlap) {
        for (ru in seq(row$ru_low, row$ru_high)) {
          occupancy[[rack]][[as.character(ru)]] <- list(
            hostname = hostname, ru_low = row$ru_low, ru_high = row$ru_high)
        }
      }
    }

    out_rows[[length(out_rows) + 1L]] <- row
  }

  # --- post-row duplicate checks ---
  for (hn in names(seen_managers)) {
    if (length(seen_managers[[hn]]) > 1L) {
      locs <- vapply(seen_managers[[hn]], function(x) paste0(x$rack, ":U", x$ru_low), "")
      issues <- cops_issue(issues, "error", NA, hn, "hostname",
                          sprintf("duplicate managed hostname '%s' at %s",
                                  hn, paste(locs, collapse = ", ")))
    }
  }
  for (hn in names(seen_infras)) {
    locs <- vapply(seen_infras[[hn]], function(x) paste0(x$rack, ":U", x$ru_low), "")
    if (length(locs) > 1L) {
      issues <- cops_issue(issues, "warning", NA, hn, "hostname",
                          sprintf("duplicate infrastructure hostname '%s' at %s",
                                  hn, paste(locs, collapse = ", ")))
    }
  }
  for (ip in names(seen_bmc_ips)) {
    hosts <- seen_bmc_ips[[ip]]
    if (length(hosts) > 1L) {
      issues <- cops_issue(issues, "warning", NA, paste(hosts, collapse = ","), "bmc_ip",
                          sprintf("duplicate BMC IP '%s' used by %s", ip, paste(hosts, collapse = ", ")))
    }
  }

  # Build data frame from out_rows for convenient consumption.
  df <- if (length(out_rows) > 0L) {
    cols <- COPS_INVENTORY_VALIDATOR_COLUMNS
    m <- do.call(rbind, lapply(out_rows, function(r) as.character(r[cols])))
    m <- as.data.frame(m, stringsAsFactors = FALSE, check.names = FALSE)
    names(m) <- cols
    m$line_no <- vapply(out_rows, function(r) as.integer(r$line_no), integer(1))
    m$ru_low <- vapply(out_rows, function(r) as.integer(r$ru_low), integer(1))
    m$ru_high <- vapply(out_rows, function(r) as.integer(r$ru_high), integer(1))
    m
  } else {
    data.frame()
  }

  # Summary
  severities <- sapply(issues, function(i) i$severity)
  errors <- issues[severities == "error"]
  warnings <- issues[severities == "warning"]
  info <- issues[severities == "info"]

  profile_counts <- table(toupper(df$profile))
  missing_bmc <- sum(df$bmc_check == "-" | df$bmc_check == "")
  unknown_bmc <- sum(df$bmc_check == "unknown")
  unreachable_bmc <- sum(df$bmc_check == "bmc_unreachable")

  summary <- list(
    total = nrow(df),
    errors = length(errors),
    warnings = length(warnings),
    info = length(info),
    rack_count = length(unique(df$rack[df$rack != ""])),
    profile_counts = profile_counts,
    cluster_count = length(unique(df$cluster[df$cluster != "" & df$cluster != "unassigned"])),
    missing_bmc = missing_bmc,
    unknown_bmc = unknown_bmc,
    unreachable_bmc = unreachable_bmc,
    duplicate_hostnames = names(seen_managers)[sapply(seen_managers, length) > 1L],
    duplicate_bmc_ips = names(seen_bmc_ips)[sapply(seen_bmc_ips, length) > 1L],
    invalid_ru = ru_issues,
    overlaps = overlap_count
  )

  list(
    rows = df,
    has_header = parsed$has_header,
    errors = errors,
    warnings = warnings,
    info = info,
    summary = summary
  )
}

#' Format a validation result for the CLI.
cops_inventory_validate_report <- function(result, path = "") {
  s <- result$summary
  lines <- c(
    "Inventory Validation",
    "--------------------",
    sprintf("File:  %s", path),
    sprintf("Header present: %s", if (isTRUE(result$has_header)) "yes" else if (is.na(result$has_header)) "malformed" else "no"),
    sprintf("Rows:  %d", s$total),
    sprintf("Racks: %d", s$rack_count),
    sprintf("Clusters: %d", s$cluster_count),
    sprintf("Errors:   %d", s$errors),
    sprintf("Warnings: %d", s$warnings),
    sprintf("Info:     %d", s$info),
    "",
    "Type counts:")
  if (length(s$profile_counts) > 0) {
    for (nm in names(s$profile_counts)) {
      lines <- c(lines, sprintf("  %-15s %d", nm, as.integer(s$profile_counts[nm])))
    }
  } else {
    lines <- c(lines, "  (none)")
  }
  lines <- c(lines, "",
             sprintf("Missing BMC:    %d", s$missing_bmc),
             sprintf("Unknown BMC:    %d", s$unknown_bmc),
             sprintf("Unreachable BMC: %d", s$unreachable_bmc),
             sprintf("Invalid RU:     %d", s$invalid_ru),
             sprintf("Overlaps:       %d", s$overlaps))

  all_issues <- c(result$errors, result$warnings, result$info)
  if (length(all_issues) > 0) {
    lines <- c(lines, "", "Issues:")
    for (i in all_issues) {
      badge <- toupper(i$severity)
      loc <- if (is.na(i$line) || !nzchar(as.character(i$line))) "" else sprintf("line %s ", i$line)
      lines <- c(lines, sprintf("%-7s %s%s / %s: %s",
                                badge, loc,
                                if (nzchar(i$hostname)) i$hostname else "-",
                                if (nzchar(i$field)) i$field else "-",
                                i$message))
    }
  }
  paste(lines, collapse = "\n")
}
