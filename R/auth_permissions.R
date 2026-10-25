# =============================================================================
# auth_permissions.R — Linux group to COPS capability mapping
# =============================================================================

library(DBI)

# Ensure safe app cache helpers are available when this module is loaded
# outside of the full Shiny source order (e.g. tests or direct source).
if (!exists("cops_app_cache_file", mode = "function")) {
  cache_roots <- unique(c(
    Sys.getenv("COPS_BASE", ""), Sys.getenv("COPS_APP_DIR", ""),
    getwd(), file.path(getwd(), ".."), file.path(getwd(), "..", "..")))
  cache_roots <- cache_roots[nzchar(cache_roots)]
  cache_files <- file.path(cache_roots, "R", "cache.R")
  cache_path <- cache_files[file.exists(cache_files)][1L]
  if (length(cache_path) == 1L && !is.na(cache_path))
    sys.source(cache_path, envir = environment())
  rm(cache_roots, cache_files, cache_path)
}

#' Default permission mapping. Admins can override via config/permissions.yml.
cops_default_permission_map <- function() {
  list(
    "cops-viewer" = c("dashboard:view", "racks:view", "nodes:view",
                      "sensors:view", "inventory:view"),
    "cops-operator" = c("dashboard:view", "racks:view", "nodes:view",
                        "sensors:view", "inventory:view", "jobs:view",
                        "jobs:details", "node:drain", "node:resume",
                        "collection:run",
                        # Unracked commissioning + canonical-identity
                        # reconciliation + batch profile assignment.
                        "inventory:commission",
                        "agent:profile:manage",
                        # OOB read-only surface: view, power status, SEL read,
                        # SOL session, generic BMC web + real VNC console.
                        # Mutations stay with cops-power.  The legacy
                        # oob:idrac:open/oob:kvm:open/bmc:kvm:open grants remain
                        # as deprecated aliases satisfying bmc:vnc:open.
                        "oob:view", "oob:power:status", "oob:sel:read",
                        "oob:sol:open", "oob:idrac:open", "oob:kvm:open",
                        "bmc:web:open", "bmc:vnc:open", "bmc:kvm:open",
                        # Login-node workload console (masked users; no
                        # reveal or policy authority).
                        "workload:view"),
    "cops-power" = c("bmc:view", "bmc:power", "sol:view",
                     "sol:interactive", "bmc:console",
                     # OOB control plane: full FreeIPMI power/SEL/SOL surface.
                     "oob:view", "oob:power:status", "oob:power:on",
                     "oob:power:off", "oob:power:reset", "oob:power:cycle",
                     "oob:sel:read", "oob:sel:clear",
                     "oob:sol:open", "oob:idrac:open", "oob:kvm:open",
                     "bmc:web:open", "bmc:vnc:open", "bmc:kvm:open"),
    "cops-notify-admin" = c("notifications:view", "notifications:manage",
                             "notifications:test"),
    # Custom rules are remote command fan-out, not ordinary notification
    # administration. Keep their authority in a separate Linux group.
    "cops-custom-rule-admin" = c("notifications:view", "custom-rules:manage",
                                  "custom-rules:execute"),
    "cops-auth-admin" = c("auth:users:view", "auth:users:manage",
                          "auth:enrollment", "auth:reset", "auth:audit:view",
                          "auth:mail:view", "auth:mail:test", "auth:sessions:revoke",
                          "security:manage"),
    # Deployment administration: BMC credential profiles, backups, inventory
    # import — separate authority from user/auth management.
    "cops-config-admin" = c("config:admin", "bmc:creds:manage",
                            "backup:manage", "inventory:import",
                            "inventory:view", "inventory:commission"),
    # Target Agent platform: agent fleet, enrollment, identity, updates and
    # host lifecycle.  Kept in a dedicated group — membership in cops-admin
    # is not required and BMC power stays a separate authority.
    "cops-agent-admin" = c("agent:read", "agent:enroll", "agent:manage",
                           "agent:update", "agent:profile:manage",
                           "identity:read", "identity:manage",
                           "user:activity:read", "host:reboot", "host:shutdown",
                           "vm:read", "vm:control",
                           "workload:view", "workload:users:reveal",
                           "workload:policy:manage", "workload:finding:ack",
                           "workload:finding:suppress"),
    "cops-agent-viewer" = c("agent:read", "identity:read", "vm:read",
                            "workload:view"),
    "cops-admin" = "*",
    "root" = "*",
    "pioneer-users" = c("cluster:pioneer:view"),
    "pioneer-operators" = c("cluster:pioneer:view", "cluster:pioneer:operate"),
    "markov3-users" = c("cluster:markov3:view"),
    "markov3-operators" = c("cluster:markov3:view", "cluster:markov3:operate")
  )
}

