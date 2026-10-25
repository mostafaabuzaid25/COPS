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
    div(class = "cops-config-hero cops-vms-hero",
      div(class = "cops-config-hero-copy",
        div(class = "cops-config-hero-icon", shiny::icon("desktop")),
        div(
          div(class = "cops-config-eyebrow", "Virtualization inventory"),
          tags$h2("VMs"),
          tags$p("Virtual machines discovered by enrolled agents, grouped by hypervisor. Select a guest card to open its node drawer.")
        )
      ),
      div(class = "cops-config-hero-side",
        div(class = "cops-config-hero-actions",
          shiny::actionButton("vms_refresh", "Refresh",
                              icon = shiny::icon("rotate"))))
    ),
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
  if (!length(vms)) {
    return(div(class = "cops-ds-empty",
               "No virtual machines discovered yet."))
  }
  col_name <- function(i) {
    h <- cops_or_dash(virt[[i]]$hypervisor %||% virt[[i]]$host, "")
    if (nzchar(h)) h else "Standalone"
  }
  groups <- split(vms, vapply(vms, col_name, character(1)))
  # Confirmed hypervisor hosts get a column even before any guest agent
  # enrolls under them — host evidence comes from the virt record
  # (hv_active / kind = "host"), never the operational profile.
  hosts <- which(vapply(seq_len(nrow(fleet)), function(i) {
    v <- virt[[i]]
    isTRUE(v$hv_active) ||
      identical(tolower(cops_or_dash(v$kind, "")), "host") ||
      # Legacy transition: a stored `hypervisor` profile that predates
      # the v17 recompute still counts as host evidence.
      identical(tolower(cops_or_dash(fleet$profile[i], "")), "hypervisor")
  }, logical(1)))
  for (hi in hosts) {
    hn <- cops_or_dash(c(fleet$os_hostname[hi], fleet$inventory_name[hi],
                         fleet$fqdn[hi]), "")
    if (nzchar(hn) && !hn %in% names(groups)) groups[[hn]] <- integer(0)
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
                     sprintf(" (%d)", length(groups[[g]])))),
            lapply(groups[[g]], card))
      }))
}
