# R/admin_shell.R — Administration Center shell (Phase A).
#
# Feature-flagged by cops_admin_center_enabled() (COPS_ADMIN_CENTER env /
# site.yml admin_center).  When ON, output$config_view renders this shell
# instead of the legacy tabset; the legacy path stays intact as the
# flag-OFF fallback.
#
# Phase A mounts the EXISTING config bodies inside the new IA so zero
# functionality is lost; per-section rebuilds land in later phases.
#
# Section selection state: input$admin_section (new).  The browser mirror
# (www/cops-url-state.js) keeps input$config_tabs synced to each section's
# legacy tab value so existing `req(input$config_tabs == ...)` readers
# (notification panels, lazy bodies) keep working, and ?tab=Config&admin=
# deep links / legacy ?section= links resolve here.

# --- Information architecture -------------------------------------------------
# Flat section registry.  `legacy` is the old config_tabs value mirrored into
# input$config_tabs on selection.  `inner` selects a tab inside the mounted
# legacy component (tabset id suffix + data-value).  `anchor` scrolls the
# mounted body to a heading with matching text.
COPS_ADMIN_SECTIONS <- list(
  overview = list(
    key = "overview", label = "Status", group = "Overview",
    legacy = "Infrastructure",
    purpose = "Administration posture at a glance — config health, backups, API, notifications, agents, and pending changes."),

  assets = list(
    key = "assets", label = "Assets", group = "Infrastructure",
    legacy = "Infrastructure",
    purpose = "Active inventory — every known asset, its identity, placement, and profile."),

  `agents-fleet` = list(
    key = "agents-fleet", label = "Fleet", group = "Infrastructure",
    subgroup = "Agents", legacy = "Infrastructure",
    inner = list(tabset = "agent_tabs", value = "Fleet"),
    purpose = "Registered Target Agents — health, identity, and per-agent detail."),
  `agents-enrollment` = list(
    key = "agents-enrollment", label = "Enrollment", group = "Infrastructure",
    subgroup = "Agents", legacy = "Infrastructure",
    inner = list(tabset = "agent_tabs", value = "Enrollment"),
    purpose = "Install the Target Agent on new nodes and track pending enrollments."),
  `agents-updates` = list(
    key = "agents-updates", label = "Updates", group = "Infrastructure",
    subgroup = "Agents", legacy = "Infrastructure",
    inner = list(tabset = "agent_tabs", value = "Updates"),
    purpose = "Plan, review, and dispatch agent release updates."),

  `bmc-profiles` = list(
    key = "bmc-profiles", label = "BMC profiles", group = "Infrastructure",
    subgroup = "Hardware access", legacy = "Infrastructure",
    purpose = "Out-of-band credential profiles for the FreeIPMI control plane — write-only secrets."),
  `bmc-bindings` = list(
    key = "bmc-bindings", label = "Bindings", group = "Infrastructure",
    subgroup = "Hardware access", legacy = "Infrastructure",
    purpose = "Map assets to credential profiles for out-of-band actions."),

  collection = list(
    key = "collection", label = "Collection", group = "Infrastructure",
    legacy = "Infrastructure",
    purpose = "Direct BMC access, hardware chassis groups, and the streamed collection pipeline."),

  `auth-status` = list(
    key = "auth-status", label = "Auth status", group = "Access & Security",
    legacy = "Auth Status",
    purpose = "Active identity boundary, session authorization context, and mail discovery."),
  `users-capabilities` = list(
    key = "users-capabilities", label = "Users & capabilities",
    group = "Access & Security", legacy = "Users & Access",
    purpose = "Access state and application capabilities without modifying Linux accounts."),
  `network-boundary` = list(
    key = "network-boundary", label = "Network boundary",
    group = "Access & Security", legacy = "Security",
    purpose = "Trusted-subnet frontend access control and internal proxy port."),
  `auth-audit` = list(
    key = "auth-audit", label = "Auth audit", group = "Access & Security",
    legacy = "Auth Status",
    purpose = "Sign-in and security events from the authentication audit log."),
  `activity-audit` = list(
    key = "activity-audit", label = "Activity audit",
    group = "Access & Security", legacy = "User Activity",
    purpose = "Operational actions taken by signed-in users — console, power, maintenance, SEL, config changes."),

  backups = list(
    key = "backups", label = "Backups", group = "Operations & Recovery",
    legacy = "Backup & Restore",
    purpose = "Verified rollback archives — create, verify, and download manifests."),
  `time-machine` = list(
    key = "time-machine", label = "Time Machine",
    group = "Operations & Recovery", legacy = "Time Machine",
    purpose = "Snapshot-history retention, restore-point cadence, and the recorded fleet timeline."),
  reports = list(
    key = "reports", label = "Reports", group = "Operations & Recovery",
    legacy = "Reports",
    purpose = "Published Data Center & Network assessment artifacts — open, download, or regenerate on demand."),
  `api-health` = list(
    key = "api-health", label = "API health", group = "Operations & Recovery",
    legacy = "API Health",
    purpose = "In-process /api/v1 metrics, dependency probes, and route latencies."),

  `comms-overview` = list(
    key = "comms-overview", label = "Overview", group = "Communications",
    legacy = "Notifications",
    inner = list(tabset = "notify_section", value = "overview"),
    purpose = "Notification service posture — worker, delivery queue, and recent outcomes."),
  `comms-rules` = list(
    key = "comms-rules", label = "Rules", group = "Communications",
    legacy = "Notifications",
    inner = list(tabset = "notify_section", value = "rules"),
    purpose = "Notification rules — the catalog and custom rule definitions."),
  `comms-deliveries` = list(
    key = "comms-deliveries", label = "Deliveries", group = "Communications",
    legacy = "Notifications",
    inner = list(tabset = "notify_section", value = "deliveries"),
    purpose = "Delivery history — what was sent, to whom, and the outcome."),
  `comms-templates` = list(
    key = "comms-templates", label = "Templates", group = "Communications",
    legacy = "Notifications",
    inner = list(tabset = "notify_section", value = "templates"),
    purpose = "Message templates for notification delivery."),
  `comms-routing` = list(
    key = "comms-routing", label = "Routing", group = "Communications",
    legacy = "Notifications",
    inner = list(tabset = "notify_section", value = "settings"),
    purpose = "Recipient groups, feed schedules, and routing settings."))

