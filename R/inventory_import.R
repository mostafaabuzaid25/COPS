# R/inventory_import.R — inventory CSV normalization / safe auto-repair.
#
# Used by bin/cops-inventory-import, the admin import UI, and the first-run
# setup wizard.  Produces a NORMALIZED data frame plus a per-row report:
#
#   KEEP        row already canonical
#   REPAIR      format fixed safely (case/whitespace/extra columns/type fold)
#   QUARANTINE  ambiguous — preserved in the report, not written
#   DROP-EMPTY  completely empty row removed
#
# SAFE repairs only: header case/alias mapping, whitespace trim, profile
# spelling normalization, integer height normalization, boolean text
# normalization, legacy `type`->profile fold, empty-row removal.  The
# importer NEVER guesses hostname/rack/RU/BMC-IP/profile/asset identity
# when ambiguous — those rows are QUARANTINED.

#' Map a header token to a canonical column name or NA.
#' Covers case variants, punctuation, and common historical aliases.
cops_import_header_map <- function(tok) {
  t <- tolower(trimws(as.character(tok)))
  t <- gsub("[[:space:]_-]+", "", t)
  switch(t,
    hostname = "hostname", host = "hostname", name = "hostname",
    device = "hostname", asset = "hostname", assetid = "hostname",
    node = "hostname",
    rack = "rack",
    ru = "ru", u = "ru", rackunit = "ru",
    height = "height", h = "height", units = "height",
    profile = "profile", class = "profile", kind = "profile",
    type = "type",
    bmcip = "bmc_ip", bmc = "bmc_ip", bmcaddr = "bmc_ip",
    ipmiip = "bmc_ip", dracip = "bmc_ip", iloip = "bmc_ip",
    bmcuser = "bmc_user", ipmiuser = "bmc_user",
    bmccheck = "bmc_check", bmcstate = "bmc_check",
    NA_character_)
}

#' Normalize a profile value.  Returns list(value, repaired, ambiguous).
cops_import_profile <- function(v) {
  orig <- v
  v <- tolower(trimws(as.character(v)))
  v <- gsub("[[:space:]_]+", "-", v)
  if (!nzchar(v)) return(list(value = "", repaired = nzchar(trimws(orig)),
                             ambiguous = FALSE))
  synonyms <- c(
    compute = "cpu", server = "cpu", node = "cpu", cpunode = "cpu",
    gpucompute = "gpu", gpunode = "gpu",
    `head` = "cluster-head", `head-node` = "cluster-head",
    headnode = "cluster-head", `clusterhead` = "cluster-head",
    `login-node` = "cluster-login", loginnode = "cluster-login",
    mgmt = "management", `mgmt-node` = "management",
    store = "storage", net = "network", netdevice = "network",
    `rack-pdu` = "rack_pdu", rackpdu = "rack_pdu",
    vm = "vm-guest", vmguest = "vm-guest", guest = "vm-guest")
  if (v %in% names(synonyms)) {
    return(list(value = unname(synonyms[[v]]), repaired = TRUE,
                ambiguous = FALSE))
  }
  if (v %in% COPS_INVENTORY_PROFILES) {
    return(list(value = v, repaired = !identical(v, orig), ambiguous = FALSE))
  }
  # Unknown non-empty profile — ambiguous; never silently reclassify.
  list(value = orig, repaired = FALSE, ambiguous = TRUE)
}

