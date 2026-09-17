# =============================================================================
# oob_service.R — CopsOobProvider: the explicit out-of-band control plane
# =============================================================================
#
# LANplus is reintroduced ONLY as an operator-triggered control plane for
# explicit OOB functions: power control, SOL, SEL list/clear.  BMC web/KVM
# console navigation is a separate, vendor-neutral capability driven by
# verified BMC endpoint metadata — it never requires a LANplus credential.
#
# This is NOT a telemetry path.  Normal collection stays on the verified-HTTPS
# Target Agent; the provider is never invoked by the collector, never as a
# fallback for an offline agent, never on a schedule, and never for
# sensor/FRU/rack telemetry.  No user action -> no LANplus call.
#
#   User action -> capability/authorization -> CopsOobProvider -> ipmitool -I
#   lanplus -> BMC
#
# All LANplus execution funnels through cops_oob_exec(); nothing else in the
# codebase may spawn ipmitool with a network interface.

#' The ONLY ipmitool argument tails the provider may emit.  Anything not on
#' this list cannot be constructed — the allowlist IS the command surface.
COPS_OOB_LANPLUS_OPS <- list(
  power.status   = c("chassis", "power", "status"),
  power.on       = c("chassis", "power", "on"),
  power.off      = c("chassis", "power", "off"),
  power.reset    = c("chassis", "power", "reset"),
  power.cycle    = c("chassis", "power", "cycle"),
  sel.list       = c("sel", "list"),
  sel.elist      = c("sel", "elist"),
  sel.info       = c("sel", "info"),
  sel.clear      = c("sel", "clear"),
  sol.info       = c("sol", "info"),
  sol.activate   = c("sol", "activate"),
  sol.deactivate = c("sol", "deactivate")
)

#' Power ops that mutate state (require confirmation + a journaled Job).
COPS_OOB_POWER_MUTATIONS <- c("power.on", "power.off", "power.reset",
                              "power.cycle")

#' Whether the LANplus OOB provider is enabled site-wide.
#' `oob_lanplus` in site.yml / COPS_OOB_LANPLUS env; default enabled —
#' availability still requires a verified BMC endpoint + credential ref +
#' capability grant per operation.
cops_oob_enabled <- function() {
  v <- tryCatch(cops_site()$oob_lanplus, error = function(e) NULL)
  v <- tolower(cops_or_dash(as.character(v)[1L] %||% "", "1"))
  !v %in% c("0", "false", "no", "off", "disabled")
}

# --- endpoint / credential resolution ---------------------------------------

