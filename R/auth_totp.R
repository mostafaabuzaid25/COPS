# =============================================================================
# auth_totp.R — RFC 6238 TOTP handling
# =============================================================================
#
# Uses the 'otp' R package (R6 TOTP/HOTP) and 'qrcode' for QR.
# Secrets are encrypted at rest with libsodium.

library(otp)
library(qrcode)

COPS_BASE32_ALPHABET <- c(LETTERS, "2", "3", "4", "5", "6", "7")

#' Base32-encode raw bytes (RFC 4648, no padding).
cops_base32_encode <- function(raw) {
  if (length(raw) == 0) return("")
  bits <- unlist(lapply(as.integer(raw), function(x) {
    as.integer(intToBits(x)[1:8])
  }))
  # pad to multiple of 5
  pad <- (5 - (length(bits) %% 5)) %% 5
  if (pad > 0) bits <- c(bits, rep(0, pad))

  out <- character(length(bits) / 5)
  for (i in seq_along(out)) {
    chunk <- bits[(i - 1) * 5 + 1:5]
    val <- sum(chunk * 2^(4:0))
    out[i] <- COPS_BASE32_ALPHABET[val + 1]
  }
  paste(out, collapse = "")
}

#' Default TOTP parameters from configuration.
cops_totp_defaults <- function() {
  list(
    digits = as.integer(cops_auth_cfg("totp", "digits") %||% 6L),
    period = as.integer(cops_auth_cfg("totp", "period_seconds") %||% 30L),
    algo   = cops_auth_cfg("totp", "algorithm") %||% "sha1",
    skew   = as.integer(cops_auth_cfg("totp", "allowed_skew_steps") %||% 1L)
  )
}

#' Generate a new base32 TOTP secret.
cops_totp_generate_secret <- function() {
  raw <- sodium::random(20)
  cops_base32_encode(raw)
}

#' Create an otp::TOTP object from a base32 secret.
cops_totp_object <- function(secret) {
  d <- cops_totp_defaults()
  otp::TOTP$new(secret, digits = d$digits, period = d$period, algorithm = d$algo)
}

#' Generate the current TOTP code for a secret.
cops_totp_current <- function(secret) {
  t <- cops_totp_object(secret)
  t$now()
}

#' Generate a QR code SVG for provisioning.
cops_totp_qr_svg <- function(username, secret, issuer = "COPS") {
  domain <- cops_auth_cfg("institutional_domain") %||%
            if (exists("cops_site") && !is.null(cops_site()$institutional_domain) && nzchar(as.character(cops_site()$institutional_domain[1]))) as.character(cops_site()$institutional_domain[1]) else "example.edu"
  label <- paste0(username, "@", domain)
  t <- cops_totp_object(secret)
  uri <- t$provisioning_uri(label, issuer = issuer)
  qr <- qrcode::qr_code(uri, ecl = "M")
  tmp <- tempfile("cops-qr-", fileext = ".svg")
  on.exit(unlink(tmp), add = TRUE)
  qrcode::generate_svg(qr, size = 240, background = "white",
                       foreground = "black", filename = tmp, show = FALSE)
  svg <- paste(readLines(tmp, warn = FALSE), collapse = "\n")
  sub("<svg ", "<svg style=\"max-width: 100%; height: auto;\" ", svg, fixed = TRUE)
}

#' Verify a TOTP code. Returns time step on success, NA on failure.
cops_totp_verify <- function(secret, code, last_accepted_step = NA_integer_) {
  t <- cops_totp_object(secret)
  now <- Sys.time()
  for (i in (-cops_totp_defaults()$skew):cops_totp_defaults()$skew) {
    candidate_time <- now + i * cops_totp_defaults()$period
    res <- t$verify(code, candidate_time, behind = 0L)
    if (!is.null(res)) {
      step <- as.integer(as.numeric(res) / cops_totp_defaults()$period)
      if (!is.na(last_accepted_step) && step <= last_accepted_step) {
        # Replay protection is monotonic.  Once a newer skew-window step was
        # accepted, an older code can never be accepted afterward.
        return(NA_integer_)
      }
      return(step)
    }
  }
  NA_integer_
}
