# R/capability_registry.R — user-facing capability contract.
#
# Rule: every user-facing backend capability must declare its full UI
# surface here.  A capability is INCOMPLETE until it has:
#
#   backend implementation   (R/services/* or equivalent)
#   permission               (COPS_PERMISSIONS entry)
#   ui_surface               (where the control/state renders)
#   control                  (Shiny input id or output id in the UI)
#   browser_test             (suite/assertion that covers the control)
#
# tests/test-capability-registry.R enforces the contract: a user-facing
# capability without a UI control, a permission, or browser coverage fails
# the suite.  API-only capabilities are declared with user_facing = FALSE
# so the omission is explicit and reviewed, not silent.

COPS_CAPABILITY_REGISTRY <- list(
  list(id = "oob.view",         user_facing = TRUE,
       permission = "oob.view",
       ui_surface = "node/maintenance/oob",
       control = "Out-of-Band Management",
       browser_test = "cops-ui-verify:oob"),
  # Generic BMC console navigation — vendor-neutral.  The retired
  # oob.idrac.open/oob.kvm.open ids are not registered: they were
  # Dell-gated and are superseded by the generic entries below.
  list(id = "bmc.web.open",     user_facing = TRUE,
       permission = "bmc.web.open",
       ui_surface = "node/maintenance/oob",
       control = "oob_bmc_open",
       browser_test = "cops-ui-verify:oob"),
  # Real VNC console — native VNC client on the management host through a
  # per-session Xvfb/x11vnc/websockify pipeline.  Requires explicit VNC
  # configuration on the bound credential profile (never vendor-inferred).
  list(id = "bmc.vnc.open",     user_facing = TRUE,
       permission = "bmc.vnc.open",
       ui_surface = "node/maintenance/oob",
       control = "oob_vnc_console",
       browser_test = "cops-ui-verify:oob-vnc"),
  # Deprecated compatibility alias — the retired KVM capability.  Legacy
  # "kvm" requests resolve through the same VNC configuration and never
  # degrade to bmc_web; it has no user-facing control of its own.
  list(id = "bmc.kvm.open",     user_facing = FALSE,
       permission = "bmc.kvm.open"),
  list(id = "oob.sol.open",     user_facing = TRUE,
       permission = "oob.sol.open",
       ui_surface = "node/maintenance/oob",
       control = "sol_open_window",
       browser_test = "cops-ui-verify:oob"),
  list(id = "oob.sol.close",    user_facing = TRUE,
       permission = "oob.sol.open",
       ui_surface = "node/maintenance/oob",
       control = "oob_sol_deactivate",
       browser_test = "cops-ui-verify:oob"),
  list(id = "oob.power.status", user_facing = TRUE,
       permission = "oob.power.status",
       ui_surface = "node/maintenance/oob",
       control = "oob_power_stat",
       browser_test = "cops-ui-verify:oob"),
  list(id = "oob.power.on",     user_facing = TRUE,
       permission = "oob.power.on",
       ui_surface = "node/maintenance/oob",
       control = "oob_power_on",
       browser_test = "cops-ui-verify:oob"),
  list(id = "oob.power.off",    user_facing = TRUE,
       permission = "oob.power.off",
       ui_surface = "node/maintenance/oob",
       control = "oob_power_off",
       browser_test = "cops-ui-verify:oob"),
  list(id = "oob.power.reset",  user_facing = TRUE,
       permission = "oob.power.reset",
       ui_surface = "node/maintenance/oob",
       control = "oob_power_reset",
       browser_test = "cops-ui-verify:oob"),
  list(id = "oob.power.cycle",  user_facing = TRUE,
       permission = "oob.power.cycle",
       ui_surface = "node/maintenance/oob",
       control = "oob_power_cycle",
       browser_test = "cops-ui-verify:oob"),
  # SEL is transport-neutral at the UI: one read + one clear control on the
  # canonical surfaces (Node SEL tab, Hardware Issues).  The unified service
  # picks the source — FreeIPMI OOB primary, legacy agent fallback.
  list(id = "sel.read",         user_facing = TRUE,
       permission = "sel.read",
       ui_surface = "node/sel",
       control = "sel_refresh_btn",
       browser_test = "cops-ui-verify:sel"),
  list(id = "sel.clear",        user_facing = TRUE,
       permission = "sel.clear",
       ui_surface = "node/sel",
       control = "sel_clear_btn",
       browser_test = "cops-ui-verify:sel"),
  # oob.sel.* stay registered as BACKEND capability ids: the API commands
  # (oob-sel / oob-sel-clear) and the unified-service OOB fallback still
  # enforce these permissions, but no UI control selects the OOB transport.
  list(id = "oob.sel.read",     user_facing = FALSE,
       permission = "oob.sel.read"),
  list(id = "oob.sel.clear",    user_facing = FALSE,
       permission = "oob.sel.clear"),
  list(id = "slurm.drain",      user_facing = TRUE,
       permission = "slurm.drain",
       ui_surface = "node/maintenance/slurm",
       control = "maint_drain",
       browser_test = "cops-ui-verify:maintenance"),
  list(id = "slurm.resume",     user_facing = TRUE,
       permission = "slurm.resume",
       ui_surface = "node/maintenance/slurm",
       control = "maint_resume",
       browser_test = "cops-ui-verify:maintenance"),
  list(id = "agent.install",    user_facing = TRUE,
       permission = "agent.enroll",
       ui_surface = "config/agents",
       control = "install_out",
       browser_test = "cops-ui-verify:agents"),
  list(id = "agent.update",     user_facing = TRUE,
       permission = "agent.update",
       ui_surface = "config/agents",
       control = "agent_update_node",
       browser_test = "cops-ui-verify:agents"),
  # Agent self-removal — node drawer Agent actions card.  Same mTLS +
  # request_id dispatch as agent.update; the node deletes its packages,
  # credentials and state and drops out of the fleet (no completion
  # callback by design).
  list(id = "agent.uninstall",  user_facing = TRUE,
       permission = "agent.manage",
       ui_surface = "node/agent",
       control = "agent_uninstall_node",
       browser_test = "cops-ui-verify:agents"),
  # Agent Updates workspace (Config → Agents → Updates): eligibility
  # preview is read-only; override and bulk policy apply are gated by
  # their own permissions.
  list(id = "agent.update.preview", user_facing = TRUE,
       permission = "agent.read",
       ui_surface = "config/agents",
       control = "upd_preview",
       browser_test = "cops-ui-verify:agents"),
  # (agent.update.channel_override retired — one production channel, no
  # override control exists to expose)
  # Users & Workloads workspace (Phase 5a backend; UI lands next
  # handoff).  Controls are declared in R/workload_ui.R's stub surface;
  # browser coverage arrives with the workloads-basic scenario.
  list(id = "workload.view", user_facing = TRUE,
       permission = "workload.view",
       ui_surface = "Users & Workloads",
       control = "workload_overview",
       browser_test = "workloads-basic"),
  list(id = "workload.users.reveal", user_facing = TRUE,
       permission = "workload.users.reveal",
       ui_surface = "Users & Workloads",
       control = "workload_users_reveal",
       browser_test = "workloads-basic"),
  list(id = "workload.policy.manage", user_facing = TRUE,
       permission = "workload.policy.manage",
       ui_surface = "Users & Workloads",
       control = "workload_policies_save",
       browser_test = "workloads-basic"),
  list(id = "workload.finding.ack", user_facing = TRUE,
       permission = "workload.finding.ack",
       ui_surface = "Users & Workloads",
       control = "workload_finding_ack",
       browser_test = "workloads-basic"),
  list(id = "user.profile.view", user_facing = TRUE,
       permission = "user.profile.view",
       ui_surface = "workloads/userdir",
       control = "userdir_modal_body",
       browser_test = "workloads-basic"),
  list(id = "user.profile.manage", user_facing = TRUE,
       permission = "user.profile.manage",
       ui_surface = "workloads/userdir",
       control = "userdir_sync",
       browser_test = "workloads-basic"),
  list(id = "user.warning.send", user_facing = TRUE,
       permission = "user.warning.send",
       ui_surface = "workloads/userdir",
       control = "userdir_warn",
       browser_test = "workloads-basic"),
  list(id = "reputation.credit.reset", user_facing = TRUE,
       permission = "reputation.credit.reset",
       ui_surface = "workloads/userdir",
       control = "userdir_reset",
       browser_test = "workloads-basic"),
  list(id = "reputation.incident.review", user_facing = TRUE,
       permission = "reputation.incident.review",
       ui_surface = "workloads/userdir",
       control = "userdir_incidents",
       browser_test = "workloads-basic"),
  list(id = "user.warning.view", user_facing = TRUE,
       permission = "user.warning.view",
       ui_surface = "workloads/warnings",
       control = "warn_catalog",
       browser_test = "workloads-basic"),
  list(id = "user.warning.templates.manage", user_facing = TRUE,
       permission = "user.warning.templates.manage",
       ui_surface = "workloads/warnings",
       control = "warn_save",
       browser_test = "workloads-basic"),
  list(id = "user.warning.auto.manage", user_facing = TRUE,
       permission = "user.warning.auto.manage",
       ui_surface = "workloads/warnings",
       control = "warn_auto",
       browser_test = "workloads-basic"),
  list(id = "user.warning.history.view", user_facing = TRUE,
       permission = "user.warning.history.view",
       ui_surface = "workloads/warnings",
       control = "warn_deliveries",
       browser_test = "workloads-basic"),
  list(id = "workload.finding.suppress", user_facing = TRUE,
       permission = "workload.finding.suppress",
       ui_surface = "Users & Workloads",
       control = "workload_finding_suppress",
       browser_test = "workloads-basic"),
  list(id = "workload.finding.notify", user_facing = TRUE,
       permission = "reputation.incident.review",
       ui_surface = "Users & Workloads",
       control = "workload_finding_notify",
       browser_test = "workloads-basic"),
  list(id = "workload.finding.profile", user_facing = TRUE,
       permission = "user.profile.view",
       ui_surface = "Users & Workloads",
       control = "workload_finding_profile",
       browser_test = "workloads-basic"),

  # Notification template preview + authorized test send (Config →
  # Notifications → Templates).  Test mail still only goes to the configured
  # test recipient via cops_notify_send_test().
  list(id = "notifications.template.preview", user_facing = TRUE,
       permission = "notifications.template.preview",
       ui_surface = "config/notifications/templates",
       control = "notify_template_choice",
       browser_test = "cops-ui-verify:notification-templates"),
  list(id = "notifications.template.test", user_facing = TRUE,
       permission = "notifications.template.test",
       ui_surface = "config/notifications/templates",
       control = "notify_template_test",
       browser_test = "cops-ui-verify:notification-templates"),
  list(id = "snmp.refresh",     user_facing = TRUE,
       permission = "monitoring.read",
       ui_surface = "infrastructure/drawer",
       control = "pdu_refresh",
       browser_test = "cops-ui-verify:pdu"),
  # Target Agent host lifecycle (graceful OS reboot/shutdown) is an
  # intentionally internal API capability — the single user-facing lifecycle
  # surface is OOB power in Maintenance.  The backend stays live for the
  # host-action service/API; it is just not rendered as a UI control.
  list(id = "host.reboot",      user_facing = FALSE,
       permission = "host.reboot"),
  list(id = "host.shutdown",    user_facing = FALSE,
       permission = "host.shutdown"),
  list(id = "bmc.credentials.manage", user_facing = TRUE,
       permission = "bmc.creds.manage",
       ui_surface = "config/infrastructure/bmc-credentials",
       control = "bmc_cred_profile_save",
       browser_test = "cops-ui-verify:bmc-creds"),
  list(id = "backup.create",    user_facing = TRUE,
       permission = "backup.manage",
       ui_surface = "config/backup-restore",
       control = "backup_create",
       browser_test = "cops-ui-verify:backup"),
  list(id = "backup.verify",    user_facing = TRUE,
       permission = "backup.manage",
       ui_surface = "config/backup-restore",
       control = "backup_verify",
       browser_test = "cops-ui-verify:backup"),
  list(id = "inventory.import", user_facing = TRUE,
       permission = "inventory.import",
       ui_surface = "config/infrastructure/inventory",
       control = "cfg_inv_csv_apply",
       browser_test = "cops-ui-verify:inventory-import"),
  list(id = "inventory.repair", user_facing = TRUE,
       permission = "inventory.import",
       ui_surface = "config/infrastructure/inventory",
       control = "cfg_inv_csv_preview",
       browser_test = "cops-ui-verify:inventory-import"),
  # Managed-assets surface (Active Inventory carries placement/identity
  # badges — the separate Unracked view and reconcile button are gone).
  list(id = "inventory.view", user_facing = TRUE,
       permission = "inventory.view",
       ui_surface = "config/infrastructure/inventory",
       control = "cfg_inventory_api_table",
       browser_test = "cops-ui-verify:active-inventory"),
  list(id = "inventory.commission", user_facing = TRUE,
       permission = "inventory.commission",
       ui_surface = "config/infrastructure/inventory",
       control = "commission_run",
       browser_test = "cops-ui-verify:commission-modal"),
  # Row-level Add/Edit/Delete on Active Inventory — placement and BMC
  # credential writes through the canonical mutate path; the save flow
  # stages a diff preview through the shared confirm overlay and the
  # observer re-checks the session capability at confirm time.
  list(id = "inventory.row.edit", user_facing = TRUE,
       permission = "inventory.commission",
       ui_surface = "config/infrastructure/inventory",
       control = "inv_save",
       browser_test = "cops-ui-verify:active-inventory"),
  # Canonical BMC assignment (schema v16): the row-level Assign-BMC
  # control on Active Inventory and the node drawer OOB card.  Both
  # render only when the session grants asset:bmc:manage; the service
  # (cops_asset_bmc_assign) re-checks before writing.
  list(id = "asset.bmc.manage", user_facing = TRUE,
       permission = "asset.bmc.manage",
       ui_surface = "config/infrastructure/inventory",
       control = "inv_bmc_assign",
       browser_test = "cops-ui-verify:bmc-assign"),
  list(id = "agent.profile.manage", user_facing = TRUE,
       permission = "agent.profile.manage",
       ui_surface = "config/infrastructure/inventory",
       control = "data-batch-apply",
       browser_test = "cops-ui-verify:batch-profile"),
  list(id = "setup.wizard",     user_facing = TRUE,
       permission = "config.admin",
       ui_surface = "setup/wizard",
       control = "setup_wizard_root",
       browser_test = "cops-ui-verify:setup"),
  # API health diagnostics — in-process metrics + dependency probes
  # (Config → API Health).  Mirrors the config:admin /api/v1/metrics route.
  # Management-cluster (HA) view — Config > Cluster.  Read-only member/
  # quorum/VIP/edge status from the local ha-agent; never a control plane.
  list(id = "ha.cluster.view",  user_facing = TRUE,
       permission = "config.admin",
       ui_surface = "config/cluster",
       control = "ha_cluster_body",
       browser_test = "cops-ui-verify:config"),
  list(id = "api.health.view",  user_facing = TRUE,
       permission = "config.admin",
       ui_surface = "config/api-health",
       control = "api_health_body",
       browser_test = "cops-ui-verify:api-health")
)

cops_capability_registry <- function() COPS_CAPABILITY_REGISTRY
