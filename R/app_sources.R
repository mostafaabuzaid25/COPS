# Source-order configuration for the COPS Shiny application.
#
# This file exists so app.R does not have to carry the full source list and
# so source-order dependencies are visible in one place.  Many modules depend
# on the helpers above them; do not reorder without checking cross-file
# references.

# Load site topology first so every supporting R/ file can use cops_site().
# (plain source: the compiled loader needs cops_site() to resolve the cache
# directory, and startup_guard must run before anything else anyway)
source("R/site.R")
source("R/startup_guard.R")

# --- Compiled-source loader ---------------------------------------------------
# Sourcing ~140 R files leaves every function uncompiled; R's JIT then
# byte-compiles them lazily inside the first sessions' reactive flushes —
# measured as a multi-second stall between session restore and first paint.
# The loader (R/source_loader.R) precompiles into a bytecode cache and
# loadcmp()s: code arrives compiled, sessions never pay the JIT tax, and
# later process starts skip the parse+compile entirely.  Any failure falls
# back to plain sys.source() — a missing/unwritable cache must never break
# the app.
source("R/source_loader.R")

COPS_R_SOURCES <- c(
"R/api_client.R",
"R/auth.R",
"R/auth_storage.R",
"R/auth_identity.R",
"R/auth_config.R",
"R/auth_sessions.R",
"R/auth_audit.R",
"R/utils.R",
"R/display_labels.R",
"R/auth_access.R",
"R/auth_password.R",
"R/auth_permissions.R",
"R/mail_discovery.R",
"R/auth_email.R",
"R/auth_enrollment.R",
"R/auth_rate_limit.R",
"R/auth_mode.R",
"R/auth_core.R",
"R/auth_cas.R",
"R/auth_ui.R",
"R/https_security.R",
"R/cache.R",
# P8 bounded in-process read cache (LRU; generation-keyed entries
# self-invalidate — see R/read_cache.R).
"R/read_cache.R",
"R/job_store.R",
"R/snapshot_history.R",
"R/power_safety.R",
"R/observability.R",
# The ONE asset classification registry — every profile/kind/color/label
# lookup derives from it; must load before color_scheme.R + rack_config.R.
"R/profile_registry.R",
"R/color_scheme.R",
"R/ui_components.R",
"R/security_config.R",
"R/rack_pdu.R",
"R/rack_config.R",
"R/retired_assets.R",
"R/snmp_profiles.R",
"R/snmp_normalize.R",
"R/rack_ui.R",
"R/pdu_ui.R",
"R/racks_workspace_ui.R",
"R/rack_pdf.R",
"R/inventory.R",
"R/browser_confirm.R",
"R/node_ui.R",
"R/node_history_ui.R",
"R/clusters_ui.R",
"R/issues_ui.R",
"R/topology.R",
"R/topology_detail.R",
"R/ssh.R",
"R/service_catalog.R",
"R/service_monitor.R",
"R/collect.R",
"R/inventory_migrate.R",
"R/inventory_import.R",
"R/migration_reachability.R",
"R/setup_state.R",
"R/setup_wizard.R",
"R/zz_console.R",
"R/telemetry.R",
"R/network.R",
"R/network_ui.R",
"R/network_tree.R",
"R/docs_ui.R",
"R/docs_public.R",

# --- API-first architecture modules -----------------------------------------
# These modules implement the target architecture: auth, audit, service, and
# API route layers.  They are loaded after the existing modules so the shared
# helpers (cops_or_dash, cops_error, etc.) are already defined.
"R/auth/permissions.R",
"R/capability_registry.R",
"R/audit/audit_logger.R",
"R/services/monitoring_service.R",
"R/services/slurm_service.R",
"R/services/bmc_service.R",
# FreeIPMI adapter + OOB collection must precede oob_service: cops_oob_exec()
# delegates all network IPMI execution to CopsFreeIpmiAdapter.
"R/services/freeipmi_service.R",
"R/services/oob_collect_service.R",
"R/services/oob_service.R",
"R/services/sel_service.R",
"R/services/bmc_creds_service.R",
"R/services/snmp_service.R",
"R/services/infra_poll_service.R",
"R/services/console_service.R",
"R/api/api_server.R",
"R/api/routes_nodes.R",
"R/api/routes_metrics.R",
"R/api/routes_slurm.R",
"R/api/routes_bmc.R",
"R/api/routes_console.R",

# --- Target Agent platform --------------------------------------------------
# Agent/Asset Registry (SQLite), Identity Resolver, discovery/correlation,
# agent store + service/route layers.  Loaded after auth/permissions so the
# service wrappers can use cops_is_permitted() and cops_error().
"R/identity/identity_registry.R",
"R/identity/identity_resolver.R",
"R/identity/identity_correlation.R",
"R/identity/identity_discovery.R",
"R/identity/migration_report.R",
"R/asset_lifecycle.R",
"R/agent_store.R",
"R/services/agent_service.R",
"R/services/agent_release_policy.R",
"R/services/agent_update_service.R",
# Canonical inventory writer validation — loaded before any write path.
"R/inventory_validator.R",
# racks.csv controlled export/import contract (4-column hostname,KH,RU,H
# — the 5-column predecessor with bmc_ip is retired) — the registry's
# rack_placements are authoritative; the file is an operator artifact
# whose writes are guaranteed by the durable csv_sync_events outbox.
"R/inventory_csv.R",
# Registry-authoritative inventory mutation + live sync — normalized
# agent-reported BMC IP is the only agent-inventory key;
# placement lives in rack_placements, racks.csv is the derived export,
# and the operator BMC assignment lives on assets.bmc_ip_assigned.
"R/data_service_client.R",
"R/inventory_live_sync.R",
# Active Inventory row-editor helpers: canonical profile/rack choices,
# rack-name validation, save-preview diff, snapshot conflict contract —
# pure functions, writes still funnel through cops_inventory_mutate().
"R/inventory_edit.R",
# lib_dir -> replica state offload: sqlite copies via the online backup
# API (WAL-consistent) + rsync mirror of the rest — writers stay local.
"R/state_offload.R",
# Paginated read API + instrumentation — served in-process by the Shiny
# request handler (ui(req)) so browser reads never spawn subprocesses.
"R/pagination.R",
"R/read_models.R",
# Standardized background-job engine — submit/claim/lease/reaper/
# rollup (workers run in bin/cops-jobs-worker; the app only submits
# and streams events).
"R/jobs/engine.R",
"R/jobs/chunks.R",
"R/jobs/handlers.R",
"R/jobs/stream_server.R",
"R/http_api.R",
# Read-only PKI/TLS status surface (docs/infrastructure/) — the handler
# resolves lazily at request time; placement after http_api is safe.
"R/pki_status.R",
# P7 lazy node domains + rack-scoped reads (route table entries are added
# in cops_api_routes(); handlers resolve at request time).
"R/api/routes_node_domains.R",
"R/services/identity_service.R",
"R/services/host_action_service.R",
"R/services/vm_service.R",
# Login-node workload monitoring (Phase 5a): store + policy engine +
# service/route layers.  Backend only — workload_ui.R is a stub holding
# the planned control ids until the Users & Workloads workspace lands.
"R/workload_store.R",
"R/workload_policy.R",
"R/services/workload_service.R",
"R/api/routes_agents.R",
"R/api/routes_agent_updates.R",
"R/api/routes_workloads.R",
"R/api/routes_identity.R",
"R/api/routes_host_actions.R",
"R/api/routes_vm.R",
"R/agent_ui.R",
"R/workload_ui.R",
"R/vm_ui.R",
"R/bmc_creds_ui.R",
"R/backup_ui.R",
"R/api_health_ui.R",
# Administration Center shell (Phase A) — IA registry, section bodies that
# remount the legacy config surfaces, pending-changes bar.  Flag-gated by
# cops_admin_center_enabled() (R/site.R).
"R/admin_shell.R",
# Administration Center Phase B — shared draft/diff/apply model
# (admin_draft.R) and the loading/error-state kit (admin_states.R) consumed
# by section rebuilds; both are presentation plumbing only.
"R/admin_states.R",
"R/admin_draft.R",
# Administration Center Phase C — rebuilt Infrastructure section bodies
# (assets, agents fleet/enrollment/updates helpers).  Presentation only;
# every control keeps its existing input id + observer.
"R/admin_infra.R",
# Administration Center Phase C — rebuilt Access & Security, Operations,
# Communications, and Appearance section bodies (masking, audit
# humanization, boundary lockout preview, backup readiness, appearance
# preview).  Presentation only; same input ids + observers.
"R/admin_sections.R",
"R/monitoring_integration.R"
)

# Compile everything in parallel on a cold cache (no-op when warm), then
# evaluate in the declared order — byte-compiled code reaches sessions
# without a first-use JIT storm.
cops_rbc_warm(COPS_R_SOURCES)
for (.cops_src in COPS_R_SOURCES) cops_source(.cops_src)
rm(.cops_src)
