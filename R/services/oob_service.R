# =============================================================================
# oob_service.R — CopsOobProvider: the explicit out-of-band control plane
# =============================================================================
#
# The OOB provider is an operator-triggered control plane for
# explicit OOB functions: power control, SOL, SEL list/clear.  BMC web
# console navigation is a vendor-neutral capability driven by verified BMC
# endpoint metadata — it never requires a BMC credential.  The VNC
# console is a separate capability: a REAL VNC session to the BMC endpoint
# through a native VNC client, enabled ONLY by explicit VNC configuration
# on the asset's bound credential profile — never inferred from vendor.
#
# The OOB CONTROL plane is operator-triggered only: power control, SOL, SEL
# clear.  Read-only BMC telemetry flows through the scheduled out-of-band
# collector (R/services/oob_collect_service.R) — a different authorization
# boundary, never this one.  No user action -> no control-plane call.
#
#   User action -> capability/authorization -> CopsOobProvider
#     -> CopsFreeIpmiAdapter -> IPMI 2.0 LAN -> BMC
#
# All OOB execution funnels through cops_oob_exec() -> cops_freeipmi_exec();
# nothing else in the codebase may spawn an IPMI process with a network
# interface, and no path may construct argv outside the adapter.

#' The OOB operation allowlist — every entry names a FreeIPMI capability in
#' COPS_FREEIPMI_OPS (R/services/freeipmi_service.R).  Anything not on this
#' list cannot be constructed — the allowlist IS the command surface, and the
#' adapter is the only place argv is built.  IPMI 2.0 LAN (driver LAN_2_0) is
#' the transport; IPMI 1.5 (driver LAN) is a documented compatibility
#' fallback selected by the binding's protocol field.
COPS_OOB_LANPLUS_OPS <- list(
  bmc.info       = "bmc_info",
  power.status   = "power_status",
  power.on       = "power_on",
  power.off      = "power_off",
  power.reset    = "power_reset",
  power.cycle    = "power_cycle",
  sel.list       = "sel",
  sel.elist      = "sel",
  sel.info       = "sel_info",
  sel.clear      = "sel_clear",
  sol.deactivate = "sol_deactivate"
)

#' Power ops that mutate state (require confirmation + a journaled Job).
COPS_OOB_POWER_MUTATIONS <- c("power.on", "power.off", "power.reset",
                              "power.cycle")

#' Whether the FreeIPMI OOB provider is enabled site-wide.
#' `oob_lanplus` in site.yml / COPS_OOB_LANPLUS env (key name retained
#' for config compatibility); default enabled — availability still
#' requires a verified BMC endpoint + credential ref + capability grant
#' per operation.
cops_oob_enabled <- function() {
  v <- tryCatch(cops_site()$oob_lanplus, error = function(e) NULL)
  v <- tolower(cops_or_dash(as.character(v)[1L] %||% "", "1"))
  !v %in% c("0", "false", "no", "off", "disabled")
}

# --- endpoint / credential resolution ---------------------------------------

#' Resolve the verified OOB endpoint for a node.  Route authority is explicit
#' relationships only: operator assignment (bmc_ip_assigned) -> the
#' operator-authored inventory address (bmc_ip_assigned / bmc_ip_mirror on
#' the inventory record, or a bare CSV bmc_ip column) -> exact-key operator
#' bmc_map over recorded names/aliases.  NO string transforms, no
#' drac-prefix guessing, no ssh_host, and NO executable discovery — the
#' agent-reported agent_bmc_ip, bare registry bmc_ip, and the frame's
#' coalesced effective bmc_ip are diagnostic metadata, never binding
#' authority.  `binding_source` records which authority produced the
#' selected address.  A resolver exception or a malformed conflict-check
#' result fails closed as binding_unavailable — resolution never falls
#' through to a different authority on a lookup failure.
cops_oob_endpoint <- function(node) {
  # Accept either a node name or the merged drawer record — the UI passes
  # the full record; normalize to the name for resolution.
  if (is.list(node)) node <- cops_or_dash(node$hostname, node$node)
  node <- tryCatch(cops_validate_node(node), error = function(e) NULL)
  if (is.null(node)) return(list(ok = FALSE, error_code = "invalid_node"))

  asset <- NULL
  if (exists("cops_resolve_asset", mode = "function")) {
    resolved <- tryCatch(cops_resolve_asset(node), error = function(e) e)
    if (inherits(resolved, "error")) {
      # A transient resolver failure must not fall through to the
      # inventory/map tiers and silently bind a different authority.
      return(list(ok = FALSE, error_code = "binding_unavailable",
              message = sprintf("asset resolver failed: %s",
                                conditionMessage(resolved))))
    }
    asset <- resolved$asset   # NULL = not found — resolution proceeds
  }

  # Route precedence — explicit relationships only, no executable
  # discovery: operator assignment (bmc_ip_assigned) -> operator-authored
  # inventory address -> exact-key operator bmc_map over the asset's
  # recorded names/aliases.  Bare registry bmc_ip, the agent-reported
  # agent_bmc_ip, and the frame's coalesced effective bmc_ip are
  # diagnostic metadata only — never binding authority.
  bmc_ip <- ""; binding_source <- ""
  assigned <- if (!is.null(asset))
    cops_registry_str(asset$bmc_ip_assigned) else NA_character_
  if (!is.na(assigned) && nzchar(assigned)) {
    # A nonempty assignment that cannot be used is an operator error —
    # fail loudly instead of silently re-targeting a different address.
    if (!cops_validate_bmc_ipv4(assigned)) {
      return(list(ok = FALSE, error_code = "bmc_binding_invalid",
              message = sprintf(paste0(
                "assigned BMC address '%s' is not a valid remote IPv4 ",
                "endpoint — fix or clear the assignment"), assigned)))
    }
    bmc_ip <- assigned; binding_source <- "assigned"
  }
  # Read-only inventory metadata: the lookup runs whenever the route is
  # still unresolved OR an asset exists — the row supplies a bmc_ip
  # candidate only in the former case, and the bmc_user fallback in both.
  # Assignment stays route authority; inventory can never override it.
  inv <- NULL
  if (!nzchar(bmc_ip) || !is.null(asset)) {
    inv <- tryCatch(cops_identity_inventory_lookup(node),
                    error = function(e) NULL)
  }
  if (!nzchar(bmc_ip)) {
    # Inventory tier — operator-AUTHORED addresses only.  The registry
    # frame projects an effective bmc_ip that coalesces assigned ->
    # agent report -> authored mirror, so a bare bmc_ip can be nothing
    # but an echo of the agent's own report: diagnostic metadata, never
    # route authority.  Authored columns (assignment, mirror) bind
    # directly; a bare bmc_ip binds only when the record carries no
    # provenance columns (CSV-shaped rows where bmc_ip IS the authored
    # field) or differs from the agent's report.
    cand <- ""
    if (!is.null(inv)) {
      authored <- c(cops_clean_scalar(inv$bmc_ip_assigned),
                    cops_clean_scalar(inv$bmc_ip_mirror))
      authored <- authored[nzchar(authored)]
      if (length(authored)) {
        cand <- authored[1L]
      } else {
        eff <- cops_clean_scalar(inv$bmc_ip)
        agent_hint <- cops_clean_scalar(inv$agent_bmc_ip)
        if (!"agent_bmc_ip" %in% names(inv) ||
            !nzchar(agent_hint) || !identical(eff, agent_hint))
          cand <- eff
      }
    }
    if (nzchar(cand) && cops_validate_bmc_ipv4(cand)) {
      bmc_ip <- cand; binding_source <- "inventory"
    }
  }
  if (!nzchar(bmc_ip)) {
    # Exact-key lookup over the asset's real names/aliases — an explicit
    # operator-maintained binding, not a derived name.  Distinct
    # configured addresses across aliases are ambiguous, never first-wins.
    keys <- tolower(tryCatch(cops_asset_name_candidates(node),
                             error = function(e) node))
    bmc_map <- tryCatch(cops_bmc_map_entries(), error = function(e) character(0))
    hits <- unique(unname(bmc_map[unique(keys[nzchar(keys)])]))
    hits <- hits[!is.na(hits) & nzchar(hits)]
    hits <- hits[vapply(hits, cops_validate_bmc_ipv4, logical(1))]
    if (length(hits) > 1L) {
      return(list(ok = FALSE, error_code = "bmc_binding_ambiguous",
              message = sprintf(paste0(
                "multiple distinct BMC addresses are configured for this ",
                "asset's names/aliases (%s) — resolve to one explicit binding"),
                paste(hits, collapse = ", "))))
    }
    if (length(hits) == 1L) {
      bmc_ip <- hits; binding_source <- "bmc_map"
    }
  }
  if (!nzchar(bmc_ip)) {
    return(list(ok = FALSE, error_code = "bmc_address_missing",
                    message = "no verified BMC address for this asset"))
  }

  # Shared fail-closed endpoint contract — web/VNC/SOL/power/SEL and the
  # collector all enforce the same remote-unicast-IPv4 boundary.  When the
  # adapter validator is not loaded the contract cannot be checked: fail
  # closed — never trust an unverified address.
  if (!exists("cops_freeipmi_validate_endpoint", mode = "function")) {
    return(list(ok = FALSE, error_code = "binding_unavailable",
            message = paste0(
              "remote endpoint validator is unavailable — refusing to ",
              "trust an unverified BMC endpoint")))
  }
  ep <- cops_freeipmi_validate_endpoint(list(bmc_ip = bmc_ip))
  if (!isTRUE(ep$ok)) {
    return(list(ok = FALSE,
            error_code = cops_or_dash(ep$reason_code, "bmc_binding_invalid"),
            message = cops_or_dash(ep$message,
              "BMC endpoint rejected by remote endpoint validation")))
  }

  # Cross-asset claim check — a selected address already claimed by
  # another asset is ambiguous, never silently bypassed.  Resolution
  # failures fail closed as binding_unavailable.
  asset_id <- cops_registry_str(asset$asset_id)
  if (!is.na(asset_id) && nzchar(asset_id) &&
      exists("cops_asset_bmc_conflicts", mode = "function")) {
    hits <- tryCatch(
      cops_asset_bmc_conflicts(bmc_ip, exclude_asset_id = asset_id),
      error = function(e) e)
    if (inherits(hits, "error")) {
      return(list(ok = FALSE, error_code = "binding_unavailable",
              message = sprintf("BMC binding conflict check failed: %s",
                                conditionMessage(hits))))
    }
    # Contract: NULL or an empty data.frame means the address is free; a
    # populated data.frame is a conflict.  Any other return is malformed —
    # the claim space is unverified, never silently clean.
    if (!is.null(hits) && !is.data.frame(hits)) {
      return(list(ok = FALSE, error_code = "binding_unavailable",
              message = sprintf(paste0(
                "BMC binding conflict check returned a malformed result ",
                "(%s) — failing closed"), class(hits)[1L])))
    }
    if (is.data.frame(hits) && nrow(hits)) {
      return(list(ok = FALSE, error_code = "bmc_binding_ambiguous",
              message = sprintf(
                "BMC %s is already claimed by %s (%s)", bmc_ip,
                paste(hits$hostname, collapse = ", "),
                paste(hits$via, collapse = ","))))
    }
  }

  # BMC user: inventory/registry metadata field, then the credential profile's
  # own username.  Never derived from the hostname.
  bmc_user <- cops_registry_str(asset$bmc_user)
  if (is.na(bmc_user) || !nzchar(bmc_user)) {
    bmc_user <- if (!is.null(inv)) cops_clean_scalar(inv$bmc_user) else ""
  }

  # Credential reference: the node_credentials map inside the root-only
  # creds file, keyed by any of the asset's real names/aliases.
  cred <- cops_oob_credential_lookup(node)
  if (isTRUE(cred$ok) && !nzchar(bmc_user)) bmc_user <- cred$username

  list(ok = TRUE, asset_id = cops_registry_str(asset$asset_id),
       hostname = cops_registry_str(asset$inventory_name) %||% node,
       bmc_ip = bmc_ip, bmc_user = bmc_user,
       binding_source = binding_source,
       cred = cred)
}

