# =============================================================================
# R/workload_policy.R — login-node workload policy engine
#
# Pure configuration + evaluation layer: no transport, no UI.  The sweep
# (R/services/workload_service.R) records samples via R/workload_store.R,
# then calls cops_workload_evaluate() to transition findings and
# cops_workload_notify() to emit notification events.
#
# CPU thresholds are ps lifetime-average percent of ONE core —
# cpu_pct = cputime/elapsed * 100; 150 means 1.5 cores sustained on
# average, not an instantaneous spike.
# =============================================================================

COPS_WORKLOAD_POLICY_TYPES <- c("cpu", "memory", "long_running", "gpu",
                                "ai_workload", "user_cpu", "user_memory")
COPS_WORKLOAD_CONFIDENCE <- c(low = 1L, medium = 2L, high = 3L)
COPS_WORKLOAD_STATES <- c("pending", "firing", "recovering", "resolved",
                          "acknowledged", "suppressed")

COPS_WORKLOAD_POLICY_DEFAULTS <- list(
  enabled = TRUE,
  poll_interval_s = 120L,
  retention = list(samples_days = 7L, findings_days = 90L),
  scope = list(
    protected_profiles = list("cluster-login", "cluster-head"),
    protected_nodes = list(),
    excluded_nodes = list()),
  exemptions = list(
    system_uid_below = 1000L,
    users = list(),
    commands = list("sshd", "bash", "zsh", "tmux", "screen", "vim",
                    "emacs", "less", "rsync", "scp", "sftp-server", "tail",
                    "slurmd", "slurmctld", "munged", "systemd", "sssd_be"),
    slurm_step_parents = TRUE),
  ai_signatures = list(
    list(comm = "ollama", confidence = "high", label = "Ollama inference server"),
    list(comm = "ollama_llama_server", confidence = "high", label = "Ollama runner"),
    list(comm = "llama-server", confidence = "high", label = "llama.cpp server"),
    list(comm = "llama-cli", confidence = "medium", label = "llama.cpp CLI"),
    list(comm = "vllm", confidence = "high", label = "vLLM"),
    list(comm = "text-generation-launcher", confidence = "high", label = "HF TGI"),
    list(comm = "tritonserver", confidence = "high", label = "Triton inference server"),
    list(comm = "koboldcpp", confidence = "medium", label = "KoboldCpp"),
    list(comm = "lmstudio", confidence = "medium", label = "LM Studio"),
    list(comm = "localai", confidence = "medium", label = "LocalAI"),
    # AI agent CLIs observed as real workloads on protected nodes — a
    # bare node/python comm is NOT evidence: generic runtimes stay
    # "compute" by resource shape, never "possible AI".
    list(comm = "claude", confidence = "medium", label = "Claude Code agent"),
    list(comm = "codex", confidence = "medium", label = "Codex agent"),
    list(comm = "aider", confidence = "medium", label = "Aider agent"),
    list(comm = "llm", confidence = "medium", label = "llm CLI")),
  policies = list(
    list(id = "login_cpu", type = "cpu", enabled = TRUE, severity = "HIGH",
         threshold = 150, min_duration_s = 600,
         trigger_persistence_s = 300, recovery_persistence_s = 300,
         cooldown_s = 3600, dry_run = FALSE,
         recipient_group = "administrators"),
    list(id = "login_memory", type = "memory", enabled = TRUE,
         severity = "HIGH", threshold = 16, min_duration_s = 300,
         trigger_persistence_s = 300, recovery_persistence_s = 300,
         cooldown_s = 3600, dry_run = FALSE,
         recipient_group = "administrators"),
    list(id = "login_long_running", type = "long_running", enabled = TRUE,
         severity = "WARNING", threshold = 50, min_duration_s = 14400,
         trigger_persistence_s = 600, recovery_persistence_s = 300,
         cooldown_s = 86400, dry_run = FALSE,
         recipient_group = "administrators"),
    list(id = "login_user_cpu", type = "user_cpu", enabled = TRUE,
         severity = "WARNING", threshold = 400, min_duration_s = 0,
         trigger_persistence_s = 600, recovery_persistence_s = 300,
         cooldown_s = 3600, dry_run = FALSE,
         recipient_group = "administrators"),
    list(id = "login_ai_workload", type = "ai_workload", enabled = TRUE,
         severity = "WARNING", threshold = 0, min_duration_s = 120,
         trigger_persistence_s = 300, recovery_persistence_s = 300,
         cooldown_s = 86400, dry_run = TRUE,
         recipient_group = "administrators", min_confidence = "medium"),
    list(id = "login_gpu", type = "gpu", enabled = FALSE,
         severity = "HIGH", threshold = 20, min_duration_s = 300,
         trigger_persistence_s = 300, recovery_persistence_s = 300,
         cooldown_s = 3600, dry_run = FALSE,
         recipient_group = "administrators")),
  notifications = list(max_events_per_cycle = 20L)
)

cops_workload_policies_path <- function() {
  tryCatch(cops_or_dash(cops_site()$workload_policies, ""),
           error = function(e) "")
}

#' Load + merge + normalize + validate.  Returns list(ok, errors, cfg)
#' where cfg is the merged config even when validation fails (callers
#' inspect ok first).
cops_workload_policies <- function() {
  path <- cops_workload_policies_path()
  loaded <- NULL
  load_err <- ""
  if (nzchar(path) && file.exists(path)) {
    loaded <- tryCatch(yaml::read_yaml(path),
                       error = function(e) { load_err <<- conditionMessage(e)
                                             NULL })
  }
  cfg <- cops_merge_config(COPS_WORKLOAD_POLICY_DEFAULTS, loaded %||% list())
  cfg <- cops_workload_policies_normalize(cfg)
  val <- cops_workload_policies_validate(cfg)
  errors <- val$errors
  if (nzchar(load_err)) errors <- c(errors,
    paste0("cannot read ", path, ": ", load_err))
  list(ok = length(errors) == 0L, errors = errors, cfg = cfg,
       path = path)
}