#' Resolve the verified OOB endpoint for a node.  Route authority is explicit
#' relationships only: registry asset bmc_ip -> inventory bmc_ip -> exact-key
#' bmc_map binding on canonical names/aliases.  NO string transforms, no
#' drac-prefix guessing, no ssh_host.
cops_oob_endpoint <- function(node) {
  # Accept either a node name or the merged drawer record — the UI passes
  # the full record; normalize to the name for resolution.
  if (is.list(node)) node <- cops_or_dash(node$hostname, node$node)
  node <- tryCatch(cops_validate_node(node), error = function(e) NULL)
  if (is.null(node)) return(list(ok = FALSE, error_code = "invalid_node"))

  asset <- NULL
  if (exists("cops_resolve_asset", mode = "function")) {
    asset <- tryCatch(cops_resolve_asset(node)$asset, error = function(e) NULL)
  }

  bmc_ip <- ""
  if (!is.null(asset)) {
    cand <- cops_registry_str(asset$bmc_ip)
    if (!is.na(cand) && cops_validate_bmc_ipv4(cand)) bmc_ip <- cand
  }
  inv <- NULL
  if (!nzchar(bmc_ip) || !is.null(asset)) {
    inv <- tryCatch(cops_identity_inventory_lookup(node),
                    error = function(e) NULL)
  }
  if (!nzchar(bmc_ip) && !is.null(inv)) {
    cand <- cops_clean_scalar(inv$bmc_ip)
    if (cops_validate_bmc_ipv4(cand)) bmc_ip <- cand
  }
  if (!nzchar(bmc_ip)) {
    # Exact-key lookup over the asset's real names/aliases — an explicit
    # operator-maintained binding, not a derived name.
    keys <- tolower(tryCatch(cops_asset_name_candidates(node),
                             error = function(e) node))
    bmc_map <- tryCatch(cops_bmc_map_entries(), error = function(e) character(0))
    for (k in unique(keys[nzchar(keys)])) {
      ip <- unname(bmc_map[k])
      if (length(ip) && nzchar(ip) && cops_validate_bmc_ipv4(ip)) {
        bmc_ip <- ip
        break
      }
    }
  }
  if (!nzchar(bmc_ip)) {
    return(list(ok = FALSE, error_code = "bmc_address_missing",
                    message = "no verified BMC address for this asset"))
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
    if (!is.null(v) && nzchar(as.character(v))) { want <- as.character(v); break }
  }
  # Profile id -> {username,password}; fall back to file-level defaults.
  prof <- NULL
  if (!is.null(want)) {
    for (p in cfg$profiles %||% list()) {
      if (identical(as.character(p$id %||% ""), want)) { prof <- p; break }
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
  list(ok = TRUE, username = user, password = pass,
       profile = cops_or_dash(want, "default"))
}

# --- the single execution boundary ------------------------------------------

#' Normalize an ipmitool failure into a stable OOB error code.
cops_oob_classify_error <- function(rc, text) {
  err <- tolower(paste(text, collapse = " "))
  if (grepl("already active|payload already|session already|in use", err)) {
    return("sol_already_active")
  }
  if (grepl("authentication|incorrect password|invalid user|privilege|ra.ok|\bauth", err)) {
    return("lanplus_authentication_failed")
  }
  if (grepl("timed out|timeout", err)) return("operation_timeout")
  if (grepl("unable to establish|no route|unreachable|connection refused|cannot connect|failed to open|could not", err)) {
    return("lanplus_unreachable")
  }
  if (grepl("not supported|not implemented|invalid command|not available", err)) {
    return("sol_unavailable")
  }
  "ipmi_command_failed"
}

#' Run ONE allowlisted ipmitool lanplus operation.  This is the only place a
#' network IPMI process is spawned.  The secret travels exclusively through
#' the IPMI_PASSWORD environment variable (ipmitool -E): never on argv, never
#' in the process list, never in logs.  `args` must be one of the
#' COPS_OOB_LANPLUS_OPS entries — arbitrary subcommands cannot be injected.
cops_oob_exec <- function(ep, op, timeout = 20, runner = NULL) {
  args <- COPS_OOB_LANPLUS_OPS[[op]]
  if (is.null(args)) {
    return(list(ok = FALSE, error_code = "ipmi_command_failed",
                message = sprintf("operation %s is not on the OOB allowlist", op),
                stdout = "", stderr = ""))
  }
  if (!isTRUE(ep$ok) || is.null(ep$cred) || !isTRUE(ep$cred$ok)) {
    code <- ep$cred$error_code %||% ep$error_code %||% "credential_missing"
    return(list(ok = FALSE, error_code = code,
                message = ep$cred$message %||% ep$message %||% "no OOB credential",
                stdout = "", stderr = ""))
  }
  if (!nzchar(ep$bmc_user)) {
    return(list(ok = FALSE, error_code = "credential_missing",
                message = "no BMC username is bound to this asset",
                stdout = "", stderr = ""))
  }
  argv <- c("-I", "lanplus", "-H", ep$bmc_ip, "-U", ep$bmc_user,
            "-E", "-N", "5", "-R", "1", args)
  # The runner is injectable so tests can exercise the full boundary without
  # a real ipmitool binary or BMC.
  if (is.null(runner)) {
    runner <- function(argv, env, timeout) {
      out <- tryCatch(
        system2("ipmitool", argv, stdout = TRUE, stderr = TRUE,
                env = env, timeout = timeout),
        error = function(e) structure(conditionMessage(e), status = 127L))
      list(rc = as.integer(attr(out, "status") %||% 0L), out = out)
    }
  }
  env <- c(paste0("IPMI_PASSWORD=", ep$cred$password))
  res <- runner(argv, env, timeout)
  ep$cred$password <- NULL   # minimize secret lifetime in R memory
  if (res$rc == 0L) {
    return(list(ok = TRUE, stdout = paste(res$out, collapse = "\n"),
                stderr = "", error_code = ""))
  }
  list(ok = FALSE, error_code = cops_oob_classify_error(res$rc, res$out),
       message = paste(res$out, collapse = "\n"),
       stdout = "", stderr = paste(res$out, collapse = "\n"))
}

# --- capability model --------------------------------------------------------

#' Explicit OOB capabilities for a node+actor.  Vendor-neutral model —
#' no capability is gated on Dell/iDRAC identification:
#'
#'   browser navigation (bmc.web.open)
#'       = verified BMC endpoint + permission
#'
#'   embedded KVM console (bmc.kvm.open)
#'       = verified BMC endpoint + permission + an explicit KVM provider
#'         capability (vendor-supported or operator-declared) — a BMC IP
#'         alone never claims KVM
#'
#'   LANplus functions (power.*, sel.*, sol.open)
#'       = verified BMC endpoint + bound credential + permission
#'
#' Browser navigation never requires the LANplus credential.  Every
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
  kvm_prov <- cops_bmc_kvm_provider(node, ep)
  has_cred <- isTRUE(ep$ok) && isTRUE(ep$cred$ok)
  permitted <- function(perms) {
    is.null(actor) ||
      all(vapply(perms, function(perm) isTRUE(tryCatch(
        cops_is_permitted(actor, COPS_PERMISSIONS[[perm]]),
        error = function(e) FALSE)), logical(1)))
  }

  # Per-capability availability reason codes:
  #   ""                  available
  #   endpoint_missing    no verified BMC address
  #   kvm_unsupported     no KVM provider exists for this asset/vendor
  #   kvm_provider_not_implemented  vendor/adapter known, no executable
  #                                 launcher implemented
  #   provider_missing    embedded console runtime not installed
  #   credential_missing  no bound OOB credential profile
  #   permission_denied   actor lacks the permission
  cap_state <- function(cap, perm, needs_kvm = FALSE, needs_cred = TRUE) {
    if (!permitted(perm))
      return(list(name = cap, available = FALSE, reason = "permission_denied"))
    if (!isTRUE(ep$ok))
      return(list(name = cap, available = FALSE, reason = "endpoint_missing"))
    if (needs_kvm && !isTRUE(kvm_prov$supported))
      return(list(name = cap, available = FALSE,
                  reason = cops_or_dash(kvm_prov$reason, "kvm_unsupported")))
    if (needs_cred && !has_cred)
      return(list(name = cap, available = FALSE, reason = "credential_missing"))
    list(name = cap, available = TRUE, reason = "")
  }

  # The console capabilities also require console.open: OPEN BMC / KVM
  # CONSOLE launch embedded noVNC sessions, which carry the console-grant
  # permission on top of the OOB surface grant.
  detail <- list(
    cap_state("bmc.web.open",  c("bmc.web.open", "console.open"),
              needs_cred = FALSE),
    cap_state("bmc.kvm.open",  c("bmc.kvm.open", "console.open"),
              needs_kvm = TRUE, needs_cred = FALSE),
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

  list(provider = "lanplus",
       available = isTRUE(ep$ok),
       agent = agent_state,
       bmc = if (isTRUE(ep$ok)) ep$bmc_ip else "",
       bmc_user = if (isTRUE(ep$ok)) ep$bmc_user else "",
       cred_profile = if (has_cred) ep$cred$profile else "",
       cred = list(ok = has_cred,
                   error_code = if (has_cred) "" else
                     cops_or_dash(ep$cred$error_code, "credential_missing")),
       vendor = vendor$vendor, bmc_product = vendor$product,
       bmc_provider = kvm_prov$provider,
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

#' TRUE when the asset is identified as Dell — kept for display badges and
#' the deprecated iDRAC alias path.  NOT a capability gate.
cops_oob_is_dell <- function(node, ep = NULL) {
  identical(cops_oob_vendor(node)$vendor, "dell")
}

# --- BmcKvmProvider model ----------------------------------------------------
#
# A KVM provider is a REAL virtual-console execution path — never "open the
# BMC web UI and click Virtual Console" (that workflow already exists as the
# bmc_web console and must not be duplicated behind the KVM button).
#
# Provider contract — each adapter implements:
#   detect(node, endpoint)         vendor/adapter identification
#   capabilities(node, endpoint)   provider descriptor:
#       list(supported, provider, mode, launcher, console_path, reason, note)
#   start(node, endpoint, session) launch the console — dispatched through
#                                  cops_bmc_kvm_provider_start() on the
#                                  descriptor's launcher
#   stop(session)                  shared console session cleanup
#   diagnostics(node, endpoint)    provider id, support state, detail
#
# Only adapters with a genuine standalone launch mechanism are supported.
# "Embedded browser" providers point the COPS X/noVNC session at the
# vendor's own HTML5 console entry point — the vendor console itself, not
# the BMC dashboard.  Vendors whose only mechanism is the embedded web UI
# report kvm_provider_not_implemented rather than re-serving bmc_web.
#
# KVM support is explicit, never inferred from the mere presence of a BMC
# address: an asset with no vendor match and no declaration gets
# kvm_unsupported.
COPS_KVM_PROVIDERS <- list(
  dell_idrac = list(
    id = "dell_idrac", vendor = "dell",
    launcher = "embedded_browser", mode = "html5_vconsole",
    # iDRAC9's documented standalone HTML5 virtual-console entry point.
    console_path = "/console",
    note = "Dell iDRAC9 HTML5 Virtual Console (embedded session)"),
  hpe_ilo = list(
    id = "hpe_ilo", vendor = "hpe",
    launcher = "embedded_browser", mode = "html5_irc",
    # iLO5's documented standalone Integrated Remote Console page.
    console_path = "/irc.htm",
    note = "HPE iLO5 Integrated Remote Console (embedded session)"),
  supermicro_bmc = list(
    id = "supermicro_bmc", vendor = "supermicro",
    launcher = NULL, mode = "unimplemented",
    note = "Supermicro iKVM has no implemented standalone launcher"),
  lenovo_xcc = list(
    id = "lenovo_xcc", vendor = "lenovo",
    launcher = NULL, mode = "unimplemented",
    note = "XCC remote console is embedded-only — no standalone launcher"),
  generic_web = list(
    id = "generic_web", vendor = "generic",
    launcher = NULL, mode = "unimplemented",
    note = "The BMC web UI is the bmc_web console — not a KVM provider"),
  none = list(
    id = "none", vendor = "unknown",
    launcher = NULL, mode = "unimplemented",
    note = "No KVM provider is declared for this asset's vendor")
)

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

#' Resolve the KVM console provider for an asset.  Explicit declaration
#' wins: `bmc_provider` names an adapter id, `bmc_kvm = true` resolves the
#' detected vendor's adapter, `bmc_kvm = false` opts the asset out.  With no
#' declaration, vendor detection picks the adapter; unknown vendors get the
#' `none` provider.  The returned descriptor is the full provider contract —
#' supported, provider, mode, launcher, console_path, reason, note — and
#' `supported` is only TRUE when the adapter has an executable launcher.
cops_bmc_kvm_provider <- function(node, ep = NULL, runtime_ok = NULL) {
  name <- if (is.list(node)) cops_or_dash(node$hostname, node$node) else node
  declared <- ""
  if (is.list(node)) {
    declared <- cops_or_dash(node$bmc_kvm, cops_or_dash(node$bmc_provider, ""))
  }
  if (!nzchar(declared) && exists("cops_resolve_asset", mode = "function")) {
    a <- tryCatch(cops_resolve_asset(name, error = function(e) NULL)$asset,
                  error = function(e) NULL)
    if (!is.null(a)) {
      declared <- cops_registry_str(a$bmc_provider)
      if (is.na(declared)) declared <- cops_registry_str(a$bmc_kvm)
    }
    if (is.na(declared)) declared <- ""
  }
  if (!nzchar(declared) &&
      exists("cops_identity_inventory_lookup", mode = "function")) {
    inv <- tryCatch(cops_identity_inventory_lookup(name),
                    error = function(e) NULL)
    if (!is.null(inv)) {
      declared <- cops_clean_scalar(inv$bmc_provider)
      if (!nzchar(declared)) declared <- cops_clean_scalar(inv$bmc_kvm)
    }
  }
  declared <- tolower(trimws(declared))

  vendor <- cops_oob_vendor(node)$vendor
  adapter <- NULL
  if (nzchar(declared)) {
    if (declared %in% c("false", "0", "no", "none", "unsupported")) {
      return(list(supported = FALSE, provider = "none",
                  reason = "kvm_unsupported",
                  note = "KVM is explicitly marked unsupported for this asset."))
    }
    # A boolean "has KVM" flag resolves the detected vendor's adapter; an
    # explicit adapter id selects it directly.
    if (declared %in% c("true", "1", "yes")) {
      matches <- Filter(function(a) identical(a$vendor, vendor),
                        COPS_KVM_PROVIDERS)
      adapter <- if (length(matches)) matches[[1L]] else NULL
    } else {
      adapter <- COPS_KVM_PROVIDERS[[declared]]
    }
    if (is.null(adapter)) {
      return(list(supported = FALSE, provider = "none",
                  reason = "kvm_unsupported",
                  note = sprintf("Unknown KVM provider declaration '%s'.",
                                 declared)))
    }
  } else {
    matches <- Filter(function(a) identical(a$vendor, vendor),
                      COPS_KVM_PROVIDERS)
    adapter <- if (length(matches)) matches[[1L]] else COPS_KVM_PROVIDERS$none
  }

  if (is.null(adapter$launcher)) {
    reason <- if (identical(adapter$id, "none")) "kvm_unsupported"
              else "kvm_provider_not_implemented"
    return(list(supported = FALSE, provider = adapter$id,
                mode = adapter$mode, launcher = NULL,
                reason = reason, note = adapter$note))
  }
  if (is.null(runtime_ok)) {
    runtime_ok <- tryCatch(cops_bmc_console_runtime_available(),
                           error = function(e) FALSE)
  }
  if (!isTRUE(runtime_ok)) {
    return(list(supported = FALSE, provider = adapter$id,
                mode = adapter$mode, launcher = adapter$launcher,
                reason = "provider_missing",
                note = "Embedded console runtime (Xvfb/Chromium/x11vnc) is not installed on this host."))
  }
  list(supported = TRUE, provider = adapter$id, mode = adapter$mode,
       launcher = adapter$launcher,
       console_path = cops_or_dash(adapter$console_path, ""),
       reason = "", note = adapter$note)
}

#' BmcKvmProvider.start — execute the provider's launcher contract.  This is
#' the ONLY path a KVM console session takes: the provider descriptor must
#' be supported and carry an executable launcher.  The `embedded_browser`
#' launcher shares the COPS X/noVNC presentation pipeline but targets the
#' vendor's own console URL — it never calls the BMC Web launcher.
cops_bmc_kvm_provider_start <- function(prov, node, ep, session_id) {
  if (is.null(prov) || !isTRUE(prov$supported) ||
      is.null(prov$launcher)) {
    stop(paste("KVM console unavailable:",
               cops_or_dash(prov$note, "no KVM provider for this asset")))
  }
  switch(prov$launcher,
    embedded_browser = {
      url <- sprintf("https://%s%s", ep$bmc_ip,
                     cops_or_dash(prov$console_path, "/"))
      res <- cops_console_start_x_session_url(session_id, url)
      res$target <- paste0("bmc-kvm:", ep$bmc_ip)
      res$provider <- prov$provider
      res
    },
    stop(sprintf("KVM console unavailable: launcher '%s' is not implemented",
                 cops_or_dash(prov$launcher, "none"))))
}

#' BmcKvmProvider.stop — shared console session cleanup.
cops_bmc_kvm_provider_stop <- function(session_id) {
  tryCatch(cops_console_stop(session_id), error = function(e) FALSE)
}

#' BmcKvmProvider.diagnostics — provider resolution detail for admins.
#' Metadata only; no host contact.
cops_bmc_kvm_diagnostics <- function(node, ep = NULL) {
  if (is.null(ep)) ep <- tryCatch(cops_oob_endpoint(node),
                                  error = function(e) NULL)
  prov <- cops_bmc_kvm_provider(node, ep)
  list(vendor = cops_oob_vendor(node)$vendor,
       provider = prov$provider, mode = cops_or_dash(prov$mode, ""),
       launcher = cops_or_dash(prov$launcher, ""),
       supported = isTRUE(prov$supported),
       reason = cops_or_dash(prov$reason, ""),
       note = cops_or_dash(prov$note, ""))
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
    command = sprintf("ipmitool -I lanplus %s",
                      paste(COPS_OOB_LANPLUS_OPS[[op]], collapse = " ")),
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

#' Chassis power through the LANplus provider.  `action` is one of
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
                       "LANplus power action dispatched", request_id,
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
                              provider = "lanplus", bmc = ep$bmc_ip,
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
       output = sprintf("OOB (LANplus) power %s dispatched to %s",
                        cmd, res$data$bmc),
       state = cops_or_dash(res$data$state, ""), exit_code = 0L)
}

#' Read the BMC SEL over LANplus (explicit operator action only — never a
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
  events <- tryCatch(cops_parse_sel_raw(res$stdout), error = function(e) list())
  crit <- sum(vapply(events, function(e) identical(e$severity, "Critical"),
                     logical(1)))
  warn <- sum(vapply(events, function(e) identical(e$severity, "Warning"),
                     logical(1)))
  list(ok = TRUE, data = list(status = "ok", events = events,
                              entries = length(events), raw = res$stdout,
                              source = "lanplus_oob", provider = "lanplus",
                              bmc = ep$bmc_ip, critical = crit,
                              warning = warn,
                              collected_at = cops_timestamp()))
}

#' Clear the BMC SEL over LANplus.  Caller must have passed the confirmation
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
                     "LANplus SEL clear dispatched", request_id,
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
  list(ok = TRUE, data = list(raw = res$stdout, provider = "lanplus",
                              request_id = request_id))
}

#' TRUE when the LANplus control plane can reach a configured endpoint for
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
cops_oob_sol_launcher <- function(ep, creds_path) {
  profile <- cops_or_dash(ep$cred$profile, "")
  if (!grepl("^[A-Za-z0-9._-]{1,64}$", profile)) profile <- ""
  paste0(
    "#!/usr/bin/env bash\n",
    "set -u\n",
    "export IPMI_PASSWORD=\"$(python3 - ", shQuote(creds_path), " ",
    shQuote(profile), " <<'COPSPY'\n",
    "import json, sys\n",
    "try:\n",
    "    cfg = json.load(open(sys.argv[1]))\n",
    "    pid = sys.argv[2]\n",
    "    prof = {}\n",
    "    for p in cfg.get('profiles', []):\n",
    "        if p.get('id') == pid:\n",
    "            prof = p\n",
    "            break\n",
    "    sys.stdout.write(str(prof.get('password') or cfg.get('password') or ''))\n",
    "except Exception:\n",
    "    pass\n",
    "COPSPY\n",
    ")\"\n",
    "exec ipmitool -I lanplus -H ", shQuote(ep$bmc_ip),
    " -U ", shQuote(ep$bmc_user), " -E -N 5 -R 1 sol activate\n")
}

#' Start an interactive SOL session for a node through the LANplus provider.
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
  writeLines(cops_oob_sol_launcher(ep, creds_path), launcher)
  Sys.chmod(launcher, mode = "0700")

  system2("tmux", c("new-session", "-d", "-s", session,
                    "-x", "200", "-y", "50",
                    paste0("bash ", shQuote(launcher))),
          stdout = FALSE, stderr = FALSE, wait = TRUE)
  # Give ipmitool a moment to negotiate, then classify the early pane output.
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
  cops_oob_audit(actor, cops_oob_node_name(node), "sol.activate", "ok", ep)
  list(ok = TRUE, session = session, state = "connected",
       provider = "lanplus", bmc = ep$bmc_ip)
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
  list(ok = TRUE, data = list(raw = res$stdout, provider = "lanplus"))
}

