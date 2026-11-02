# =============================================================================
# cache.R — local snapshot cache on the COPS management node
# =============================================================================
#
# COPS runs on the management node (<COPS_MGMT>), which is the single application, collection, cache,
# and orchestration host.  Managed-node OS + hardware telemetry arrives over
# the Target Agent HTTP(S) API — each agent runs OS-native probes only
# (BMC data comes from the management-side FreeIPMI OOB collector over
# remote IPMI 2.0 LAN).  The Slurm collector queries the
# exporter/agent on configured head nodes only.  All collectors write under
# <COPS_COLLECTION_DIR>/ and the merge engine produces
# <COPS_COLLECTION_FILE>.  A background script
# (bin/cops-refresh) runs frequently: collect, merge, and write the snapshot.
# The Shiny app polls this file for instant updates.
#
# The cache stores the raw backend payload (before local rack merge) so the
# merge can re-run against the latest rack CSV.

site <- if (exists("cops_site")) cops_site() else list()
COPS_CACHE_DIR <- if (!is.null(site$cache_dir) && nzchar(as.character(site$cache_dir[1]))) as.character(site$cache_dir[1]) else Sys.getenv("COPS_CACHE_DIR", "/var/cache/cops-hpc-ops")
COPS_CACHE_FILE <- file.path(COPS_CACHE_DIR, "snapshot.json")
# COPS_* env outranks site.yml (documented cops_site() precedence) — test
# fixtures redirect the merged path through the env and must never hydrate
# the production snapshot.
.cops_env_collection_file <- Sys.getenv("COPS_COLLECTION_FILE", "")
COPS_COLLECTION_FILE <- if (nzchar(.cops_env_collection_file)) .cops_env_collection_file else if (!is.null(site$collection_merged_file) && nzchar(as.character(site$collection_merged_file[1]))) as.character(site$collection_merged_file[1]) else "/etc/cops-hpc-ops/collection/merged/all.json"

# In-memory cache keyed on path, mtime, and size to avoid re-parsing the same
# JSON. Keep a small number of entries so the live and mounted Time Machine
# snapshots can coexist without evicting one another. The limit is deliberately
# an entry count rather than a TTL: snapshots are immutable for a given file
# version and entries are invalidated immediately by the file signature.
COPS_CACHE_LAST <- list(path = NULL, mtime = NULL, size = NULL, data = NULL)
COPS_SNAPSHOT_CACHE <- new.env(parent = emptyenv())
COPS_SNAPSHOT_CACHE_MAX_ENTRIES <- suppressWarnings(as.integer(
  Sys.getenv("COPS_SNAPSHOT_CACHE_ENTRIES", "2")
))
if (is.na(COPS_SNAPSHOT_CACHE_MAX_ENTRIES) || COPS_SNAPSHOT_CACHE_MAX_ENTRIES < 1L) {
  COPS_SNAPSHOT_CACHE_MAX_ENTRIES <- 2L
}
COPS_SNAPSHOT_CACHE_MAX_ENTRIES <- min(COPS_SNAPSHOT_CACHE_MAX_ENTRIES, 8L)

# The generation commit marker (merged/generation.json) is the semantic
# version of the snapshot; mtime/size stay as fast pre-checks so a same-second
# same-size rewrite is still caught by a generation change.
cops_cache_file_generation <- function(path) {
  if (exists("cops_snapshot_generation", mode = "function")) {
    tryCatch(cops_snapshot_generation(path), error = function(e) "")
  } else ""
}

cops_cache_file_id <- function(path, info = NULL) {
  if (!is.character(path) || length(path) != 1L || !nzchar(path) || !file.exists(path)) {
    return("missing")
  }
  if (is.null(info)) info <- file.info(path)
  paste(
    normalizePath(path, winslash = "/", mustWork = FALSE),
    format(as.numeric(info$mtime), scientific = FALSE, digits = 16),
    format(as.numeric(info$size), scientific = FALSE, digits = 16),
    cops_cache_file_generation(path),
    sep = "|"
  )
}

