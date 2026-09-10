# R/cache/cache_manager.R — simple TTL cache for API-first COPS.
#
# Wraps the existing in-memory cache used by api_client.R and collect.R with
# a common TTL-based interface.  The cache prevents querying infrastructure
# every time a Shiny component redraws and allows results to be reused across
# tabs.

.cops_api_cache <- new.env(parent = emptyenv())

#' Store a value in the API cache with a TTL in seconds.
cops_cache_set <- function(key, value, ttl = 30) {
  key <- as.character(key)[1L]
  .cops_api_cache[[key]] <- list(value = value, expires = as.numeric(Sys.time()) + ttl)
  invisible(value)
}

#' Retrieve a cached value if it has not expired.
cops_cache_get <- function(key, default = NULL) {
  key <- as.character(key)[1L]
  entry <- .cops_api_cache[[key]]
  if (is.null(entry)) return(default)
  if (as.numeric(Sys.time()) > entry$expires) {
    rm(list = key, envir = .cops_api_cache)
    return(default)
  }
  entry$value
}

#' Invalidate one or all cached entries.
cops_cache_invalidate <- function(key = NULL) {
  if (is.null(key)) {
    to_remove <- ls(envir = .cops_api_cache)
  } else {
    to_remove <- as.character(key)[1L]
    if (!to_remove %in% ls(envir = .cops_api_cache)) return(invisible(FALSE))
  }
  for (k in to_remove) rm(list = k, envir = .cops_api_cache)
  invisible(TRUE)
}