#' Normalize shapes after merge: lists → atomic vectors, canonical
#' profiles via cops_profile_normalize, lowercase comm keys.
cops_workload_policies_normalize <- function(cfg) {
  flat <- function(x) {
    x <- unlist(x %||% list(), use.names = FALSE)
    if (is.null(x)) character(0) else as.character(x)
  }
  normalize_profile <- function(p) {
    p <- tolower(trimws(as.character(p)))
    if (!nzchar(p)) return(NA_character_)
    if (exists("cops_profile_normalize", mode = "function")) {
      np <- tryCatch(cops_profile_normalize(p), error = function(e) NULL)
      if (!is.null(np) && length(np) && !is.na(np[1L])) return(as.character(np[1L]))
    }
    p
  }
  scope <- cfg$scope %||% list()
  scope$protected_profiles <- unique(c(na.omit(vapply(
    flat(scope$protected_profiles), normalize_profile, character(1)))))
  scope$protected_nodes <- unique(flat(scope$protected_nodes))
  scope$excluded_nodes <- unique(flat(scope$excluded_nodes))
  cfg$scope <- scope

  ex <- cfg$exemptions %||% list()
  ex$commands <- flat(ex$commands)
  users <- ex$users %||% list()
  ex$users <- lapply(users, function(u) {
    if (is.list(u)) u else list(user = as.character(u)[1L])
  })
  ex$slurm_step_parents <- isTRUE(ex$slurm_step_parents)
  cfg$exemptions <- ex

  sigs <- cfg$ai_signatures %||% list()
  cfg$ai_signatures <- lapply(sigs, function(s) {
    s$comm <- tolower(as.character(s$comm)[1L])
    s$confidence <- tolower(cops_or_dash(s$confidence, ""))
    s
  })

  pols <- cfg$policies %||% list()
  cfg$policies <- lapply(pols, function(p) {
    p$id <- cops_or_dash(p$id, "")
    p$type <- tolower(cops_or_dash(p$type, ""))
    p$enabled <- isTRUE(p$enabled)
    p$dry_run <- isTRUE(p$dry_run)
    p$severity <- toupper(cops_or_dash(p$severity, "WARNING"))
    if (!is.null(p$min_confidence))
      p$min_confidence <- tolower(cops_or_dash(p$min_confidence, ""))
    p
  })
  cfg
}

#' Structural validation — every problem is reported, none thrown.
cops_workload_policies_validate <- function(cfg) {
  add <- character(0); push <- function(...) add <<- c(add, sprintf(...))
  bool <- function(v) isTRUE(v) || identical(v, FALSE)
  num <- function(v) is.numeric(v) && length(v) == 1L && is.finite(v)

  if (!is.list(cfg)) return(list(ok = FALSE, errors = "config is not a mapping"))
  if (!bool(cfg$enabled)) push("enabled must be true or false")
  if (!num(cfg$poll_interval_s)) {
    push("poll_interval_s must be a number")
  } else if (cfg$poll_interval_s < 30) {
    push("poll_interval_s must be >= 30")
  }
  ret <- cfg$retention %||% list()
  for (f in c("samples_days", "findings_days"))
    if (!num(ret[[f]]) || ret[[f]] < 1) push("retention.%s must be a positive number", f)
  scope <- cfg$scope %||% list()
  for (f in c("protected_profiles", "protected_nodes", "excluded_nodes")) {
    v <- scope[[f]]
    if (!is.null(v) && !is.character(v) && !is.list(v))
      push("scope.%s must be a list of names", f)
  }
  if (exists("COPS_PROFILES", mode = "any") && is.character(scope$protected_profiles)) {
    bad <- setdiff(scope$protected_profiles, names(COPS_PROFILES))
    if (length(bad)) push("scope.protected_profiles has unknown profiles: %s",
                          paste(bad, collapse = ", "))
  }
  ex <- cfg$exemptions %||% list()
  if (!num(ex$system_uid_below) || ex$system_uid_below < 0)
    push("exemptions.system_uid_below must be a nonnegative number")
  if (!is.null(ex$commands) && !is.character(ex$commands) && !is.list(ex$commands))
    push("exemptions.commands must be a list of names")
  for (u in ex$users %||% list()) {
    if (!is.list(u) || !nzchar(cops_or_dash(u$user, "")))
      push("exemptions.users entries need a user field")
    if (!is.null(u$expires) && !is.na(u$expires) && nzchar(as.character(u$expires)) &&
        is.na(as.numeric(as.POSIXct(as.character(u$expires), tz = "UTC",
                                    tryFormats = c("%Y-%m-%dT%H:%M:%S%z",
                                                   "%Y-%m-%dT%H:%M:%SZ",
                                                   "%Y-%m-%d %H:%M:%S")))))
      push("exemptions.users entry for %s has unparsable expires",
           cops_or_dash(u$user, "?"))
  }
  for (s in cfg$ai_signatures %||% list()) {
    if (!is.list(s) || !nzchar(cops_or_dash(s$comm, "")))
      { push("ai_signatures entry missing comm"); next }
    if (!tolower(cops_or_dash(s$confidence, "")) %in% names(COPS_WORKLOAD_CONFIDENCE))
      push("ai_signature %s confidence must be low|medium|high", s$comm)
  }
  ids <- character(0)
  for (p in cfg$policies %||% list()) {
    pid <- cops_or_dash(p$id, "")
    if (!nzchar(pid)) { push("policy missing id"); next }
    if (pid %in% ids) push("duplicate policy id %s", pid)
    ids <- c(ids, pid)
    if (!tolower(cops_or_dash(p$type, "")) %in% COPS_WORKLOAD_POLICY_TYPES)
      push("policy %s has invalid type %s", pid, cops_or_dash(p$type, ""))
    if (!toupper(cops_or_dash(p$severity, "")) %in%
        c("INFO", "WARNING", "HIGH", "CRITICAL"))
      push("policy %s severity must be INFO|WARNING|HIGH|CRITICAL", pid)
    for (f in c("threshold", "min_duration_s", "trigger_persistence_s",
                "recovery_persistence_s", "cooldown_s")) {
      if (is.null(p[[f]])) next
      if (!num(p[[f]])) { push("policy %s %s must be a number", pid, f); next }
      if (p[[f]] < 0) push("policy %s %s must be nonnegative", pid, f)
    }
    if (!is.null(p$min_confidence) &&
        !tolower(cops_or_dash(p$min_confidence, "")) %in% names(COPS_WORKLOAD_CONFIDENCE))
      push("policy %s min_confidence must be low|medium|high", pid)
  }
  m <- cfg$notifications$max_events_per_cycle
  if (!is.null(m) && (!num(m) || m < 1))
    push("notifications.max_events_per_cycle must be a positive number")
  list(ok = length(add) == 0L, errors = add)
}

#' Validate then atomically write (temp -> rename, 0600) with an audit row.
cops_workload_policies_save <- function(cfg, actor = "system") {
  cfg <- cops_workload_policies_normalize(cfg)
  val <- cops_workload_policies_validate(cfg)
  if (!isTRUE(val$ok)) {
    warning("[COPS][workload] ", paste(val$errors, collapse = "; "))
    return(list(ok = FALSE, errors = val$errors))
  }
  path <- cops_workload_policies_path()
  if (!nzchar(path)) return(list(ok = FALSE, errors = "workload_policies path unset"))
  res <- tryCatch({
    dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
    tmp <- tempfile("workload-policies-", tmpdir = dirname(path))
    yaml::write_yaml(cfg, tmp)
    if (!Sys.chmod(tmp, mode = "0600")) stop("cannot protect policy file")
    if (!file.rename(tmp, path)) stop("cannot atomically replace policy file")
    TRUE
  }, error = function(e) {
    warning("[COPS][workload] failed to save ", path, ": ", conditionMessage(e))
    FALSE
  })
  if (!isTRUE(res)) return(list(ok = FALSE, errors = "write failed"))
  if (exists("cops_audit_log", mode = "function"))
    tryCatch(cops_audit_log("workload.policy.save", target = path,
                            result = "ok", actor = actor, email = FALSE),
             error = function(e) NULL)
  list(ok = TRUE, errors = character(0), path = path)
}

