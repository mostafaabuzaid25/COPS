# R/inventory_edit.R — Active Inventory row-editor helpers.
#
# Pure/testable functions backing the Config → Infrastructure →
# Inventory Add/Edit row modal in R/app_server.R: canonical profile
# choices, the existing-rack <select> with an explicit new-rack
# sentinel, rack-name normalization/validation, the field diff that
# feeds the save-preview confirm overlay, and the open-time snapshot /
# in-mutate conflict contract.  Nothing here writes — every inventory
# persistence still funnels through cops_inventory_mutate().

# Ownership split (.agents/skills/cops-inventory-live-truth):
#   identity  (hostname, profile, bmc_ip) — agent-owned on live-bound
#             rows; the modal hides those inputs and the save path
#             re-reads the canonical row for them.
#   operator  (rack, ru, height, bmc_user, bmc_check) — operator-owned
#             always; heartbeats never overwrite them.
COPS_INVENTORY_IDENTITY_FIELDS <- c("hostname", "profile", "bmc_ip")
COPS_INVENTORY_OPERATOR_FIELDS <- c("rack", "ru", "height",
                                    "bmc_user", "bmc_check")

# Sentinel <option> value in the rack <select> — choosing it reveals the
# new-rack text input.  Rack-name validation rejects this literal so it
# can never reach racks.csv.
COPS_INVENTORY_RACK_NEW <- "__new__"

# Max accepted length for a new rack name — generous for datacenter
# conventions, still bounds the CSV cell.
COPS_INVENTORY_RACK_NAME_MAX <- 64L

#' Canonical profile <select> choices: COPS_PROFILE_KEYS in registry
#' order labelled through cops_profile_label_map().  `auto` is a
#' detection policy (never a stored profile) and aliases/noncanonical
#' tokens never appear — the dropdown can only emit canonical keys.
cops_inventory_profile_choices <- function() {
  labels <- cops_profile_label_map()
  stats::setNames(COPS_PROFILE_KEYS,
                  unname(labels[COPS_PROFILE_KEYS]))
}

#' Rack names currently present in the canonical inventory frame —
#' sorted unique non-empty rack cells for the editor select.
cops_inventory_rack_names <- function(frame) {
  if (is.null(frame) || !is.data.frame(frame) ||
      !("rack" %in% names(frame))) return(character(0))
  racks <- trimws(frame$rack)
  sort(unique(racks[nzchar(racks)]))
}

#' Rack <select> choices: existing racks (identity label/value) plus the
#' explicit "new rack" sentinel appended last.
cops_inventory_rack_choices <- function(racks) {
  racks <- sort(unique(racks[nzchar(racks)]))
  c(stats::setNames(racks, racks),
    stats::setNames(COPS_INVENTORY_RACK_NEW, "+ New rack\u2026"))
}

#' Normalize and validate a NEW rack name — same convention as the
#' rack-level editor (uppercase, all whitespace stripped).  Returns
#' list(ok, name, error); `name` is the normalized value on ok.
#'
#' Rules: non-empty after trim, no control characters (newline/CR/tab
#' can never enter the canonical CSV), no commas or quotes, no leading
#' '#' (comment line on reread), bounded length, not the sentinel
#' literal, and no case-insensitive duplicate of an existing rack.
cops_inventory_rack_name_check <- function(name,
                                         existing = character(0)) {
  raw <- cops_or_dash(name, "")
  norm <- function(error) list(ok = FALSE, name = "", error = error)
  if (!nzchar(trimws(raw)))
    return(norm("Rack name is required"))
  if (grepl("[[:cntrl:]]", raw))
    return(norm("Rack name may not contain control characters"))
  nm <- toupper(gsub("\\s+", "", trimws(raw)))
  if (!nzchar(nm))
    return(norm("Rack name is required"))
  if (grepl("[,\"']", nm))
    return(list(ok = FALSE, name = nm,
                error = "Rack name may not contain commas or quotes"))
  if (startsWith(nm, "#"))
    return(list(ok = FALSE, name = nm,
                error = "Rack name may not start with '#'"))
  if (nchar(nm) > COPS_INVENTORY_RACK_NAME_MAX)
    return(list(ok = FALSE, name = nm, error = sprintf(
      "Rack name is too long (max %d characters)",
      COPS_INVENTORY_RACK_NAME_MAX)))
  if (identical(nm, toupper(COPS_INVENTORY_RACK_NEW)))
    return(list(ok = FALSE, name = nm, error = sprintf(
      "'%s' is reserved", COPS_INVENTORY_RACK_NEW)))
  if (tolower(nm) %in% tolower(existing))
    return(list(ok = FALSE, name = nm,
                error = sprintf("Rack %s already exists", nm)))
  list(ok = TRUE, name = nm, error = "")
}

