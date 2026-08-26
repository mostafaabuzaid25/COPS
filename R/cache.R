# =============================================================================
# cache.R — local snapshot cache on the COPS management node
# =============================================================================
#
# COPS runs on the management node (<COPS_MGMT>), which is the single application, collection, cache,
# IPMI, node-management, and orchestration host.  The IPMI collector runs
# local ipmitool to BMCs; the SSH collector fans out local pdsh/ssh to
# compute nodes; the Slurm collector SSHes to configured head nodes
# (configured head nodes).  All collectors write under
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
COPS_COLLECTION_FILE <- if (!is.null(site$collection_merged_file) && nzchar(as.character(site$collection_merged_file[1]))) as.character(site$collection_merged_file[1]) else Sys.getenv("COPS_COLLECTION_FILE", "/etc/cops-hpc-ops/collection/merged/all.json")

# In-memory cache keyed on mtime to avoid re-parsing the same JSON.
# Caches the PARSED object, not just the text, so repeated reads within the
# same mtime window return instantly without re-parsing.
COPS_CACHE_LAST <- list(path = NULL, mtime = NULL, size = NULL, data = NULL)

#' Ensure the cache directory exists.
cops_cache_init <- function() {
  tryCatch({
    if (!dir.exists(COPS_CACHE_DIR)) dir.create(COPS_CACHE_DIR, recursive = TRUE)
  }, error = function(e) NULL)
}

#' Read the cached snapshot. Returns NULL if no cache or unreadable.
#' Extracts the `data` payload from the backend envelope.  Cached by mtime
#' so repeated reads (e.g. every 1s in the poller) do not re-parse JSON.
cops_cache_read <- function() {
  tryCatch({
    # Prefer the new collection merge file, fall back to the legacy snapshot.
    path <- if (file.exists(COPS_COLLECTION_FILE)) COPS_COLLECTION_FILE else COPS_CACHE_FILE
    if (!file.exists(path)) return(NULL)
    info <- file.info(path)
    # Return cached parsed object if mtime and size are unchanged.
    # Checking both mtime and size guards against atomic-replace edge cases
    # where a temp file is renamed onto the target within the same second.
    if (identical(COPS_CACHE_LAST$path, path) &&
        !is.null(COPS_CACHE_LAST$mtime) &&
        COPS_CACHE_LAST$mtime == info$mtime &&
        identical(COPS_CACHE_LAST$size, info$size) &&
        !is.null(COPS_CACHE_LAST$data)) {
      return(COPS_CACHE_LAST$data)
    }
    json <- readLines(path, warn = FALSE)
    if (length(json) == 0) return(NULL)
    envelope <- jsonlite::fromJSON(paste(json, collapse = "\n"),
                                   simplifyVector = FALSE,
                                   simplifyDataFrame = FALSE,
                                   simplifyMatrix = FALSE)
    # The legacy cache stores {ok, command, data, error}.  The new collection
    # file stores {nodes, generated_at}, which we treat as the data payload.
    data <- if (isTRUE(envelope$ok)) envelope$data
            else if (is.list(envelope$nodes)) list(
              nodes = envelope$nodes,
              meta = if (is.list(envelope$meta)) envelope$meta else list(),
              generated_at = envelope$generated_at
            )
            else NULL
    if (!is.null(data)) {
      COPS_CACHE_LAST$path <<- path
      COPS_CACHE_LAST$mtime <<- info$mtime
      COPS_CACHE_LAST$size <<- info$size
      COPS_CACHE_LAST$data <<- data
    }
    data
  }, error = function(e) NULL)
}

#' Cache metadata for display (age, path, size).
cops_cache_info <- function() {
  tryCatch({
    path <- if (file.exists(COPS_COLLECTION_FILE)) COPS_COLLECTION_FILE else COPS_CACHE_FILE
    if (!file.exists(path)) return(NULL)
    info <- file.info(path)
    list(path = path,
         mtime = info$mtime,
         size = info$size)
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

#' Trigger an immediate one-shot refresh (non-blocking).
#' @param mode  "fast" = Slurm only (seconds), "full" = IPMI+SSH+Slurm (minutes)
cops_cache_refresh_now <- function(mode = "fast") {
  script <- file.path(getwd(), "bin", "cops-refresh")
  if (!file.exists(script)) return()
  if (mode == "full") {
    system2(script, "once",
            stdout = cops_site()$refresh_log,
            stderr = cops_site()$refresh_log,
            wait = FALSE)
  } else {
    # Fast: Slurm only.  Do not wait for the slow IPMI/SSH sweep.
    system2(script, c("--slurm", "--force"),
            stdout = cops_site()$refresh_log,
            stderr = cops_site()$refresh_log,
            wait = FALSE)
  }
}
