# =============================================================================
# auth_master_key.R — Load or generate the COPS master encryption key
# =============================================================================
#
# Key path: /etc/cops-auth/master.key
# The key is a libsodium secret key used for authenticated encryption
# of TOTP secrets. It MUST be owned by root with mode 0600 and outside Git.

library(sodium)

cops_master_key_path <- function() {
  cops_auth_cfg("storage", "master_key_path") %||%
    if (exists("cops_site") && !is.null(cops_site()$master_key) && nzchar(as.character(cops_site()$master_key[1]))) as.character(cops_site()$master_key[1]) else "/etc/cops-auth/master.key"
}

#' Read the master key from a root-only file. Generates one in test mode only.
cops_load_master_key <- function(allow_test_gen = FALSE) {
  path <- cops_master_key_path()

  if (!file.exists(path)) {
    test_root <- normalizePath(tempdir(), winslash = "/", mustWork = TRUE)
    candidate <- normalizePath(dirname(path), winslash = "/", mustWork = FALSE)
    if (isTRUE(allow_test_gen) && identical(Sys.getenv("COPS_TEST_MODE", ""), "1") &&
        startsWith(candidate, test_root)) {
      # In testing, generate an ephemeral key in a temp file with 0600 perms.
      # NEVER use this for production.
      key <- sodium::random(32)
      tmp_dir <- dirname(path)
      if (!dir.exists(tmp_dir)) dir.create(tmp_dir, recursive = TRUE, mode = "0700")
      writeLines(sodium::bin2hex(key), path)
      Sys.chmod(path, mode = "0600")
      return(key)
    }
    stop(sprintf("Master key not found: %s", path))
  }

  info <- file.info(path)
  if (is.na(info$mode) || bitwAnd(as.integer(info$mode), 63L) != 0L) {
    # Key file is group/other readable — fail closed
    stop(sprintf("Master key has insecure permissions: %s", path))
  }

  txt <- trimws(readLines(path, warn = FALSE))
  if (length(txt) == 0 || !nzchar(txt[1])) stop(sprintf("Master key file is empty: %s", path))
  tryCatch(sodium::hex2bin(txt[1]), error = function(e) {
    stop(sprintf("Master key is not valid hex: %s", path))
  })
}

#' Load master key from file. The env var fallback is kept only for
#' backward compatibility with existing test harnesses that set
#' COPS_MASTER_KEY directly; production always reads from the file.
cops_master_key <- function(allow_test_gen = FALSE) {
  env <- Sys.getenv("COPS_MASTER_KEY", "")
  if (nzchar(env)) {
    if (file.exists(env)) {
      # COPS_MASTER_KEY is a file path: read the hex key from it.
      return(cops_load_master_key(allow_test_gen = allow_test_gen))
    }
    # Raw key material in an environment variable is allowed only in an
    # explicit test process. Production must use a protected key file.
    if (!identical(Sys.getenv("COPS_TEST_MODE", ""), "1")) {
      stop("COPS_MASTER_KEY must name a protected key file outside test mode")
    }
    key <- sodium::hex2bin(env)
    if (length(key) != 32L) stop("COPS_MASTER_KEY must contain exactly 32 bytes")
    return(key)
  }
  cops_load_master_key(allow_test_gen = allow_test_gen)
}

#' Encrypt a plaintext secret (character or raw) into a hex ciphertext.
cops_encrypt_secret <- function(plaintext, key = cops_master_key()) {
  if (is.character(plaintext)) plaintext <- charToRaw(plaintext)
  nonce <- sodium::random(24)
  cipher <- sodium::data_encrypt(plaintext, key, nonce = nonce)
  c(nonce, cipher)
}

#' Decrypt a ciphertext (raw with prepended nonce) back to plaintext raw.
cops_decrypt_secret <- function(ciphertext, key = cops_master_key()) {
  if (length(ciphertext) <= 24) stop("Invalid ciphertext")
  nonce <- ciphertext[1:24]
  cipher <- ciphertext[-(1:24)]
  sodium::data_decrypt(cipher, key, nonce = nonce)
}
