# R/admin_infra.R — Administration Center Phase C: Infrastructure surfaces.
#
# Rebuilt bodies for the flag-ON Admin Center sections.  Every control
# keeps its EXISTING input id and observer — these layouts are presentation
# only; the same backend paths (pending_action funnel, draft registry,
# /api/v1 read models) do the work.  The flag-OFF legacy Config renders the
# original markup from the same renderUI outputs, untouched.
#
# Consumed primitives:
#   * cops_state_*          — loading/empty/error/noperm shells
#   * CopsAdminTable        — assets + fleet tables (www/cops-admin-table.js)
#   * data-cops-draft       — staged edits through the pending bar
#   * cops_browser_confirm  — destructive/unbind confirms (existing funnel)

# --- Shared bits ------------------------------------------------------------

#' Numbered step block for wizard-style admin surfaces (enrollment,
#' update planner).  Pure presentation: `body` holds the existing inputs.
cops_admin_step <- function(n, title, body = NULL, hint = NULL) {
  div(class = "cops-admin-step",
    div(class = "cops-admin-step-num", `aria-hidden` = "true", n),
    div(class = "cops-admin-step-body",
      div(class = "cops-admin-step-title", title),
      if (!is.null(hint)) div(class = "cops-muted cops-admin-step-hint", hint),
      body))
}

#' Clickable filter chip.  `data-preset` names the client-side preset
#' (resolved by www/admin-infra.js against the bound table controller).
cops_admin_chip <- function(label, preset, count = NULL, title = NULL) {
  tags$button(type = "button",
    class = "cops-admin-chip",
    `data-preset` = preset,
    title = title,
    label,
    if (!is.null(count)) span(class = "cops-admin-chip-count", count))
}

#' "Bulk tools" dropdown — one labeled menu button holding the
#' secondary/destructive bulk actions.  Plain <details> so the controls
#' inside keep their normal Shiny bindings.
cops_admin_bulk_menu <- function(...) {
  tags$details(class = "cops-admin-bulk cops-table-tool",
    tags$summary(class = "btn btn-sm btn-default",
      `aria-label` = "Bulk tools",
      icon("layer-group"), " Bulk tools"),
    div(class = "cops-admin-bulk-menu", role = "menu", ...))
}

# --- Infra > Assets -----------------------------------------------------------

#' Assets section body — mounted by output$inventory_view when
#' cops_admin_center_enabled() is TRUE (the legacy markup is the flag-OFF
#' branch of the same renderUI, so output ids never collide and no
#' functionality is lost).
#'
#' Layout: one slim summary strip, saved-filter chips driving the existing
#' /api/v1/inventory params (placement/record/sort) plus client-side page
#' filters where no server param exists, a "Bulk tools" menu for the
#' secondary actions, and the shared CopsAdminTable chrome on
#' #cfg_inventory_api_table (configured in output$cfg_inventory_table).
cops_admin_assets_ui <- function() {
  div(class = "cops-asset-shell cops-admin-assets",
    # Compact summary strip — replaces the tall KPI hero (same counts).
    uiOutput("admin_inv_strip"),
    tabsetPanel(id = "cfg_inventory_asset_tabs", type = "tabs",
      tabPanel("Active Inventory",
        div(class = "cops-asset-panel",
          `data-batch-scope` = "inv_",
          `data-check-input` = "inv_batch_selection",
          div(class = "cops-asset-toolbar",
            div(class = "cops-asset-actions",
              actionButton("cfg_inv_add", "Add asset",
                           class = "btn btn-sm btn-primary",
                           icon = icon("plus")),
              cops_action_button("cfg_inv_refresh", "Refresh",
                           class = "btn btn-sm btn-default",
                           icon = icon("sync")),
              cops_admin_bulk_menu(
                actionButton("cfg_inv_bulk", "Bulk edit",
                             class = "btn btn-sm btn-default",
                             icon = icon("table-list"),
                             role = "menuitem"),
                actionButton("cfg_inv_import_show", "Import bundle",
                             class = "btn btn-sm btn-default",
                             icon = icon("upload"), role = "menuitem"),
                actionButton("cfg_inv_csv_import_show", "Import CSV",
                             class = "btn btn-sm btn-default",
                             icon = icon("file-import"), role = "menuitem",
                             title = "Normalize/repair a CSV inventory — ambiguous rows are quarantined, never guessed"),
                downloadButton("cfg_inv_export_csv", "Export CSV",
                               class = "btn btn-sm btn-default"),
                downloadButton("cfg_inv_export", "Export bundle",
                               class = "btn btn-sm btn-default"))),
            div(class = "cops-asset-filters",
              div(class = "cops-asset-search",
                textInput("cfg_inv_search", "Find asset", value = "",
                          placeholder = "Hostname, rack, cluster, IP…")),
              # Saved-filter presets — client chips driving the existing
              # server params (placement / record / sort) plus current-page
              # filters for the two views with no server parameter.
              div(class = "cops-admin-chip-row", role = "group",
                  `aria-label` = "Saved filters",
                cops_admin_chip("All assets", "all"),
                cops_admin_chip("Missing placement", "not_placed",
                  title = "Rows with no rack or RU (placement=not_placed)"),
                cops_admin_chip("No agent", "no_agent",
                  title = "Rows on this page with no live agent binding"),
                cops_admin_chip("No BMC credentials", "no_bmc",
                  title = "Rows on this page with no BMC username recorded"),
                cops_admin_chip("Incomplete record", "incomplete",
                  title = "Record health = incomplete (record=incomplete_only)"),
                cops_admin_chip("Recently changed", "recent",
                  title = "Sort by last change, newest first")))),
          div(class = "cops-asset-table-wrap",
              `data-profile-input` = "inv_profile_set",
              uiOutput("cfg_inventory_table")),
          uiOutput("cfg_inventory_result"))),
      tabPanel("Retired Assets",
        div(class = "cops-asset-panel cops-asset-panel-retired",
          div(class = "cops-asset-panel-head",
            div(
              div(class = "cops-asset-panel-eyebrow", "Lifecycle archive"),
              tags$h3("Retired assets"),
              tags$p(paste0(
                "Protected archive — records immutable. Preserved final ",
                "records for assets removed from active inventory, ",
                "including legacy equipment that predates COPS."))),
            div(class = "cops-asset-panel-tools",
              span(class = "cops-asset-panel-chip is-retired",
                   icon("shield-alt"), " Protected archive"),
              actionButton("retired_add_legacy", "Add legacy asset",
                           icon = icon("plus"),
                           class = "btn btn-sm btn-primary"),
              actionButton("retired_edit_selected", "Edit selected",
                           icon = icon("pen"),
                           class = "btn btn-sm btn-default"))),
          uiOutput("retired_inventory_summary"),
          div(class = "cops-asset-table-wrap cops-retired-table-card",
            DT::DTOutput("retired_inventory_table"))))))
}
