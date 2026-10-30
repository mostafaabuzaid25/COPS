# vm_ui.R — Virtual Machines workspace: kanban board of discovered VMs.
#
# Data comes from the agent registry's virt DISCOVERY records
# (assets.virt_json — pipeline B), never the operational profile: a VM
# guest keeps its compute/login role while virt_json$kind marks it a
# guest; a hypervisor host can run any profile and still leads a board
# column.  Cards are clickable — they open the standard node drawer.

#' UI shell for the VMs tab (kanban board).
cops_vms_workspace_ui <- function() {
  div(class = "cops-vms-workspace",
    cops_page_header("VMs",
      eyebrow = "Infrastructure",
      icon_name = "desktop",
      description = paste0("Virtual machines discovered by enrolled ",
        "agents, grouped by hypervisor. Select a guest card to open its ",
        "node drawer."),
      actions = cops_action_button("vms_refresh", "Refresh",
                                   icon = shiny::icon("rotate"))),
    shiny::uiOutput("vms_board"))
}

#' Kanban board body: columns per hypervisor (+ "Standalone"), one card
#' per VM.  `fleet` is the agent fleet data.frame.
cops_vms_board <- function(fleet) {
  if (is.null(fleet) || !is.data.frame(fleet) || !nrow(fleet)) {
    return(div(class = "cops-ds-empty",
               "No agents registered — enroll an agent on the hosts and guests."))
  }
  virt <- lapply(fleet$virt_json %||% rep("{}", nrow(fleet)), function(v)
    tryCatch(jsonlite::fromJSON(cops_or_dash(v, "{}")),
             error = function(e) list()))
  # Guest = virt evidence says so — profile membership is irrelevant
  # (vm-guest/hypervisor retired; legacy `type` marks still qualify for
  # agents that predate the `kind`/`is_guest` fields).
  is_vm <- vapply(virt, function(v) {
    if (isTRUE(v$is_guest) ||
        identical(tolower(cops_or_dash(v$kind, "")), "guest"))
      return(TRUE)
    t <- tolower(cops_or_dash(v$type %||% v$hypervisor_type %||% "", ""))
    nzchar(t) && !(t %in% c("baremetal", "none", "physical", "host",
                            "unknown"))
  }, logical(1))
  vms <- which(is_vm)
  # Confirmed hypervisor hosts get a column even before any guest agent
  # enrolls under them — host evidence comes from the virt record
  # (hv_active / kind = "host"), never the operational profile.  A
  # libvirtd stack with zero defined guests earns no column: hosts like
  # management boxes that merely run libvirt must not pollute the board.
  hosts <- which(vapply(seq_len(nrow(fleet)), function(i) {
    v <- virt[[i]]
    defined <- suppressWarnings(as.numeric(v$vm_definitions %||% 0))
    has_guests <- length(v$guests %||% list()) > 0 ||
      (is.finite(defined) && defined > 0)
    has_guests &&
      (isTRUE(v$hv_active) ||
       identical(tolower(cops_or_dash(v$kind, "")), "host") ||
       # Legacy transition: a stored `hypervisor` profile that predates
       # the v17 recompute still counts as host evidence.
       identical(tolower(cops_or_dash(fleet$profile[i], "")), "hypervisor"))
  }, logical(1)))
  if (!length(vms) && !length(hosts)) {
    return(div(class = "cops-ds-empty",
               "No virtual machines discovered yet."))
  }
  col_name <- function(i) {
    h <- cops_or_dash(virt[[i]]$hypervisor %||% virt[[i]]$host, "")
    if (nzchar(h)) h else "Standalone"
  }
  groups <- if (length(vms))
    split(vms, vapply(vms, col_name, character(1))) else list()
  host_by_col <- list()
  for (hi in hosts) {
    hn <- cops_or_dash(c(fleet$os_hostname[hi], fleet$inventory_name[hi],
                         fleet$fqdn[hi]), "")
    if (nzchar(hn)) {
      host_by_col[[hn]] <- hi
      if (!hn %in% names(groups)) groups[[hn]] <- integer(0)
    }
  }
  # Guests the host defines but which have no enrolled agent still render —
  # as non-clickable placeholders so the column reflects real definitions.
  defined_guests <- function(col) {
    hi <- host_by_col[[col]]
    if (is.null(hi)) return(character(0))
    gs <- virt[[hi]]$guests %||% list()
    vapply(gs, function(g) {
      if (is.list(g)) cops_or_dash(g$name %||% g$hostname, "") else
        cops_or_dash(as.character(g), "")
    }, character(1))
  }
  placeholder <- function(gname) {
    div(class = "cops-vm-card cops-ds-card cops-vm-card--placeholder",
        span(class = "cops-vm-card-title",
             shiny::icon("desktop"), tags$strong(gname)),
        span(class = "cops-vm-card-meta",
             span(class = "cops-muted", "defined — no agent")))
  }
  card <- function(i) {
    nm <- cops_or_dash(c(fleet$os_hostname[i], fleet$inventory_name[i],
                         fleet$fqdn[i], fleet$agent_id[i]), "vm")
    click <- sprintf(
      "Shiny.setInputValue('node_click','%s',{priority:'event'})",
      gsub("'", "", nm))
    state <- cops_or_dash(fleet$state_label[i], "")
    tags$button(type = "button",
        class = "cops-vm-card cops-ds-card", onclick = click,
        span(class = "cops-vm-card-title",
            shiny::icon("desktop"), tags$strong(nm)),
        span(class = "cops-vm-card-meta",
            span(class = "cops-muted",
                 cops_or_dash(virt[[i]]$type %||% virt[[i]]$hypervisor_type,
                              "vm")),
            cops_ds_pill(state, cops_agent_state_kind(state))),
        span(class = "cops-muted cops-vm-card-sub",
            cops_or_dash(fleet$fqdn[i], "")))
  }
  div(class = "cops-vm-kanban",
      lapply(names(groups), function(g) {
        div(class = "cops-vm-col",
            div(class = "cops-vm-col-head",
                shiny::icon("server"), " ", g,
                span(class = "cops-muted",
                     sprintf(" (%d)", length(groups[[g]]) +
                       if (!length(groups[[g]])) length(defined_guests(g)) else 0L))),
            lapply(groups[[g]], card),
            if (!length(groups[[g]]))
              lapply(defined_guests(g), placeholder))
      }))
}