#' Normalize the whole input file.  `lines` are raw CSV lines (header
#' optional).  Returns list(frame = canonical data.frame, report =
#' data.frame(input_row, normalized, action, reason)).
cops_inventory_import <- function(lines) {
  if (!length(lines)) {
    return(list(frame = NULL,
                report = data.frame(input_row = character(0),
                                    normalized = character(0),
                                    action = character(0),
                                    reason = character(0),
                                    stringsAsFactors = FALSE)))
  }
  lines <- trimws(lines)
  lines <- lines[nzchar(lines) | seq_along(lines) == 1L]

  # --- header handling --------------------------------------------------------
  header_map <- NULL
  first <- strsplit(lines[1], ",", fixed = TRUE)[[1]]
  mapped <- vapply(first, cops_import_header_map, character(1))
  has_header <- any(!is.na(mapped)) &&
    any(grepl("hostname|host|device|name|node", tolower(first)))
  if (has_header) {
    header_map <- mapped
    lines <- lines[-1]
  }
  canonical <- COPS_INVENTORY_FILE_COLUMNS
  report <- list()
  out_rows <- list()

  for (ln in lines) {
    ln <- trimws(ln)
    # A completely empty row (or only commas/whitespace) drops out.
    if (!nzchar(gsub("[,[:space:]]", "", ln))) {
      report[[length(report) + 1L]] <-
        list(input_row = ln, normalized = "",
             action = "DROP-EMPTY", reason = "empty row")
      next
    }
    parts <- strsplit(ln, ",", fixed = TRUE)[[1]]
    if (!is.null(header_map)) {
      # Column-oriented input: pick canonical fields by header position.
      vals <- stats::setNames(rep("", length(canonical)), canonical)
      for (i in seq_along(parts)) {
        col <- if (i <= length(header_map)) header_map[i] else NA_character_
        if (is.na(col) || !col %in% names(vals)) next
        vals[[col]] <- parts[i]
      }
      # Legacy `type` folds into a blank profile cell.
      typ <- ""
      for (i in seq_along(parts)) {
        if (i <= length(header_map) &&
            identical(unname(header_map[i]), "type")) typ <- trimws(parts[i])
      }
      row <- unname(vals)
      names(row) <- canonical
      row_extra_type <- typ
    } else {
      # Positional input: pad/truncate to the canonical width.
      row_extra_type <- ""
      if (length(parts) == length(canonical) + 1L) {
        # Legacy 9-column row: ...,type,profile,... — fold type.
        row_extra_type <- parts[5]
        parts <- parts[-5]
      }
      if (length(parts) < length(canonical)) {
        parts <- c(parts, rep("", length(canonical) - length(parts)))
      }
      if (length(parts) > length(canonical)) {
        # Extra trailing columns are ignored — the report records it.
        parts <- parts[seq_len(length(canonical))]
      }
      row <- parts
      names(row) <- canonical
    }
    row <- vapply(row, function(x) trimws(as.character(x)), character(1))

    reasons <- character(0)
    action <- "KEEP"

    # Legacy `type` folds into blank profile.
    if (nzchar(row_extra_type) && !nzchar(row[["profile"]])) {
      lt <- tolower(row_extra_type)
      if (lt %in% names(COPS_TYPE_PROFILE)) {
        row[["profile"]] <- unname(COPS_TYPE_PROFILE[[lt]])
        reasons <- c(reasons, "type folded into profile")
        action <- "REPAIR"
      }
    }

    # Profile spelling normalization.
    if (nzchar(row[["profile"]])) {
      pr <- cops_import_profile(row[["profile"]])
      if (isTRUE(pr$ambiguous)) {
        report[[length(report) + 1L]] <- list(
          input_row = ln,
          normalized = paste(unname(row), collapse = ","),
          action = "QUARANTINE",
          reason = sprintf("unrecognized profile '%s'", row[["profile"]]))
        next
      }
      if (isTRUE(pr$repaired) && !identical(pr$value, row[["profile"]])) {
        reasons <- c(reasons, sprintf("profile normalized to %s", pr$value))
        row[["profile"]] <- pr$value
        action <- "REPAIR"
      }
    }

    # HEIGHT: normalize integer text; non-integer -> quarantine (never guess).
    if (nzchar(row[["height"]])) {
      h <- trimws(row[["height"]])
      if (grepl("^[0-9]+$", h)) {
        if (!identical(h, row[["height"]])) {
          reasons <- c(reasons, "height normalized")
          action <- "REPAIR"
        }
        row[["height"]] <- h
      } else if (grepl("^[0-9]+u$", tolower(h))) {
        row[["height"]] <- sub("[uU]$", "", h)
        reasons <- c(reasons, "height unit suffix removed")
        action <- "REPAIR"
      } else {
        report[[length(report) + 1L]] <- list(
          input_row = ln,
          normalized = paste(unname(row), collapse = ","),
          action = "QUARANTINE",
          reason = sprintf("height '%s' is not an integer", h))
        next
      }
    }

    # Hostname: trim/case-fold only — never invent one.
    row[["hostname"]] <- tolower(trimws(row[["hostname"]]))
    if (!nzchar(row[["hostname"]])) {
      report[[length(report) + 1L]] <- list(
        input_row = ln,
        normalized = paste(unname(row), collapse = ","),
        action = "QUARANTINE", reason = "missing hostname")
      next
    }

    # PDU bay (profile=pdu) keeps "1.1" as a STRING — never cast to numeric.
    # RU may legitimately carry a letter suffix or a bay for rack_pdu/pdu;
    # anything else non-numeric is quarantined, not guessed.
    if (nzchar(row[["ru"]])) {
      ru <- trimws(row[["ru"]])
      prof <- row[["profile"]]
      if (prof %in% c("pdu", "rack_pdu")) {
        if (!grepl("^[0-9]+\\.[0-9]+$", ru) && !grepl("^[0-9]+[A-Za-z]?$", ru)) {
          report[[length(report) + 1L]] <- list(
            input_row = ln,
            normalized = paste(unname(row), collapse = ","),
            action = "QUARANTINE",
            reason = sprintf("PDU bay '%s' is not 1.1-1.4 or a numeric RU", ru))
          next
        }
      } else if (!grepl("^[0-9]+[A-Za-z]?$", ru)) {
        report[[length(report) + 1L]] <- list(
          input_row = ln,
          normalized = paste(unname(row), collapse = ","),
          action = "QUARANTINE",
          reason = sprintf("RU '%s' is not numeric", ru))
        next
      }
      if (!identical(ru, row[["ru"]])) {
        row[["ru"]] <- ru
        action <- "REPAIR"
        reasons <- c(reasons, "RU whitespace trimmed")
      }
    }

    # BMC IP: validate shape; a malformed value is quarantined, not dropped.
    if (nzchar(row[["bmc_ip"]]) && row[["bmc_ip"]] != "-") {
      if (!grepl(COPS_BMC_IPV4_RE, row[["bmc_ip"]])) {
        report[[length(report) + 1L]] <- list(
          input_row = ln,
          normalized = paste(unname(row), collapse = ","),
          action = "QUARANTINE",
          reason = sprintf("malformed BMC IP '%s'", row[["bmc_ip"]]))
        next
      }
    }
    if (!nzchar(row[["bmc_check"]])) {
      row[["bmc_check"]] <- "-"
      reasons <- c(reasons, "bmc_check sentinel filled")
    }

    # KEEP means the row was already canonical — header mapping alone does
    # not count as a repair; only an actual change (or a recorded reason)
    # marks REPAIR.
    normalized <- paste(unname(row), collapse = ",")
    if (!identical(normalized, trimws(ln))) action <- "REPAIR"

    out_rows[[length(out_rows) + 1L]] <- row
    report[[length(report) + 1L]] <- list(
      input_row = ln,
      normalized = normalized,
      action = action,
      reason = paste(reasons, collapse = "; "))
  }

  frame <- if (length(out_rows)) {
    as.data.frame(do.call(rbind, out_rows), stringsAsFactors = FALSE)
  } else {
    as.data.frame(setNames(replicate(length(canonical), character(0),
                                   simplify = FALSE), canonical),
                  stringsAsFactors = FALSE)
  }
  rep <- if (length(report)) {
    as.data.frame(do.call(rbind, lapply(report, function(r)
      data.frame(input_row = r$input_row, normalized = r$normalized,
                 action = r$action, reason = r$reason,
                 stringsAsFactors = FALSE))), stringsAsFactors = FALSE)
  } else {
    data.frame(input_row = character(0), normalized = character(0),
               action = character(0), reason = character(0),
               stringsAsFactors = FALSE)
  }
  list(frame = frame, report = rep)
}

#' Import a CSV file from disk -> normalized frame + report.
cops_inventory_import_file <- function(path) {
  lines <- tryCatch(readLines(path, warn = FALSE), error = function(e) NULL)
  if (is.null(lines)) {
    return(list(frame = NULL, report = NULL,
                error = sprintf("cannot read %s", path)))
  }
  cops_inventory_import(lines)
}