#' Look up the BMC credential profile for a node inside the root-only creds
#' file.  Returns the secret in memory only — it is never written to Jobs,
#' logs, audit, the API, or the browser.
cops_oob_credential_lookup <- function(node, creds_path = NULL) {
  if (is.list(node)) node <- cops_or_dash(node$hostname, node$node)
  if (is.null(creds_path)) {
    creds_path <- tryCatch(cops_site()$bmc_creds_file, error = function(e) "")
    if (!nzchar(cops_or_dash(creds_path, ""))) {
      creds_path <- Sys.getenv("COPS_BMC_CREDS_FILE",
                               Sys.getenv("COPS_BMC_CREDS",
                                          "/etc/cops-hpc/bmc_creds.json"))
    }
  }
  if (!file.exists(creds_path)) {
    return(list(ok = FALSE, error_code = "credential_missing",
                message = "no OOB credential store is configured"))
  }
  cfg <- tryCatch(jsonlite::fromJSON(creds_path, simplifyVector = FALSE),
                  error = function(e) NULL)
  if (is.null(cfg)) {
    return(list(ok = FALSE, error_code = "credential_missing",
                message = "OOB credential store is unreadable"))
  }
  keys <- tryCatch(cops_asset_name_candidates(node),
                   error = function(e) node)
  keys <- unique(c(keys, tolower(keys)))
  want <- NULL
  ncreds <- cfg$node_credentials %||% list()
  for (k in keys) {
    v <- ncreds[[k]]
    if (is.list(v)) {
      # Agent-provisioned per-node account — a direct credential record;
      # a record without a usable secret binds but fails at pass below.
      want <- v; break
    }
    if (!is.null(v) && nzchar(as.character(v))) {
      want <- as.character(v); break
    }
  }
  # Profile id -> {username,password}; direct records carry their own.
  prof <- NULL
  if (is.character(want)) {
    for (p in cfg$profiles %||% list()) {
      if (identical(as.character(p$id %||% ""), want)) { prof <- p; break }
    }
  } else if (is.list(want)) {
    prof <- want
    if (!nzchar(as.character(prof$password %||% "")) &&
        nzchar(sup <- as.character(prof$superseded_profile %||% "")[1L])) {
      # Unusable provisioned record — fall back to the preserved legacy
      # binding instead of going credential_missing.
      for (p in cfg$profiles %||% list()) {
        if (identical(as.character(p$id %||% ""), sup)) {
          prof <- p; want <- sup; break
        }
      }
    }
  }
  user <- as.character(prof$username %||% cfg$username %||% "")
  pass <- as.character(prof$password %||% cfg$password %||% "")
  if (!nzchar(pass)) {
    return(list(ok = FALSE, error_code = "credential_missing",
                message = "no OOB credential profile is bound to this asset"))
  }
  if (!grepl("^[A-Za-z0-9._ -]{1,32}$", user)) {
    return(list(ok = FALSE, error_code = "credential_missing",
                message = "OOB credential username is not a safe BMC account name"))
  }
  label <- if (is.list(want)) "agent_provisioned"
    else cops_or_dash(want, "default")
  list(ok = TRUE, username = user, password = pass,
       profile = label)
}

# --- the single execution boundary ------------------------------------------

#' Normalize a FreeIPMI failure into a stable OOB error code.  Kept for
#' result-shape compatibility — the canonical classification now lives in
#' cops_freeipmi_classify(); this wrapper maps the adapter's normalized
#' taxonomy onto the historical OOB vocabulary for legacy consumers.
cops_oob_classify_error <- function(rc, text) {
  err <- tolower(paste(text, collapse = " "))
  if (grepl("already active|payload already|session already|in use", err)) {
    return("sol_already_active")
  }
  cops_freeipmi_classify(rc, err)
}

