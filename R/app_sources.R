# Source-order configuration for the COPS Shiny application.
#
# This file exists so app.R does not have to carry the full source list and
# so source-order dependencies are visible in one place.  Many modules depend
# on the helpers above them; do not reorder without checking cross-file
# references.

# Load site topology first so every supporting R/ file can use cops_site().
source("R/site.R")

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
source("R/auth_ui.R")
source("R/https_security.R")
source("R/cache.R")
source("R/snapshot_history.R")
source("R/power_safety.R")
source("R/observability.R")
source("R/color_scheme.R")
source("R/ui_components.R")
source("R/security_config.R")
source("R/rack_pdu.R")
source("R/rack_config.R")
source("R/retired_assets.R")
source("R/rack_ui.R")
source("R/racks_workspace_ui.R")
source("R/rack_pdf.R")
source("R/inventory.R")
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
source("R/zz_console.R")
source("R/telemetry.R")
source("R/network.R")
source("R/network_ui.R")
source("R/network_tree.R")
source("R/docs_ui.R")
# Keep catalog reconciliation immediately after the base docs catalog so the
# live Shiny Documentation Center sees the same API-first entries/wording as
# repository documentation and tests.
source("R/zz_docs_catalog_api_first.R")
source("R/docs_public.R")

# --- API-first architecture modules -----------------------------------------
# These modules implement the target architecture: auth, audit, cache,
# service, and API route layers.  They are loaded after the existing modules
# so the shared helpers (cops_or_dash, cops_error, etc.) are already defined.
source("R/auth/permissions.R")
source("R/audit/audit_logger.R")
source("R/cache/cache_manager.R")
source("R/services/monitoring_service.R")
source("R/services/slurm_service.R")
source("R/services/bmc_service.R")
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
source("R/identity/identity_conflicts.R")
source("R/identity/identity_correlation.R")
source("R/identity/identity_discovery.R")
source("R/agent_store.R")
source("R/services/agent_service.R")
source("R/services/agent_update_service.R")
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
source("R/monitoring_integration.R")