# Group display order + which section keys sit under each (subgroups render
# as indented, non-clickable labels inside the group).
COPS_ADMIN_NAV <- list(
  list(group = "Overview", items = list("overview")),
  list(group = "Infrastructure", items = list(
    "assets",
    list(subgroup = "Agents",
         items = list("agents-fleet", "agents-enrollment", "agents-updates")),
    list(subgroup = "Hardware access",
         items = list("bmc-profiles", "bmc-bindings")),
    "collection")),
  list(group = "Access & Security", items = list(
    "auth-status", "users-capabilities", "network-boundary",
    "auth-audit", "activity-audit")),
  list(group = "Operations & Recovery", items = list(
    "backups", "time-machine", "reports", "api-health", "ai-provider")),
  list(group = "Communications", items = list(
    "comms-overview", "comms-rules", "comms-deliveries",
    "comms-templates", "comms-routing")),
  list(group = "Appearance", items = list(
    "appearance-status", "appearance-profiles", "appearance-metrics",
    "appearance-contrast")))

COPS_ADMIN_SECTIONS[["appearance-status"]] <- list(
  key = "appearance-status", label = "Status colors", group = "Appearance",
  legacy = "Color Scheme", anchor = "Slurm states",
  purpose = "Categorical palettes for Slurm and health states — live preview, theme-aware.")
COPS_ADMIN_SECTIONS[["appearance-profiles"]] <- list(
  key = "appearance-profiles", label = "Profile colors", group = "Appearance",
  legacy = "Color Scheme", anchor = "Profiles",
  purpose = "Per-profile color palette used across racks, inventory, and the fleet.")
COPS_ADMIN_SECTIONS[["ai-provider"]] <- list(
  key = "ai-provider", label = "AI provider",
  group = "Operations & Recovery", legacy = "AI Provider",
  purpose = "Inference provider state, settings, and a bounded chat smoke test — disabled/local/remote/external modes.")
COPS_ADMIN_SECTIONS[["appearance-metrics"]] <- list(
  key = "appearance-metrics", label = "Metric palettes", group = "Appearance",
  legacy = "Color Scheme", anchor = "CPU utilization",
  purpose = "Continuous palettes for CPU, GPU, temperature, and power metrics.")
