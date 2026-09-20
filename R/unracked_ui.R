# =============================================================================
# R/unracked_ui.R — Unracked Assets table + batch profile toolbar
# =============================================================================
#
# Live registry state only — an unracked row IS the registry asset (agent
# reporting, identity known, no racks.csv placement).  Nothing here creates
# fake CSV rows for display.

#' Profile choices for manual assignment — "auto" clears a manual lock.
COPS_UNRACKED_PROFILE_CHOICES <- c("auto", "cpu", "gpu", "storage",
  "cluster-login", "cluster-head", "management", "vm-guest",
  "hypervisor", "dtn", "compute", "generic")

#' Batch toolbar: selected counter + profile picker + apply button.
#' `ns` prefixes every id; the cops-paged-table controller owns selection
#' state (a persistent asset_id Set) inside the `data-batch-scope`
#' container.  Select-all applies to the CURRENT PAGE ONLY — unloaded
#' matching rows are never silently selected.
cops_unracked_batch_bar <- function(ns_prefix = "") {
  div(class = "cops-unracked-batch",
    tags$label(class = "cops-unracked-selall",
      tags$input(type = "checkbox", class = "cops-unracked-checkall",
                 `data-checkall` = ns_prefix,
                 title = "Select all on this page only"),
      " Select all (this page)"),
    span(class = "cops-unracked-count", `data-batch-count` = ns_prefix,
         "Selected: 0"),
    tags$button(type = "button", class = "btn btn-sm btn-default",
                `data-batch-clear` = ns_prefix,
                icon("xmark"), " Clear selection"),
    selectInput(paste0(ns_prefix, "batch_profile"), "Profile",
                choices = COPS_UNRACKED_PROFILE_CHOICES,
                selected = "auto", width = "160px"),
    tags$button(type = "button", class = "btn btn-sm btn-primary",
                `data-batch-apply` = ns_prefix,
                icon("sliders-h"), " Apply Profile")
  )
}

#' The Unracked Assets table is rendered by the cops-paged-table browser
#' controller (kind="unracked" in www/cops-paged-table.js) against
#' /api/v1/assets?scope=unracked — no R-side row renderer exists anymore.
#' Columns: checkbox, hostname, BMC IP, agent status, detected profile,
#' effective profile, profile mode, last seen, version, identity state,
#' action (ASSIGN TO RACK).
.cops_unracked_table_removed <- function() NULL

#' asset_id -> {hostname, bmc_ip, profile} map for the commission modal's
#' client-side prefill (selection fills the form without a round trip).
unracked_prefill_map <- function(assets) {
  out <- list()
  if (is.null(assets) || !is.data.frame(assets) || !nrow(assets))
    return(out)
  for (i in seq_len(nrow(assets))) {
    a <- as.list(assets[i, , drop = FALSE])
    mode <- tolower(cops_or_dash(a$profile_mode, "auto"))
    prof <- tolower(cops_or_dash(a$desired_profile, ""))
    if (!nzchar(prof)) prof <- tolower(cops_or_dash(a$profile, ""))
    out[[cops_registry_str(a$asset_id)]] <- list(
      hostname = cops_or_dash(a$display_name, ""),
      bmc_ip = cops_or_dash(a$bmc, ""),
      # mode=auto preselects the AUTO choice so accepting the default can
      # never write a manual lock for a merely-detected profile.
      profile = if (identical(mode, "auto")) "auto" else prof,
      profile_mode = mode)
  }
  out
}

#' Dropdown choices for the commission dialog's Unracked Agent picker —
#' "<host> — <bmc> — <PROFILE>" labelled by asset_id.
cops_unracked_choices <- function(assets) {
  if (is.null(assets) || !is.data.frame(assets) || !nrow(assets))
    return(character(0))
  labels <- vapply(seq_len(nrow(assets)), function(i) {
    a <- as.list(assets[i, , drop = FALSE])
    sprintf("%s — %s — %s",
            cops_or_dash(a$display_name, "unknown"),
            cops_or_dash(a$bmc, "no-bmc"),
            toupper(cops_or_dash(a$profile, "auto")))
  }, character(1))
  stats::setNames(as.character(assets$asset_id), labels)
}