#' Memoized agent fleet for workload read paths.  cops_agent_fleet()
#' costs a full registry scan plus a per-row status-label pass (~0.7s at
#' fleet scale) and every Overview render / nodes API call / Policies
#' render paid it — often twice per page.  Scope resolution only reads
#' hostname/profile/exclusion columns, which change on enrollment or
#' policy edits, never on heartbeat: a short TTL collapses repeat calls
#' without hiding real scope changes for long.  Callers needing live
#' liveness labels keep using cops_agent_fleet() directly.
.cops_workload_fleet_cache <- new.env(parent = emptyenv())
.cops_workload_fleet_ttl_s <- 60

cops_workload_fleet <- function(ttl_s = NULL) {
  ttl <- suppressWarnings(as.numeric(ttl_s %||%
    .cops_workload_fleet_ttl_s))
  if (!is.finite(ttl) || ttl < 0) ttl <- .cops_workload_fleet_ttl_s
  if (exists("entry", envir = .cops_workload_fleet_cache,
             inherits = FALSE)) {
    ent <- get("entry", envir = .cops_workload_fleet_cache)
    age <- as.numeric(difftime(Sys.time(), ent$at, units = "secs"))
    if (is.finite(age) && age < ttl) return(ent$fleet)
  }
  fleet <- if (exists("cops_agent_fleet", mode = "function"))
    tryCatch(cops_agent_fleet(), error = function(e) NULL) else NULL
  if (is.data.frame(fleet)) {
    assign("entry", list(fleet = fleet, at = Sys.time()),
           envir = .cops_workload_fleet_cache)
  }
  fleet
}

#' Test/ops hook — drop the memoized fleet so the next read re-scans.
cops_workload_fleet_reset <- function() {
  if (exists("entry", envir = .cops_workload_fleet_cache,
             inherits = FALSE))
    rm("entry", envir = .cops_workload_fleet_cache)
  invisible(NULL)
}

#' Resolve protected nodes from the registered agent fleet: canonical
#' profile membership ∪ protected_nodes − excluded_nodes.  `fleet` may be
#' injected for tests; it must carry at least asset_id/hostname/profile.
cops_workload_scope <- function(cfg, fleet = NULL) {
  if (is.null(fleet) && exists("cops_agent_fleet", mode = "function"))
    fleet <- cops_workload_fleet()
  if (is.null(fleet) || !is.data.frame(fleet) || !nrow(fleet)) {
    return(data.frame(asset_id = character(0), hostname = character(0),
                      profile = character(0), stringsAsFactors = FALSE))
  }
  profs <- as.character(cfg$scope$protected_profiles %||% character(0))
  extra <- as.character(cfg$scope$protected_nodes %||% character(0))
  drop <- as.character(cfg$scope$excluded_nodes %||% character(0))
  n <- nrow(fleet)
  col <- function(nm) {
    if (!nm %in% names(fleet)) return(rep("", n))
    v <- as.character(fleet[[nm]])
    v[is.na(v)] <- ""
    v
  }
  host <- col("os_hostname")
  for (nm in c("inventory_name", "hostname", "canonical_hostname",
               "asset_id")) {
    miss <- !nzchar(host)
    alt <- col(nm)
    host[miss] <- alt[miss]
  }
  canon <- if (exists("cops_profile_normalize", mode = "function")) {
    vapply(seq_len(nrow(fleet)), function(i) {
      np <- tryCatch(cops_profile_normalize(fleet$profile[i]),
                     error = function(e) NULL)
      cops_or_dash(np[1L] %||% fleet$profile[i], "")
    }, character(1))
  } else as.character(fleet$profile %||% rep("", nrow(fleet)))
  in_scope <- (canon %in% profs) | (host %in% extra)
  in_scope <- in_scope & !(host %in% drop)
  # A sample needs a node identity — a fleet row that resolves to no
  # hostname would record samples under node "" and can never be shown.
  in_scope <- in_scope & nzchar(host)
  # Full fleet rows — never a thin projection.  cops_agent_url() needs the
  # route/TLS fields to reach the agent; stripping them turns every
  # scheduled sweep into no_route.
  out <- fleet[in_scope, , drop = FALSE]
  out$hostname <- host[in_scope]
  out$profile <- canon[in_scope]
  # One sample stream per resolved host: two asset rows collapsing to the
  # same hostname (duplicate enrollment, alias collision) write split
  # samples under one node key in a single sweep — the same collected_at
  # on both then makes every MAX(collected_at) join return a tied pair.
  # Keep the first fleet row (stable fleet order) — never both.
  out[!duplicated(tolower(out$hostname)), , drop = FALSE]
}

#' One row per node from a latest-samples frame.  Samples written before
#' scope dedupe can tie on (node, collected_at), and every consumer of
#' cops_workload_latest_nodes() must collapse them the same way: newest
#' sample_id wins, output node-sorted like the GROUP BY order callers
#' historically saw.  Idempotent — safe on already-clean frames.
cops_workload_latest_dedupe <- function(df) {
  if (!is.data.frame(df) || nrow(df) < 2L) return(df)
  pick <- df
  if ("sample_id" %in% names(df))
    pick <- df[order(-suppressWarnings(as.numeric(df$sample_id))), ,
               drop = FALSE]
  out <- pick[!duplicated(pick$node), , drop = FALSE]
  out[order(tolower(out$node)), , drop = FALSE]
}

#' Resolved protected-scope hostnames, or NULL when the agent fleet or
#' policy config cannot be consulted.  NULL means "pass rows through"
#' (degrade honestly); a character vector — possibly empty — means
#' "this is the scope truth" and callers must filter to it.
cops_workload_scope_hosts <- function(cfg = NULL, fleet = NULL) {
  if (is.null(fleet)) {
    if (!exists("cops_agent_fleet", mode = "function")) return(NULL)
    fleet <- cops_workload_fleet()
    if (!is.data.frame(fleet)) return(NULL)
  }
  if (is.null(cfg)) {
    loaded <- tryCatch(cops_workload_policies(), error = function(e) NULL)
    cfg <- if (isTRUE(loaded$ok)) loaded$cfg else NULL
    if (is.null(cfg)) return(NULL)
  }
  scope <- tryCatch(cops_workload_scope(cfg, fleet), error = function(e) NULL)
  if (!is.data.frame(scope)) return(NULL)
  hosts <- unique(as.character(scope$hostname %||% character(0)))
  hosts[nzchar(hosts)]
}