#' Load permission mapping from config/permissions.yml or use defaults.
cops_permission_map <- function() {
  path <- file.path("config", "permissions.yml")
  if (file.exists(path)) {
    return(cops_app_cache_file("permissions_map", path, function(p) {
      tryCatch({
        cfg <- config::get(file = p)
        if (!is.null(cfg$permissions)) return(cfg$permissions)
      }, error = function(e) {
        warning("Failed to load config/permissions.yml: ", conditionMessage(e))
      })
      cops_default_permission_map()
    }))
  }
  cops_default_permission_map()
}

#' Capability set for a configured service principal.
#'
#' `service:<name>` actors are NOT Linux accounts: they are automation
#' identities defined in the service-principals file
#' (site$service_principals_file / COPS_SERVICE_PRINCIPALS_FILE).  The file
#' maps name -> {secret_sha256, capabilities} — the secret is verified at
#' the API boundary (bin/cops-api); inside a trusted backend process the
#' actor string alone selects the principal's fixed capability set.  A
#' name absent from the file yields NO capabilities — service identities
#' cannot be invented by callers.
cops_service_principal_caps <- function(actor) {
  name <- sub("^service:", "", as.character(actor %||% "")[1L])
  if (!nzchar(name) || !grepl("^[A-Za-z0-9._-]{1,64}$", name)) {
    return(character(0))
  }
  path <- Sys.getenv("COPS_SERVICE_PRINCIPALS_FILE", "")
  if (!nzchar(path)) {
    path <- tryCatch(cops_site()$service_principals_file,
                     error = function(e) "")
  }
  if (!nzchar(path)) path <- "/etc/cops-hpc-ops/service-principals.json"
  cfg <- tryCatch(
    jsonlite::fromJSON(path, simplifyVector = FALSE),
    error = function(e) NULL)
  ent <- if (is.list(cfg)) cfg[[name]] else NULL
  caps <- if (is.list(ent)) ent$capabilities else NULL
  caps <- as.character(caps %||% character(0))
  caps <- caps[nzchar(caps)]
  if ("*" %in% caps) return("*")
  unique(caps)
}

#' TRUE when the actor string is a service-principal reference.
cops_is_service_principal <- function(actor) {
  grepl("^service:[A-Za-z0-9._-]{1,64}$", as.character(actor %||% "")[1L])
}

#' Return the configured per-user superusers (always "*").
cops_superusers <- function() {
  env <- Sys.getenv("COPS_SUPERUSERS",
                    if (exists("cops_site")) cops_site()$superusers else "")
  cfg <- cops_auth_cfg("permissions", "superusers") %||% character(0)
  c(
    unlist(strsplit(env, "[,[:space:]]+"), use.names = FALSE),
    as.character(cfg)
  )
}

#' Check whether a user has a specific capability.
#' Always FALSE if BANNED (caller should check access state first).
cops_user_has_capability <- function(username, capability) {
  u <- cops_validate_username(username)
  if (is.null(u)) return(FALSE)
  if (!identical(tryCatch(cops_user_access_state(u, ensure = FALSE),
                          error = function(e) "DENIED"), "ALLOWED")) return(FALSE)
  if (!isTRUE(tryCatch(cops_server_user_exists(u), error = function(e) FALSE))) return(FALSE)
  if (!isTRUE(tryCatch(cops_password_is_active(u), error = function(e) FALSE))) return(FALSE)
  caps <- cops_user_capabilities(u)
  if (length(caps) == 1 && caps == "*") return(TRUE)
  capability %in% caps
}