#' Run ONE allowlisted out-of-band operation through the FreeIPMI adapter.
#' This is the only place the control plane reaches a BMC; the actual argv
#' and credential-conf construction lives in cops_freeipmi_exec().
#'
#' Transport: remote IPMI 2.0 LAN (driver LAN_2_0) against the binding's
#' explicit BMC endpoint — never localhost, never an in-band driver, never
#' auto-probe.  Credentials travel in a per-execution 0600 freeipmi.conf —
#' never on argv, never in env, never in logs.
#'
#' `runner` (injectable for tests) takes the adapter signature
#' (tool, argv, timeout) -> list(rc=, out=, err=).
cops_oob_exec <- function(ep, op, timeout = 20, runner = NULL) {
  freeipmi_op <- COPS_OOB_LANPLUS_OPS[[op]]
  if (is.null(freeipmi_op)) {
    return(list(ok = FALSE, error_code = "unsupported_capability",
                message = sprintf("operation %s is not on the OOB allowlist", op),
                stdout = "", stderr = ""))
  }
  if (!isTRUE(ep$ok) || is.null(ep$cred) || !isTRUE(ep$cred$ok)) {
    code <- ep$cred$error_code %||% ep$error_code %||% "credential_missing"
    return(list(ok = FALSE, error_code = code,
                message = ep$cred$message %||% ep$message %||% "no OOB credential",
                stdout = "", stderr = ""))
  }
  if (!nzchar(cops_or_dash(ep$bmc_user, "")) &&
      !nzchar(cops_or_dash(ep$cred$username, ""))) {
    return(list(ok = FALSE, error_code = "credential_missing",
                message = "no BMC username is bound to this asset",
                stdout = "", stderr = ""))
  }
  # Assemble the canonical binding — protocol/cipher/privilege/port policy
  # may be overridden per-asset in the node_credentials entry.
  binding <- list(
    hostname = cops_or_dash(ep$hostname, ""),
    asset_id = cops_or_dash(ep$asset_id, ""),
    bmc_ip   = ep$bmc_ip,
    bmc_port = 623L,
    protocol = "ipmi20",
    enabled  = TRUE)
  ov <- list()
  if (exists(".cops_bmc_binding_overrides", mode = "function")) {
    ov <- tryCatch(.cops_bmc_binding_overrides(binding$hostname),
                   error = function(e) list())
    for (f in names(ov)) binding[[f]] <- ov[[f]]
  }
  # Control ops need at least operator privilege on the BMC account; the
  # adapter enforces the floor — an explicit user-level profile is refused,
  # never silently escalated.
  spec <- COPS_FREEIPMI_OPS[[freeipmi_op]]
  binding$privilege <- if (isTRUE(spec$control)) "operator" else "user"
  if (nzchar(cops_or_dash(ov$privilege, ""))) binding$privilege <- ov$privilege
  cred <- ep$cred
  if (!nzchar(cops_or_dash(cred$username, ""))) {
    cred$username <- ep$bmc_user
  }
  res <- cops_freeipmi_exec(binding, cred, freeipmi_op,
                            timeout = timeout, runner = runner)
  # Automatic protocol fallback: a binding at the default ipmi20 policy
  # that fails with a protocol/transport-class error retries once over
  # the documented ipmi15 (LAN) compatibility path — BMCs that never
  # implemented LAN_2_0 present exactly as ipmi20 timeouts/protocol
  # errors.  Authentication and privilege failures never fall back: the
  # credential verdict does not change with the wire protocol, and
  # retrying would hammer the account against lockout policy.  An
  # explicit per-asset protocol override is honoured as-is — fallback
  # only engages from the default.
  .cops_oob_fallback_codes <- c("ipmi_2_0_unavailable", "protocol_error",
                                "unsupported_cipher_suite", "connection_timeout")
  if (!isTRUE(res$ok) && identical(binding$protocol, "ipmi20") &&
      !is.null(res$error_code) && res$error_code %in% .cops_oob_fallback_codes) {
    binding15 <- binding
    binding15$protocol <- "ipmi15"
    res15 <- cops_freeipmi_exec(binding15, cred, freeipmi_op,
                                timeout = timeout, runner = runner)
    if (isTRUE(res15$ok)) {
      res <- res15
      res$protocol_used <- "ipmi15"
      res$fallback <- "ipmi20->ipmi15"
    }
  }
  ep$cred$password <- NULL   # minimize secret lifetime in R memory
  if (!isTRUE(res$ok)) {
    return(list(ok = FALSE, error_code = res$error_code,
                message = res$message, stdout = "", stderr = res$stderr))
  }
  # Normalize stdout to the historical contract where consumers parse it:
  #   power.status -> "Chassis Power is on|off"
  #   sel.list/elist -> "record_id | timestamp | sensor | event" lines
  stdout <- res$stdout
  sel <- NULL
  if (identical(freeipmi_op, "power_status")) {
    p <- cops_freeipmi_parse_power_status(stdout, binding$bmc_ip)
    stdout <- sprintf("Chassis Power is %s", p$power)
  } else if (identical(freeipmi_op, "sel")) {
    sel <- cops_freeipmi_parse_sel(stdout)
    if (length(sel$events)) stdout <- sel$raw
  }
  list(ok = TRUE, stdout = stdout, stderr = res$stderr,
       error_code = "", duration_ms = res$duration_ms %||% 0, sel = sel)
}

# --- capability model --------------------------------------------------------

#' Explicit OOB capabilities for a node+actor.  Vendor-neutral model —
#' no capability is gated on Dell/iDRAC identification:
#'
#'   browser navigation (bmc.web.open)
#'       = verified BMC endpoint + permission
#'
#'   VNC console (bmc.vnc.open)
#'       = verified BMC endpoint + permission + explicit VNC configuration
#'         on the bound credential profile (enabled + port + password)
#'         + a native VNC client on this host — a BMC IP or vendor alone
#'         never claims VNC
#'
#'   FreeIPMI functions (power.*, sel.*, sol.open)
#'       = verified BMC endpoint + bound credential + permission
#'
#' Browser navigation never requires the BMC credential.  Every
#' declared capability reports its own availability reason in
#' `caps_detail` so the UI can show a disabled control with an
#' explanation instead of hiding the feature.
cops_oob_capabilities <- function(node, actor = NULL) {
  if (!cops_oob_enabled()) return(NULL)
  ep <- cops_oob_endpoint(node)
  agent_state <- "unknown"
  if (exists("cops_agent_for_node", mode = "function")) {
    det <- tryCatch(cops_agent_for_node(
      if (is.list(node)) cops_or_dash(node$hostname, node$node) else node),
      error = function(e) NULL)
    if (!is.null(det$asset)) {
      agent_state <- tryCatch(cops_agent_status_label(det$asset),
                              error = function(e) "unknown")
    }
  }
  vendor <- cops_oob_vendor(node)
  vnc <- cops_oob_vnc_config(node, ep)
  has_cred <- isTRUE(ep$ok) && isTRUE(ep$cred$ok)
  permitted <- function(perms) {
    is.null(actor) ||
      all(vapply(perms, function(perm) isTRUE(tryCatch(
        cops_is_permitted(actor, COPS_PERMISSIONS[[perm]]),
        error = function(e) FALSE)), logical(1)))
  }

  # Per-capability availability reason codes:
  #   ""                    available
  #   endpoint_missing      no verified BMC address
  #   credential_missing    no bound OOB credential profile
  #   vnc_not_configured    bound profile carries no VNC block
  #   vnc_disabled          VNC explicitly disabled in the profile
  #   vnc_port_missing      VNC enabled but no port configured
  #   vnc_password_missing  VNC enabled but no VNC secret stored
  #   vnc_client_missing    no native VNC client on the management host
  #   provider_missing      embedded console runtime not installed
  #   permission_denied     actor lacks the permission
  cap_state <- function(cap, perm, needs_vnc = FALSE, needs_cred = TRUE) {
    if (!permitted(perm))
      return(list(name = cap, available = FALSE, reason = "permission_denied"))
    if (!isTRUE(ep$ok))
      return(list(name = cap, available = FALSE, reason = "endpoint_missing"))
    if (needs_vnc && !isTRUE(vnc$available))
      return(list(name = cap, available = FALSE,
                  reason = cops_or_dash(vnc$reason, "vnc_not_configured")))
    if (needs_cred && !has_cred)
      return(list(name = cap, available = FALSE, reason = "credential_missing"))
    list(name = cap, available = TRUE, reason = "")
  }

  # The console capabilities also require console.open: OPEN BMC / VNC
  # CONSOLE launch embedded noVNC sessions, which carry the console-grant
  # permission on top of the OOB surface grant.
  detail <- list(
    cap_state("bmc.web.open",  c("bmc.web.open", "console.open"),
              needs_cred = FALSE),
    cap_state("bmc.vnc.open",  c("bmc.vnc.open", "console.open"),
              needs_vnc = TRUE, needs_cred = FALSE),
    cap_state("power.status",  "oob.power.status"),
    cap_state("power.on",      "oob.power.on"),
    cap_state("power.off",     "oob.power.off"),
    cap_state("power.reset",   "oob.power.reset"),
    cap_state("power.cycle",   "oob.power.cycle"),
    cap_state("sel.list",      "oob.sel.read"),
    cap_state("sel.clear",     "oob.sel.clear"),
    cap_state("sol.open",      c("oob.sol.open", "console.open"))
  )
  names(detail) <- vapply(detail, `[[`, "", "name")
  caps <- names(detail)[vapply(detail, function(d) isTRUE(d$available), logical(1))]

  list(provider = "freeipmi",
       available = isTRUE(ep$ok),
       agent = agent_state,
       bmc = if (isTRUE(ep$ok)) ep$bmc_ip else "",
       bmc_user = if (isTRUE(ep$ok)) ep$bmc_user else "",
       cred_profile = if (has_cred) ep$cred$profile else "",
       cred = list(ok = has_cred,
                   error_code = if (has_cred) "" else
                     cops_or_dash(ep$cred$error_code, "credential_missing")),
       vendor = vendor$vendor, bmc_product = vendor$product,
       vnc = vnc,
       dell = identical(vendor$vendor, "dell"),
       caps = caps, caps_detail = detail,
       error_code = if (isTRUE(ep$ok))
         (if (has_cred) "" else "credential_missing") else ep$error_code)
}

