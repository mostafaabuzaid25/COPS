# =============================================================================
# auth_master_key.R — Load or generate the COPS master encryption key
# =============================================================================
#
# Key path: /etc/cops-auth/master.key
# The key is a libsodium secret key used for authenticated encryption
# of TOTP secrets. It MUST be owned by root with mode 0600 and outside Git.

library(sodium)

ksl_master_key_path <- function() {
  ksl_auth_cfg("storage", "master_key_path") %||% "/etc/cops-auth/master.key"
}

#' Read the master key from a root-only file. Generates one in test mode only.
ksl_load_master_key <- function(allow_test_gen = FALSE) {
  path <- ksl_master_key_path()

  if (!file.exists(path)) {
    if (isTRUE(allow_test_gen)) {
      # In testing, generate a deterministic-ephemeral key in temp.
      # NEVER use this for production.
      key <- sodium::random(32)
      Sys.setenv(COPS_MASTER_KEY = sodium::bin2hex(key))
      return(key)
    }
    stop(sprintf("Master key not found: %s", path))
  }

  info <- file.info(path)
  if (isTRUE(info$mode & 077)) {
    # Key file is group/other readable — fail closed
    stop(sprintf("Master key has insecure permissions: %s", path))
  }

<<<<<<< HEAD
  txt <- trimws(readLines(path, warn = FALSE))
  if (length(txt) == 0 || !nzchar(txt[1])) stop(sprintf("Master key file is empty: %s", path))
  tryCatch(sodium::hex2bin(txt[1]), error = function(e) {
    stop(sprintf("Master key is not valid hex: %s", path))
  })
=======
  raw <- readBin(path, "raw", n = 64)
  if (length(raw) < 32) stop(sprintf("Master key too short: %s", path))
  raw[1:32]
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
}

#' Load master key from env var or file.
ksl_master_key <- function(allow_test_gen = FALSE) {
  env <- Sys.getenv("COPS_MASTER_KEY", "")
  if (nzchar(env)) {
    return(sodium::hex2bin(env))
  }
  ksl_load_master_key(allow_test_gen = allow_test_gen)
}

#' Encrypt a plaintext secret (character or raw) into a hex ciphertext.
ksl_encrypt_secret <- function(plaintext, key = ksl_master_key()) {
  if (is.character(plaintext)) plaintext <- charToRaw(plaintext)
<<<<<<< HEAD
  nonce <- sodium::random(24)
  cipher <- sodium::data_encrypt(plaintext, key, nonce = nonce)
  c(nonce, cipher)
}

#' Decrypt a ciphertext (raw with prepended nonce) back to plaintext raw.
ksl_decrypt_secret <- function(ciphertext, key = ksl_master_key()) {
  if (length(ciphertext) <= 24) stop("Invalid ciphertext")
  nonce <- ciphertext[1:24]
  cipher <- ciphertext[-(1:24)]
  sodium::data_decrypt(cipher, key, nonce = nonce)
=======
  sodium::data_encrypt(plaintext, key, nonce = sodium::random(24))
}

#' Decrypt a ciphertext (raw) back to plaintext raw.
ksl_decrypt_secret <- function(ciphertext, key = ksl_master_key()) {
  sodium::data_decrypt(ciphertext, key)
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
}
