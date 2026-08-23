# =============================================================================
# auth_totp.R — RFC 6238 TOTP handling
# =============================================================================
#
# Uses package 'otp' for TOTP generation/verification and 'qrcode' for QR.
# Secrets are encrypted at rest with libsodium (R/auth_master_key.R).

library(otp)
library(qrcode)
library(sodium)

#' Default TOTP parameters from configuration.
ksl_totp_defaults <- function() {
  list(
    digits = ksl_auth_cfg("totp", "digits") %||% 6L,
    period = ksl_auth_cfg("totp", "period_seconds") %||% 30L,
    algo   = ksl_auth_cfg("totp", "algorithm") %||% "sha1",
    skew   = ksl_auth_cfg("totp", "allowed_skew_steps") %||% 1L
  )
}

#' Generate a new base32 TOTP secret.
ksl_totp_generate_secret <- function() {
  otp::otp_gen_key(20)
}

#' Generate a QR code SVG for provisioning.
ksl_totp_qr_svg <- function(username, secret, issuer = "COPS") {
  domain <- ksl_auth_cfg("institutional_domain") %||% "case.edu"
  label <- paste0(username, "@", domain)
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
    }
  }
  NA_integer_
}