#' Vendor/product detection — enhances behavior and display, never decides
#' whether the generic BMC surface exists.  Returns vendor id
#' (dell|hpe|lenovo|supermicro|generic|unknown) and a product label.
cops_oob_vendor <- function(node) {
  cands <- character(0)
  if (is.list(node)) {
    cands <- c(node$manufacturer, node$system$manufacturer,
               node$hardware$manufacturer, node$bmc$manufacturer,
               node$system$product_name)
  }
  name <- if (is.list(node)) cops_or_dash(node$hostname, node$node) else node
  if (exists("cops_resolve_asset", mode = "function")) {
    a <- tryCatch(cops_resolve_asset(name, error = function(e) NULL)$asset,
                  error = function(e) NULL)
    if (!is.null(a)) {
      cands <- c(cands, a$manufacturer, a$vendor, a$product_name,
                 a$bmc_vendor)
    }
  }
  if (exists("cops_identity_inventory_lookup", mode = "function")) {
    inv <- tryCatch(cops_identity_inventory_lookup(name),
                    error = function(e) NULL)
    if (!is.null(inv)) {
      cands <- c(cands, inv$manufacturer, inv$bmc_vendor, inv$bmc_check)
    }
  }
  raw <- as.character(unlist(cands))
  txt <- tolower(paste(raw, collapse = " "))
  product <- raw[nzchar(raw)][1L] %||% ""
  vendor <- if (grepl("dell|idrac|drac", txt)) "dell"
    else if (grepl("hpe|hewlett|ilo", txt)) "hpe"
    else if (grepl("lenovo|xcc|thinksystem", txt)) "lenovo"
    else if (grepl("supermicro|super micro", txt)) "supermicro"
    else if (nzchar(trimws(txt))) "generic"
    else "unknown"
  list(vendor = vendor, product = product)
}


# --- VncConsoleProvider model ------------------------------------------------
#
# The VNC console is a REAL VNC session to the BMC endpoint — a native VNC
# client (vncviewer/TigerVNC) on the management host renders the remote
# framebuffer on a dedicated Xvfb display, and the existing
# x11vnc/websockify/noVNC pipeline carries that display to the operator's
# browser.  It is NOT "open the BMC web UI and click Virtual Console" —
# that workflow already exists as the bmc_web console and is never
# duplicated behind the VNC button.
#
# VNC is enabled ONLY by explicit configuration on the asset's bound BMC
# credential profile: vnc.enabled + vnc.port + vnc.password.  A verified
# BMC address, a detected vendor, or an available BMC web UI NEVER imply
# VNC support — unconfigured assets report vnc_not_configured.
#
#   VncConsoleProvider.start = cops_console_start_vnc() in R/zz_console.R
#   VncConsoleProvider.stop  = cops_console_stop() shared session cleanup

#' Whether the embedded-console runtime (Xvfb + Chromium + x11vnc) exists on
#' this management host.  Injectable for tests.
cops_bmc_console_runtime_available <- function(which_fn = NULL) {
  if (is.null(which_fn)) {
    which_fn <- function(bin) {
      isTRUE(tryCatch(
        nzchar(system2("sh", c("-c", sprintf("command -v %s", shQuote(bin))),
                       stdout = TRUE, stderr = FALSE, wait = TRUE)[1L]),
        error = function(e) FALSE))
    }
  }
  all(vapply(c("Xvfb", "x11vnc"), which_fn, logical(1))) &&
    any(vapply(c("chromium-browser", "chromium", "google-chrome"),
               which_fn, logical(1)))
}

#' Whether a supported native VNC client exists on this management host.
#' TigerVNC's vncviewer is the supported client.  Injectable for tests.
cops_vnc_client_available <- function(which_fn = NULL) {
  if (is.null(which_fn)) {
    which_fn <- function(bin) {
      isTRUE(tryCatch(
        nzchar(system2("sh", c("-c", sprintf("command -v %s", shQuote(bin))),
                       stdout = TRUE, stderr = FALSE, wait = TRUE)[1L]),
        error = function(e) FALSE))
    }
  }
  any(vapply(c("vncviewer", "vncviewer64"), which_fn, logical(1)))
}

#' Whether the Xvfb + x11vnc export pipeline exists on this host (the VNC
#' client is checked separately).  Injectable for tests.
cops_vnc_pipeline_available <- function(which_fn = NULL) {
  if (is.null(which_fn)) {
    which_fn <- function(bin) {
      isTRUE(tryCatch(
        nzchar(system2("sh", c("-c", sprintf("command -v %s", shQuote(bin))),
                       stdout = TRUE, stderr = FALSE, wait = TRUE)[1L]),
        error = function(e) FALSE))
    }
  }
  all(vapply(c("Xvfb", "x11vnc"), which_fn, logical(1)))
}

#' Resolve the VNC console configuration for a node from its bound BMC
#' credential profile.  Returns the VNC secret in memory only — it is never
#' written to Jobs, logs, audit, the API, or the browser.  Distinct from
#' the BMC credential: `password` here is the VNC password, not the
#' BMC/IPMI account password.
cops_oob_vnc_lookup <- function(node, creds_path = NULL) {
  if (is.list(node)) node <- cops_or_dash(node$hostname, node$node)
  if (is.null(creds_path)) {
    creds_path <- tryCatch(cops_site()$bmc_creds_file, error = function(e) "")
    if (!nzchar(cops_or_dash(creds_path, ""))) {
      creds_path <- Sys.getenv("COPS_BMC_CREDS_FILE",
                               Sys.getenv("COPS_BMC_CREDS",
                                          "/etc/cops-hpc/bmc_creds.json"))
    }
  }
  if (!file.exists(creds_path)) {
    return(list(ok = FALSE, error_code = "vnc_not_configured",
                message = "no OOB credential store is configured"))
  }
  cfg <- tryCatch(jsonlite::fromJSON(creds_path, simplifyVector = FALSE),
                  error = function(e) NULL)
  if (is.null(cfg)) {
    return(list(ok = FALSE, error_code = "vnc_not_configured",
                message = "OOB credential store is unreadable"))
  }
  keys <- tryCatch(cops_asset_name_candidates(node),
                   error = function(e) node)
  keys <- unique(c(keys, tolower(keys)))
  want <- NULL
  ncreds <- cfg$node_credentials %||% list()
  for (k in keys) {
    v <- ncreds[[k]]
    if (is.list(v)) { want <- v; break }
    if (!is.null(v) && nzchar(as.character(v))) {
      want <- as.character(v); break
    }
  }
  if (is.null(want)) {
    return(list(ok = FALSE, error_code = "credential_missing",
                profile = "",
                message = "no BMC credential record is bound to this asset"))
  }
  prof <- NULL
  if (is.character(want)) {
    for (p in cfg$profiles %||% list()) {
      if (identical(as.character(p$id %||% ""), want)) { prof <- p; break }
    }
  } else {
    prof <- want
  }
  vnc <- prof$vnc %||% cfg$vnc %||% NULL
  if (is.null(prof) || !is.list(vnc)) {
    return(list(ok = FALSE, error_code = "vnc_not_configured",
                profile = if (is.list(want)) "agent_provisioned"
                  else cops_or_dash(want, ""),
                message = "no VNC configuration on the bound credential record"))
  }
  port <- suppressWarnings(as.integer(as.character(vnc$port %||% "")[1L]))
  if (is.na(port) || port < 1L || port > 65535L) port <- NULL
  vlabel <- if (is.list(want)) "agent_provisioned"
    else cops_or_dash(want, "default")
  list(ok = TRUE, enabled = isTRUE(vnc$enabled), port = port,
       password = as.character(vnc$password %||% ""),
       password_configured = nzchar(as.character(vnc$password %||% "")),
       # Agent-provisioned records carry the in-band outcome reason
       # (e.g. racadm_missing / bmc_vnc_unsupported) on a disabled block.
       provision_reason = cops_or_dash(vnc$reason, ""),
       profile = vlabel)
}