#' Backward-compatible role-to-capability shim for existing cops_guard calls.
cops_role_capabilities <- function(role) {
  switch(tolower(role),
    "admin" = "*",
    "operator" = c("dashboard:view", "racks:view", "nodes:view",
                   "sensors:view", "inventory:view", "jobs:view",
                   "jobs:details",
                   "node:drain", "node:resume", "collection:run"),
    c("dashboard:view", "racks:view", "nodes:view",
      "sensors:view", "inventory:view")
  )
}

#' Check if a user is authorized for a capability, including admin fallback.
cops_authorize <- function(username, capability) {
  caps <- cops_user_capabilities(username)
  if (length(caps) == 1 && caps == "*") return(TRUE)
  if (length(capability) == 1) return(capability %in% caps)
  any(capability %in% caps)
}

#' Cluster names granted by cluster:<name>:view/operate capabilities.
cops_capability_clusters <- function(capabilities) {
  caps <- as.character(capabilities %||% character(0))
  matches <- regexec("^cluster:([A-Za-z0-9._-]+):(view|operate)$", caps, perl = TRUE)
  values <- regmatches(caps, matches)
  clusters <- vapply(Filter(function(x) length(x) == 3L, values), `[[`, "", 2L)
  sort(unique(tolower(clusters[nzchar(clusters)])))
}

cops_capabilities_global_data_view <- function(capabilities) {
  caps <- as.character(capabilities %||% character(0))
  identical(caps, "*") || any(c(
    "dashboard:view", "racks:view", "nodes:view", "sensors:view",
    "inventory:view", "jobs:view", "collection:run"
  ) %in% caps)
}

cops_capabilities_include <- function(capabilities, capability) {
  caps <- as.character(capabilities %||% character(0))
  identical(caps, "*") || capability %in% caps
}