COPS_ADMIN_SECTIONS[["appearance-contrast"]] <- list(
  key = "appearance-contrast", label = "Contrast previews",
  group = "Appearance", legacy = "Color Scheme",
  purpose = "The effective palettes rendered on dark and light surfaces — a readability spot-check.")

# Legacy config_tabs value → admin section key (deep links + legacy internal
# callers that only know the old tab names).
COPS_ADMIN_LEGACY_MAP <- c(
  "Infrastructure" = "collection",
  "Backup & Restore" = "backups",
  "Auth Status" = "auth-status",
  "Security" = "network-boundary",
  "Users & Access" = "users-capabilities",
  "User Activity" = "activity-audit",
  "Notifications" = "comms-overview",
  "API Health" = "api-health",
  "AI Provider" = "ai-provider",
  "Time Machine" = "time-machine",
  "Reports" = "reports",
  "Color Scheme" = "appearance-status")

cops_admin_section <- function(key) {
  sec <- COPS_ADMIN_SECTIONS[[key %||% ""]]
  if (is.null(sec)) COPS_ADMIN_SECTIONS$overview else sec
}

# --- Nav rendering -------------------------------------------------------------

.cops_admin_nav_item <- function(sec) {
  tags$li(
    tags$a(href = "#", class = "cops-admin-nav-link",
      `data-admin-section` = sec$key,
      `data-admin-legacy` = sec$legacy %||% "",
      sec$label))
}

.cops_admin_nav_list <- function() {
  render_items <- function(items) {
    tags$ul(class = "cops-admin-nav-items",
      lapply(items, function(it) {
        if (is.list(it)) {
          tags$li(class = "cops-admin-nav-subgroup",
            div(class = "cops-admin-nav-subgroup-label", it$subgroup),
            tags$ul(class = "cops-admin-nav-items is-nested",
              lapply(it$items, function(k)
                .cops_admin_nav_item(COPS_ADMIN_SECTIONS[[k]]))))
        } else {
          .cops_admin_nav_item(COPS_ADMIN_SECTIONS[[it]])
        }
      }))
  }
  tags$ul(class = "cops-admin-nav-groups",
    lapply(COPS_ADMIN_NAV, function(grp) {
      # Progressive disclosure: multi-item groups collapse into a
      # <details> accordion — first paint shows six group headers, not a
      # 27-link wall.  markAdminCurrent() opens the group holding the
      # active section and closes the rest (one-open accordion).
      # Single-item groups (Overview → Status) stay flat — a disclosure
      # for one link adds a click and hides nothing.
      if (length(grp$items) == 1L && !is.list(grp$items[[1]])) {
        tags$li(class = "cops-admin-nav-group",
          div(class = "cops-admin-nav-group-label", grp$group),
          render_items(grp$items))
      } else {
        tags$li(class = "cops-admin-nav-group",
          tags$details(class = "cops-admin-nav-group-details",
            tags$summary(class = "cops-admin-nav-group-label", grp$group),
            render_items(grp$items)))
      }
    }))
}

#' Administration Center shell — persistent left nav (desktop) + details
#' drawer (mobile), work area, and the sticky pending-changes bar.
cops_admin_shell_ui <- function() {
  nav_list <- .cops_admin_nav_list()
  nav_filter <- tags$input(type = "search", class = "cops-admin-nav-filter",
    placeholder = "Filter sections\u2026",
    `aria-label` = "Filter administration sections")
  div(class = "cops-admin-root",
    # Desktop: persistent nav landmark.
    tags$nav(class = "cops-admin-nav", `aria-label` = "Administration",
      nav_filter,
      nav_list),
    # Mobile <=700px: same IA as an accessible <details> drawer — the link
    # click handler (cops-url-state.js) closes the drawer on selection.
    tags$details(class = "cops-admin-nav-drawer",
      tags$summary(class = "cops-admin-nav-toggle",
        `aria-label` = "Open administration menu",
        icon("bars"), span("Administration")),
      tags$div(class = "cops-admin-nav-drawer-list", nav_filter, nav_list)),
    tags$section(class = "cops-admin-work", id = "cops-admin-main",
      `aria-label` = "Administration workspace",
      uiOutput("admin_body", container = div),
      uiOutput("admin_pending_bar", container = div)))
}

# --- Page chrome ----------------------------------------------------------------

