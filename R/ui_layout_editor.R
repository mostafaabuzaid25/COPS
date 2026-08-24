# ui_layout_editor.R — Configurable ordering/visibility of Config sub-tabs.
#
# Lets admins reorder and hide the Config > ... sub-tabs without changing code.
# The layout is stored in /etc/ksl-hpc-ops/config/ui_layout.json and is read
# at app startup, so a page refresh is needed to apply changes.

# --- Registry of available Config sub-tabs -----------------------------------
KSL_CONFIG_TAB_REGISTRY <- list(
  auth_status  = list(label = "Auth Status",     icon = "lock"),
  users_access = list(label = "Users & Access",  icon = "users"),
  infrastructure = list(label = "Infrastructure", icon = "server"),
  color_scheme = list(label = "Color Scheme",    icon = "palette"),
  documentation = list(label = "Documentation",  icon = "book"),
  ui_layout    = list(label = "UI Layout",       icon = "sliders-h")
)

# --- Persistence -------------------------------------------------------------
ksl_ui_layout_path <- function() {
  Sys.getenv("COPS_UI_LAYOUT_FILE", "/etc/ksl-hpc-ops/config/ui_layout.json")
}

ksl_ui_layout_default <- function() {
  list(
    tabs = names(KSL_CONFIG_TAB_REGISTRY),
    hidden = character(0)
  )
}

ksl_load_ui_layout <- function() {
  default <- ksl_ui_layout_default()
  path <- ksl_ui_layout_path()
  if (!file.exists(path)) return(default)
  tryCatch({
    data <- jsonlite::fromJSON(path, simplifyDataFrame = FALSE)
    if (!is.list(data)) return(default)
    ids <- names(KSL_CONFIG_TAB_REGISTRY)
    tabs <- if (is.character(data$tabs)) intersect(data$tabs, ids) else ids
    if (length(tabs) == 0L) tabs <- ids
    hidden <- if (is.character(data$hidden)) intersect(data$hidden, ids) else character(0)
    list(tabs = tabs, hidden = hidden)
  }, error = function(e) default)
}

ksl_save_ui_layout <- function(layout) {
  path <- ksl_ui_layout_path()
  dir.create(dirname(path), showWarnings = FALSE, recursive = TRUE, mode = "0700")
  txt <- jsonlite::toJSON(layout, auto_unbox = TRUE, pretty = TRUE)
  writeLines(txt, path, useBytes = TRUE)
  Sys.chmod(path, mode = "0600")
  TRUE
}

# --- Tabset builder ----------------------------------------------------------
ksl_build_config_tabset <- function(layout, contents) {
  panels <- lapply(layout$tabs, function(id) {
    if (id %in% layout$hidden) return(NULL)
    info <- KSL_CONFIG_TAB_REGISTRY[[id]]
    fn <- contents[[id]]
    if (is.null(info) || is.null(fn)) return(NULL)
    tabPanel(title = info$label, value = id, icon = icon(info$icon), fn())
  })
  panels <- panels[!vapply(panels, is.null, logical(1))]
  do.call(tabsetPanel, c(list(id = "config_tabs", type = "tabs"), panels))
}

# --- Editor UI ---------------------------------------------------------------
ksl_ui_layout_editor_ui <- function() {
  labels <- vapply(KSL_CONFIG_TAB_REGISTRY, function(x) x$label, character(1))
  ids <- names(labels)
  names(ids) <- labels

  ksl_section(
    title = "UI Layout",
    div(class = "ksl-muted",
        "Drag tabs to reorder them and check any tabs you want to hide. ",
        "Save stores the layout. Refresh the page to apply the new order."),
    br(),
    sortable::rank_list(
      text = "Config tab order (drag to reorder)",
      labels = ids,
      input_id = "ui_layout_order"
    ),
    br(),
    checkboxGroupInput("ui_layout_hidden", "Hide tabs",
                       choices = ids, selected = NULL, inline = TRUE),
    br(),
    div(class = "ksl-toolbar-left",
        actionButton("ui_layout_save", "Save Layout", class = "btn btn-sm btn-success"),
        actionButton("ui_layout_reset", "Reset to Default", class = "btn btn-sm btn-danger")
    ),
    br(),
    uiOutput("ui_layout_editor_status")
  )
}

# --- Editor server -----------------------------------------------------------
ksl_ui_layout_editor_server <- function(input, output, session,
                                         config_reload, session_role, guard_fn) {
  # Initial render of hidden checkboxes follows the saved layout.
  output$ui_layout_editor_status <- renderUI({
    div(class = "ksl-muted", "Changes take effect after a page refresh.")
  })

  observeEvent(input$ui_layout_save, {
    if (!isTRUE(guard_fn("admin", session))) {
      showNotification("UI layout editing requires admin rights.", type = "error", duration = 3)
      return()
    }

    order <- input$ui_layout_order
    labels <- vapply(KSL_CONFIG_TAB_REGISTRY, function(x) x$label, character(1))
    ids <- names(labels)
    names(ids) <- labels

    if (is.null(order) || length(order) == 0L) {
      order <- labels
    }
    tab_ids <- unname(ids[order])
    if (any(is.na(tab_ids)) || length(tab_ids) == 0L) {
      tab_ids <- names(KSL_CONFIG_TAB_REGISTRY)
    }

    hidden <- input$ui_layout_hidden
    if (is.null(hidden)) hidden <- character(0)
    # Never hide the UI Layout editor itself, or the user could get stuck.
    hidden <- setdiff(hidden, "ui_layout")

    layout <- list(tabs = tab_ids, hidden = hidden)
    if (isTRUE(ksl_save_ui_layout(layout))) {
      config_reload(config_reload() + 1)
      output$ui_layout_editor_status <- renderUI({
        div(class = "text-success",
            icon("check"), " Layout saved. Refresh the page to apply.")
      })
      showNotification("Config tab layout saved.", type = "message", duration = 3)
    } else {
      showNotification("Failed to save UI layout.", type = "error", duration = 3)
    }
  }, ignoreInit = TRUE)

  observeEvent(input$ui_layout_reset, {
    if (!isTRUE(guard_fn("admin", session))) {
      showNotification("UI layout editing requires admin rights.", type = "error", duration = 3)
      return()
    }
    ksl_save_ui_layout(ksl_ui_layout_default())
    config_reload(config_reload() + 1)
    updateCheckboxGroupInput(session, "ui_layout_hidden", selected = character(0))
    output$ui_layout_editor_status <- renderUI({
      div(class = "text-success",
          icon("check"), " Layout reset to default. Refresh the page to apply.")
    })
    showNotification("Config tab layout reset to default.", type = "message", duration = 3)
  }, ignoreInit = TRUE)
}