#' VncConsoleProvider.capabilities — the VNC availability descriptor for an
#' asset.  available is TRUE only when the bound profile explicitly enables
#' VNC with a port AND a password AND a native VNC client exists on this
#' host.  `reason` names the exact missing prerequisite; the UI renders it
#' instead of hiding the control.
cops_oob_vnc_config <- function(node, ep = NULL,
                                runtime_ok = NULL, client_ok = NULL) {
  if (is.null(ep)) ep <- tryCatch(cops_oob_endpoint(node),
                                  error = function(e) NULL)
  base <- list(available = FALSE, provider = "vnc", enabled = FALSE,
               port = NULL, password_configured = FALSE,
               endpoint = "", reason = "endpoint_missing",
               note = "No verified BMC endpoint for this asset")
  if (is.null(ep) || !isTRUE(ep$ok)) return(base)

  vnc <- cops_oob_vnc_lookup(node)
  if (!isTRUE(vnc$ok)) {
    return(utils::modifyList(base, list(
      enabled = FALSE, reason = cops_or_dash(vnc$error_code, "vnc_not_configured"),
      note = cops_or_dash(vnc$message,
                          "no VNC configuration on the bound credential profile"))))
  }
  port <- suppressWarnings(as.integer(cops_or_dash(vnc$port, "")))
  ep_label <- if (!is.na(port) && nzchar(ep$bmc_ip))
    sprintf("%s:%d", ep$bmc_ip, port) else ""
  desc <- list(provider = "vnc", enabled = isTRUE(vnc$enabled),
               port = if (is.na(port)) NULL else port,
               password_configured = isTRUE(vnc$password_configured),
               endpoint = ep_label, profile = cops_or_dash(vnc$profile, ""))
  if (!isTRUE(vnc$enabled)) {
    preason <- cops_or_dash(vnc$provision_reason, "")
    return(c(list(available = FALSE, reason = "vnc_disabled",
                  note = if (nzchar(preason))
                    sprintf("VNC not provisioned (%s)", preason)
                  else "VNC is disabled in the bound credential profile"),
             desc))
  }
  if (is.null(vnc$port)) {
    return(c(list(available = FALSE, reason = "vnc_port_missing",
                  note = "VNC is enabled but no VNC port is configured"),
             desc))
  }
  if (!isTRUE(vnc$password_configured)) {
    return(c(list(available = FALSE, reason = "vnc_password_missing",
                  note = "VNC is enabled but no VNC password is stored"),
             desc))
  }
  if (is.null(client_ok)) {
    client_ok <- tryCatch(cops_vnc_client_available(), error = function(e) FALSE)
  }
  if (!isTRUE(client_ok)) {
    return(c(list(available = FALSE, reason = "vnc_client_missing",
                  note = "No native VNC client (vncviewer) is installed on this host"),
             desc))
  }
  if (is.null(runtime_ok)) {
    runtime_ok <- tryCatch(cops_vnc_pipeline_available(),
                           error = function(e) FALSE)
  }
  if (!isTRUE(runtime_ok)) {
    return(c(list(available = FALSE, reason = "provider_missing",
                  note = "Embedded console runtime (Xvfb/x11vnc) is not installed on this host"),
             desc))
  }
  c(list(available = TRUE, reason = "",
         note = "Real VNC console through the native VNC client"), desc)
}

#' VncConsoleProvider.diagnostics — VNC resolution detail for admins.
#' Metadata only; no host contact, never the secret.
cops_oob_vnc_diagnostics <- function(node, ep = NULL) {
  if (is.null(ep)) ep <- tryCatch(cops_oob_endpoint(node),
                                  error = function(e) NULL)
  cfg <- cops_oob_vnc_config(node, ep)
  list(vendor = cops_oob_vendor(node)$vendor,
       provider = "vnc",
       available = isTRUE(cfg$available),
       enabled = isTRUE(cfg$enabled),
       port = cfg$port,
       endpoint = cops_or_dash(cfg$endpoint, ""),
       password_configured = isTRUE(cfg$password_configured),
       reason = cops_or_dash(cfg$reason, ""),
       note = cops_or_dash(cfg$note, ""))
}

#' DEPRECATED compatibility shim — the BmcKvmProvider model is retired.
#' Old callers get the VNC descriptor: `supported` maps to VNC availability
#' so a legacy "kvm" request works ONLY when an explicit VNC profile is
#' configured, and reports vnc_not_configured otherwise.  Never maps to
#' bmc_web.
cops_bmc_kvm_provider <- function(node, ep = NULL, runtime_ok = NULL) {
  cfg <- cops_oob_vnc_config(node, ep, runtime_ok = runtime_ok)
  list(supported = isTRUE(cfg$available), provider = "vnc",
       mode = "native_vnc",
       launcher = if (isTRUE(cfg$available)) "vnc_client" else NULL,
       reason = cops_or_dash(cfg$reason, "vnc_not_configured"),
       note = cops_or_dash(cfg$note, "VNC not configured"))
}

#' DEPRECATED compatibility shim — dispatch a legacy KVM start through the
#' VNC launcher (never the BMC Web launcher).
cops_bmc_kvm_provider_start <- function(prov, node, ep, session_id) {
  if (!exists("cops_console_start_vnc", mode = "function")) {
    stop("VNC console unavailable: vnc launcher not loaded")
  }
  cops_console_start_vnc(node, session_id)
}

#' DEPRECATED compatibility alias — generic name is cops_oob_vnc_diagnostics().
cops_bmc_kvm_diagnostics <- function(node, ep = NULL) {
  cops_oob_vnc_diagnostics(node, ep)
}

# --- service operations ------------------------------------------------------

#' Node name for audit/messages whether the caller passed a string or a
#' merged record.
cops_oob_node_name <- function(node) {
  if (is.list(node)) return(cops_or_dash(node$hostname, node$node))
  cops_or_dash(node, "")
}

#' Journal one consequential OOB action into the Jobs store.  The command
#' field records the allowlisted operation name — never argv, never secrets.
#' Consequential mutations must journal BEFORE dispatch (the durable record
#' is the audit trail); when the journal is unavailable the operation must
#' not proceed, so `must_write = TRUE` uses the gated writer.
cops_oob_journal <- function(type, node, op, actor, status, message,
                             request_id = "", job_id = NULL,
                             must_write = FALSE) {
  id <- if (nzchar(cops_or_dash(job_id, ""))) job_id else {
    rid <- sub("\\.", "", cops_or_dash(request_id, ""))
    if (nzchar(rid)) sprintf("oob-%s-%s", op, rid) else
      sprintf("oob-%s-%s", op,
              format(Sys.time(), "%Y%m%d%H%M%OS3", tz = "UTC"))
  }
  job <- list(
    id = id, job_id = id, type = type, target = node,
    command = sprintf("freeipmi %s %s",
                      cops_or_dash(COPS_FREEIPMI_OPS[[
                        cops_or_dash(COPS_OOB_LANPLUS_OPS[[op]], "")]]$tool,
                        "?"), op),
    actor = actor, requested_by = actor, request_id = request_id,
    status = status, state = status, progress = if (status %in% "done") 1 else 0,
    message = message, created_at = Sys.time(), started_at = Sys.time(),
    updated_at = Sys.time(),
    finished_at = if (status %in% c("done", "failed")) Sys.time() else NULL)
  writer <- if (isTRUE(must_write) &&
                  exists("cops_job_journal_must_write", mode = "function"))
    cops_job_journal_must_write else cops_job_journal_write
  tryCatch(writer(job), error = function(e)
    if (isTRUE(must_write)) stop(e) else NULL)
  invisible(id)
}

