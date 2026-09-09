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
source("R/fetch_progress_ui.R")
source("R/zz_console.R")
source("R/telemetry.R")
source("R/network.R")
source("R/network_ui.R")
source("R/network_tree.R")
source("R/docs_ui.R")
source("R/docs_public.R")

# The main Shiny server function. It is loaded last so it can see all helpers
# and the UI definition. The server body will be split into module-specific
# *_server() helpers in subsequent refactors.
source("R/app_server.R")