#' Latest per-node samples restricted to the CURRENT protected scope.
#' workload_samples is history: a node that left the fleet or scope
#' keeps rows until retention prunes them — serving them as monitored
#' nodes is a lie (the "All protected nodes" contract).  When
#' fill_missing is TRUE, scope hosts with NO sample are synthesized as
#' ok=0/error_code=no_sample rows so surfaces show an honest
#' UNREACHABLE chip/count instead of silently dropping the node.
#' `scope` may be passed to skip re-resolving (evaluate already has it).
cops_workload_scoped_latest <- function(con = NULL, fill_missing = TRUE,
                                        cfg = NULL, fleet = NULL,
                                        scope = NULL) {
  latest <- cops_workload_latest_dedupe(
    cops_workload_latest_nodes(con = con))
  hosts <- if (!is.null(scope)) {
    h <- unique(as.character(scope$hostname %||% character(0)))
    h[nzchar(h)]
  } else cops_workload_scope_hosts(cfg, fleet)
  if (is.null(hosts)) return(latest)
  latest <- latest[latest$node %in% hosts, , drop = FALSE]
  missing <- setdiff(hosts, latest$node)
  if (isTRUE(fill_missing) && length(missing)) {
    add <- data.frame(node = missing, ok = 0L, error_code = "no_sample",
                      stringsAsFactors = FALSE)
    if (is.data.frame(latest) && ncol(latest)) {
      for (nm in setdiff(names(latest), names(add))) add[[nm]] <- NA
      latest <- rbind(latest, add[, names(latest), drop = FALSE])
    } else {
      # Query failed outright — still emit the canonical samples shape
      # (chip/KPI readers dereference these columns unconditionally).
      for (nm in c("sample_id", "collected_at", "load1", "ncpu",
                   "memory_used_pct", "session_count", "user_count",
                   "gpu_json")) add[[nm]] <- NA
      latest <- add
    }
    latest <- latest[order(tolower(latest$node)), , drop = FALSE]
  }
  latest
}

#' Classify one data.frame of process rows against exemptions/signatures.
#' Returns a data.frame the same length with classification + confidence.
cops_workload_classify <- function(procs, cfg) {
  n <- if (is.data.frame(procs)) nrow(procs) else 0L
  out <- data.frame(classification = rep("unknown", n),
                    confidence = rep("", n),
                    workload = rep("", n), stringsAsFactors = FALSE)
  if (!n) return(out)
  ex <- cfg$exemptions %||% list()
  uid_below <- suppressWarnings(as.numeric(ex$system_uid_below %||% 0))
  exempt_users <- tolower(vapply(ex$users %||% list(), function(u)
    cops_or_dash(if (is.list(u)) u$user else u, ""), character(1)))
  now <- Sys.time()
  active_user <- function(u) {
    for (e in ex$users %||% list()) {
      un <- tolower(cops_or_dash(if (is.list(e)) e$user else e, ""))
      if (un != tolower(u)) next
      exd <- if (is.list(e)) e$expires else NULL
      if (is.null(exd) || !nzchar(as.character(exd))) return(TRUE)
      t <- suppressWarnings(as.POSIXct(as.character(exd), tz = "UTC",
        tryFormats = c("%Y-%m-%dT%H:%M:%S%z", "%Y-%m-%dT%H:%M:%SZ",
                       "%Y-%m-%d %H:%M:%S")))
      if (is.na(t) || t > now) return(TRUE)
    }
    FALSE
  }
  allow <- tolower(as.character(ex$commands %||% character(0)))
  sigs <- cfg$ai_signatures %||% list()
  sig_hit <- lapply(tolower(procs$comm %||% rep("", n)), function(cm) {
    for (s in sigs) if (identical(tolower(s$comm), cm)) return(s)
    NULL
  })
  sig_conf <- vapply(sig_hit, function(s) cops_or_dash(s$confidence, ""),
                     character(1))
  sig_label <- vapply(sig_hit, function(s) cops_or_dash(s$label, ""),
                      character(1))

  # slurmstepd ancestry only counts when the ppid chain is present.
  comm_col <- as.character(procs$comm %||% rep("", n))
  comm_col[is.na(comm_col)] <- ""
  comm_l <- tolower(comm_col)
  pid <- suppressWarnings(as.integer(procs$pid %||% rep(NA_integer_, n)))
  ppid <- suppressWarnings(as.integer(procs$ppid %||% rep(NA_integer_, n)))
  by_pid <- setNames(seq_len(n), as.character(pid))
  slurm_step <- rep(FALSE, n)
  if (isTRUE(ex$slurm_step_parents) && !all(is.na(ppid))) {
    for (i in seq_len(n)) {
      seen <- character(0); cur <- ppid[i]; hops <- 0L
      while (!is.na(cur) && cur > 0L && hops < 16L) {
        key <- as.character(cur)
        if (key %in% seen) break
        seen <- c(seen, key)
        j <- suppressWarnings(by_pid[key])
        if (is.null(j) || !length(j) || is.na(j)) break
        if (identical(comm_l[j], "slurmstepd")) { slurm_step[i] <- TRUE; break }
        cur <- ppid[j]; hops <- hops + 1L
      }
    }
  }

  uid <- suppressWarnings(as.integer(procs$uid %||% rep(NA_integer_, n)))
  user_col <- as.character(procs$user %||% rep("", n))
  user_col[is.na(user_col)] <- ""
  user_l <- tolower(user_col)
  cpu <- suppressWarnings(as.numeric(procs$cpu_pct %||% rep(0, n)))
  rss <- suppressWarnings(as.numeric(procs$rss_bytes %||% rep(0, n)))
  for (i in seq_len(n)) {
    if (isTRUE(slurm_step[i])) { out$classification[i] <- "slurm_step"; next }
    if (!is.na(uid[i]) && uid[i] < uid_below) { out$classification[i] <- "system"; next }
    if (user_l[i] %in% exempt_users && active_user(procs$user[i])) {
      out$classification[i] <- "system"; next
    }
    if (comm_l[i] %in% allow) { out$classification[i] <- "interactive"; next }
    if (nzchar(sig_conf[i])) {
      out$classification[i] <- "ai_candidate"
      out$confidence[i] <- sig_conf[i]
      next
    }
    if ((is.finite(cpu[i]) && cpu[i] >= 50) ||
        (is.finite(rss[i]) && rss[i] >= 1073741824)) {
      out$classification[i] <- "compute"; next
    }
  }
  # Human-readable workload class — the signature label for known AI
  # tooling ("Ollama inference server"), a trait label for heavy compute,
  # plain names for the non-violation classes.
  out$workload <- vapply(seq_len(n), function(i) {
    switch(out$classification[i],
      slurm_step = "Slurm job step",
      system = "System process",
      interactive = "Interactive session",
      ai_candidate = cops_or_dash(sig_label[i], "AI workload"),
      compute = {
        hi_cpu <- is.finite(cpu[i]) && cpu[i] >= 50
        hi_mem <- is.finite(rss[i]) && rss[i] >= 1073741824
        if (hi_cpu && hi_mem) "CPU- and memory-heavy process"
        else if (hi_mem) "Memory-heavy process" else "CPU-bound process"
      },
      "Unclassified process")
  }, character(1))
  out
}