#' Audit record for an OOB action — user, asset, BMC identity, action,
#' request id, timestamp, result.  Never the credential.
cops_oob_audit <- function(actor, node, op, result, ep = NULL, detail = "") {
  tryCatch(
    cops_audit_log(sprintf("oob_%s", sub("\\.", "_", op)),
                   target = cops_or_dash(node, ""),
                   result = result,
                   reason = sprintf("bmc=%s op=%s",
                                    cops_or_dash(ep$bmc_ip, ""), op),
                   actor = actor, email = FALSE),
    error = function(e) NULL)
}

#' Chassis power through the FreeIPMI provider.  `action` is one of
#' status/on/off/reset/cycle.  Mutations additionally require the caller to
#' have passed the staged confirmation (handled by the UI/service boundary)
#' and carry the matching oob:power:<action> capability.
cops_oob_power <- function(node, action, actor = "", request_id = "",
                          runner = NULL) {
  op <- paste0("power.", action)
  if (!op %in% names(COPS_OOB_LANPLUS_OPS)) {
    return(cops_error("invalid_request",
                      sprintf("unknown OOB power action: %s", action)))
  }
  perm <- COPS_PERMISSIONS[[paste0("oob.", op)]]
  if (is.null(perm) ||
      !isTRUE(tryCatch(cops_is_permitted(actor, perm),
                     error = function(e) FALSE))) {
    cops_oob_audit(actor, node, op, "denied")
    return(cops_error("permission_denied",
                      sprintf("Permission denied: %s", perm)))
  }
  ep <- cops_oob_endpoint(node)
  if (!isTRUE(ep$ok)) {
    cops_oob_audit(actor, node, op, "denied", ep, ep$error_code)
    return(cops_error(ep$error_code, ep$message))
  }
  jid <- NULL
  if (op %in% COPS_OOB_POWER_MUTATIONS) {
    # Journal intent BEFORE dispatch — a failed journal aborts the action.
    jid <- tryCatch(
      cops_oob_journal("oob.power", node, op, actor, "running",
                       "FreeIPMI power action dispatched", request_id,
                       must_write = TRUE),
      error = function(e) {
        cops_oob_audit(actor, node, op, "denied", ep,
                       "journal write failed")
        NULL
      })
    if (is.null(jid)) {
      return(cops_error("journal_unavailable",
                        "Jobs journal unavailable — OOB power action aborted"))
    }
  }
  res <- cops_oob_exec(ep, op, runner = runner)
  if (op %in% COPS_OOB_POWER_MUTATIONS) {
    cops_oob_journal("oob.power", node, op, actor,
                     if (isTRUE(res$ok)) "done" else "failed",
                     cops_or_dash(res$message,
                                  sprintf("power %s ok", action)),
                     request_id, job_id = jid)
  }
  cops_oob_audit(actor, node, op, if (isTRUE(res$ok)) "ok" else "error",
                 ep, res$message)
  if (!isTRUE(res$ok)) {
    return(cops_error(res$error_code, res$message))
  }
  state <- ""
  if (identical(op, "power.status")) {
    state <- cops_ipmi_power_state(res$stdout)
  }
  list(ok = TRUE, data = list(raw = res$stdout, state = state,
                              provider = "freeipmi", bmc = ep$bmc_ip,
                              asset_id = ep$asset_id, request_id = request_id))
}

#' Guarded OOB power dispatch — what the collector/API command path calls.
#' Re-runs the maintenance interlock with the OOB transport substitution
#' inside the execution process, so a CLI or API invocation cannot skip the
#' drain/zero-jobs/fresh-evidence checks the UI staged.  Returns the legacy
#' collector result shape (ok/output/state/exit_code) so the existing
#' async polling and confirmation flow works unchanged.
cops_oob_power_guarded <- function(node, cmd, actor = "", request_id = "",
                                   runner = NULL) {
  node <- tryCatch(cops_validate_node(node), error = function(e) NULL)
  if (is.null(node)) {
    return(list(ok = FALSE, command = paste("oob power", cmd),
                output = "Invalid node name", state = "", exit_code = -1L))
  }
  if (identical(cmd, "stat") || identical(cmd, "status")) {
    res <- cops_oob_power(node, "status", actor = actor, runner = runner)
    if (!isTRUE(res$ok)) {
      return(list(ok = FALSE, command = paste("oob power stat", node),
                  output = cops_or_dash(res$error$message,
                                        "OOB power status failed"),
                  state = cops_or_dash(res$error$status, ""), exit_code = -1L))
    }
    return(list(ok = TRUE, command = paste("oob power stat", node),
                output = cops_or_dash(res$data$raw, ""),
                state = cops_or_dash(res$data$state, ""), exit_code = 0L))
  }
  decision <- cops_power_live_decision(node, oob = TRUE)
  if (!isTRUE(decision$allowed)) {
    return(list(ok = FALSE, command = paste("oob power", cmd, node),
                output = decision$message,
                state = cops_or_dash(decision$reason, ""), exit_code = -1L))
  }
  res <- cops_oob_power(decision$node, cmd, actor = actor,
                        request_id = request_id, runner = runner)
  if (!isTRUE(res$ok)) {
    return(list(ok = FALSE, command = paste("oob power", cmd, decision$node),
                output = cops_or_dash(res$error$message,
                                      "OOB power action failed"),
                state = cops_or_dash(res$error$status, ""), exit_code = -1L))
  }
  list(ok = TRUE, command = paste("oob power", cmd, decision$node),
       output = sprintf("OOB (FreeIPMI) power %s dispatched to %s",
                        cmd, res$data$bmc),
       state = cops_or_dash(res$data$state, ""), exit_code = 0L)
}

#' Read the BMC SEL over FreeIPMI OOB (explicit operator action only — never a
#' background sweep).  Returns normalized events compatible with the SEL UI
#' plus the raw BMC text for diagnostics.
cops_oob_sel_list <- function(node, actor = "", elist = TRUE, runner = NULL) {
  if (!isTRUE(tryCatch(cops_is_permitted(actor, COPS_PERMISSIONS$oob.sel.read),
                     error = function(e) FALSE))) {
    cops_oob_audit(actor, node, "sel.list", "denied")
    return(cops_error("permission_denied",
                      "Permission denied: oob.sel.read"))
  }
  ep <- cops_oob_endpoint(node)
  if (!isTRUE(ep$ok)) return(cops_error(ep$error_code, ep$message))
  res <- cops_oob_exec(ep, if (elist) "sel.elist" else "sel.list",
                       timeout = 60, runner = runner)
  cops_oob_audit(actor, node, "sel.list",
                 if (isTRUE(res$ok)) "ok" else "error", ep, res$message)
  if (!isTRUE(res$ok)) return(cops_error(res$error_code, res$message))
  # The FreeIPMI parser already supplies typed records including direction.
  # Its compact diagnostic text is not the six-column legacy elist format;
  # reparsing that text would discard every record from a successful read.
  events <- if (is.list(res$sel)) res$sel$events %||% list() else
    tryCatch(cops_parse_sel_raw(res$stdout), error = function(e) list())
  partial <- is.list(res$sel) && isTRUE(res$sel$partial > 0L)
  crit <- sum(vapply(events, function(e) identical(e$severity, "Critical"),
                     logical(1)))
  warn <- sum(vapply(events, function(e) identical(e$severity, "Warning"),
                     logical(1)))
  list(ok = TRUE, data = list(status = "ok", events = events,
                              entries = length(events), raw = res$stdout,
                              partial = partial,
                              source = "freeipmi_oob", provider = "freeipmi",
                              bmc = ep$bmc_ip, critical = crit,
                              warning = warn,
                              collected_at = cops_timestamp()))
}