#' One section page: breadcrumb, h1, purpose line, freshness, action slots,
#' then the mounted body.  `inner`/`anchor` hints ride data attributes for
#' the client (cops-url-state.js) to apply after render.
cops_admin_section_page <- function(sec, body) {
  crumb <- c("Administration", sec$group,
             if (!is.null(sec$subgroup)) sec$subgroup, sec$label)
  root_attrs <- c(
    list(class = "cops-admin-section",
         `data-admin-section` = sec$key),
    if (!is.null(sec$inner)) list(
      `data-admin-inner-tabset` = sec$inner$tabset,
      `data-admin-inner-value` = sec$inner$value),
    if (!is.null(sec$anchor)) list(`data-admin-anchor` = sec$anchor))
  do.call(div, c(root_attrs, list(
    tags$nav(class = "cops-admin-breadcrumb", `aria-label` = "Breadcrumb",
      tags$ol(lapply(seq_along(crumb), function(i) {
        tags$li(crumb[i],
                `aria-current` = if (i == length(crumb)) "page" else NULL)
      }))),
    tags$header(class = "cops-admin-pagehead",
      div(class = "cops-admin-pagehead-copy",
        tags$h1(sec$label),
        tags$p(class = "cops-admin-purpose", sec$purpose)),
      div(class = "cops-admin-pagehead-side",
        div(class = "cops-admin-freshness",
          `aria-label` = "Data freshness",
          icon("clock"), uiOutput("admin_freshness",
                                  container = tags$span)),
        div(class = "cops-admin-actions", id = "cops-admin-primary-slot"),
        tags$details(class = "cops-admin-overflow",
          tags$summary(`aria-label` = "More actions",
                       class = "cops-admin-overflow-toggle",
                       icon("ellipsis-vertical")),
          div(class = "cops-admin-overflow-menu", role = "menu",
            tags$a(href = "#", role = "menuitem",
              `data-admin-overflow` = "refresh",
              "Reload section data"))))),
    div(class = "cops-admin-body", body))))
}

# --- Pending-changes bar ---------------------------------------------------------

#' Sticky pending-changes bar.  Visibility is wired to input$cops_pending_count
#' (set via window.CopsPending in cops-url-state.js — Phase B+ pages call
#' CopsPending.add()/set() as edits accumulate).  Apply/Discard emit
#' cops_pending_apply / cops_pending_discard inputs for phase-B observers;
#' Discard also clears the client counter.
cops_admin_pending_bar <- function(count) {
  hidden <- !isTRUE(count > 0L)
  do.call(div, c(
    list(id = "cops-pending-bar", class = "cops-pending-bar",
         role = "status", `aria-live` = "polite"),
    if (hidden) list(hidden = NA),
    list(
    span(class = "cops-pending-count",
      sprintf("%d pending change%s", count, if (count == 1L) "" else "s")),
    span(class = "cops-pending-hint",
      "Edits are staged — nothing has been applied yet."),
    div(class = "cops-pending-actions",
      tags$button(type = "button", class = "btn btn-sm btn-default",
        `data-cops-pending` = "discard", "Discard"),
      tags$button(type = "button", class = "btn btn-sm btn-primary",
        `data-cops-pending` = "apply", "Apply changes")))))
}

# --- Shared bodies (extracted from the legacy config tabset — one source) -------

#' Collection tab body — mounted by both the legacy Infrastructure > Collection
#' tab and the Administration Center's Infrastructure > Collection section.
cops_config_collection_ui <- function() {
  cops_config_workspace(
    "Infrastructure & Collection",
    "Configure direct BMC access and hardware chassis groups, then run the streamed data-center collection pipeline.",
    icon_name = "network-wired",
    eyebrow = "Collection infrastructure",
    badges = tagList(
      cops_config_badge("Direct IPMI", "server", "good"),
      cops_config_badge("Parallel collection", "project-diagram", "info"),
      cops_config_badge("Streamed progress", "stream", "neutral")
    ),
    class = "cops-config-infrastructure",
    uiOutput("cfg_ipmi_summary"),
    cops_config_panel("Hardware chassis groups",
      subtitle = "Define Slurm and bare-metal groups, access heads, and visual identity before collection.",
      icon_name = "cubes",
      uiOutput("cfg_cluster_table"),
      div(class = "cops-config-panel-footer",
        actionButton("cfg_add_cluster", "Add Group",
                     icon = icon("plus"), class = "btn btn-sm btn-primary"),
        cops_action_button("cfg_initiate", "Fetch data",
                     icon = icon("sync"), class = "btn btn-sm btn-success")
      ),
      uiOutput("cfg_cluster_form"),
      tags$details(class = "cops-ga-assign",
        tags$summary("Assign assets to a group"),
        cops_group_assign_ui("ga_hw", "Assets"))
    ),
    cops_config_panel("Out-of-band hardware collection",
      subtitle = "Hardware telemetry (identity, chassis, sensors, SEL, FRU, DCMI) is collected by the COPS management services over remote IPMI 2.0 LAN via GNU FreeIPMI — directly to each asset's bound BMC endpoint, never through the node OS or Target Agent.",
      icon_name = "microchip",
      div(class = "cops-muted",
        "Every collected asset resolves to an explicit BMC binding and credential profile. A BMC that is unreachable or unbound reports its own honest state; one failure never fails the fleet."),
      uiOutput("cfg_oob_summary")
    ))
}

