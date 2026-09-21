# =============================================================================
# rack_pdu.R — four zero-U vertical PDU bays per physical rack
# =============================================================================

COPS_RACK_PDU_COLUMNS <- c("rack", "slot", "device", "amps", "voltage", "phase", "feed", "label")
COPS_RACK_PDU_SLOT_COUNT <- 4L

cops_rack_pdu_path <- function() {
  configured <- Sys.getenv("COPS_RACK_PDUS_FILE", "")
  if (nzchar(configured)) return(configured)
  racks_file <- tryCatch(cops_site()$racks_file, error = function(error) "")
  if (!nzchar(racks_file) && exists("COPS_CONFIG", inherits = TRUE)) {
    racks_file <- cops_or_dash(COPS_CONFIG$racks_file, "")
  }
  if (!nzchar(racks_file)) racks_file <- cops_config_file("racks.csv")
  file.path(dirname(racks_file), "rack_pdus.csv")
}

cops_rack_pdu_empty_frame <- function() {
  as.data.frame(setNames(replicate(length(COPS_RACK_PDU_COLUMNS), character(0), simplify = FALSE),
                         COPS_RACK_PDU_COLUMNS), stringsAsFactors = FALSE)
}

cops_load_rack_pdu_config <- function(path = cops_rack_pdu_path()) {
  if (!file.exists(path)) return(cops_rack_pdu_empty_frame())
  frame <- tryCatch(read.csv(path, stringsAsFactors = FALSE, colClasses = "character",
                             check.names = FALSE, na.strings = character(0)),
                    error = function(error) NULL)
  if (is.null(frame)) return(cops_rack_pdu_empty_frame())
  for (column in COPS_RACK_PDU_COLUMNS) if (!(column %in% names(frame))) frame[[column]] <- ""
  frame <- frame[, COPS_RACK_PDU_COLUMNS, drop = FALSE]
  frame[is.na(frame)] <- ""
  frame$rack <- trimws(frame$rack)
  frame$slot <- as.character(suppressWarnings(as.integer(frame$slot)))
  valid <- nzchar(frame$rack) & suppressWarnings(as.integer(frame$slot)) %in% seq_len(COPS_RACK_PDU_SLOT_COUNT)
  frame[valid, , drop = FALSE]
}

cops_rack_pdu_number <- function(value, label, maximum) {
  text <- trimws(cops_or_dash(value, ""))
  if (!nzchar(text)) return("")
  number <- suppressWarnings(as.numeric(text))
  if (!is.finite(number) || number <= 0 || number > maximum) {
    stop(sprintf("%s must be a positive number no greater than %s.", label, maximum), call. = FALSE)
  }
  format(number, scientific = FALSE, trim = TRUE)
}

cops_save_rack_pdu_slot <- function(rack, slot, fields,
                                    path = cops_rack_pdu_path()) {
  rack <- trimws(cops_or_dash(rack, ""))
  slot <- suppressWarnings(as.integer(slot))
  if (!nzchar(rack)) stop("Rack is required.", call. = FALSE)
  if (!is.finite(slot) || !(slot %in% seq_len(COPS_RACK_PDU_SLOT_COUNT))) {
    stop("PDU slot must be between 1 and 4.", call. = FALSE)
  }
  clean <- function(name) {
    value <- trimws(cops_or_dash(fields[[name]], ""))
    gsub("[\r\n]", " ", value)
  }
  phase <- clean("phase")
  if (nzchar(phase) && !(phase %in% c("1", "3"))) stop("Phase must be 1 or 3.", call. = FALSE)
  row <- data.frame(
    rack = rack, slot = as.character(slot), device = clean("device"),
    amps = cops_rack_pdu_number(fields$amps, "Rated amps", 400),
    voltage = cops_rack_pdu_number(fields$voltage, "Voltage", 1000),
    phase = phase, feed = clean("feed"), label = clean("label"),
    stringsAsFactors = FALSE, check.names = FALSE
  )
  frame <- cops_load_rack_pdu_config(path)
  keep <- !(tolower(frame$rack) == tolower(rack) & suppressWarnings(as.integer(frame$slot)) == slot)
  frame <- frame[keep, , drop = FALSE]
  if (any(nzchar(unlist(row[1, setdiff(COPS_RACK_PDU_COLUMNS, c("rack", "slot")), drop = FALSE])))) {
    frame <- rbind(frame, row)
  }
  if (nrow(frame)) {
    frame <- frame[order(vapply(frame$rack, cops_rack_sort_key, ""), as.integer(frame$slot)), , drop = FALSE]
  }
  if (!dir.exists(dirname(path))) dir.create(dirname(path), recursive = TRUE, mode = "0750")
  tmp <- tempfile(pattern = ".rack-pdus.", tmpdir = dirname(path))
  on.exit(unlink(tmp), add = TRUE)
  write.csv(frame, tmp, row.names = FALSE, quote = TRUE, na = "")
  Sys.chmod(tmp, mode = "0640")
  if (!file.rename(tmp, path)) stop("Unable to publish rack PDU configuration.", call. = FALSE)
  invisible(row)
}