#' Candidate extraction for one policy against one sample payload.
#' Returns a data.frame of subject rows (user, uid, pid, comm,
#' measured, confidence, duration_s).
cops_workload_candidates <- function(pol, payload, node_gpu = NULL) {
  empty <- data.frame(user = character(0), uid = integer(0),
                      pid = integer(0), comm = character(0),
                      measured = numeric(0), confidence = character(0),
                      duration_s = numeric(0), label = character(0),
                      workload = character(0), classification = character(0),
                      stringsAsFactors = FALSE)
  procs <- payload$processes
  users <- payload$users
  thr <- suppressWarnings(as.numeric(pol$threshold %||% 0))
  mind <- suppressWarnings(as.numeric(pol$min_duration_s %||% 0))
  type <- tolower(pol$type)
  gib <- 1073741824

  if (type %in% c("cpu", "memory", "long_running", "ai_workload")) {
    if (!is.data.frame(procs) || !nrow(procs)) return(empty)
    el <- suppressWarnings(as.numeric(procs$elapsed_s))
    cpu <- suppressWarnings(as.numeric(procs$cpu_pct))
    rss <- suppressWarnings(as.numeric(procs$rss_bytes))
    keep <- switch(type,
      cpu = (is.finite(cpu) & cpu >= thr) & (is.finite(el) & el >= mind),
      memory = (is.finite(rss) & rss >= thr * gib) & (is.finite(el) & el >= mind),
      long_running = (is.finite(el) & el >= mind) & (is.finite(cpu) & cpu >= thr),
      ai_workload = {
        conf_rank <- COPS_WORKLOAD_CONFIDENCE[tolower(procs$confidence)]
        conf_rank[is.na(conf_rank)] <- 0L
        need <- COPS_WORKLOAD_CONFIDENCE[tolower(
          cops_or_dash(pol$min_confidence, "low"))]
        if (is.na(need)) need <- 1L
        (procs$classification %in% "ai_candidate") & (conf_rank >= need) &
          (is.finite(el) & el >= mind)
      })
    keep[is.na(keep)] <- FALSE
    if (type != "ai_workload") {
      keep <- keep & !(procs$classification %in%
                         c("system", "interactive", "slurm_step"))
    }
    rows <- procs[keep, , drop = FALSE]
    if (!nrow(rows)) return(empty)
    return(data.frame(
      user = as.character(rows$user), uid = as.integer(rows$uid),
      pid = as.integer(rows$pid), comm = as.character(rows$comm),
      measured = switch(type, cpu = as.numeric(rows$cpu_pct),
                        memory = as.numeric(rows$rss_bytes) / gib,
                        long_running = as.numeric(rows$elapsed_s) / 3600,
                        as.numeric(rows$cpu_pct)),
      confidence = as.character(rows$confidence),
      duration_s = suppressWarnings(as.numeric(rows$elapsed_s)),
      label = cops_or_dash(pol$label, pol$id), threshold = thr,
      workload = as.character(rows$workload %||% rep("", nrow(rows))),
      classification = as.character(
        rows$classification %||% rep("", nrow(rows))),
      stringsAsFactors = FALSE))
  }
  if (type %in% c("user_cpu", "user_memory")) {
    if (!is.data.frame(users) || !nrow(users)) return(empty)
    ex <- as.character(users$user %||% rep("", nrow(users)))
    uid <- suppressWarnings(as.integer(users$uid))
    uid_below <- suppressWarnings(as.numeric(
      payload$exemptions_uid_below %||% NA))
    val <- if (type == "user_cpu") suppressWarnings(as.numeric(users$cpu_pct))
           else suppressWarnings(as.numeric(users$rss_bytes)) / gib
    keep <- is.finite(val) & val >= thr &
      !(is.finite(uid) & is.finite(uid_below) & uid < uid_below)
    rows <- users[keep, , drop = FALSE]
    if (!nrow(rows)) return(empty)
    return(data.frame(
      user = as.character(rows$user), uid = as.integer(rows$uid),
      pid = NA_integer_, comm = "",
      measured = val[keep], confidence = "",
      duration_s = mind, label = cops_or_dash(pol$label, pol$id),
      threshold = thr, workload = "Aggregate user workload",
      classification = "aggregate", stringsAsFactors = FALSE))
  }
  if (type == "gpu") {
    if (is.null(node_gpu)) return(empty)
    util <- suppressWarnings(as.numeric(
      node_gpu$utilization_max_pct %||% node_gpu$util_pct %||% NA))
    if (!is.finite(util) || util < thr) return(empty)
    return(data.frame(user = "", uid = NA_integer_, pid = NA_integer_,
                      comm = "gpu", measured = util, confidence = "",
                      duration_s = mind, label = cops_or_dash(pol$label, pol$id),
                      threshold = thr, workload = "GPU process",
                      classification = "gpu", stringsAsFactors = FALSE))
  }
  empty
}

cops_workload_fingerprint <- function(event_type, node, component) {
  cops_notify_event_fingerprint("WORKLOAD", event_type, node,
                                component = component)
}

cops_workload_event_type <- function(policy_type) {
  if (identical(tolower(policy_type), "ai_workload"))
    "UNAUTHORIZED_WORKLOAD_SUSPECTED" else "LOGIN_NODE_RESOURCE_POLICY"
}

cops_workload_component <- function(pol, cand) {
  subject <- if (is.finite(cand$pid) && !is.na(cand$pid)) {
    paste0("pid:", cand$pid)
  } else "user"
  paste(pol$id, cops_or_dash(cand$uid, cand$user), subject, sep = ":")
}

