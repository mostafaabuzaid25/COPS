#!/usr/bin/env Rscript

# Agent UI tests — fleet display, drawer integration, identity rendering,
# provenance, profile-driven tabs, and the no-naming-convention guarantee.

tmp <- tempfile("agent-ui-"); dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "registry.sqlite"))

suppressPackageStartupMessages(library(shiny))
# Site helpers must precede api_client.R, matching the application bootstrap.
source("R/site.R")
for (file in sort(list.files("R", pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

# --- Seed a registry asset with deliberately independent identities ---------
con <- cops_registry_db(); cops_registry_init(con)
cops_registry_upsert_asset(list(
  asset_id = "node-alpha01", inventory_name = "alpha01",
  in_inventory = 1L,
  os_hostname = "linux-host-x", fqdn = "admin-node.example.edu",
  ssh_host = "admin-node.example.edu", ssh_port = "22",
  slurm_name = "worker-Z9", slurm_hostname = "linux-host-x",
  slurm_addr = "10.9.9.9", cluster = "researchA",
  profile = "compute", agent_version = "1.2.0",
  installed_version = "1.2.0", desired_version = "1.2.0",
  update_channel = "production", update_policy = "manual",
  certificate_expiry = format(Sys.time() + 200 * 86400,
                              "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
  certificate_serial = "0A1B",
  last_seen = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
  status = "healthy"), con)
for (al in c("alpha01", "linux-host-x", "admin-node.example.edu",
             "worker-Z9")) {
  cops_registry_add_alias("node-alpha01", al, "test", "authoritative", con)
}
cops_registry_provenance_set("node-alpha01", "cluster", "researchA",
                            "slurm-controller", "authoritative", con)
cops_registry_provenance_set("node-alpha01", "ssh_host",
                            "admin-node.example.edu",
                            "agent+cops-validation", "validated", con)
cops_registry_provenance_set("node-alpha01", "os_hostname", "linux-host-x",
                            "agent", "authoritative", con)

# Login + virt-host assets for profile-tab coverage.  The VM surface is
# keyed on the virt discovery record (hv_active/kind=host), never a
# profile label — hv01 runs an ordinary operational profile.
cops_registry_upsert_asset(list(
  asset_id = "node-login01", inventory_name = "login01",
  in_inventory = 1L,
  profile = "cluster-login", status = "healthy",
  last_seen = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")), con)
cops_registry_upsert_asset(list(
  asset_id = "node-hv01", inventory_name = "hv01",
  in_inventory = 1L,
  profile = "management", status = "healthy",
  virt_json = jsonlite::toJSON(list(
    kind = "host", is_guest = FALSE, hv_active = TRUE,
    type = "baremetal", guests = list("vm-a", "vm-b")), auto_unbox = TRUE),
  last_seen = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")), con)
# Production assets always carry aliases (added at enrollment); mirror that.
for (al in c("login01", "hv01")) {
  cops_registry_add_alias(paste0("node-", al), al, "test",
                          "authoritative", con)
}
cops_registry_close(con)

# ---------------------------------------------------------------------------
# 1. Resolution: every identity resolves to the same asset
# ---------------------------------------------------------------------------
for (nm in c("alpha01", "linux-host-x", "admin-node.example.edu",
             "worker-Z9")) {
  res <- cops_resolve_asset(nm)
  expect(identical(res$asset_id, "node-alpha01"),
         sprintf("'%s' must resolve to node-alpha01, got '%s'",
                 nm, res$asset_id))
}

# ---------------------------------------------------------------------------
# 2. Fleet display table
# ---------------------------------------------------------------------------
fleet <- cops_agent_fleet()
expect(nrow(fleet) == 3L, sprintf("fleet must have 3 assets, got %d",
                                  nrow(fleet)))
disp <- cops_agent_fleet_display(fleet, cops_agent_alias_map())
expect(all(c("Node", "Profile", "Location", "State", "Agent", "Installed",
             "Release", "Last Seen", "Cluster",
             "Slurm Name", "SSH Host", "Certificate", "Update",
             "Identities") %in% names(disp)),
       "fleet display must expose the spec column set")
expect(!any(c("Role", "Detected", "Effective", "Mode", "Channel",
              "Policy") %in% names(disp)),
       "no parallel classification, channel, or policy columns may remain")
row <- disp[disp$Node == "alpha01", ]
expect(nrow(row) == 1L, "alpha01 must appear once in the fleet table")
expect(identical(row$`Slurm Name`, "worker-Z9"),
       sprintf("Slurm Name column must be the authoritative 'worker-Z9', got '%s'",
               row$`Slurm Name`))
expect(identical(row$`SSH Host`, "admin-node.example.edu"),
       "SSH Host column must be the configured/discovered value")
expect(identical(row$Cluster, "researchA"),
       "Cluster column must be the authoritative cluster")
# Every alias must be searchable through the Identities blob
for (needle in c("alpha01", "linux-host-x", "admin-node.example.edu",
                 "worker-Z9", "node-alpha01")) {
  expect(grepl(needle, row$Identities, fixed = TRUE),
         sprintf("Identities blob must contain '%s'", needle))
}
# State pill rendered as HTML
expect(grepl("cops-ds-pill", row$State, fixed = TRUE),
       "State column must render the design-system pill")

# ---------------------------------------------------------------------------
# 3. THE naming-convention regression: four independent identities render
#    verbatim — no 't' insertion, no prefix transforms anywhere in the card
# ---------------------------------------------------------------------------
det <- cops_agent_for_node("alpha01")
expect(!is.null(det), "cops_agent_for_node must resolve alpha01")
ident_html <- as.character(cops_agent_identity_card(
  det$asset, det$provenance, det$aliases))
for (needle in c("alpha01", "linux-host-x", "admin-node.example.edu",
                 "worker-Z9", "researchA")) {
  expect(grepl(needle, ident_html, fixed = TRUE),
         sprintf("identity card must show '%s' verbatim", needle))
}
expect(!grepl("alphat01", ident_html, fixed = TRUE) &&
       !grepl("linuxt-host", ident_html, fixed = TRUE) &&
       !grepl("workert-Z9", ident_html, fixed = TRUE) &&
       !grepl("workertZ9", ident_html, fixed = TRUE),
       "identity card must never display naming-convention transforms")
# Provenance badges present
expect(grepl("Authoritative", ident_html, fixed = TRUE) &&
       grepl("Verified", ident_html, fixed = TRUE),
       "identity card must render provenance badges")

# ---------------------------------------------------------------------------
# 4. Detail UI: agent/cert/update sections + capabilities
# ---------------------------------------------------------------------------
detail_html <- as.character(cops_agent_detail_ui(det, show_actions = TRUE))
expect(grepl("Agent version", detail_html, fixed = TRUE) &&
       grepl("1.2.0", detail_html, fixed = TRUE),
       "detail UI must show the agent version")
expect(grepl("Certificate", detail_html, fixed = TRUE) &&
       grepl("Valid", detail_html, fixed = TRUE),
       "detail UI must show certificate state")
expect(!grepl("Update channel", detail_html, fixed = TRUE) &&
       !grepl("Update policy", detail_html, fixed = TRUE),
       "detail UI shows no channel or policy rows — updates are manual")
expect(grepl("agent_update_node", detail_html, fixed = TRUE),
       "detail UI must render the Update Agent action")
expect(!grepl("agent_reboot", detail_html, fixed = TRUE),
       "OS actions are internal-only — no UI control anywhere in the drawer")

# The agent reports capabilities as a JSON *array* of dotted names — the
# detail UI must not crash on it and must still expose agent.update.
det_arr <- det
det_arr$asset$capabilities_json <- paste0(
  '["agent.capabilities","agent.health","identity.read","telemetry.read",',
  '"slurm.local_identity","sel.read","sel.clear",',
  '"agent.update","host.reboot","host.shutdown"]')
caps <- cops_agent_capabilities(det_arr$asset)
expect(is.list(caps) && isTRUE(caps$agent_update) && isTRUE(caps$slurm) &&
       isTRUE(caps$reboot) && isTRUE(caps$bmc),
       "array-form capabilities must normalize to a named logical list")
arr_html <- as.character(cops_agent_detail_ui(det_arr, show_actions = TRUE))
expect(grepl("agent_update_node", arr_html, fixed = TRUE),
       "array-form capabilities must not break the Agent tab")
expect(grepl("Capabilities", arr_html, fixed = TRUE),
       "capability card must render for array-form caps")
# Object form and junk stay safe too.
expect(isTRUE(cops_agent_capabilities(
  list(capabilities_json = '{"agent_update": true}'))$agent_update),
  "object-form capabilities still work")
expect(is.null(cops_agent_capabilities(list(capabilities_json = "[]"))) &&
       is.null(cops_agent_capabilities(list(capabilities_json = "junk"))),
       "empty/invalid capabilities must degrade to NULL, never crash")

# ---------------------------------------------------------------------------
# 5. Certificate states
# ---------------------------------------------------------------------------
cs <- cops_agent_cert_state(list(certificate_expiry = "", certificate_serial = ""))
expect(identical(cs$label, "Not Enrolled") && identical(cs$kind, "muted"),
       "enrolled-less asset must show Not Enrolled")
cs <- cops_agent_cert_state(list(
  certificate_expiry = format(Sys.time() + 10 * 86400,
                              "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
  certificate_serial = "x"))
expect(identical(cs$kind, "warn"), "cert < 30 days must warn")
cs <- cops_agent_cert_state(list(
  certificate_expiry = format(Sys.time() - 86400,
                              "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
  certificate_serial = "x"))
expect(identical(cs$kind, "bad") && identical(cs$label, "Expired"),
       "expired cert must be bad/Expired")

# ---------------------------------------------------------------------------
# 6. Update lifecycle steps — honest states incl. UNCONFIRMED
# ---------------------------------------------------------------------------
steps <- as.character(cops_agent_update_steps("INSTALLING"))
expect(grepl("done", steps, fixed = TRUE) &&
       grepl("Package installed", steps, fixed = TRUE),
       "in-progress update must mark completed steps")
steps_bad <- as.character(cops_agent_update_steps("UNCONFIRMED",
                                                "agent did not reconnect"))
expect(grepl("Update unconfirmed", steps_bad, ignore.case = TRUE),
       "a vanished agent must read 'Update Unconfirmed', never 'successful'")

# ---------------------------------------------------------------------------
# 7. Node drawer integration — Agent tab + profile-driven tabs
# ---------------------------------------------------------------------------
mknode <- function(nm) list(
  node = nm, cluster = "researchA", profile = "cpu", power = "on",
  has_gpu = FALSE, location = list(rack = "R1", rack_unit = 1L),
  health = list(state = "HEALTHY"), ssh = list(status = "reachable"),
  bmc = list(status = "ok", power_state = "on"),
  os = list(), slurm = list(state = "IDLE", active_jobs = 0L),
  gpu = list(), hardware = list(), jobs = list(), sources = list())

dr <- as.character(cops_node_drawer(mknode("alpha01"), actor = "root"))
expect(grepl(">Agent<", dr, fixed = TRUE),
       "drawer must contain an Agent tab")
expect(grepl("AGENT OK", dr, fixed = TRUE),
       "drawer header must show the compact agent pill")
expect(grepl("Slurm NodeName", dr, fixed = TRUE),
       "drawer Agent tab must render the identity card")
expect(!grepl(">Activity<", dr, fixed = TRUE) &&
       !grepl("Virtual Machines", dr, fixed = TRUE),
       "compute profile must not show Activity/VM tabs")

dr_login <- as.character(cops_node_drawer(mknode("login01"), actor = "root"))
expect(grepl(">Activity<", dr_login, fixed = TRUE),
       "login profile must expose the Activity tab")
expect(grepl("Aggregate session counters", dr_login, fixed = TRUE),
       "Activity tab must state the privacy boundary")
expect(!grepl("command history|keystrokes collected", dr_login),
       "Activity tab must not imply invasive collection")

dr_hv <- as.character(cops_node_drawer(mknode("hv01"), actor = "root"))
expect(grepl("Virtual Machines", dr_hv, fixed = TRUE),
       "a confirmed virt host (virt record) exposes the VM tab on any profile")

# Unregistered node → Agent tab shows the enrollment hint, not an error
dr_none <- as.character(cops_node_drawer(mknode("ghost-node"), actor = "root"))
expect(grepl("No Target Agent registered", dr_none, fixed = TRUE),
       "unregistered nodes must show a friendly unenrolled state")
expect(!grepl("AGENT OK", dr_none, fixed = TRUE),
       "unregistered nodes must not show an agent health pill")

# Maintenance tab: resolved agent address, OOB section, NO OS lifecycle
# surface (host.reboot/host.shutdown are internal API capabilities — the
# single canonical lifecycle control is OOB power).
expect(grepl("Agent address", dr, fixed = TRUE) &&
       grepl("admin-node.example.edu:22", dr, fixed = TRUE),
       "console tab must display the resolved node route")
expect(!grepl("Operating System", dr, fixed = TRUE) &&
       !grepl("GRACEFUL REBOOT|agent_reboot|agent_shutdown", dr),
       "Maintenance must not render an Operating System action section")
expect(grepl("Out-of-Band", dr, fixed = TRUE) ||
       grepl("iDRAC|BMC", dr), "OOB section must remain visually distinct")

# A DRAINED node still has no OS lifecycle controls — the host-action
# backend is internal-only; lifecycle power lives on the OOB surface.
drained <- mknode("alpha01")
drained$hostname <- "alpha01"
drained$slurm$state <- "DRAINED"
drained$slurm$status <- "ok"
drained$slurm$source_state <- "collected"
drained$slurm$safe_for_maintenance <- TRUE
drained$slurm$collected_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ",
                                    tz = "UTC")
drained$sources <- list(slurm = list(state = "collected",
                                     collected_at = drained$slurm$collected_at))
dr_drained <- as.character(cops_node_drawer(drained, actor = "root"))
expect(!grepl("agent_reboot|agent_shutdown|GRACEFUL REBOOT", dr_drained),
       "a DRAINED node must still expose no OS lifecycle controls")
expect(grepl("oob_power_on|Power Control", dr_drained),
       "the canonical power surface is the OOB power control")

# ---------------------------------------------------------------------------
# 8. Issues integration
# ---------------------------------------------------------------------------
con <- cops_registry_db(); cops_registry_init(con)
# Commissioned inventory asset (racks.csv authority) with a bound agent
# that has gone offline — exactly the "offline managed asset can alert" case.
cops_registry_upsert_asset(list(
  asset_id = "node-dead01", inventory_name = "dead01",
  profile = "compute", status = "registered",
  in_inventory = 1L, inventory_present = 1L,
  last_seen = format(Sys.time() - 90000, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
  last_update_result = ""), con)
cops_registry_close(con)
issues <- cops_agent_issues()
dead <- Filter(function(r) identical(r$node, "dead01"), issues)
expect(length(dead) == 1L && identical(dead[[1]]$severity, "critical") &&
       grepl("offline", dead[[1]]$description, ignore.case = TRUE),
       "an offline agent must produce a critical issue record")
summary <- cops_issues_merge_agent(
  list(records = list(), total_events = 0L, unique_alerts = 0L,
       affected_nodes = 0L,
       event_counts = c(critical = 0L, warning = 0L, recovered = 0L,
                        info = 0L, other = 0L),
       alert_counts = c(critical = 0L, warning = 0L, recovered = 0L,
                        info = 0L, other = 0L),
       stale_nodes = character(0), stale_node_count = 0L,
       collected_at = ""), issues)
expect(summary$total_events >= 1L && summary$unique_alerts >= 1L,
       "agent records must merge into the issues summary counts")
issues_html <- as.character(cops_hardware_issues_ui(summary))
expect(grepl("dead01", issues_html, fixed = TRUE),
       "agent issue must render in the standard issues table")

# ---------------------------------------------------------------------------
# 9. State labels and rack dot
# ---------------------------------------------------------------------------
sm <- cops_agent_state_map()
expect(identical(sm[["alpha01"]], "Healthy") &&
       identical(sm[["worker-Z9"]], "Healthy"),
       "state map must resolve through aliases")
dot <- cops_agent_rack_dot("alpha01", sm)
expect(!is.null(dot) && grepl("cops-rack-agent-dot", as.character(dot)),
       "rack dot must render for a known agent")
expect(is.null(cops_agent_rack_dot("ghost-node", sm)),
       "rack dot must be absent for unregistered nodes")

# ---------------------------------------------------------------------------
# 10. Privacy-bounded activity + VM renderers
# ---------------------------------------------------------------------------
act <- cops_activity_body(list(
  active_users = 2, active_sessions = 3, login_rate_per_hour = 5,
  auth_failures_per_hour = 0,
  users = list(list(user = "abc123", sessions = 2, cpu_pct = "14%",
                    memory_mb = "6800", processes = 28,
                    longest_session = "03:21:17",
                    source = "sshd"))))
expect(grepl("abc123", act, fixed = TRUE) && grepl("03:21:17", act,
                                                 fixed = TRUE),
       "activity body must render per-user aggregates")
expect(!grepl("command|argv|history", act, ignore.case = TRUE),
       "activity body must never render command detail")
expect(grepl('aria-label="Active user sessions', act, fixed = TRUE) &&
       grepl('tabindex="0"', act, fixed = TRUE),
       "wide user-session table must be keyboard- and screen-reader reachable")

vms <- cops_vms_body(list(vms = list(
  list(name = "vm-a", state = "running", vcpus = 4, memory_mb = 8192,
       guest_agent = "yes", os = "rhel9"),
  list(name = "vm-b", state = "shutoff", vcpus = 2, memory_mb = 4096,
       guest_agent = "no", os = ""))))
expect(grepl("vm-a", vms, fixed = TRUE) && grepl("vm-b", vms, fixed = TRUE),
       "VM body must render the guest list")
expect(grepl('aria-label="Virtual machine inventory', vms, fixed = TRUE) &&
       grepl('tabindex="0"', vms, fixed = TRUE),
       "wide VM inventory table must be keyboard- and screen-reader reachable")

cat("agent UI tests: OK\n")

# ---------------------------------------------------------------------------
# 11. Agent Updates workspace — release picker + control ids
# ---------------------------------------------------------------------------
repo_dir <- file.path(tmp, "agent-repo", "pypi", "packages")
dir.create(repo_dir, recursive = TRUE, showWarnings = FALSE)
file.create(file.path(repo_dir, "cops_agent-1.1.9-py3-none-any.whl"))
file.create(file.path(repo_dir, "cops_agent-1.2.0-py3-none-any.whl"))
file.create(file.path(repo_dir, "cops_agent-1.2.1-py3-none-any.whl"))
Sys.setenv(COPS_AGENT_REPO_DIR = file.path(tmp, "agent-repo"))
con <- cops_registry_db(); cops_registry_init(con)
DBI::dbExecute(con, paste0(
  "INSERT OR REPLACE INTO releases ",
  "(version, channel, notes, state, registered_by, registered_at) ",
  "VALUES (?,?,?,?,?,?), (?,?,?,?,?,?), (?,?,?,?,?,?)"),
  params = list("1.2.0", "production", "test", "AVAILABLE", "test",
                "2026-01-01T00:00:00Z",
                "1.2.1", "production", "retired artifact", "RETIRED", "test",
                "2026-01-02T00:00:00Z",
                "1.2.2", "production", "unbuilt release", "AVAILABLE", "test",
                "2026-01-03T00:00:00Z"))
cops_registry_close(con)

choices <- cops_agent_release_choices()
expect(is.character(choices) && unname(choices)[1] == "latest" &&
       identical(names(choices)[1], "Latest release"),
       "release choices must lead with 'Latest release'")
vers <- unname(choices[choices != "latest"])
expect(identical(vers, "1.2.0"),
       "picker includes only registered AVAILABLE releases with a wheel")
expect(identical(names(choices)[2], "1.2.0 · AVAILABLE"),
       "registered release label reflects the deployable state")
expect(!any(grepl("unregistered|RETIRED|1.2.2", names(choices))),
       "unregistered, retired, and unbuilt artifacts are not selectable")
expect(identical(cops_agent_update_latest_for_channel(), "1.2.0"),
       "latest resolves from the exact release set shown in the picker")
expect(!any(grepl("channel|development", names(choices),
                  ignore.case = TRUE)),
       "release labels carry no channel text — one channel exists")

ui_html <- as.character(cops_agent_ui("agents"))
for (id in c("agents-upd_release", "agents-upd_mode",
             "agents-upd_preview",
             "agents-upd_go_ui")) {
  expect(grepl(id, ui_html, fixed = TRUE),
         paste("Updates workspace must render control", id))
}
for (id in c("agents-upd_channel", "agents-upd_override",
             "agents-upd_channel_note", "agents-upd_version",
             "agents-pol_channel")) {
  expect(!grepl(id, ui_html, fixed = TRUE),
         paste("retired channel control must NOT render:", id))
}

# The Policies machinery is gone — no standalone tab, no policy
# controls, no policy column.
for (id in c("agents-pol_asset_ui", "agents-pol_policy",
             "agents-pol_apply", "agents-fleet_policy")) {
  expect(!grepl(id, ui_html, fixed = TRUE),
         paste("no update-policy control renders:", id))
}
expect(!grepl('tabPanel\\(\\s*"Policies"', paste(deparse(cops_agent_ui), collapse = "")),
       "no Policies tab exists")
expect(!grepl("Update policy", ui_html, fixed = TRUE),
       "no Update policy panel renders")

# ---------------------------------------------------------------------------
# 12. PROFILE DIAGNOSTICS — detection evidence inside the identity card,
#     never a second classification.
# ---------------------------------------------------------------------------
mk_diag_asset <- function(over = list()) {
  base <- list(
    asset_id = "as-diag1", canonical_hostname = "diag01",
    os_hostname = "diag01", inventory_name = "diag01",
    profile = "gpu", lifecycle_state = "active",
    agent_id = "agent-diag1",
    profile_mode = "auto", detected_profile = "gpu",
    detector_schema = "4", profile_source = "auto_detection",
    profile_previous = "cpu",
    detection_json = jsonlite::toJSON(list(
      detected_profile = "gpu", confidence = "high",
      gpu = list(count = 2, models = "H100",
                 sources = c("sysfs_pci", "lspci_numeric", "nvidia_smi"),
                 probe_failed = FALSE, probe_failures = list(),
                 gpu_platform = TRUE, platform_model = "DGX H100",
                 pci_inventory_unavailable = FALSE),
      evidence = list(
        display_devices = list(
          list(vendor_name = "Matrox", class = "display_controller")),
        machine_mark = "compute-node"),
      operational_role = ""), auto_unbox = TRUE))
  for (k in names(over)) base[[k]] <- over[[k]]
  base
}
diag_html <- as.character(cops_agent_identity_card(mk_diag_asset()))
expect(grepl("PROFILE DIAGNOSTICS", diag_html, fixed = TRUE),
       "diagnostics group renders")
expect(grepl("Detector result", diag_html, fixed = TRUE),
       "detector result row renders")
expect(grepl("Detection confidence", diag_html, fixed = TRUE) &&
       grepl("cops-ds-pill good", diag_html, fixed = TRUE) &&
       grepl(">High<", diag_html),
       "high confidence renders a good pill")
expect(grepl("Profile policy", diag_html, fixed = TRUE) &&
       grepl("Auto", diag_html), "policy renders")
expect(grepl("Profile source", diag_html, fixed = TRUE) &&
       grepl("Auto-detected", diag_html, fixed = TRUE),
       "auto_detection labels as Auto-detected")
expect(grepl("Previous profile", diag_html, fixed = TRUE),
       "previous profile renders when different")
expect(grepl("Detector schema", diag_html, fixed = TRUE) &&
       !grepl("(stale)", diag_html, fixed = TRUE),
       "current schema has no stale marker")
expect(grepl("cops-diag-evidence", diag_html, fixed = TRUE) &&
       grepl("Evidence", diag_html, fixed = TRUE),
       "evidence renders as an expandable details block")
for (needle in c("sysfs PCI", "lspci -Dn", "nvidia-smi")) {
  expect(grepl(needle, diag_html, fixed = TRUE),
         paste("provider renders:", needle))
}
expect(grepl("Matrox", diag_html, fixed = TRUE) &&
       grepl("display-only", diag_html, fixed = TRUE),
       "display-only exclusion notes render")
expect(grepl("DGX H100", diag_html, fixed = TRUE),
       "GPU platform model renders")
expect(grepl("compute-node", diag_html, fixed = TRUE),
       "operational role falls back to the machine mark")
# Exactly ONE operator-facing Profile field — diagnostics never become a
# second classification column.
expect(length(gregexpr(">Profile<", diag_html, fixed = TRUE)[[1]]) == 1L,
       "exactly one operator-facing Profile row in the card")

# Stale schema marker.
stale_html <- as.character(cops_agent_identity_card(
  mk_diag_asset(list(detector_schema = "3"))))
expect(grepl("(stale)", stale_html, fixed = TRUE),
       "schema behind the current detector renders the stale marker")

# Medium/low confidence tiers.
med_json <- jsonlite::toJSON(list(
  detected_profile = "cpu", confidence = "medium", evidence = list()),
  auto_unbox = TRUE)
med_html <- as.character(cops_agent_identity_card(
  mk_diag_asset(list(detected_profile = "cpu", profile = "cpu",
                     detection_json = med_json))))
expect(grepl("cops-ds-pill warn", med_html, fixed = TRUE) &&
       grepl(">Medium<", med_html),
       "medium confidence renders a warn pill")

# Malformed JSON degrades to 'unavailable', never an error.
bad_html <- as.character(cops_agent_identity_card(
  mk_diag_asset(list(detection_json = "{not-json"))))
expect(grepl("unavailable", bad_html, fixed = TRUE),
       "malformed detection JSON renders 'unavailable'")
expect(is.null(cops_agent_detection_parse("")),
       "empty detection_json parses to NULL")
expect(!isTRUE(cops_agent_detection_parse("{bad")$ok),
       "malformed detection_json parses ok=FALSE")

# Previous profile equal to the current one is suppressed.
same_html <- as.character(cops_agent_identity_card(
  mk_diag_asset(list(profile_previous = "gpu"))))
expect(!grepl("Previous profile", same_html, fixed = TRUE),
       "identical previous profile is not rendered")

# Locked mode labels the operator pin.
lock_html <- as.character(cops_agent_identity_card(
  mk_diag_asset(list(profile_mode = "locked",
                     profile_source = "operator_lock"))))
expect(grepl("Operator lock", lock_html, fixed = TRUE),
       "operator_lock labels as Operator lock")

# Probe-failed flags render from the gpu block.
probe_json <- jsonlite::toJSON(list(
  detected_profile = "cpu", confidence = "low",
  gpu = list(count = 0, sources = list(), probe_failed = TRUE,
             probe_failures = c("nvidia_smi", "nvidia_proc")),
  evidence = list(gpu_probe_failed = TRUE)), auto_unbox = TRUE)
probe_html <- as.character(cops_agent_identity_card(
  mk_diag_asset(list(detected_profile = "cpu", profile = "cpu",
                     detection_json = probe_json))))
expect(grepl("PROBE FAILED", probe_html, fixed = TRUE),
       "probe-failed flag renders")

cat("agent UI tests: OK\n")