#' Resolve the submitted rack <select> + new-rack text into a rack name.
#' list(ok, rack, error).  `existing` is the rack-name list captured at
#' modal open (the duplicate check needs the full set, not just select
#' choices — a typed name can collide with any row's rack).
cops_inventory_rack_resolve <- function(select, new_name,
                                      existing = character(0)) {
  sel <- cops_or_dash(select, "")
  if (identical(sel, COPS_INVENTORY_RACK_NEW)) {
    chk <- cops_inventory_rack_name_check(new_name, existing)
    if (!isTRUE(chk$ok))
      return(list(ok = FALSE, rack = "", error = chk$error))
    return(list(ok = TRUE, rack = chk$name, error = ""))
  }
  if (!nzchar(sel))
    return(list(ok = FALSE, rack = "", error = "Rack is required"))
  list(ok = TRUE, rack = sel, error = "")
}

#' One inventory row as a flat named list of character cells — the
#' shared shape for stored-row, snapshot-field and submitted-value
#' comparisons (data.frame row, inventory_rows list, or named list all
#' normalize here).
cops_inventory_row_list <- function(row) {
  if (is.null(row)) return(NULL)
  r <- as.list(row)
  for (f in COPS_INVENTORY_FILE_COLUMNS)
    if (!(f %in% names(r))) r[[f]] <- ""
  lapply(r, function(v) cops_or_dash(v, ""))
}

#' Open-time snapshot for optimistic concurrency.  `fields` carries the
#' values the modal lets the operator change (all file columns on an
#' offline row, operator-owned fields only on a live-bound row), plus
#' the live-bound flag, the row's normalized BMC key for live-row
#' re-lookup, and the racks.csv revision token at open.
#'
#' v16: the live-binding key is the AGENT-reported BMC — `agent_bmc_ip`
#' on the extended row when present, with `bmc_ip` as the pre-v16
#' fallback.  The projected bmc_ip may hold the operator's assignment
#' (assigned-first COALESCE), which is never the live claim.
cops_inventory_edit_snapshot <- function(row, live_bound,
                                         revision = "",
                                         live_keys = character(0)) {
  r <- cops_inventory_row_list(row)
  fields <- r[COPS_INVENTORY_FILE_COLUMNS]
  live_src <- if (nzchar(cops_or_dash(r$agent_bmc_ip, "")))
    r$agent_bmc_ip else r$bmc_ip
  list(hostname = cops_or_dash(r$hostname, ""),
       live_bound = isTRUE(live_bound),
       bmc_key = {
         k <- cops_bmc_ip_normalize(cops_or_dash(live_src, ""))
         if (is.na(k)) "" else k
       },
       revision = cops_or_dash(revision, ""),
       live_keys = as.character(live_keys %||% character(0)),
       fields = fields)
}

#' Verify the canonical frame still matches the open-time snapshot —
#' called INSIDE the cops_inventory_mutate() closure so the check and
#' the write are one locked operation.  Returns list(ok, row, index)
#' or list(ok = FALSE, error = "CONFLICT: ...") — never writes.
#'
#' `live_keys`/`live_hosts` are the freshly computed live-agent claim
#' sets at save time (BMC keys, plus canonical hostnames of live
#' BMC-less agents): a row that gained or lost a live claim since the
#' modal opened is a different ownership contract than the operator
#' edited against.
cops_inventory_snapshot_check <- function(frame, snapshot,
                                          live_keys = character(0),
                                          live_hosts = character(0)) {
  conflict <- function(msg) list(ok = FALSE,
                                 error = paste0("CONFLICT: ", msg))
  if (is.null(frame) || !is.data.frame(frame) || !nrow(frame) ||
      !("hostname" %in% names(frame)))
    return(conflict("row removed by another writer"))
  idx <- which(trimws(frame$hostname) == snapshot$hostname)
  if (!length(idx) && isTRUE(snapshot$live_bound) &&
      nzchar(cops_or_dash(snapshot$bmc_key, ""))) {
    # Live rows bind by the AGENT-REPORTED BMC key (agent_bmc_ip on the
    # frame — the assigned-first bmc_ip column is never the claim);
    # bmc_ip is the pre-v16 fallback for frames without the extra column.
    key <- cops_bmc_ip_normalize(snapshot$bmc_key)
    if (!is.na(key)) {
      raw <- as.character(if ("agent_bmc_ip" %in% names(frame))
                          frame$agent_bmc_ip else frame$bmc_ip)
      raw[is.na(raw)] <- ""
      keys <- vapply(raw, cops_bmc_ip_normalize, character(1))
      idx <- which(!is.na(keys) & keys == key)
    }
  }
  if (!length(idx))
    return(conflict("row removed by another writer"))
  row <- cops_inventory_row_list(frame[idx[1L], , drop = FALSE])
  # Same agent-claim precedence: bmc_ip on the row is assigned-first and
  # may differ from the live key.
  nb <- cops_bmc_ip_normalize(cops_or_dash(row$agent_bmc_ip, ""))
  if (is.na(nb))
    nb <- cops_bmc_ip_normalize(cops_or_dash(row$bmc_ip, ""))
  current_live <- (!is.na(nb) && nb %in% live_keys) ||
    (is.na(nb) &&
     tolower(trimws(cops_or_dash(row$hostname, ""))) %in% live_hosts)
  if (!isTRUE(snapshot$live_bound) && current_live)
    return(conflict(paste0(
      "row became live-bound; identity fields are now agent-owned")))
  if (isTRUE(snapshot$live_bound) && !current_live)
    return(conflict(paste0(
      "row is no longer live-bound; identity fields are now ",
      "operator-managed")))
  # Only the fields the modal let the operator change participate — a
  # heartbeat rewriting live hostname/profile under the operator's feet
  # is expected, not a conflict.
  check_fields <- if (isTRUE(snapshot$live_bound))
    COPS_INVENTORY_OPERATOR_FIELDS else COPS_INVENTORY_FILE_COLUMNS
  for (f in check_fields) {
    if (!identical(cops_or_dash(row[[f]], ""),
                   cops_or_dash(snapshot$fields[[f]], "")))
      return(conflict(sprintf("row changed since opened (%s)", f)))
  }
  list(ok = TRUE, row = row, index = idx[1L])
}