#' Evaluate all enabled policies over the latest sample per protected
#' node.  Freshness gate: a node's latest sample older than
#' 3 * poll_interval_s freezes its findings in place.  `con_w` is the
#' workload store connection.
cops_workload_evaluate <- function(cfg, now = NULL, con = NULL,
                                   fleet = NULL, con_w = NULL) {
  now <- now %||% Sys.time()
  now_t <- if (inherits(now, "POSIXct")) now else
    as.POSIXct(now, tz = "UTC")
  own_w <- is.null(con_w)
  if (own_w) {
    con_w <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con_w), error = function(e) NULL),
            add = TRUE)
  }
  cops_workload_init_db(con_w)
  scope <- cops_workload_scope(cfg, fleet)
  latest <- cops_workload_scoped_latest(con = con_w, fill_missing = FALSE,
                                        scope = scope)
  pols <- Filter(function(p) isTRUE(p$enabled), cfg$policies %||% list())
  stale_s <- 3 * suppressWarnings(as.numeric(cfg$poll_interval_s %||% 120))
  transitions <- list(); evaluated <- 0L; skipped_stale <- 0L

  fmt_at <- function(t) format(t, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  parse_at <- function(x) {
    x <- cops_or_dash(x, "")
    if (!nzchar(x)) return(as.POSIXct(NA))
    suppressWarnings(as.POSIXct(x, tz = "UTC",
      tryFormats = c("%Y-%m-%dT%H:%M:%S%z", "%Y-%m-%dT%H:%M:%SZ",
                     "%Y-%m-%d %H:%M:%S")))
  }

  for (node in scope$hostname) {
    rows <- latest[latest$node == node, , drop = FALSE]
    if (!nrow(rows)) next
    sample <- as.list(rows[1L, , drop = FALSE])
    sample_at <- parse_at(sample$collected_at)
    if (is.na(sample_at)) next
    if (!isTRUE(as.integer(sample$ok) == 1L)) next
    if (as.numeric(difftime(now_t, sample_at, units = "secs")) > stale_s) {
      skipped_stale <- skipped_stale + 1L
      DBI::dbExecute(con_w, paste0(
        "UPDATE workload_findings SET evaluation_detail = ? ",
        "WHERE node = ? AND state IN ('pending','firing','recovering')"),
        params = list(sprintf("stale sample: last collected %s",
                              sample$collected_at), node))
      next
    }
    payload <- cops_workload_sample_payload(sample$sample_id, con = con_w)
    payload$exemptions_uid_below <- cfg$exemptions$system_uid_below
    gpu_block <- tryCatch(jsonlite::fromJSON(sample$gpu_json %||% "null",
                                             simplifyVector = TRUE),
                          error = function(e) NULL)
    evaluated <- evaluated + 1L
    for (pol in pols) {
      cands <- cops_workload_candidates(pol, payload,
                                        node_gpu = gpu_block)
      etype <- cops_workload_event_type(pol$type)
      # Load open findings for this policy+node.
      open <- tryCatch(DBI::dbGetQuery(con_w, paste0(
        "SELECT * FROM workload_findings WHERE policy_id = ? AND node = ? ",
        "AND state IN ('pending','firing','recovering','acknowledged','suppressed')"),
        params = list(pol$id, node)), error = function(e) data.frame())
      seen_fp <- character(0)
      for (ci in seq_len(nrow(cands))) {
        cand <- as.list(cands[ci, , drop = FALSE])
        comp <- cops_workload_component(pol, cand)
        fp <- cops_workload_fingerprint(etype, node, comp)
        seen_fp <- c(seen_fp, fp)
        existing <- if (nrow(open)) open[open$fingerprint == fp, , drop = FALSE]
                    else data.frame()
        if (!nrow(existing)) {
          fid <- digest::digest(paste(fp, fmt_at(now_t)), "sha1",
                                serialize = FALSE)
          # Zero persistence means "fire on first sighting" — the state
          # machine still records pending -> firing as one transition.
          trig0 <- suppressWarnings(as.numeric(
            pol$trigger_persistence_s %||% 0))
          init_state <- if (is.finite(trig0) && trig0 <= 0)
            "firing" else "pending"
          DBI::dbExecute(con_w, paste0(
            "INSERT INTO workload_findings ",
            "(finding_id, policy_id, policy_type, node, user, uid, pid, ",
            "comm, state, severity, first_seen, last_seen, occurrences, ",
            "evidence_json, fingerprint, dry_run, trigger_at) ",
            "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,1,?,?,?,?)"),
            params = list(fid, pol$id, pol$type, node,
              cops_or_dash(cand$user, ""),
              suppressWarnings(as.integer(cand$uid)),
              suppressWarnings(as.integer(cand$pid)),
              cops_or_dash(cand$comm, ""), init_state, pol$severity,
              fmt_at(now_t), fmt_at(now_t),
              tryCatch(jsonlite::toJSON(cand, auto_unbox = TRUE),
                       error = function(e) "{}"), fp,
              if (isTRUE(pol$dry_run)) 1L else 0L,
              if (init_state == "firing") fmt_at(now_t) else NA))
          transitions[[length(transitions) + 1L]] <- list(
            fingerprint = fp, finding_id = fid, from = "",
            to = init_state, pol = pol, cand = cand, node = node,
            sample_at = sample$collected_at,
            subject = list(user = cand$user, uid = cand$uid,
                           pid = cand$pid, comm = cand$comm))
          next
        }
        f <- as.list(existing[1L, , drop = FALSE])
        st <- f$state
        if (st %in% c("acknowledged")) {
          DBI::dbExecute(con_w,
            "UPDATE workload_findings SET last_seen = ?, occurrences = occurrences + 1, evaluation_detail = NULL WHERE finding_id = ?",
            params = list(fmt_at(now_t), f$finding_id))
          next
        }
        if (st == "suppressed") {
          until <- parse_at(f$suppressed_until)
          if (!is.na(until) && until > now_t) {
            DBI::dbExecute(con_w,
              "UPDATE workload_findings SET last_seen = ?, occurrences = occurrences + 1 WHERE finding_id = ?",
              params = list(fmt_at(now_t), f$finding_id))
            next
          }
          # suppression lapsed — reopen as pending
          st <- "pending"
          DBI::dbExecute(con_w, paste0(
            "UPDATE workload_findings SET state = 'pending', ",
            "first_seen = ?, suppressed_until = NULL WHERE finding_id = ?"),
            params = list(fmt_at(now_t), f$finding_id))
        }
        trig <- suppressWarnings(as.numeric(pol$trigger_persistence_s %||% 0))
        first_seen <- parse_at(f$first_seen)
        persist_ok <- !is.na(first_seen) &&
          as.numeric(difftime(now_t, first_seen, units = "secs")) >= trig
        if (st %in% c("pending", "recovering") && persist_ok) {
          to <- "firing"
          DBI::dbExecute(con_w, paste0(
            "UPDATE workload_findings SET state = 'firing', trigger_at = ?, ",
            "last_seen = ?, occurrences = occurrences + 1, ",
            "recovering_since = NULL, evaluation_detail = NULL ",
            "WHERE finding_id = ?"),
            params = list(fmt_at(now_t), fmt_at(now_t), f$finding_id))
          transitions[[length(transitions) + 1L]] <- list(
            fingerprint = fp, finding_id = f$finding_id, from = st,
            to = to, pol = pol, cand = cand, node = node,
            sample_at = sample$collected_at,
            subject = list(user = cand$user, uid = cand$uid,
                           pid = cand$pid, comm = cand$comm))
        } else {
          DBI::dbExecute(con_w, paste0(
            "UPDATE workload_findings SET last_seen = ?, ",
            "occurrences = occurrences + 1, evaluation_detail = NULL ",
            "WHERE finding_id = ?"),
            params = list(fmt_at(now_t), f$finding_id))
        }
      }
      # Findings of this policy+node whose subject is no longer a candidate.
      gone <- if (nrow(open)) open[!(open$fingerprint %in% seen_fp), , drop = FALSE]
              else data.frame()
      for (gi in seq_len(nrow(gone))) {
        f <- as.list(gone[gi, , drop = FALSE])
        st <- f$state
        if (st == "firing") {
          DBI::dbExecute(con_w, paste0(
            "UPDATE workload_findings SET state = 'recovering', ",
            "recovering_since = ?, last_seen = ? WHERE finding_id = ?"),
            params = list(fmt_at(now_t), fmt_at(now_t), f$finding_id))
          transitions[[length(transitions) + 1L]] <- list(
            fingerprint = f$fingerprint, finding_id = f$finding_id,
            from = "firing", to = "recovering", pol = pol, node = node,
            sample_at = sample$collected_at,
            subject = list(user = f$user, uid = f$uid,
                           pid = f$pid, comm = f$comm))
        } else if (st == "recovering") {
          rec <- parse_at(f$recovering_since)
          need <- suppressWarnings(as.numeric(
            pol$recovery_persistence_s %||% 0))
          if (!is.na(rec) &&
              as.numeric(difftime(now_t, rec, units = "secs")) >= need) {
            DBI::dbExecute(con_w, paste0(
              "UPDATE workload_findings SET state = 'resolved', ",
              "resolved_at = ?, last_seen = ? WHERE finding_id = ?"),
              params = list(fmt_at(now_t), fmt_at(now_t), f$finding_id))
            transitions[[length(transitions) + 1L]] <- list(
              fingerprint = f$fingerprint, finding_id = f$finding_id,
              from = "recovering", to = "resolved", pol = pol, node = node,
              event_id = f$event_id,
              sample_at = sample$collected_at,
              subject = list(user = f$user, uid = f$uid,
                             pid = f$pid, comm = f$comm))
          }
        } else if (st %in% c("pending", "acknowledged")) {
          # Silent — never fired, or the operator already owns it.  An
          # acknowledged finding that previously fired must still emit
          # the recovery (handled in cops_workload_notify via event_id).
          DBI::dbExecute(con_w, paste0(
            "UPDATE workload_findings SET state = 'resolved', ",
            "resolved_at = ?, last_seen = ? WHERE finding_id = ?"),
            params = list(fmt_at(now_t), fmt_at(now_t), f$finding_id))
          transitions[[length(transitions) + 1L]] <- list(
            fingerprint = f$fingerprint, finding_id = f$finding_id,
            from = st, to = "resolved", pol = pol, node = node,
            event_id = f$event_id,
            sample_at = sample$collected_at,
            subject = list(user = f$user, uid = f$uid,
                           pid = f$pid, comm = f$comm))
        }
      }
    }
  }
  list(transitions = transitions, evaluated = evaluated,
       skipped_stale = skipped_stale)
}

