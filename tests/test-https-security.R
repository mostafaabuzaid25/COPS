#!/usr/bin/env Rscript
# Server-authenticated HTTPS boundary tests. Browser authorization is supplied
# by the existing identity, password, role, and session layers.

suppressPackageStartupMessages(library(shiny))
source("R/site.R")
source("R/auth_identity.R")
source("R/ui_components.R")
source("R/security_config.R")
source("R/https_security.R")

temporary_root <- tempfile("cops-https-test-")
dir.create(temporary_root, mode = "0700")
on.exit(unlink(temporary_root, recursive = TRUE, force = TRUE), add = TRUE)
secret_file <- file.path(temporary_root, "proxy.secret")
proxy_secret <- paste(rep("a", 48), collapse = "")
writeLines(proxy_secret, secret_file)

Sys.setenv(
  COPS_PROXY_SECRET_FILE = secret_file,
  COPS_TLS_HOSTNAME = "cops.example.edu",
  COPS_ENV = "production",
  COPS_ALLOW_INSECURE_DEV = "false"
)

request <- list(
  REMOTE_ADDR = "127.0.0.1",
  HTTP_X_COPS_PROXY_SECRET = proxy_secret,
  HTTP_X_FORWARDED_PROTO = "https",
  HTTP_X_FORWARDED_HOST = "cops.example.edu",
  HTTP_X_FORWARDED_FOR = "192.0.2.10"
)
stopifnot(
  cops_request_is_secure(request),
  identical(cops_request_source_ip(request), "192.0.2.10")
)

forged <- request
forged$REMOTE_ADDR <- "192.0.2.44"
forged$HTTP_X_COPS_PROXY_SECRET <- "client-supplied-fake"
stopifnot(
  !cops_request_is_secure(forged),
  identical(cops_request_source_ip(forged), "192.0.2.44")
)

wrong_host <- request
wrong_host$HTTP_X_FORWARDED_HOST <- "other.example.edu"
stopifnot(!cops_request_is_secure(wrong_host))

Sys.setenv(COPS_ENV = "development", COPS_ALLOW_INSECURE_DEV = "true")
stopifnot(cops_request_is_secure(list()))

markup <- as.character(cops_https_security_ui())
stopifnot(
  grepl("HTTPS Security", markup, fixed = TRUE),
  !grepl("client certificate", markup, ignore.case = TRUE),
  !grepl("device", markup, ignore.case = TRUE)
)

cat("HTTPS security tests: OK\n")
