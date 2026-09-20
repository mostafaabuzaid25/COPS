# =============================================================================
# read_cache.R — bounded in-process LRU for deterministic read derivations
# =============================================================================
#
# P8 read cache.  Keys carry the caller's revision/generation seed, so a
# generation change makes old entries unreachable WITHOUT any explicit
# global invalidation sweep ("natural invalidation").  Only deterministic
# read derivations are cached — never authorization decisions, mutation
# results, secrets, or confirmations.
#
# Contract:
#   cops_read_cache_get(key)      -> value or NULL (miss)
#   cops_read_cache_set(key, val) -> bounded insert (LRU evict)
#   cops_read_cache(key, fn)      -> get-or-compute convenience wrapper
#   cops_read_cache_stats()       -> counters for the metrics endpoint
#
# Limits come from the environment (same tuning-knob convention as
# R/collect.R):  COPS_READ_CACHE_MAX_ENTRIES (default 128, hard cap 1024),
# COPS_READ_CACHE_MAX_BYTES (default 64 MiB best-effort by object size).

.cops_read_cache <- new.env(parent = emptyenv())
.cops_read_cache$entries <- new.env(parent = emptyenv())  # key -> list(value, size, tick)
.cops_read_cache$order <- character(0)                    # LRU order, oldest first
.cops_read_cache$stats <- new.env(parent = emptyenv())    # hit/miss/evict counters
.cops_read_cache$tick <- 0

cops_read_cache_limits <- function() {
  env_int <- function(nm, default, lo, hi) {
    v <- suppressWarnings(as.integer(Sys.getenv(nm, "")))
    if (is.na(v) || v < 1L) default else max(lo, min(hi, v))
  }
  list(
    max_entries = env_int("COPS_READ_CACHE_MAX_ENTRIES", 128L, 1L, 1024L),
    max_bytes   = env_int("COPS_READ_CACHE_MAX_BYTES",
                          64L * 1024L * 1024L, 1024L, 1024L * 1024L * 1024L)
  )
}

cops_read_cache_stat_bump <- function(name, by = 1) {
  cur <- .cops_read_cache$stats[[name]]
  .cops_read_cache$stats[[name]] <- (if (is.null(cur)) 0 else cur) + by
}

cops_read_cache_size <- function(value) {
  tryCatch(as.numeric(object.size(value)), error = function(e) 0)
}

cops_read_cache_get <- function(key) {
  key <- as.character(key)[1L]
  e <- .cops_read_cache$entries[[key]]
  if (is.null(e)) {
    cops_read_cache_stat_bump("miss")
    return(NULL)
  }
  # LRU touch — move key to the tail of the order vector.
  ord <- .cops_read_cache$order
  .cops_read_cache$order <- c(ord[ord != key], key)
  .cops_read_cache$tick <- .cops_read_cache$tick + 1
  e$tick <- .cops_read_cache$tick
  .cops_read_cache$entries[[key]] <- e
  cops_read_cache_stat_bump("hit")
  e$value
}

cops_read_cache_set <- function(key, value) {
  key <- as.character(key)[1L]
  lim <- cops_read_cache_limits()
  sz <- cops_read_cache_size(value)
  # Oversized single value: never cached (bytes cap is a bound, not a goal).
  if (sz > lim$max_bytes) {
    cops_read_cache_stat_bump("oversize_skip")
    return(invisible(FALSE))
  }
  .cops_read_cache$tick <- .cops_read_cache$tick + 1
  if (exists(key, envir = .cops_read_cache$entries, inherits = FALSE)) {
    .cops_read_cache$order <-
      c(.cops_read_cache$order[.cops_read_cache$order != key], key)
  } else {
    .cops_read_cache$order <- c(.cops_read_cache$order, key)
  }
  .cops_read_cache$entries[[key]] <-
    list(value = value, size = sz, tick = .cops_read_cache$tick)
  cops_read_cache_evict()
  invisible(TRUE)
}

cops_read_cache_evict <- function() {
  lim <- cops_read_cache_limits()
  ord <- .cops_read_cache$order
  while (length(ord) > lim$max_entries) {
    victim <- ord[1L]
    ord <- ord[-1L]
    rm(list = victim, envir = .cops_read_cache$entries)
    cops_read_cache_stat_bump("evict")
  }
  .cops_read_cache$order <- ord
  # Byte bound — best-effort: evict oldest until under the cap.
  total <- .cops_read_cache_bytes()
  ord <- .cops_read_cache$order
  while (total > lim$max_bytes && length(ord)) {
    victim <- ord[1L]
    ord <- ord[-1L]
    e <- .cops_read_cache$entries[[victim]]
    total <- total - (if (is.null(e)) 0 else e$size)
    rm(list = victim, envir = .cops_read_cache$entries)
    cops_read_cache_stat_bump("evict")
  }
  .cops_read_cache$order <- ord
  invisible(TRUE)
}

.cops_read_cache_bytes <- function() {
  ord <- .cops_read_cache$order
  if (!length(ord)) return(0)
  sum(vapply(ord, function(k) {
    e <- .cops_read_cache$entries[[k]]
    if (is.null(e)) 0 else e$size
  }, numeric(1)))
}

cops_read_cache <- function(key, fn) {
  hit <- cops_read_cache_get(key)
  if (!is.null(hit)) return(hit)
  value <- fn()
  cops_read_cache_set(key, value)
  value
}

cops_read_cache_stats <- function() {
  st <- .cops_read_cache$stats
  grab <- function(n) { v <- st[[n]]; if (is.null(v)) 0 else v }
  list(
    entries = length(.cops_read_cache$order),
    bytes   = .cops_read_cache_bytes(),
    hit     = grab("hit"),
    miss    = grab("miss"),
    evict   = grab("evict"),
    oversize_skip = grab("oversize_skip")
  )
}

# Test/maintenance hook — drops every entry.  Not wired into invalidation;
# generation-keyed entries expire themselves by key mismatch.
cops_read_cache_reset <- function() {
  rm(list = ls(.cops_read_cache$entries), envir = .cops_read_cache$entries)
  .cops_read_cache$order <- character(0)
  invisible(TRUE)
}