#' Remove fields that belong to a more privileged read capability.
#'
#' Cluster view/operate grants retain complete records only for nodes in the
#' named cluster. Global read grants remain composable: for example, nodes:view
#' alone must not silently disclose job identities, BMC addresses, or hardware
#' telemetry merely because those fields share a JSON record with node identity.
#' This per-node decision matters when a user has both a fleet-wide basic grant
#' and a richer cluster-scoped grant.
cops_redact_snapshot_fields <- function(data, capabilities) {
  if (is.null(data) || !is.list(data$nodes)) return(data)
  caps <- as.character(capabilities %||% character(0))
  allowed_clusters <- cops_capability_clusters(caps)
  admin <- identical(caps, "*")
  global_jobs <- cops_capabilities_include(caps, "jobs:view")
  global_jobs_details <- cops_capabilities_include(caps, "jobs:details")
  global_sensors <- cops_capabilities_include(caps, "sensors:view")
  global_inventory <- any(c("inventory:view", "racks:view", "bmc:view") %in% caps)

  data$nodes <- lapply(data$nodes, function(node) {
    if (!is.list(node)) return(node)
    node_cluster <- tryCatch(
      tolower(trimws(as.character(node$cluster %||% "")[1L])),
      error = function(error) ""
    )
    cluster_unrestricted <- length(allowed_clusters) > 0L &&
      !is.na(node_cluster) && nzchar(node_cluster) && node_cluster %in% allowed_clusters
    unrestricted <- admin || cluster_unrestricted
    allow_jobs <- unrestricted || global_jobs
    allow_jobs_details <- unrestricted || global_jobs_details
    allow_sensors <- unrestricted || global_sensors
    allow_inventory <- unrestricted || global_inventory
    if (!allow_jobs) {
      node$jobs <- NULL
      if (!is.null(node$slurm) && is.list(node$slurm)) {
        for (field in c("active_jobs", "users", "cpu_allocated",
                        "memory_allocated_mb", "gpu_allocated")) {
          node$slurm[[field]] <- NULL
        }
      }
      if (!is.null(node$sources) && !is.null(node$sources$slurm) &&
          !is.null(node$sources$slurm$data) && is.list(node$sources$slurm$data)) {
        node$sources$slurm$data$jobs <- list()
        node$sources$slurm$data$users <- NULL
        node$sources$slurm$data$active_jobs <- NULL
      }
    } else if (!allow_jobs_details) {
      # Job command line and working directory expose research detail; strip
      # them from users without the jobs:details capability.
      redact_job_details <- function(j) {
        if (!is.list(j)) return(j)
        j$command <- NULL
        j$work_dir <- NULL
        j
      }
      if (!is.null(node$jobs)) node$jobs <- lapply(node$jobs, redact_job_details)
      if (!is.null(node$sources) && !is.null(node$sources$slurm) &&
          !is.null(node$sources$slurm$data) && is.list(node$sources$slurm$data) &&
          !is.null(node$sources$slurm$data$jobs)) {
        node$sources$slurm$data$jobs <- lapply(node$sources$slurm$data$jobs, redact_job_details)
      }
    }
    if (!allow_sensors) {
      for (field in c("temperatures", "sensors", "sdr", "fru", "sel",
                      "mc_info", "node_telemetry", "gpu")) {
        node[[field]] <- NULL
      }
      if (!is.null(node$bmc) && is.list(node$bmc)) {
        for (field in c("temperatures", "sensors", "sdr", "fans", "fru",
                        "sel", "mc_info")) node$bmc[[field]] <- NULL
      }
      if (!is.null(node$sources) && !is.null(node$sources$ssh) &&
          is.list(node$sources$ssh)) node$sources$ssh$hardware <- list()
      if (!allow_inventory) node$hardware <- NULL
    }
    if (!allow_inventory) {
      for (field in c("bmc_ip", "ipmi_ip", "bmc_user", "inventory")) node[[field]] <- NULL
      if (!is.null(node$bmc) && is.list(node$bmc)) node$bmc$bmc_ip <- NULL
      if (!is.null(node$sources) && !is.null(node$sources$ipmi) &&
          is.list(node$sources$ipmi)) {
        node$sources$ipmi$bmc_ip <- NULL
        node$sources$ipmi$bmc_user <- NULL
      }
    }
    node
  })
  data
}