#' Case-insensitive hostname presence check for the Add path — run
#' inside the mutate closure so a concurrent writer's append is caught.
cops_inventory_hostname_taken <- function(frame, hostname) {
  if (is.null(frame) || !is.data.frame(frame) || !nrow(frame) ||
      !("hostname" %in% names(frame))) return(FALSE)
  hn <- tolower(cops_or_dash(hostname, ""))
  nzchar(hn) && hn %in% tolower(trimws(frame$hostname))
}

#' Field-level diff for the save preview — list of
#' list(field, old, new) for every changed field in `fields`.
#' `old_row`/`new_row` may be data.frame rows or named lists; values are
#' compared as character cells.
cops_inventory_edit_diff <- function(old_row, new_row,
                                     fields = COPS_INVENTORY_FILE_COLUMNS) {
  old_l <- cops_inventory_row_list(old_row) %||% list()
  new_l <- cops_inventory_row_list(new_row) %||% list()
  diffs <- list()
  for (f in fields) {
    ov <- cops_or_dash(old_l[[f]] %||% "", "")
    nv <- cops_or_dash(new_l[[f]] %||% "", "")
    if (!identical(ov, nv))
      diffs[[length(diffs) + 1L]] <- list(field = f, old = ov, new = nv)
  }
  diffs
}

#' Render a diff list (or a full new row for Add) as the confirm
#' overlay's `details` named list — "field" = "old → new".
cops_inventory_diff_details <- function(diffs) {
  if (!length(diffs)) return(list())
  out <- lapply(diffs, function(d)
    sprintf("%s \u2192 %s",
            if (nzchar(cops_or_dash(d$old, ""))) d$old else "(blank)",
            if (nzchar(cops_or_dash(d$new, ""))) d$new else "(blank)"))
  stats::setNames(out, vapply(diffs, `[[`, "", "field"))
}

#' Full-row summary details for the Add preview — every non-empty field.
cops_inventory_add_details <- function(new_row,
                                       fields = COPS_INVENTORY_FILE_COLUMNS) {
  r <- cops_inventory_row_list(new_row)
  vals <- lapply(fields, function(f) cops_or_dash(r[[f]], ""))
  keep <- nzchar(unlist(vals))
  stats::setNames(vals[keep], fields[keep])
}

#' Compact single-line audit reason for a row save — "added" for Add,
#' "removed" for delete, "field: old→new; ..." for edits.
cops_inventory_diff_reason <- function(diffs, prefix = "") {
  if (!length(diffs)) return(prefix)
  paste(c(if (nzchar(prefix)) prefix else character(0),
          vapply(diffs, function(d)
            sprintf("%s: %s->%s", d$field,
                    if (nzchar(d$old)) d$old else "-",
                    if (nzchar(d$new)) d$new else "-"),
          character(1))), collapse = "; ")
}

#' History section body for the Edit modal — compact rows
#' (time, actor, action, reason, result) from the bounded-tail audit
#' read for this hostname; muted "no history" when the log is missing,
#' unreadable, or has no inventory_* entries for the row.
cops_inventory_history_ui <- function(target, n = 10L, path = NULL) {
  h <- tryCatch(
    cops_audit_recent(action_prefix = "inventory_", target = target,
                      n = n, path = path),
    error = function(e) NULL)
  if (is.null(h) || !nrow(h))
    return(htmltools::div(class = "cops-muted", "no history"))
  rows <- lapply(seq_len(nrow(h)), function(i) {
    htmltools::tags$tr(
      htmltools::tags$td(cops_or_dash(h$timestamp[i], "")),
      htmltools::tags$td(cops_or_dash(h$actor[i], "")),
      htmltools::tags$td(cops_or_dash(h$action[i], "")),
      htmltools::tags$td(cops_or_dash(h$reason[i], "")),
      htmltools::tags$td(cops_or_dash(h$result[i], "")))
  })
  htmltools::tags$table(class = "table table-condensed cops-history-table",
    htmltools::tags$thead(htmltools::tags$tr(
      htmltools::tags$th("When"), htmltools::tags$th("By"),
      htmltools::tags$th("Action"), htmltools::tags$th("Reason"),
      htmltools::tags$th("Result"))),
    htmltools::tags$tbody(rows))
}