#' Verified BMC web URL for an asset — generic, vendor-neutral.  This is
#' pure browser navigation to the asset's verified BMC address: it is NOT a
#' LANplus call and carries no credentials.  No vendor requirement — Dell,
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

#' KVM console info for an asset: resolves the explicit KVM provider
#' capability and reports the vendor console mechanism.  KVM is never
#' claimed from the BMC address alone — a provider with an executable
#' launcher must exist; unsupported/unimplemented providers report their
#' real reason rather than masquerading as the BMC Web console.
cops_oob_kvm_console <- function(node, actor = "") {
  if (!isTRUE(tryCatch(cops_is_permitted(actor, COPS_PERMISSIONS$bmc.kvm.open),
                     error = function(e) FALSE))) {
    return(cops_error("permission_denied",
                      "Permission denied: bmc.kvm.open"))
  }
  ep <- cops_oob_endpoint(node)
  if (!isTRUE(ep$ok)) return(cops_error(ep$error_code, ep$message))
  prov <- cops_bmc_kvm_provider(node, ep)
  if (!isTRUE(prov$supported)) {
    return(cops_error(cops_or_dash(prov$reason, "kvm_unsupported"),
                      cops_or_dash(prov$note,
                                   "No KVM provider is configured for this asset")))
  }
  cops_oob_audit(actor, cops_oob_node_name(node), "bmc.kvm.open", "ok", ep)
  list(ok = TRUE, data = list(
    url = sprintf("https://%s%s", ep$bmc_ip,
                  cops_or_dash(prov$console_path, "/")),
    provider = prov$provider, mode = cops_or_dash(prov$mode, ""),
    launcher = cops_or_dash(prov$launcher, ""),
    note = prov$note))
}

#' Deprecated compatibility alias — generic name is cops_oob_kvm_console().
cops_oob_kvm_info <- function(node, actor = "") {
  cops_oob_kvm_console(node, actor = actor)
}