#' Apply capability scope before a snapshot reaches any Shiny output.
#'
#' Global data viewers receive the full snapshot. Cluster-only viewers receive
#' only nodes and rack slots in their permitted clusters. Administrative roles
#' without data-view authority receive an empty operational snapshot.
cops_filter_snapshot_for_capabilities <- function(data, capabilities) {
  if (is.null(data)) return(NULL)
  if (cops_capabilities_global_data_view(capabilities)) {
    return(cops_redact_snapshot_fields(data, capabilities))
  }

  allowed_clusters <- cops_capability_clusters(capabilities)
  nodes <- if (is.list(data$nodes)) data$nodes else list()
  keep <- if (length(allowed_clusters)) vapply(nodes, function(node) {
    cluster <- tolower(trimws(as.character(node$cluster %||% "")[1]))
    nzchar(cluster) && cluster %in% allowed_clusters
  }, logical(1)) else logical(length(nodes))
  scoped_nodes <- nodes[keep]

  identifiers <- unique(tolower(unlist(lapply(names(scoped_nodes), function(key) {
    node <- scoped_nodes[[key]]
    values <- c(key, node$node, node$hostname,
                node$ssh_host, node$slurm_name)
    values <- trimws(as.character(values[!vapply(values, is.null, logical(1))]))
    c(values[nzchar(values)], sub("t(?=[0-9]+$)", "", values[nzchar(values)], perl = TRUE))
  }), use.names = FALSE)))

  empty_slot <- function(slot) {
    list(ru = slot$ru %||% NULL, kind = "empty", device = NULL,
         is_server = FALSE, is_origin = TRUE, height = 1L,
         cluster = NULL, node_class = NULL)
  }
  racks <- list()
  if (is.list(data$racks)) {
    for (rack_name in names(data$racks)) {
      rack <- data$racks[[rack_name]]
      slots <- rack$slots %||% list()
      slot_allowed <- vapply(slots, function(slot) {
        device <- tolower(trimws(as.character(slot$device %||% "")[1]))
        nzchar(device) && device %in% identifiers
      }, logical(1))
      if (!any(slot_allowed)) next
      rack$slots <- Map(function(slot, allowed) if (allowed) slot else empty_slot(slot),
                        slots, slot_allowed)
      rack$pdu_slots <- list()
      origins <- vapply(rack$slots, function(slot)
        isTRUE(slot$is_server) && isTRUE(slot$is_origin), logical(1))
      rack$server_count <- sum(origins)
      # Rack-level draw and PDU slots are intentionally removed for
      # cluster-scoped viewers; the rack view only shows the permitted nodes.
      rack$power_w <- NULL
      rack$power_servers_reporting <- 0L
      rack$power_servers_missing <- rack$server_count
      racks[[rack_name]] <- rack
    }
  }

  meta <- list(
    generated_at = data$meta$generated_at %||% data$generated_at %||% NULL,
    node_count = length(scoped_nodes),
    capability_scope = if (length(allowed_clusters)) allowed_clusters else "none",
    generation_id = cops_or_dash(data$generation_id,
                                 cops_or_dash(data$meta$generation_id, ""))
  )
  scoped <- list(
    nodes = scoped_nodes,
    racks = racks,
    not_placed = intersect(as.character(data$not_placed %||% character(0)), names(scoped_nodes)),
    issues = list(),
    generated_at = data$generated_at %||% meta$generated_at,
    generation_id = meta$generation_id,
    meta = meta
  )
  cops_redact_snapshot_fields(scoped, capabilities)
}

#' Return the complete set of known COPS capability strings.
#' Derived from the default permission map, the config file mapping, and
#' the role capability shim so the permission editor always stays in sync.
cops_all_capabilities <- function() {
  pmap <- cops_permission_map()
  vals <- unlist(pmap, use.names = FALSE)
  vals <- as.character(vals)
  vals <- vals[vals != "*"]
  role_caps <- c(cops_role_capabilities("admin"), cops_role_capabilities("operator"))
  # Expose the role markers themselves in the Users and Access UI so an
  # administrator can grant the full admin/operator/root role without selecting
  # every individual capability.
  role_markers <- c("admin", "operator", "root")
  all <- sort(unique(c(vals, role_caps, role_markers)))
  all[nzchar(all) & all != "*"]
}

#' List per-user COPS application capabilities persisted in the auth DB.
cops_user_extra_capabilities <- function(username, con = NULL) {
  u <- cops_validate_username(username)
  if (is.null(u)) return(character(0))
  close_con <- is.null(con)
  con <- if (close_con) cops_auth_db() else con
  on.exit(if (close_con) cops_auth_db_close(con), add = TRUE)

  rows <- DBI::dbGetQuery(con,
    "SELECT capability FROM user_capabilities WHERE username = :u ORDER BY capability",
    list(u = u))
  if (nrow(rows) == 0) return(character(0))
  as.character(rows$capability)
}

#' Return all effective capabilities for a user: Linux group-derived
#' capabilities plus application-level per-user capabilities.
cops_user_roles <- function(username) {
  if (!exists("cops_validate_username", mode = "function")) return("viewer")
  u <- tryCatch(cops_validate_username(username), error = function(e) NULL)
  if (is.null(u)) return("viewer")
  if (!exists("cops_user_capabilities", mode = "function")) return("viewer")
  caps <- tryCatch(cops_user_capabilities(u), error = function(e) NULL)
  if (length(caps) == 1L && caps == "*") return("admin")
  if (exists("cops_capabilities_to_role", mode = "function")) {
    role <- tryCatch(cops_capabilities_to_role(caps), error = function(e) NULL)
    if (!is.null(role) && nzchar(role)) return(role)
  }
  "viewer"
}