#' Stable static-asset version for cache-busted URLs.
#'
#' The version changes ONLY when the file content changes (mtime+size, with
#' an optional build/version component) — never on wall-clock time.  Results
#' are memoized per process so a page render does not re-stat every asset.
#' Usage: paste0("styles.css?v=", cops_asset_version("www/styles.css")).
COPS_ASSET_VERSION_CACHE <- new.env(parent = emptyenv())

cops_asset_version <- function(path) {
  if (!is.character(path) || length(path) != 1L || !nzchar(path)) return("0")
  # Re-stat every call (cheap) so a live asset edit busts the URL; only the
  # formatted version string is memoized, keyed by the file identity itself.
  info <- file.info(path)
  if (is.null(info) || is.na(info$mtime)) {
    # Missing file: fall back to the app build so the URL is still stable
    # within a release and changes on upgrade.
    return(if (exists("COPS_VERSION")) paste0("b", COPS_VERSION) else "0")
  }
  key <- paste(normalizePath(path, winslash = "/", mustWork = FALSE),
               as.numeric(info$mtime), as.numeric(info$size), sep = "|")
  hit <- COPS_ASSET_VERSION_CACHE[[key]]
  if (!is.null(hit)) return(hit)
  v <- sprintf("%x-%x", as.integer(info$mtime), as.integer(info$size) %% 16777216L)
  if (length(ls(COPS_ASSET_VERSION_CACHE)) < 512L)
    COPS_ASSET_VERSION_CACHE[[key]] <- v
  v
}

#' Deferred static-asset manifest consumed by www/cops-assets.js.
#'
#' `common` loads immediately after the authenticated shell first paints;
#' `tabs` entries load once, on first activation of the named main_nav tab.
#' All URLs carry stable cops_asset_version() fingerprints.
cops_asset_manifest <- function() {
  v <- function(p) as.list(paste0(p, "?v=", cops_asset_version(file.path("www", p))))
  list(
    common = list(
      # topology.css is common, not Network-only: the node/infra drawer
      # hardware-topology canvas (.cops-topology-canvas) styles come from it
      # and must exist before a user ever opens the Network tab.
      css = v(c("racks.css", "node-drawer.css", "topology.css")),
      js  = v(c("sol_terminal.js", "action-busy.js", "confirm-modal.js",
                "cops-shell.js", "rack-interactions.js", "cops-api-client.js",
                "cops-job-stream.js", "cops-paged-table.js",
                "keyboard-activation.js",
                "display-labels.js", "cops-url-state.js"))),
    tabs = list(
      "Slurm" = list(css = v("clusters.css"), js = list()),
      "Hardware Issues" = list(css = v("issues.css"), js = v("issues.js")),
      "Network Topology" = list(
        css = v("network-topology.css"),
        js  = v("network-topology.js")),
      "Workloads" = list(css = v("workloads.css"), js = list()),
      "Documentation" = list(css = v("docs.css"), js = v("docs.js")),
      "Config" = list(css = v(c("rule-editor.css", "admin-center.css",
                                "reports.css")),
                      js = v(c("agent-fleet.js", "rule-editor.js",
                               "admin-pending.js", "cops-admin-table.js",
                               "admin-infra.js", "admin-sections.js")))))
}

cops_snapshot_cache_key <- function(path) {
  normalizePath(path, winslash = "/", mustWork = FALSE)
}

cops_snapshot_cache_prune <- function() {
  keys <- ls(COPS_SNAPSHOT_CACHE, all.names = TRUE)
  excess <- length(keys) - COPS_SNAPSHOT_CACHE_MAX_ENTRIES
  if (excess <= 0L) return(invisible(NULL))
  accessed <- vapply(keys, function(key) {
    value <- COPS_SNAPSHOT_CACHE[[key]]$accessed_at
    if (is.null(value)) value <- as.POSIXct(0, origin = "1970-01-01")
    as.numeric(value)
  }, numeric(1))
  rm(list = keys[order(accessed)][seq_len(excess)], envir = COPS_SNAPSHOT_CACHE)
  invisible(NULL)
}

