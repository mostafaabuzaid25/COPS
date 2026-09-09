# R/https_security.R — reverse-proxy source-IP helpers
#
# COPS relies on an upstream HTTPS terminator for transport security. This
# file only contains the proxy-secret validation and source-IP extraction that
# lets COPS trust the X-Forwarded-* headers from the configured upstream.

cops_proxy_secret_file <- function() {
  Sys.getenv("COPS_PROXY_SECRET_FILE", "/etc/cops/proxy.secret")
}

cops_proxy_secret <- function() {
  path <- cops_proxy_secret_file()
  if (!file.exists(path)) return("")
  value <- tryCatch(trimws(readLines(path, n = 1L, warn = FALSE)), error = function(e) "")
  if (length(value) != 1L || nchar(value) < 32L) "" else value
}

cops_request_value <- function(request, key, default = "") {
  value <- tryCatch(request[[key]], error = function(e) NULL)
  if (is.null(value) || length(value) == 0L || is.na(value[1])) return(default)
  as.character(value[1])
}

cops_constant_time_equal <- function(a, b) {
  if (!is.character(a) || !is.character(b) || length(a) != 1L || length(b) != 1L) return(FALSE)
  ar <- as.integer(charToRaw(enc2utf8(a)))
  br <- as.integer(charToRaw(enc2utf8(b)))
  if (length(ar) != length(br) || length(ar) == 0L) return(FALSE)
  difference <- 0L
  for (i in seq_along(ar)) difference <- bitwOr(difference, bitwXor(ar[i], br[i]))
  identical(difference, 0L)
}

cops_request_proxy_authenticated <- function(request) {
  expected <- cops_proxy_secret()
  supplied <- cops_request_value(request, "HTTP_X_COPS_PROXY_SECRET")
  nzchar(expected) && nzchar(supplied) && cops_constant_time_equal(expected, supplied)
}

cops_request_source_ip <- function(request) {
  remote <- cops_request_value(request, "REMOTE_ADDR")
  if (!cops_request_proxy_authenticated(request)) return(substr(remote, 1L, 64L))
  forwarded <- cops_request_value(request, "HTTP_X_FORWARDED_FOR")
  candidate <- trimws(strsplit(forwarded, ",", fixed = TRUE)[[1L]][1L])
  valid <- nzchar(candidate) && tryCatch({
    ipaddress::ip_address(candidate)
    TRUE
  }, error = function(e) FALSE)
  if (isTRUE(valid)) candidate else substr(remote, 1L, 64L)
}