#' TTL (seconds) for the per-process capability memo below.
COPS_CAPS_MEMO_SEC <- 5

# Short-lived in-process capability memo — one entry per resolved actor.
# cops_user_capabilities() runs on EVERY authenticated request and the
# uncached path pays an `id -nG` subprocess plus an auth-DB read.  The
# result is a pure function of slow-moving inputs (Linux group membership,
# user_capabilities rows, config/permissions.yml, the superuser list), so
# a few-second memo is safe — with one documented tradeoff: an out-of-band
# change to any of those inputs can lag enforcement by up to the TTL
# (revocation lag).  Grants written through cops_user_capabilities_set()
# evict the user immediately, so the in-app write path has no lag at all.
# Callers that pass a pre-resolved `groups`/`con` (the login context)
# always bypass the memo.
.cops_caps_memo <- new.env(parent = emptyenv())

cops_caps_memo_forget <- function(username = NULL) {
  if (is.null(username)) {
    rm(list = ls(.cops_caps_memo, all.names = TRUE),
       envir = .cops_caps_memo)
  } else {
    key <- as.character(username)[1L]
    if (!is.na(key) && exists(key, envir = .cops_caps_memo,
                              inherits = FALSE))
      rm(list = key, envir = .cops_caps_memo)
  }
  invisible(TRUE)
}

cops_user_capabilities <- function(username, groups = NULL, con = NULL) {
  memoize <- is.null(groups) && is.null(con)
  key <- as.character(username %||% "")[1L]
  if (memoize && !is.na(key)) {
    hit <- .cops_caps_memo[[key]]
    if (!is.null(hit) &&
        (as.numeric(Sys.time()) - hit$t) < COPS_CAPS_MEMO_SEC)
      return(hit$v)
  }
  v <- cops_user_capabilities_compute(username, groups, con)
  # Store the epoch as numeric — `as.numeric(Sys.time()) - hit$t` on a
  # POSIXct stamp errors ("can only subtract from POSIXt"), which
  # cops_is_permitted()'s tryCatch converts to deny-all on every hit.
  if (memoize && !is.na(key))
    .cops_caps_memo[[key]] <- list(v = v, t = as.numeric(Sys.time()))
  v
}

cops_user_capabilities_compute <- function(username, groups = NULL, con = NULL) {
  # Service principals are not Linux accounts — resolve their configured
  # capability set before username validation would reject the prefix.
  if (cops_is_service_principal(username)) {
    return(cops_service_principal_caps(username))
  }
  u <- cops_validate_username(username)
  if (is.null(u)) return(character(0))

  # Per-user superuser override
  if (u %in% cops_superusers()) return("*")

  # groups/con may be pre-resolved by the consolidated auth context so one
  # login performs a single `id` lookup and a single DB open.
  if (is.null(groups)) groups <- cops_get_server_groups(u)
  own <- is.null(con)
  if (own) con <- cops_auth_db()
  on.exit(if (own) cops_auth_db_close(con))

  extra <- cops_user_extra_capabilities(u, con)

  pmap <- cops_permission_map()
  caps <- character(0)

  for (g in groups) {
    if (g %in% names(pmap)) {
      entry <- pmap[[g]]
      if (length(entry) == 1 && as.character(entry) == "*") {
        return("*")
      }
      caps <- c(caps, as.character(entry))
    }
  }

  cops_expand_capabilities(c(caps, extra))
}

#' Expand role-marker capabilities into their real capability set.
#' "admin" and "root" both expand to the wildcard "*".
#' "operator" expands to the operator role capability set.
#' Any other string is returned unchanged.
cops_expand_role_capability <- function(cap) {
  cap <- as.character(cap)[1L]
  if (is.na(cap) || !nzchar(cap)) return(character(0))
  if (cap %in% c("admin", "root")) return("*")
  if (cap == "operator") return(cops_role_capabilities("operator"))
  cap
}