#' Resolve the observation currently shown by COPS. A Time Machine restore is
#' a read-only display override stored separately from the collector's live
#' merged file, so collection, notifications, and hardware state keep running.
cops_cache_active_path <- function() {
  state <- if (exists("cops_snapshot_time_machine_state", mode = "function")) {
    tryCatch(cops_snapshot_time_machine_state(), error = function(e) NULL)
  } else NULL
  if (!is.null(state) && !is.null(state$snapshot_path) && file.exists(state$snapshot_path)) {
    return(as.character(state$snapshot_path[1L]))
  }
  if (file.exists(COPS_COLLECTION_FILE)) COPS_COLLECTION_FILE else COPS_CACHE_FILE
}

#' Ensure the cache directory exists.
cops_cache_init <- function() {
  tryCatch({
    if (!dir.exists(COPS_CACHE_DIR)) dir.create(COPS_CACHE_DIR, recursive = TRUE)
  }, error = function(e) NULL)
}

#' TRUE when `path` is the collector's current merged snapshot — the only
#' file that gets a hot-path live.rds companion.
.cops_cache_is_merged_path <- function(path) {
  identical(normalizePath(path, winslash = "/", mustWork = FALSE),
            normalizePath(COPS_COLLECTION_FILE, winslash = "/", mustWork = FALSE))
}

#' Parse one explicit snapshot path. This never selects a Time Machine path.
#' tier = "live" reads the slim projection (merged file only), "full" reads
#' the complete snapshot, "auto" picks live for the merged file and full
#' for everything else.  Cache entries are tier-keyed: a live projection
#' must never satisfy a full-detail request.
cops_cache_read_path <- function(path, tier = c("auto", "live", "full")) {
  tryCatch({
    tier <- match.arg(tier)
    if (!is.character(path) || length(path) != 1L || !nzchar(path) || !file.exists(path)) return(NULL)
    info <- file.info(path)
    file_id <- cops_cache_file_id(path, info)
    if (identical(tier, "auto")) {
      tier <- if (.cops_cache_is_merged_path(path)) "live" else "full"
    }
    key <- paste0(cops_snapshot_cache_key(path), "|", tier)
    if (exists(key, envir = COPS_SNAPSHOT_CACHE, inherits = FALSE)) {
      cached <- COPS_SNAPSHOT_CACHE[[key]]
      if (identical(cached$file_id, file_id) && !is.null(cached$data)) {
        cached$accessed_at <- Sys.time()
        COPS_SNAPSHOT_CACHE[[key]] <- cached
        COPS_CACHE_LAST <<- list(path = path, mtime = info$mtime, size = info$size,
                                data = cached$data)
        return(cached$data)
      }
    }
    if (!is.finite(info$size) || info$size <= 0) return(NULL)

    # Prefer a native RDS snapshot when available: it is parsed in a fraction
    # of the time needed for a large JSON file and eliminates the multi-second
    # UI freeze that causes the reverse proxy to 502 during a full refresh.
    # Live tier reads the slim live.rds projection published beside all.rds;
    # a missing projection falls back to the full companion so the app keeps
    # working on snapshots written before this feature existed.
    rds_path <- if (identical(tier, "live")) {
      file.path(dirname(path), "live.rds")
    } else {
      paste0(tools::file_path_sans_ext(path), ".rds")
    }
    rds_info <- if (file.exists(rds_path)) file.info(rds_path) else NULL
    if (is.null(rds_info) && identical(tier, "live")) {
      rds_path <- paste0(tools::file_path_sans_ext(path), ".rds")
      rds_info <- if (file.exists(rds_path)) file.info(rds_path) else NULL
    }
    if (!is.null(rds_info)) {
      # RDS companion exists; only accept it when it is at least as fresh as the
      # JSON.  If it is still being written by the collector, return NULL so the
      # next reactivePoll tick retries instead of paying the multi-second JSON
      # parse cost that was freezing the event loop during a full refresh.
      if (is.finite(rds_info$size) && rds_info$size > 0 &&
          as.numeric(difftime(rds_info$mtime, info$mtime, units = "secs")) >= -2) {
        data <- tryCatch(readRDS(rds_path), error = function(e) NULL)
        # Generation-consistency: when a commit marker exists, the RDS must
        # carry exactly that generation.  A mismatch means the RDS is stale —
        # fall through to the JSON parse instead of serving old data.
        gen <- cops_cache_file_generation(path)
        rds_gen <- if (is.list(data)) {
          cops_or_dash(data$generation_id,
                       if (is.list(data$meta)) cops_or_dash(data$meta$generation_id, "") else "")
        } else ""
        if (is.list(data) && !is.null(data$nodes) &&
            (!nzchar(gen) || identical(rds_gen, gen))) {
          COPS_SNAPSHOT_CACHE[[key]] <- list(
            file_id = file_id,
            content_id = digest::digest(path, algo = "xxhash64", file = TRUE),
            data = data,
            accessed_at = Sys.time()
          )
          cops_snapshot_cache_prune()
          COPS_CACHE_LAST <<- list(path = path, mtime = info$mtime, size = info$size,
                                  data = data)
          return(data)
        }
        if (nzchar(gen) && !identical(rds_gen, gen)) {
          # Stale RDS — parse JSON directly rather than returning nothing.
          rds_info <- NULL
        } else {
          return(NULL)
        }
      } else {
        # The RDS companion lags the JSON beyond the write window.  When a
        # generation marker exists the JSON is authoritative — an RDS write
        # that failed or was skipped must not freeze the view on stale data
        # forever, so fall through to the JSON parse instead of retrying.
        if (nzchar(cops_cache_file_generation(path))) {
          rds_info <- NULL
        } else {
          return(NULL)
        }
      }
    }

    # Let jsonlite stream from the file instead of allocating a second 47 MB
    # character vector and then pasting it into a third copy.
    envelope <- jsonlite::fromJSON(path, simplifyVector = FALSE,
                                   simplifyDataFrame = FALSE,
                                   simplifyMatrix = FALSE)
    # The legacy cache stores {ok, command, data, error}.  The new collection
    # file stores {nodes, generated_at}, which we treat as the data payload.
    data <- if (isTRUE(envelope$ok)) envelope$data
            else if (is.list(envelope$nodes)) list(
              nodes = envelope$nodes,
              meta = if (is.list(envelope$meta)) envelope$meta else list(),
              generated_at = envelope$generated_at,
              generation_id = envelope$generation_id
            )
            else NULL
    if (!is.null(data)) {
      COPS_SNAPSHOT_CACHE[[key]] <- list(
        file_id = file_id,
        content_id = digest::digest(path, algo = "xxhash64", file = TRUE),
        data = data,
        accessed_at = Sys.time()
      )
      cops_snapshot_cache_prune()
      COPS_CACHE_LAST <<- list(path = path, mtime = info$mtime, size = info$size,
                              data = data)
    }
    data
  }, error = function(e) {
    if (exists("cops_diag_log", mode = "function")) {
      cops_diag_log(
        "cache", "snapshot_read_failed", "Unable to parse the active snapshot",
        "ERROR", list(path = path, error = conditionMessage(e)),
        dedupe_key = paste0("snapshot_read_failed:", path), min_interval = 60
      )
    }
    NULL
  })
}

