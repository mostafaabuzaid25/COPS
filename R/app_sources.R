# Source-order configuration for the COPS Shiny application.
#
# This file exists so app.R does not have to carry the full source list and
# so source-order dependencies are visible in one place.  Many modules depend
# on the helpers above them; do not reorder without checking cross-file
# references.

# Load site topology first so every supporting R/ file can use cops_site().
source("R/site.R")
source("R/startup_guard.R")

source("R/api_client.R")
source("R/auth.R")
source("R/auth_storage.R")
source("R/auth_identity.R")
source("R/auth_config.R")
source("R/auth_sessions.R")
source("R/auth_audit.R")
source("R/utils.R")
source("R/auth_access.R")
source("R/auth_password.R")
source("R/auth_permissions.R")
source("R/mail_discovery.R")
source("R/auth_email.R")
source("R/auth_enrollment.R")
source("R/auth_rate_limit.R")
source("R/auth_mode.R")
source("R/auth_core.R")
source("R/auth_cas.R")
source("R/auth_ui.R")
source("R/https_security.R")
source("R/cache.R")
# P8 bounded in-process read cache (LRU; generation-keyed entries
# self-invalidate — see R/read_cache.R).
source("R/read_cache.R")
source("R/job_store.R")
source("R/snapshot_history.R")
source("R/power_safety.R")
source("R/observability.R")
# The ONE asset classification registry — every profile/kind/color/label
# lookup derives from it; must load before color_scheme.R + rack_config.R.
source("R/profile_registry.R")
source("R/color_scheme.R")
source("R/ui_components.R")
source("R/security_config.R")
source("R/rack_pdu.R")
source("R/rack_config.R")
source("R/retired_assets.R")
source("R/snmp_profiles.R")
source("R/snmp_normalize.R")
source("R/rack_ui.R")
source("R/pdu_ui.R")
source("R/racks_workspace_ui.R")
source("R/rack_pdf.R")
source("R/inventory.R")
source("R/browser_confirm.R")
source("R/node_ui.R")
source("R/node_history_ui.R")
source("R/clusters_ui.R")
source("R/issues_ui.R")
source("R/topology.R")
source("R/topology_detail.R")
source("R/ssh.R")
source("R/service_catalog.R")
source("R/service_monitor.R")
source("R/collect.R")
source("R/inventory_migrate.R")
source("R/inventory_import.R")
source("R/migration_reachability.R")
source("R/setup_state.R")
source("R/setup_wizard.R")
source("R/zz_console.R")
source("R/telemetry.R")
source("R/network.R")
source("R/network_ui.R")
source("R/network_tree.R")
source("R/docs_ui.R")
source("R/docs_public.R")

# --- API-first architecture modules -----------------------------------------
# These modules implement the target architecture: auth, audit, service, and
# API route layers.  They are loaded after the existing modules so the shared
# helpers (cops_or_dash, cops_error, etc.) are already defined.
source("R/auth/permissions.R")
source("R/capability_registry.R")
source("R/audit/audit_logger.R")
source("R/services/monitoring_service.R")
source("R/services/slurm_service.R")
source("R/services/bmc_service.R")
source("R/services/oob_service.R")
source("R/services/sel_service.R")
source("R/services/bmc_creds_service.R")
source("R/services/snmp_service.R")
source("R/services/console_service.R")
source("R/api/api_server.R")
source("R/api/routes_nodes.R")
source("R/api/routes_metrics.R")
source("R/api/routes_slurm.R")
source("R/api/routes_bmc.R")
source("R/api/routes_console.R")

# --- Target Agent platform --------------------------------------------------
# Agent/Asset Registry (SQLite), Identity Resolver, discovery/correlation,
# agent store + service/route layers.  Loaded after auth/permissions so the
# service wrappers can use cops_is_permitted() and cops_error().
source("R/identity/identity_registry.R")
source("R/identity/identity_resolver.R")
source("R/identity/identity_correlation.R")
source("R/identity/identity_discovery.R")
source("R/identity/migration_report.R")
source("R/asset_lifecycle.R")
source("R/agent_store.R")
source("R/services/agent_service.R")
source("R/services/agent_update_service.R")
# Canonical inventory writer validation — loaded before any write path.
source("R/inventory_validator.R")
# racks.csv live-truth sync: normalized in-band BMC IP is the only
# agent-inventory key; live hostname/profile hydrate the canonical CSV,
# placement stays operator-owned, offline rows are preserved.
source("R/inventory_live_sync.R")
# Paginated read API + instrumentation — served in-process by the Shiny
# request handler (ui(req)) so browser reads never spawn subprocesses.
source("R/pagination.R")
source("R/read_models.R")
# Standardized background-job engine — submit/claim/lease/reaper/
# rollup (workers run in bin/cops-jobs-worker; the app only submits
# and streams events).
source("R/jobs/engine.R")
source("R/jobs/chunks.R")
source("R/jobs/handlers.R")
source("R/jobs/stream_server.R")
source("R/http_api.R")
# P7 lazy node domains + rack-scoped reads (route table entries are added
# in cops_api_routes(); handlers resolve at request time).
source("R/api/routes_node_domains.R")
source("R/services/identity_service.R")
source("R/services/host_action_service.R")
source("R/services/vm_service.R")
source("R/api/routes_agents.R")
source("R/api/routes_agent_updates.R")
source("R/api/routes_identity.R")
source("R/api/routes_host_actions.R")
source("R/api/routes_vm.R")
source("R/agent_ui.R")
source("R/vm_ui.R")
source("R/bmc_creds_ui.R")
source("R/backup_ui.R")
source("R/monitoring_integration.R")