#' Deprecated capability aliases — a stored legacy grant also satisfies its
#' canonical replacement.  "bmc:kvm:open"/"oob:kvm:open" (retired KVM
#' console names) grant "bmc:vnc:open"; the reverse is NOT implied at the
#' capability layer (new grants do not masquerade as old ones).
COPS_CAPABILITY_DEPRECATED_ALIASES <- list(
  "bmc:vnc:open" = c("bmc:kvm:open", "oob:kvm:open"),
  "bmc:web:open" = c("oob:idrac:open")
)

#' Expand a vector of stored capabilities/role markers.
#' Returns "*" as soon as any marker maps to the wildcard, otherwise a sorted
#' unique vector of concrete capabilities.  Deprecated capability aliases
#' expand to their canonical replacement so legacy grants keep working.
cops_expand_capabilities <- function(caps) {
  caps <- as.character(caps)
  expanded <- character(0)
  for (c in caps) {
    e <- cops_expand_role_capability(c)
    if (length(e) == 1L && e == "*") return("*")
    expanded <- c(expanded, e)
  }
  expanded <- unique(expanded[nzchar(expanded)])
  # Grant canonical capabilities implied by deprecated aliases.
  implied <- unlist(lapply(names(COPS_CAPABILITY_DEPRECATED_ALIASES),
    function(canon) {
      if (any(COPS_CAPABILITY_DEPRECATED_ALIASES[[canon]] %in% expanded)) canon
      else character(0)
    }), use.names = FALSE)
  sort(unique(c(expanded, implied)))
}

#' Set the per-user COPS application capabilities.
#' Replaces the existing extra capabilities for the user with the supplied
#' vector. Requires auth:users:manage capability to be enforced by the caller.
cops_user_capabilities_set <- function(username, capabilities, actor = "", reason = "") {
  u <- cops_validate_username(username)
  if (is.null(u)) stop("Invalid username")
  if (!cops_server_user_exists(u)) stop("Linux user does not exist")

  capabilities <- as.character(capabilities)
  capabilities <- unique(trimws(capabilities[nzchar(capabilities)]))
  delegable <- cops_all_capabilities()
  invalid <- setdiff(capabilities, delegable)
  if (length(invalid)) {
    stop("Capability is not delegable: ", paste(invalid, collapse = ", "))
  }
  actor_name <- cops_validate_username(actor)
  if (!is.null(actor_name)) {
    actor_caps <- cops_user_capabilities(actor_name)
    actor_is_admin <- length(actor_caps) == 1L && identical(actor_caps, "*")
    if (!actor_is_admin && any(!capabilities %in% actor_caps)) {
      stop("Cannot delegate a capability the actor does not possess")
    }
  }

  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  DBI::dbBegin(con)
  tryCatch({
    DBI::dbExecute(con, "DELETE FROM user_capabilities WHERE username = :u", list(u = u))

    now <- cops_ts()

    if (length(capabilities) > 0) {
      for (cap in capabilities) {
        DBI::dbExecute(con,
          "INSERT INTO user_capabilities (username, capability, granted_at, granted_by, reason)
           VALUES (:u, :c, :t, :a, :r)",
          list(u = u, c = cap, t = now, a = actor, r = reason))
      }
    }

    DBI::dbCommit(con)
  }, error = function(e) {
    DBI::dbRollback(con)
    stop(e)
  })

  cops_caps_memo_forget(u)

  cops_auth_audit_log("USER_PERMISSIONS_UPDATED", actor = actor, target_user = u,
                      result = paste(capabilities, collapse = ","),
                      reason = reason,
                      metadata = list(capabilities = capabilities))
  invisible(TRUE)
}

#' List all per-user capability grants with optional username filter.
cops_user_capabilities_list <- function(query = "", limit = 200L) {
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  sql <- "SELECT * FROM user_capabilities"
  params <- list()
  if (nzchar(query)) {
    sql <- paste(sql, "WHERE username LIKE :q OR capability LIKE :q")
    params$q <- paste0("%", tolower(query), "%")
  }
  sql <- paste(sql, "ORDER BY username, capability LIMIT :lim")
  params$lim <- as.integer(limit)
  DBI::dbGetQuery(con, sql, params)
}