#' Return the content fingerprint for a cached snapshot.
#'
#' The digest is computed once from the JSON file on a parse miss. Unlike
#' digesting the large nested R object in every Shiny session, subsequent calls
#' are constant-time. Reading is triggered when necessary so callers always get
#' an ID for the current file version.
cops_cache_content_id <- function(path = cops_cache_active_path()) {
  if (!is.character(path) || length(path) != 1L || !nzchar(path) || !file.exists(path)) return("")
  info <- file.info(path)
  file_id <- cops_cache_file_id(path, info)
  # Same tier resolution as cops_cache_read_path("auto") — entries are
  # stored under the tier-suffixed key, so an un-suffixed lookup always
  # misses and hot callers would see a permanent "" (blank snapshot_hash).
  tier <- if (.cops_cache_is_merged_path(path)) "live" else "full"
  key <- paste0(cops_snapshot_cache_key(path), "|", tier)
  entry <- if (exists(key, envir = COPS_SNAPSHOT_CACHE, inherits = FALSE)) {
    COPS_SNAPSHOT_CACHE[[key]]
  } else NULL
  if (is.null(entry) || !identical(entry$file_id, file_id)) {
    if (is.null(cops_cache_read_path(path))) return("")
    entry <- COPS_SNAPSHOT_CACHE[[key]]
  }
  if (is.null(entry$content_id)) "" else as.character(entry$content_id)
}