#' Human-readable policy label for summaries/templates.
cops_workload_policy_label <- function(pol) {
  labs <- c(cpu = "CPU", memory = "memory", long_running = "long-running",
            gpu = "GPU", ai_workload = "AI workload", user_cpu = "aggregate CPU",
            user_memory = "aggregate memory")
  sprintf("%s usage", cops_or_dash(labs[tolower(pol$type)], pol$type))
}

#' Unit-aware measured-vs-threshold label per policy type — shared by the
#' violations table and the notification current_value.
cops_workload_measure_label <- function(policy_type, measured,
                                        threshold = NULL) {
  type <- tolower(cops_or_dash(policy_type, ""))
  m <- suppressWarnings(as.numeric(measured))
  t <- suppressWarnings(as.numeric(threshold))
  gib <- 1073741824
  dur <- function(h) {
    if (!is.finite(h)) return("—")
    s <- h * 3600
    hh <- floor(s / 3600); mm <- round((s %% 3600) / 60)
    if (hh >= 24) sprintf("%dd %dh", floor(hh / 24), hh %% 24)
    else if (hh > 0) sprintf("%dh %dm", hh, mm)
    else sprintf("%dm", mm)
  }
  fmt <- function(v) switch(type,
    cpu = sprintf("%.0f %%", v),
    user_cpu = sprintf("%.0f %%", v),
    memory = sprintf("%.1f GiB", v),
    user_memory = sprintf("%.1f GiB", v),
    long_running = dur(v),
    gpu = sprintf("%.0f GPU %%", v),
    ai_workload = sprintf("%.0f %%", v),
    sprintf("%.1f", v))
  lhs <- if (is.finite(m)) fmt(m) else "—"
  if (is.finite(t)) paste0(lhs, " / ", fmt(t)) else lhs
}

cops_workload_current_value <- function(pol, cand) {
  if (is.null(cand)) return("")
  type <- tolower(pol$type)
  m <- suppressWarnings(as.numeric(cand$measured))
  dur <- suppressWarnings(as.numeric(cand$duration_s))
  dur_txt <- if (is.finite(dur)) {
    h <- floor(dur / 3600); mn <- floor((dur %% 3600) / 60)
    if (h > 0) sprintf("%dh %dm", h, mn) else sprintf("%dm", mn)
  } else ""
  ml <- cops_workload_measure_label(type, m, pol$threshold)
  switch(type,
    cpu = sprintf("cpu %s (%s cores avg) · running %s",
                  ml, round(m / 100, 1), dur_txt),
    memory = sprintf("rss %s · running %s", ml, dur_txt),
    user_cpu = sprintf("user cpu %s (%s cores avg)", ml,
                       round(m / 100, 1)),
    user_memory = sprintf("user rss %s", ml),
    gpu = sprintf("gpu util %s", ml),
    ai_workload = sprintf("%s (confidence %s) · running %s",
                          cops_or_dash(cand$comm, "process"),
                          cops_or_dash(cand$confidence, "?"), dur_txt),
    long_running = sprintf("%s at %s cpu avg", dur_txt, ml),
    sprintf("measured %s", ml))
}