#' User Activity audit body — mounted by the legacy User Activity tab and the
#' Administration Center's Access & Security > Activity audit section.
cops_activity_audit_ui <- function() {
  cops_config_workspace(
    "User Activity Audit",
    "Review operational actions taken by signed-in users — console sessions, power requests, maintenance, SEL operations, and configuration changes.",
    icon_name = "user-clock",
    eyebrow = "Accountability",
    badges = tagList(
      cops_config_badge("Append-only log", "list-check", "info"),
      cops_config_badge("Session-correlated", "link", "neutral"),
      cops_config_badge("No secrets recorded", "shield-halved", "good")
    ),
    class = "cops-config-activity",
    cops_config_panel(
      "Operational activity log",
      subtitle = "Newest entries first, read from the JSONL audit log. Filter by actor or action substring.",
      icon_name = "clipboard-list",
      div(class = "cops-config-filterbar", uiOutput("activity_audit_filters")),
      div(class = "cops-config-datatable", DT::DTOutput("activity_audit_table"))
    ))
}

#' Time Machine body — mounted by the legacy Time Machine tab and the
#' Administration Center's Operations & Recovery > Time Machine section.
cops_time_machine_ui <- function() {
  cops_config_workspace(
    "Time Machine",
    "Tune snapshot-history retention, restore-point cadence, and metric heartbeats for the recorded fleet timeline.",
    icon_name = "clock-rotate-left",
    eyebrow = "Snapshot history",
    badges = tagList(
      cops_config_badge("SQLite history", "database", "info"),
      cops_config_badge("Compressed restore points", "box-archive", "good"),
      cops_config_badge("Read-only restore", "rotate-left", "neutral")
    ),
    class = "cops-config-time-machine",
    uiOutput("cfg_time_machine"))
}

#' Auth audit body — the sign-in/audit evidence half of the legacy
#' Auth Status workspace, mounted standalone under
#' Access & Security > Auth audit (only one section renders at a time, so
#' the auth_audit_* output ids never duplicate in the DOM).
cops_auth_audit_section_ui <- function() {
  cops_config_workspace(
    "Authentication audit",
    "Filter recent security events by Linux username or event type.",
    icon_name = "clipboard-list",
    eyebrow = "Security evidence",
    class = "cops-config-auth",
    cops_config_panel(
      "Authentication audit",
      subtitle = "Append-only sign-in and security events.",
      icon_name = "clipboard-list",
      div(class = "cops-config-filterbar", uiOutput("auth_audit_filters")),
      div(class = "cops-config-datatable", DT::DTOutput("auth_audit_table"))))
}

#' Color-scheme body — mounted by the legacy Color Scheme tab and the
#' Administration Center's Appearance sections (status/profiles/metric
#' scroll to anchors inside it).
cops_color_scheme_ui <- function() {
  cops_config_workspace(
    "Color Scheme",
    "Tune categorical and metric palettes with immediate previews, then apply a consistent theme across the entire interface.",
    icon_name = "palette",
    eyebrow = "Visual system",
    badges = tagList(
      cops_config_badge("Live preview", "eye", "info"),
      cops_config_badge("Theme-aware", "adjust", "good"),
      cops_config_badge("Custom palettes", "swatchbook", "neutral")),
    class = "cops-config-colors",
    cops_config_panel("Palette editor",
      subtitle = "Preset changes update immediately. Manual color edits mark that section as Custom.",
      icon_name = "paint-brush",
      uiOutput("cfg_color_scheme")))
}