#' Clear the BMC SEL over FreeIPMI OOB.  Caller must have passed the confirmation
#' dialog; the action is journaled and audited, and the caller is expected to
#' refresh the SEL once afterwards.
cops_oob_sel_clear <- function(node, actor = "", request_id = "", runner = NULL) {
  if (!isTRUE(tryCatch(cops_is_permitted(actor, COPS_PERMISSIONS$oob.sel.clear),
                     error = function(e) FALSE))) {
    cops_oob_audit(actor, node, "sel.clear", "denied")
    return(cops_error("permission_denied",
                      "Permission denied: oob.sel.clear"))
  }
  ep <- cops_oob_endpoint(node)
  if (!isTRUE(ep$ok)) return(cops_error(ep$error_code, ep$message))
  # Evidence preservation: snapshot the current BMC SEL before the
  # destructive clear — same archive-first discipline as the agent path.
  pre <- cops_oob_exec(ep, "sel.elist", timeout = 60, runner = runner)
  if (isTRUE(pre$ok) && nzchar(pre$stdout)) {
    arch_dir <- tryCatch(cops_site()$sel_archive_dir, error = function(e) "")
    if (nzchar(cops_or_dash(arch_dir, ""))) {
      tryCatch({
        dir.create(arch_dir, recursive = TRUE, showWarnings = FALSE)
        writeLines(pre$stdout, file.path(
          arch_dir, sprintf("%s-oob-sel-%s.txt", cops_oob_node_name(node),
                            format(Sys.time(), "%Y%m%d%H%M%S", tz = "UTC"))))
      }, error = function(e) NULL)
    }
  }
  jid <- tryCatch(
    cops_oob_journal("oob.sel", node, "sel.clear", actor, "running",
                     "FreeIPMI SEL clear dispatched", request_id,
                     must_write = TRUE),
    error = function(e) NULL)
  if (is.null(jid)) {
    cops_oob_audit(actor, node, "sel.clear", "denied", ep,
                   "journal write failed")
    return(cops_error("journal_unavailable",
                      "Jobs journal unavailable — SEL clear aborted"))
  }
  res <- cops_oob_exec(ep, "sel.clear", timeout = 60, runner = runner)
  cops_oob_journal("oob.sel", node, "sel.clear", actor,
                   if (isTRUE(res$ok)) "done" else "failed",
                   cops_or_dash(res$message, "SEL cleared"), request_id,
                   job_id = jid)
  cops_oob_audit(actor, node, "sel.clear",
                 if (isTRUE(res$ok)) "ok" else "error", ep, res$message)
  if (!isTRUE(res$ok)) return(cops_error(res$error_code, res$message))
  list(ok = TRUE, data = list(raw = res$stdout, provider = "freeipmi",
                              request_id = request_id))
}

#' TRUE when the OOB control plane can reach a configured endpoint for
#' this asset — metadata only (registry/inventory/credential-file reads), NO
#' BMC contact.  Used by the power interlock to substitute the agent-online
#' transport check when the caller selected the OOB plane.
cops_oob_transport_available <- function(node) {
  if (!cops_oob_enabled()) return(FALSE)
  ep <- tryCatch(cops_oob_endpoint(node), error = function(e) NULL)
  isTRUE(ep$ok) && isTRUE(ep$cred$ok) && nzchar(ep$bmc_user)
}

#' Build the per-node SOL launcher script.  The script resolves the BMC
#' password itself from the root-only credential store at exec time — the
#' secret is never written into the script, never on argv, never in R memory
#' beyond the credential lookup.  `profile`/`user`/`bmc` are single-quoted
#' after strict charset validation upstream.
cops_oob_sol_launcher <- function(ep, creds_path, conf_parent = "/tmp") {
  profile <- cops_or_dash(ep$cred$profile, "")
  if (!grepl("^[A-Za-z0-9._-]{1,64}$", profile)) profile <- ""
  # conf_parent comes from cops_site()$console_log_dir at call time — never
  # /tmp: a routine /tmp purge mid-session would delete the 0600 credential
  # conf while ipmiconsole still needs it, and the socket dir lives beside
  # it (cops_tmux_dir) so both survive together.
  conf_parent <- cops_or_dash(conf_parent, "/tmp")
  if (!grepl("^/[A-Za-z0-9._/-]+$", conf_parent) || grepl("\\.\\.", conf_parent)) {
    conf_parent <- "/tmp"
  }
  paste0(
    "#!/usr/bin/env bash\n",
    "set -u\n",
    "CONFDIR=$(mktemp -d ", shQuote(file.path(conf_parent, "cops-sol-conf-XXXXXXXX")), ")\n",
    "chmod 700 \"$CONFDIR\"\n",
    "trap 'rm -rf \"$CONFDIR\"' EXIT\n",
    "CONF=\"$CONFDIR/freeipmi.conf\"\n",
    "umask 077\n",
    "python3 - ", shQuote(creds_path), " ", shQuote(profile), " \"$CONF\" <<'COPSPY'\n",
    "import json, sys, os\n",
    "try:\n",
    "    cfg = json.load(open(sys.argv[1]))\n",
    "    pid = sys.argv[2]\n",
    "    out = sys.argv[3]\n",
    "    prof = {}\n",
    "    for p in cfg.get('profiles', []):\n",
    "        if p.get('id') == pid:\n",
    "            prof = p\n",
    "            break\n",
    "    user = str(prof.get('username') or cfg.get('username') or '')\n",
    "    pw = str(prof.get('password') or cfg.get('password') or '')\n",
    "    kg = str(prof.get('k_g') or cfg.get('k_g') or '')\n",
    "    # SOL's Activate Payload needs ADMINISTRATOR on iDRAC-class BMCs\n",
    "    # (ipmiconsole's own upstream default) — a per-profile\n",
    "    # privilege_level/privilege key overrides for operator-only sites.\n",
    "    priv = str(prof.get('privilege_level') or prof.get('privilege') or\n",
    "             cfg.get('privilege_level') or 'ADMINISTRATOR').strip().upper()\n",
    "    if priv not in ('USER', 'OPERATOR', 'ADMINISTRATOR', 'OEM'):\n",
    "        priv = 'ADMINISTRATOR'\n",
    "    lines = ['username %s' % user, 'password %s' % pw,\n",
    "             'privilege-level %s' % priv]\n",
    "    if kg:\n",
    "        lines.append('k_g %s' % kg)\n",
    "    open(out, 'w').write('\\n'.join(lines) + '\\n')\n",
    "    os.chmod(out, 0o600)\n",
    "except Exception:\n",
    "    pass\n",
    "COPSPY\n",
    "exec ipmiconsole -h ", shQuote(ep$bmc_ip),
    " --config-file \"$CONF\" --serial-keepalive\n")
}

