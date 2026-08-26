# =============================================================================
# utils.R — Shared safe extraction helpers used across report modules.
#
# These helpers normalize the NULL/empty/list/value patterns that appear
# throughout the COPS snapshot. Each report module previously defined its
# own copy (cops_rep_or, cops_rd_or, cops_lc_or, cops_rec_or). They now
# delegate to these shared implementations.
# =============================================================================

#' Safe string extraction: return default for NULL/empty/NA.
cops_safe_or <- function(x, default = NA_character_) {
  if (is.null(x) || length(x) == 0L) return(as.character(default))
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (is.list(x)) x <- unlist(x, use.names = FALSE)
  v <- as.character(x[1L])
  if (is.na(v) || !nzchar(v)) as.character(default) else v
}

#' Strip CR/LF from email addresses and free-form text to prevent
#' email header injection.
cops_sanitize_recipient <- function(x) {
  if (is.null(x) || length(x) == 0) return("")
  x <- as.character(x)
  x <- gsub("[\r\n]", "", x)
  trimws(x)
}

#' Coerce x to string with a fallback for NULL/NA/empty values.
cops_or_dash <- function(x, dash = "") {
  if (is.null(x) || length(x) == 0) return(as.character(dash))
  v <- as.character(x[1L])
  if (is.na(v) || !nzchar(v)) as.character(dash) else v
}

#' Escape a subject line by removing CR/LF.
cops_escape_subject <- function(x) {
  if (is.null(x)) return("")
  x <- as.character(x)
  x <- gsub("[\r\n]", "", x)
  x
}

#' Escape HTML special characters for safe rendering.
cops_escape_html <- function(x) {
  if (is.null(x) || length(x) == 0) return("")
  x <- as.character(x)
  x <- gsub("&", "&amp;", x, fixed = TRUE)
  x <- gsub("<", "&lt;", x, fixed = TRUE)
  x <- gsub(">", "&gt;", x, fixed = TRUE)
  x <- gsub('"', "&quot;", x, fixed = TRUE)
  x
}

#' Safe numeric extraction: return default for NULL/empty/NA/non-finite.
cops_safe_num <- function(x, default = NA_real_) {
  if (is.null(x)) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (is.list(x)) x <- unlist(x, use.names = FALSE)
  v <- suppressWarnings(as.numeric(x[1L]))
  if (length(v) == 0L || is.na(v) || !is.finite(v)) default else v
}