#' Emit notification events for evaluator transitions.  Dedupe is carried
#' by the stable fingerprint (cops_notify_store_event merges repeats),
#' cooldown by the events/outbox pipeline.  `dry_run` findings are stored
#' SUPPRESSED and never queued.
cops_workload_notify <- function(transitions, cfg, con = NULL,
                                 dispatch = FALSE) {
  if (is.null(transitions) || !length(transitions)) return(invisible(list()))
  if (!exists("cops_notify_event", mode = "function")) return(invisible(list()))
  if (exists("cops_notify_enabled", mode = "function") &&
      !cops_notify_enabled()) {
    if (exists("cops_notify_suppress_audit", mode = "function"))
      cops_notify_suppress_audit("WORKLOAD_PROCESS_SUPPRESSED",
                                 reason = "notifications_disabled")
    return(invisible(list()))
  }
  close_con <- is.null(con)
  if (close_con) con <- cops_notify_db()
  on.exit(if (close_con) try(DBI::dbDisconnect(con), silent = TRUE), add = TRUE)
  cops_notify_init_db(con)

  max_events <- suppressWarnings(as.integer(
    cfg$notifications$max_events_per_cycle %||% 20L))
  if (!is.finite(max_events) || max_events < 1L) max_events <- 20L

  DBI::dbExecute(con, "BEGIN IMMEDIATE")
  committed <- FALSE
  on.exit(if (!committed) try(DBI::dbRollback(con), silent = TRUE),
          add = TRUE, after = FALSE)
  emitted <- 0L; overflow <- list(); out <- list()
  con_w <- cops_workload_db()
  on.exit(try(DBI::dbDisconnect(con_w), silent = TRUE), add = TRUE)

  for (tr in transitions) {
    if (!identical(tr$to, "firing")) next
    if (!identical(tr$from, "pending") && !identical(tr$from, "")) next
    # recovering -> firing re-notifies only after cooldown — the merged
    # event's flood control handles it via the notification rule match.
    if (emitted >= max_events) { overflow[[length(overflow) + 1L]] <- tr; next }
    pol <- tr$pol; cand <- tr$cand; node <- tr$node
    etype <- cops_workload_event_type(pol$type)
    comp <- cops_workload_component(pol, cand)
    dry <- isTRUE(pol$dry_run)
    label <- cops_workload_policy_label(pol)
    who <- cops_or_dash(cand$user, "")
    proc <- cops_or_dash(cand$comm, "")
    pid <- suppressWarnings(as.integer(cand$pid))
    wk <- cops_or_dash(cand$workload, "")
    subject <- if (is.finite(pid) && !is.na(pid)) {
      sprintf("%s %s (pid %d)", who, proc, pid)
    } else who
    if (nzchar(wk)) subject <- paste0(subject, " — ", wk)
    summary <- sprintf("%s: %s — %s", node, label, subject)
    ev <- cops_notify_event(etype, "WORKLOAD", pol$severity,
      status = if (dry) "SUPPRESSED" else "OPEN",
      summary = summary,
      details = sprintf(paste0(
        "Policy %s measured %s on login node %s. ",
        "CPU values are ps lifetime-average percent of one core."),
        pol$id, cops_workload_current_value(pol, cand), node),
      hostname = node, component = comp, source = "workload-evaluator",
      current_value = cops_workload_current_value(pol, cand),
      recommendation = "Review with the user; consider moving the workload to a Slurm job.",
      metadata = list(
        policy_id = pol$id, policy_label = label,
        threshold = suppressWarnings(as.numeric(pol$threshold %||% 0)),
        measured = suppressWarnings(as.numeric(cand$measured)),
        duration_s = suppressWarnings(as.numeric(cand$duration_s)),
        evidence_collected_at = cops_or_dash(
          tr$sample_at,
          format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")),
        uid = suppressWarnings(as.integer(cand$uid)),
        pid = pid, comm = proc, user = who,
        username = who, process = proc,
        confidence = cops_or_dash(cand$confidence, ""),
        workload_class = cops_or_dash(cand$workload, ""),
        finding_id = tr$finding_id,
        dry_run = dry))
    # Top-level fields the workload template renders directly (event
    # metadata is stored nested; templates only see data[[k]]).
    ev$policy_label <- label
    ev$username <- who
    ev$process <- proc
    ev$finding_id <- tr$finding_id
    ev$threshold <- suppressWarnings(as.numeric(pol$threshold %||% 0))
    ev$measured <- suppressWarnings(as.numeric(cand$measured))
    ev$duration_s <- suppressWarnings(as.numeric(cand$duration_s))
    ev$evidence_collected_at <- ev$metadata$evidence_collected_at
    ev$confidence <- cops_or_dash(cand$confidence, "")
    ev$workload_class <- cops_or_dash(cand$workload, "")
    ev <- cops_notify_store_event(ev, con)
    if (!dry) cops_notify_queue_event(ev, con)
    DBI::dbExecute(con_w,
      "UPDATE workload_findings SET event_id = ? WHERE finding_id = ?",
      params = list(cops_or_dash(ev$event_id, ""), tr$finding_id))
    emitted <- emitted + 1L
    out[[length(out) + 1L]] <- ev
  }
  for (tr in transitions) {
    if (!identical(tr$to, "resolved")) next
    if (!tr$from %in% c("recovering", "acknowledged")) next
    # A pending finding that disappeared never fired — nothing to close.
    # An acknowledged one only needs the recovery when an OPEN event
    # exists on the fingerprint (event_id is set by the firing path).
    if (identical(tr$from, "acknowledged") &&
        !nzchar(cops_or_dash(tr$event_id, ""))) next
    subj <- tr$subject %||% list()
    who <- cops_or_dash(subj$user, "subject")
    pid <- suppressWarnings(as.integer(subj$pid))
    ident <- if (is.finite(pid) && !is.na(pid)) {
      sprintf("%s %s (pid %d)", who, cops_or_dash(subj$comm, ""), pid)
    } else who
    rec <- cops_notify_event_recovery(tr$fingerprint,
      sprintf("%s: %s cleared — %s", tr$node,
              cops_workload_policy_label(tr$pol), ident), con)
    if (!is.null(rec)) {
      rec <- cops_notify_store_event(rec, con)
      cops_notify_queue_event(rec, con)
      out[[length(out) + 1L]] <- rec
    }
  }
  if (length(overflow)) {
    nodes_n <- length(unique(vapply(overflow, function(t) t$node,
                                    character(1))))
    ev <- cops_notify_event("WORKLOAD_POLICY_SUMMARY", "WORKLOAD",
      "WARNING", "OPEN",
      summary = sprintf("%d additional workload findings on %d node(s)",
                        length(overflow), nodes_n),
      details = paste0("Per-cycle notification cap reached; these findings ",
                       "remain visible in the workload console."),
      source = "workload-evaluator",
      component = "workload:summary",
      metadata = list(suppressed_count = length(overflow),
                      nodes = nodes_n))
    ev <- cops_notify_store_event(ev, con)
    cops_notify_queue_event(ev, con)
    out[[length(out) + 1L]] <- ev
  }
  DBI::dbCommit(con)
  committed <- TRUE
  if (isTRUE(dispatch) && exists("cops_notify_process_outbox", mode = "function"))
    try(cops_notify_process_outbox(limit = 100, con = con), silent = TRUE)
  invisible(out)
}

#' Acknowledge / suppress a finding (service layer calls these after the
#' capability check).
cops_workload_finding_ack <- function(finding_id, actor, note = "",
                                      con = NULL) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  n <- DBI::dbExecute(con, paste0(
    "UPDATE workload_findings SET state = 'acknowledged', ack_by = ?, ",
    "ack_at = ?, ack_note = ? WHERE finding_id = ? AND state IN ",
    "('pending','firing','recovering','suppressed')"),
    params = list(as.character(actor)[1L], now,
                  as.character(note)[1L], as.character(finding_id)[1L]))
  n > 0
}

cops_workload_finding_suppress <- function(finding_id, actor, until,
                                           con = NULL) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  # A missing/empty/unparseable deadline is an invalid request, not a
  # crash: NULL/character(0) reached `if (is.na(<length-0>))`, and a free
  # text value made as.POSIXct() error — both 500'd the route.
  until_t <- if (inherits(until, "POSIXct")) until[1L] else
    tryCatch(suppressWarnings(as.POSIXct(
      as.character(until %||% NA_character_)[1L], tz = "UTC",
      tryFormats = c("%Y-%m-%dT%H:%M:%S%z", "%Y-%m-%dT%H:%M:%SZ",
                     "%Y-%m-%d %H:%M:%S"))),
      error = function(e) as.POSIXct(NA))
  if (!length(until_t) || is.na(until_t)) return(FALSE)
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  n <- DBI::dbExecute(con, paste0(
    "UPDATE workload_findings SET state = 'suppressed', ",
    "suppressed_until = ?, suppressed_by = ?, last_seen = ? ",
    "WHERE finding_id = ? AND state IN ",
    "('pending','firing','recovering','acknowledged')"),
    params = list(format(until_t, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
                  as.character(actor)[1L], now,
                  as.character(finding_id)[1L]))
  n > 0
}

cops_workload_finding_unsuppress <- function(finding_id, actor,
                                             con = NULL) {
  own <- is.null(con)
  if (own) {
    con <- cops_workload_db()
    on.exit(tryCatch(DBI::dbDisconnect(con), error = function(e) NULL))
  }
  cops_workload_init_db(con)
  n <- DBI::dbExecute(con, paste0(
    "UPDATE workload_findings SET state = 'pending', ",
    "suppressed_until = NULL, suppressed_by = NULL ",
    "WHERE finding_id = ? AND state = 'suppressed'"),
    params = list(as.character(finding_id)[1L]))
  n > 0
}