#' Cache-hit-only snapshot read — returns the already-parsed snapshot for
#' the CURRENT file generation, or NULL when it has never been parsed in
#' this process.  Never pays the parse cost: the landing path uses this so
#' a first paint cannot be blocked by a 50MB RDS/JSON decode.
cops_cache_read_cached <- function(tier = c("auto", "live", "full")) {
  tier <- match.arg(tier)
  path <- cops_cache_active_path()
  if (!is.character(path) || !nzchar(path) || !file.exists(path)) return(NULL)
  info <- file.info(path)
  file_id <- cops_cache_file_id(path, info)
  if (identical(tier, "auto")) {
    tier <- if (.cops_cache_is_merged_path(path)) "live" else "full"
  }
  key <- paste0(cops_snapshot_cache_key(path), "|", tier)
  entry <- if (exists(key, envir = COPS_SNAPSHOT_CACHE, inherits = FALSE)) {
    COPS_SNAPSHOT_CACHE[[key]]
  } else NULL
  if (is.null(entry) || !identical(entry$file_id, file_id)) return(NULL)
  entry$data
}

#' Read the observation selected for display (live or Time Machine).
#' For the merged collection file this is the slim live projection — the
#' heavyweight detail subtrees stay in the full companion read.
cops_cache_read <- function() {
  cops_cache_read_path(cops_cache_active_path(), tier = "auto")
}

#' Read the COMPLETE snapshot (every detail subtree) for the observation
#' selected for display.  Use for domain endpoints, detail drawers, rule
#' evaluation, and any path that needs fields stripped from the live
#' projection.
cops_cache_read_full <- function() {
  cops_cache_read_path(cops_cache_active_path(), tier = "full")
}

#' Read only the collector's current merged snapshot (complete record).
#'
#' State-changing operations must use this function, never cops_cache_read(),
#' because the latter intentionally follows the global Time Machine pointer.
#' Returns the full record — mutations and evaluations need every subtree.
cops_cache_read_live <- function() {
  if (!file.exists(COPS_COLLECTION_FILE)) return(NULL)
  cops_cache_read_path(COPS_COLLECTION_FILE, tier = "full")
}

#' Merge the heavyweight detail subtrees back into one live-projection
#' node.  The fleet views run on the slim live tier; a detail drawer still
#' needs the complete record, so copy the stripped fields from the cached
#' full-tier read (one hydrate per generation, shared with the network
#' page and domain endpoints).  A missing full snapshot or node returns
#' the input unchanged — drawer fields render their normal "—" fallback.
cops_node_detail_enrich <- function(node, name = NULL, full = NULL) {
  if (!is.list(node)) return(node)
  strip <- if (exists("COPS_LIVE_STRIP_FIELDS", inherits = TRUE)) {
    get("COPS_LIVE_STRIP_FIELDS", inherits = TRUE)
  } else character(0)
  missing <- setdiff(strip, names(node))
  if (!length(missing)) return(node)
  if (is.null(full)) {
    full <- tryCatch(cops_cache_read_full(), error = function(e) NULL)
  }
  nodes <- if (is.list(full) && is.list(full$nodes)) full$nodes else NULL
  src <- NULL
  if (!is.null(nodes)) {
    key <- name %||% node$id %||% node$hostname
    if (!is.null(key) && nzchar(as.character(key)[1L])) {
      src <- nodes[[as.character(key)[1L]]]
    }
    if (is.null(src) && !is.null(node$hostname)) {
      hit <- which(vapply(nodes, function(n) {
        identical(as.character(n$hostname %||% ""), as.character(node$hostname))
      }, logical(1)))
      if (length(hit)) src <- nodes[[hit[1L]]]
    }
  }
  if (is.null(src)) return(node)
  for (f in missing) {
    if (!is.null(src[[f]])) node[[f]] <- src[[f]]
  }
  node
}

cops_cache_time_machine_active <- function() {
  if (!exists("cops_snapshot_time_machine_state", mode = "function")) return(FALSE)
  !is.null(tryCatch(cops_snapshot_time_machine_state(), error = function(e) NULL))
}