cops_rack_pdu_infer_amps <- function(...) {
  text <- paste(vapply(list(...), cops_or_dash, "", dash = ""), collapse = " ")
  match <- regmatches(tolower(text), regexpr("(^|[^0-9])(20|30|50|60|100)[[:space:]]*a(mp)?([^a-z]|$)",
                                          tolower(text), perl = TRUE))
  if (!length(match) || !nzchar(match)) return("")
  sub(".*?(20|30|50|60|100).*", "\\1", match)
}

cops_rack_pdu_slots <- function(rack_name, pdu_devices = list(), config = NULL) {
  if (is.null(config)) config <- cops_load_rack_pdu_config()
  slots <- lapply(seq_len(COPS_RACK_PDU_SLOT_COUNT), function(index) list(
    rack = rack_name, slot = index, side = if (index <= 2L) "left" else "right",
    position = if (index %% 2L == 1L) 1L else 2L,
    device = "", amps = "", voltage = "", phase = "", feed = "", label = "",
    source = "empty", conflict = character(0)
  ))

  rows <- config[tolower(config$rack) == tolower(rack_name), , drop = FALSE]
  if (nrow(rows)) {
    for (i in seq_len(nrow(rows))) {
      index <- suppressWarnings(as.integer(rows$slot[i]))
      if (!is.finite(index) || !(index %in% seq_len(COPS_RACK_PDU_SLOT_COUNT))) next
      for (field in setdiff(COPS_RACK_PDU_COLUMNS, c("rack", "slot"))) {
        slots[[index]][[field]] <- cops_or_dash(rows[[field]][i], "")
      }
      slots[[index]]$source <- "configured"
    }
  }

  # Inventory `pdu` rows bind ONLY through their explicit bay value
  # (`ru` = "1.1"-"1.4") — no automatic assignment to the first empty
  # slot.  A second claim on the same slot produces NO authoritative
  # owner: every claimant (sitting owner included) moves into the
  # conflict list and the slot renders as contested, not silently won.
  devices <- Filter(function(device) identical(tolower(cops_or_dash(device$kind, "")), "pdu"),
                    pdu_devices %||% list())
  if (length(devices)) {
    configured_devices <- tolower(vapply(slots, function(slot) cops_or_dash(slot$device, ""), ""))
    for (device in devices) {
      name <- cops_or_dash(device$device, "")
      if (!nzchar(name) || tolower(name) %in% configured_devices) next
      bay <- trimws(cops_or_dash(device$bay, ""))
      index <- if (grepl("^1\\.[1-4]$", bay)) {
        as.integer(substr(bay, 3L, 3L))
      } else NA_integer_
      # No explicit bay -> the row stays in inventory but takes no slot.
      if (is.na(index)) next
      if (identical(slots[[index]]$source, "conflict") ||
          nzchar(slots[[index]]$device)) {
        # Contested: pull any sitting owner out — the bay has no
        # authoritative owner while two or more PDUs claim it.
        slots[[index]]$conflict <- unique(c(
          slots[[index]]$conflict %||% character(0),
          if (nzchar(slots[[index]]$device)) slots[[index]]$device,
          name))
        slots[[index]]$device <- ""
        slots[[index]]$source <- "conflict"
        next
      }
      slots[[index]]$device <- name
      slots[[index]]$amps <- cops_rack_pdu_infer_amps(name, device$cluster, device$node_class)
      slots[[index]]$source <- "inventory"
      configured_devices[index] <- tolower(name)
    }
  }
  slots
}

#' Sum configured PDU apparent-power ratings for a rack.
#'
#' A rating is used only when current, voltage, and phase are all explicit.
#' Missing electrical evidence is never silently filled with a site default.
#' Lives here (not rack_ui.R) so the rack API computes the identical figure
#' without loading UI code.
cops_rack_pdu_capacity_w <- function(rack) {
  slots <- rack$pdu_slots %||% list()
  if (!length(slots)) return(NA_real_)
  ratings <- vapply(slots, function(pdu) {
    amps <- suppressWarnings(as.numeric(cops_rack_scalar(pdu$amps, "")))
    volts <- suppressWarnings(as.numeric(cops_rack_scalar(pdu$voltage, "")))
    phase <- cops_rack_scalar(pdu$phase, "")
    if (!is.finite(amps) || !is.finite(volts) || !(phase %in% c("1", "3"))) {
      return(NA_real_)
    }
    amps * volts * if (identical(phase, "3")) sqrt(3) else 1
  }, numeric(1))
  ratings <- ratings[is.finite(ratings) & ratings > 0]
  if (!length(ratings)) NA_real_ else sum(ratings)
}
