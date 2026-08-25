# =============================================================================
# utils.R — Shared safe extraction helpers used across report modules.
#
# These helpers normalize the NULL/empty/list/value patterns that appear
# throughout the COPS snapshot. Each report module previously defined its
# own copy (ksl_rep_or, ksl_rd_or, ksl_lc_or, ksl_rec_or). They now
# delegate to these shared implementations.
# =============================================================================

#' Safe string extraction: return default for NULL/empty/NA.
ksl_safe_or <- function(x, default = NA_character_) {
  if (is.null(x) || length(x) == 0L) return(as.character(default))
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (is.list(x)) x <- unlist(x, use.names = FALSE)
  v <- as.character(x[1L])
  if (is.na(v) || !nzchar(v)) as.character(default) else v
}

#' Strip CR/LF from email addresses and free-form text to prevent
#' email header injection.
ksl_sanitize_recipient <- function(x) {
  if (is.null(x) || length(x) == 0) return("")
  x <- as.character(x)
  x <- gsub("[\r\n]", "", x)
  trimws(x)
}

#' Safe numeric extraction: return default for NULL/empty/NA/non-finite.
ksl_safe_num <- function(x, default = NA_real_) {
  if (is.null(x)) return(default)
  if (is.list(x) && !is.null(x$value)) x <- x$value
  if (is.list(x)) x <- unlist(x, use.names = FALSE)
  v <- suppressWarnings(as.numeric(x[1L]))
  if (length(v) == 0L || is.na(v) || !is.finite(v)) default else v
}