#' Cache metadata for display (age, path, size).
cops_cache_info <- function() {
  tryCatch({
    path <- cops_cache_active_path()
    if (!file.exists(path)) return(NULL)
    info <- file.info(path)
    state <- if (exists("cops_snapshot_time_machine_state", mode = "function")) {
      tryCatch(cops_snapshot_time_machine_state(), error = function(e) NULL)
    } else NULL
    list(path = path,
         mtime = info$mtime,
         size = info$size,
         generation = cops_cache_file_generation(path),
         time_machine = !is.null(state),
         time_machine_state = state)
  }, error = function(e) NULL)
}

#' Start the background refresh script if not already running.
cops_cache_start_refresh <- function(interval = 60) {
  script <- file.path(getwd(), "bin", "cops-refresh")
  if (!file.exists(script)) return()
  interval <- suppressWarnings(as.integer(interval))
  if (is.na(interval) || interval < 1L) interval <- 60L
  # Check if already running (pgrep returns PIDs of matching processes)
  existing <- tryCatch(
    suppressWarnings(system2("pgrep", c("-f", "cops-refresh"),
                             stdout = TRUE, stderr = FALSE)),
    error = function(e) character(0))
  if (length(existing) > 0 && any(nzchar(existing))) return()  # already running
  # Start with nohup so it survives the R session
  log_file <- file.path(COPS_CACHE_DIR, "refresh.log")
  # system2() does not invoke a shell, so shell redirection tokens must not
  # be passed as arguments. Let system2 wire both streams to the log instead.
  system2("nohup", c(script, as.character(interval)),
          stdout = log_file, stderr = log_file, wait = FALSE)
}

# =============================================================================
# Safe in-memory cache for read-only app metadata
# =============================================================================
#
# Use this only for expensive, read-only lookups whose source rarely changes
# (config files, permission maps, metric registries).  The cache is keyed on
# both the logical key and a file mtime / version token so stale data is never
# returned.  Any writer MUST call cops_app_cache_invalidate() to clear the
# relevant key immediately after mutation.
#
# Data that must NOT be cached here:
#   - session tokens, user session state, current node state
#   - live sensor values, triggered events, notification outbox
#   - authorization decisions that can change between requests

COPS_APP_CACHE <- new.env(parent = emptyenv())

#' Safe app cache read.
#'
#' @param key      Logical cache key.
#' @param version  Version token (e.g. file mtime or hash). If NULL, current
#'   version is read from COPS_APP_CACHE[[key]]$version.
#' @return Cached value or NULL if missing / version mismatch.
cops_app_cache_get <- function(key, version = NULL) {
  if (!exists(key, envir = COPS_APP_CACHE)) return(NULL)
  entry <- COPS_APP_CACHE[[key]]
  if (!is.null(version) && !identical(entry$version, version)) return(NULL)
  if (is.null(version) && !is.null(entry$version)) return(NULL)
  entry$value
}

#' Safe app cache write.
#'
#' @param key      Logical cache key.
#' @param value    Value to cache.
#' @param version  Version token; the cache entry is only valid for callers
#'   that pass the same version, or for callers that do not specify one.
#'   A NULL version means "use current entry version".
cops_app_cache_set <- function(key, value, version = NULL) {
  COPS_APP_CACHE[[key]] <- list(value = value, version = version, time = Sys.time())
  invisible(value)
}

#' Invalidate one or all app cache entries.
#'
#' @param key  Logical key. If missing or NULL, the entire cache is cleared.
cops_app_cache_invalidate <- function(key = NULL) {
  if (is.null(key)) {
    rm(list = ls(COPS_APP_CACHE, all.names = TRUE), envir = COPS_APP_CACHE)
  } else if (exists(key, envir = COPS_APP_CACHE)) {
    rm(list = key, envir = COPS_APP_CACHE)
  }
  invisible(NULL)
}

#' Cache a static file-backed value.
#'
#' @param key      Logical key.
#' @param path     File path to use for mtime-based invalidation.
#' @param reader   Function to call when cache miss.
cops_app_cache_file <- function(key, path, reader) {
  mtime <- if (file.exists(path)) as.numeric(file.info(path)["mtime"]) else NULL
  value <- cops_app_cache_get(key, mtime)
  if (is.null(value)) {
    value <- reader(path)
    cops_app_cache_set(key, value, mtime)
  }
  value
}