#' Section body dispatcher — mounts the EXISTING config bodies under their
#' new section keys.  Only the active section's DOM exists (admin_body is a
#' single uiOutput), so output ids shared across sections never collide.
cops_admin_section_body <- function(key) {
  switch(key,
    overview = uiOutput("admin_overview_body"),
    assets = cops_config_workspace(
      "Assets", "Active inventory — every known asset, its identity, placement, and profile.",
      icon_name = "server", eyebrow = "Fleet inventory",
      class = "cops-config-inventory",
      uiOutput("inventory_view")),
    `agents-fleet` = ,
    `agents-enrollment` = ,
    `agents-updates` = cops_agent_ui("agent_mgmt"),
    `bmc-profiles` = cops_config_workspace(
      "BMC credential profiles",
      "Out-of-band credential profiles for the FreeIPMI control plane (Power/SEL/SOL). Secrets live in the root-only store and never reach the browser.",
      icon_name = "key", eyebrow = "Hardware access",
      badges = tagList(
        cops_config_badge("Write-only secrets", "lock", "good"),
        cops_config_badge("Atomic 0600 store", "shield-halved", "info")),
      class = "cops-config-bmc",
      cops_bmc_creds_profiles_ui()),
    `bmc-bindings` = cops_config_workspace(
      "Asset bindings",
      "Map an asset/hostname (or alias) to a credential profile. Out-of-band FreeIPMI Power/SEL/SOL actions resolve the profile through this map.",
      icon_name = "link", eyebrow = "Hardware access",
      class = "cops-config-bmc",
      cops_bmc_creds_bindings_ui()),
    collection = cops_config_collection_ui(),
    `auth-status` = cops_admin_auth_status_ui(),
    `users-capabilities` = cops_admin_user_access_ui(),
    `network-boundary` = cops_config_workspace(
      "Frontend access control",
      subtitle = "Restrict browser access to trusted subnets and set the internal proxy port.",
      icon_name = "network-wired", eyebrow = "Network boundary",
      class = "cops-config-security",
      cops_config_panel("Allowed subnets", uiOutput("security_config_view"))),
    `auth-audit` = cops_admin_auth_audit_ui(),
    `activity-audit` = cops_admin_activity_audit_ui(),
    backups = cops_admin_backup_ui(),
    `time-machine` = cops_admin_time_machine_ui(),
    # Retired main-nav REPORTS tab — same mounted output the legacy config
    # tab uses; regeneration status/actions live inside the body.
    reports = uiOutput("reports_body"),
    `api-health` = cops_config_workspace(
      "API Health", "In-process /api/v1 diagnostics — request metrics, dependency probes, route latencies.",
      icon_name = "heart-pulse", eyebrow = "Operations & recovery",
      class = "cops-config-api-health",
      uiOutput("api_health_body")),
    `ai-provider` = cops_ai_config_ui(),
    `comms-overview` = , `comms-rules` = , `comms-deliveries` = ,
    `comms-templates` = , `comms-routing` = cops_notify_config_ui(),
    `appearance-status` = , `appearance-profiles` = ,
    `appearance-metrics` = cops_admin_appearance_ui(),
    `appearance-contrast` = uiOutput("admin_contrast_preview"),
    cops_state_empty("Unknown administration section",
      "This section key is not registered — pick a section from the Administration nav."))
}

#' Patch-assign card — bulk-assign members to a group.  Shared by the
#' chassis-groups panel (assets) and the agent Fleet tab (agents).
#' `prefix` is the full input-id prefix; observers key on
#' `<prefix>_members` / `<prefix>_group` / `<prefix>_custom` /
#' `<prefix>_apply` / `<prefix>_result`.
cops_group_assign_ui <- function(prefix, member_label = "Members") {
  tagList(
    div(class = "cops-ga-row",
      selectizeInput(paste0(prefix, "_members"), member_label,
        choices = NULL, multiple = TRUE, width = "320px",
        options = list(placeholder = "Pick assets…",
                       plugins = list("remove_button"))),
      selectInput(paste0(prefix, "_group"), "Group",
        choices = c("(unassign)" = "", "Custom…" = "custom"),
        width = "180px"),
      uiOutput(paste0(prefix, "_custom_ui")),
      cops_action_button(paste0(prefix, "_apply"), "Assign",
        icon = icon("tag"), class = "btn btn-sm btn-primary")),
    uiOutput(paste0(prefix, "_result")))
}