#' Start an interactive SOL session for a node through the FreeIPMI provider.
#'
#' Spawns ONE controlled PTY: a tmux session (keyed on the node, detachable)
#' running the launcher above.  After spawn the pane is polled briefly and
#' the early output is classified so `sol_already_active`, authentication and
#' reachability failures surface as stable states instead of a silent black
#' terminal.  `actor` is audited; authorization was already enforced by the
#' console-grant boundary (`sol:interactive`) and re-verified here through
#' the capability map.
cops_oob_sol_start <- function(node, actor = "") {
  if (!cops_oob_enabled()) {
    return(list(ok = FALSE, error = COPS_SOL_UNAVAILABLE,
                session = cops_sol_session_name(node),
                state = "not_supported"))
  }
  # Provider-side authorization: the console grant already required
  # sol:interactive; the OOB plane separately requires oob.sol.open.
  if (!isTRUE(tryCatch(cops_is_permitted(actor, COPS_PERMISSIONS$oob.sol.open),
                     error = function(e) FALSE))) {
    return(list(ok = FALSE, error = "Permission denied: oob.sol.open",
                error_code = "permission_denied",
                session = cops_sol_session_name(node),
                state = "unavailable"))
  }
  ep <- cops_oob_endpoint(node)
  if (!isTRUE(ep$ok)) {
    cops_oob_audit(actor, cops_oob_node_name(node), "sol.activate",
                   "denied", ep, ep$error_code)
    return(list(ok = FALSE,
                error = cops_or_dash(ep$message, "OOB endpoint unavailable"),
                error_code = ep$error_code,
                session = cops_sol_session_name(node), state = "unavailable"))
  }
  if (!isTRUE(ep$cred$ok)) {
    cops_oob_audit(actor, cops_oob_node_name(node), "sol.activate",
                   "denied", ep, ep$cred$error_code)
    return(list(ok = FALSE,
                error = cops_or_dash(ep$cred$message, "no OOB credential"),
                error_code = ep$cred$error_code,
                session = cops_sol_session_name(node), state = "unavailable"))
  }

  creds_path <- tryCatch(cops_site()$bmc_creds_file, error = function(e) "")
  if (!nzchar(cops_or_dash(creds_path, ""))) {
    creds_path <- Sys.getenv("COPS_BMC_CREDS_FILE",
                             Sys.getenv("COPS_BMC_CREDS",
                                        "/etc/cops-hpc/bmc_creds.json"))
  }
  session <- cops_sol_session_name(node)
  log_dir <- tryCatch(cops_site()$console_log_dir, error = function(e) "")
  if (!nzchar(cops_or_dash(log_dir, ""))) log_dir <- tempdir()
  launcher <- file.path(log_dir, sprintf("%s.sh", session))
  writeLines(cops_oob_sol_launcher(ep, creds_path, conf_parent = log_dir),
             launcher)
  Sys.chmod(launcher, mode = "0700")

  cops_tmux(c("new-session", "-d", "-s", session,
              "-x", "200", "-y", "50",
              paste0("bash ", shQuote(launcher))),
            stdout = FALSE, stderr = FALSE, wait = TRUE)
  # Give ipmiconsole a moment to negotiate, then classify the early pane output.
  Sys.sleep(2)
  early <- tryCatch(cops_sol_capture(node), error = function(e) "")
  early_txt <- tolower(cops_or_dash(early, ""))
  state <- ""
  if (grepl("already active|payload already|already activated", early_txt)) {
    state <- "already_active"
  } else if (grepl("error|failed|unable|incorrect|authentication|not supported|unreachable|timed out",
                   early_txt)) {
    state <- "failed"
  }
  if (nzchar(state)) {
    # Do not leave a dead pane/tmux session behind on a failed activation.
    tryCatch(cops_sol_stop(node), error = function(e) NULL)
    code <- cops_oob_classify_error(1L, early_txt)
    cops_oob_audit(actor, cops_oob_node_name(node), "sol.activate",
                   "error", ep, code)
    msg <- if (identical(state, "already_active")) {
      "SOL session already active on the BMC — another console payload owns the serial port."
    } else {
      cops_or_dash(early, "SOL activation failed")
    }
    return(list(ok = FALSE, error = msg, error_code = code,
                session = session, state = state))
  }
  # The pane can die AFTER the classification window (late negotiation
  # failure, BMC closing the payload with no output).  A surviving tmux
  # session is the real "connected" proof — a missing one here is the exact
  # "no sessions" the operator would otherwise see inside the console pane.
  alive <- identical(as.integer(cops_tmux(c("has-session", "-t", session),
                                        stdout = FALSE, stderr = FALSE,
                                        wait = TRUE)), 0L)
  if (!alive) {
    cops_oob_audit(actor, cops_oob_node_name(node), "sol.activate",
                   "error", ep, "session_exited")
    return(list(ok = FALSE,
                error = "SOL session exited during activation — the BMC closed the serial payload or ipmiconsole failed late; retry or check OOB reachability",
                error_code = "session_exited",
                session = session, state = "failed"))
  }
  cops_oob_audit(actor, cops_oob_node_name(node), "sol.activate", "ok", ep)
  list(ok = TRUE, session = session, state = "connected",
       provider = "freeipmi", bmc = ep$bmc_ip)
}

#' One-shot `sol deactivate` — used by the authorized "kill the existing
#' session" path and by session teardown.  Requires oob:sol:open.
cops_oob_sol_deactivate <- function(node, actor = "", runner = NULL) {
  if (!isTRUE(tryCatch(cops_is_permitted(actor, COPS_PERMISSIONS$oob.sol.open),
                     error = function(e) FALSE))) {
    return(cops_error("permission_denied",
                      "Permission denied: oob.sol.open"))
  }
  ep <- cops_oob_endpoint(node)
  if (!isTRUE(ep$ok)) return(cops_error(ep$error_code, ep$message))
  res <- cops_oob_exec(ep, "sol.deactivate", runner = runner)
  cops_oob_audit(actor, node, "sol.deactivate",
                 if (isTRUE(res$ok)) "ok" else "error", ep, res$message)
  if (!isTRUE(res$ok)) return(cops_error(res$error_code, res$message))
  list(ok = TRUE, data = list(raw = res$stdout, provider = "freeipmi"))
}

#' Verified BMC web URL for an asset — generic, vendor-neutral.  This is
#' pure browser navigation to the asset's verified BMC address: it is NOT a
#' OOB call and carries no credentials.  No vendor requirement — Dell,
#' HPE, Lenovo, Supermicro and generic BMCs all qualify on endpoint alone.
cops_oob_bmc_web_url <- function(node, actor = "") {
  if (!isTRUE(tryCatch(cops_is_permitted(actor, COPS_PERMISSIONS$bmc.web.open),
                     error = function(e) FALSE))) {
    return(cops_error("permission_denied",
                      "Permission denied: bmc.web.open"))
  }
  ep <- cops_oob_endpoint(node)
  if (!isTRUE(ep$ok)) return(cops_error(ep$error_code, ep$message))
  cops_oob_audit(actor, cops_oob_node_name(node), "bmc.web.open", "ok", ep)
  list(ok = TRUE, data = list(url = sprintf("https://%s/", ep$bmc_ip),
                              provider = "browser", bmc = ep$bmc_ip,
                              vendor = cops_oob_vendor(node)$vendor))
}

#' Deprecated compatibility alias — generic name is cops_oob_bmc_web_url().
#' Kept so old session/UI records and out-of-tree callers keep working.
cops_oob_idrac_url <- function(node, actor = "") {
  cops_oob_bmc_web_url(node, actor = actor)
}

#' VNC console info for an asset: resolves the explicit VNC configuration
#' on the bound credential profile and reports the console endpoint.
#' VNC is never claimed from the BMC address or vendor alone — an explicit
#' vnc block (enabled + port + password) plus a native VNC client must
#' exist; unconfigured assets report vnc_not_configured rather than
#' masquerading as the BMC Web console.  Never returns the VNC secret.
cops_oob_vnc_console <- function(node, actor = "") {
  if (!isTRUE(tryCatch(cops_is_permitted(actor, COPS_PERMISSIONS$bmc.vnc.open),
                     error = function(e) FALSE))) {
    return(cops_error("permission_denied",
                      "Permission denied: bmc.vnc.open"))
  }
  ep <- cops_oob_endpoint(node)
  if (!isTRUE(ep$ok)) return(cops_error(ep$error_code, ep$message))
  cfg <- cops_oob_vnc_config(node, ep)
  if (!isTRUE(cfg$available)) {
    return(cops_error(cops_or_dash(cfg$reason, "vnc_not_configured"),
                      cops_or_dash(cfg$note,
                                   "No VNC configuration for this asset")))
  }
  cops_oob_audit(actor, cops_oob_node_name(node), "bmc.vnc.open", "ok", ep)
  list(ok = TRUE, data = list(
    endpoint = cfg$endpoint, port = cfg$port,
    provider = "vnc", mode = "native_vnc", launcher = "vnc_client",
    note = cfg$note))
}

#' DEPRECATED compatibility alias — canonical name is cops_oob_vnc_console().
#' A legacy "kvm" API call resolves ONLY through explicit VNC configuration;
#' it never maps to bmc_web and returns vnc_not_configured when unset.
cops_oob_kvm_console <- function(node, actor = "") {
  cops_oob_vnc_console(node, actor = actor)
}

