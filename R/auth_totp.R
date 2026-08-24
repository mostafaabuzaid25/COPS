# =============================================================================
# auth_totp.R — RFC 6238 TOTP handling
# =============================================================================
#
<<<<<<< HEAD
# Uses the 'otp' R package (R6 TOTP/HOTP) and 'qrcode' for QR.
# Secrets are encrypted at rest with libsodium.

library(otp)
library(qrcode)

KSL_BASE32_ALPHABET <- c(LETTERS, "2", "3", "4", "5", "6", "7")

#' Base32-encode raw bytes (RFC 4648, no padding).
ksl_base32_encode <- function(raw) {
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
    out[i] <- KSL_BASE32_ALPHABET[val + 1]
  }
  paste(out, collapse = "")
}
=======
# Uses package 'otp' for TOTP generation/verification and 'qrcode' for QR.
# Secrets are encrypted at rest with libsodium (R/auth_master_key.R).

library(otp)
library(qrcode)
library(sodium)
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c

#' Default TOTP parameters from configuration.
ksl_totp_defaults <- function() {
  list(
<<<<<<< HEAD
    digits = as.integer(ksl_auth_cfg("totp", "digits") %||% 6L),
    period = as.integer(ksl_auth_cfg("totp", "period_seconds") %||% 30L),
    algo   = ksl_auth_cfg("totp", "algorithm") %||% "sha1",
    skew   = as.integer(ksl_auth_cfg("totp", "allowed_skew_steps") %||% 1L)
=======
    digits = ksl_auth_cfg("totp", "digits") %||% 6L,
    period = ksl_auth_cfg("totp", "period_seconds") %||% 30L,
    algo   = ksl_auth_cfg("totp", "algorithm") %||% "sha1",
    skew   = ksl_auth_cfg("totp", "allowed_skew_steps") %||% 1L
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
  )
}

#' Generate a new base32 TOTP secret.
ksl_totp_generate_secret <- function() {
<<<<<<< HEAD
  raw <- sodium::random(20)
  ksl_base32_encode(raw)
}

#' Create an otp::TOTP object from a base32 secret.
ksl_totp_object <- function(secret) {
  d <- ksl_totp_defaults()
  otp::TOTP$new(secret, digits = d$digits, period = d$period, algorithm = d$algo)
}

#' Generate the current TOTP code for a secret.
ksl_totp_current <- function(secret) {
  t <- ksl_totp_object(secret)
  t$now()
=======
  otp::otp_gen_key(20)
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
}

#' Generate a QR code SVG for provisioning.
ksl_totp_qr_svg <- function(username, secret, issuer = "COPS") {
  domain <- ksl_auth_cfg("institutional_domain") %||% "case.edu"
  label <- paste0(username, "@", domain)
<<<<<<< HEAD
  t <- ksl_totp_object(secret)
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
ksl_totp_verify <- function(secret, code, last_accepted_step = NA_integer_) {
  t <- ksl_totp_object(secret)
  now <- Sys.time()
  for (i in (-ksl_totp_defaults()$skew):ksl_totp_defaults()$skew) {
    candidate_time <- now + i * ksl_totp_defaults()$period
    res <- t$verify(code, candidate_time, behind = 0L)
    if (!is.null(res)) {
      step <- as.integer(as.numeric(res) / ksl_totp_defaults()$period)
      if (!is.na(last_accepted_step) && step == last_accepted_step) {
        # Exact same time step used again — reject replay.
        return(NA_integer_)
      }
      return(step)
=======
  uri <- otp::otp_uri(label = label, secret = secret, issuer = issuer,
                      digits = ksl_totp_defaults()$digits,
                      period = ksl_totp_defaults()$period,
                      algorithm = ksl_totp_defaults()$algo)
  qr <- qrcode::qr_code(uri, ecl = "M")
  qrcode::generate_svg(qr, size = 2, padding = 1, background = "white", 
                       foreground = "black", css = "")
}

#' Verify a TOTP code. Returns current time step on success, NA on failure.
ksl_totp_verify <- function(secret, code, last_accepted_step = NA_integer_) {
  d <- ksl_totp_defaults()
  step <- as.integer(Sys.time() / d$period)

  for (i in (-d$skew):d$skew) {
    candidate <- step + i
    expected <- otp::totp(secret, digits = d$digits, period = d$period,
                          algorithm = d$algo, T0 = 0, t = candidate * d$period)
    if (identical(as.character(expected), as.character(code))) {
      if (!is.na(last_accepted_step) && identical(candidate, as.integer(last_accepted_step))) {
        # replay
        return(NA_integer_)
      }
      return(candidate)
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
    }
  }
  NA_integer_
}
