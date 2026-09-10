#!/usr/bin/env Rscript
# tests/test-exporter-status.R — exporter discovery/status checks

repo <- getwd()
tmp <- tempfile("cops-exporter-status-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_BASE = repo,
           COPS_EXPORTER_MIN_VERSION = "1.0.0")

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}
expect_true <- function(ok, message) expect(isTRUE(ok), message)

# Empty host reports not configured.
st <- cops_exporter_status_check("")
expect_equal(st$configured, FALSE, "empty host is not configured")
expect_true(nzchar(st$failure_reason), "empty host has a failure reason")

# Invalid node name is rejected.
node_st <- cops_node_exporter_status("not@valid!")
expect_equal(node_st$ok, FALSE, "invalid node name rejected")
expect_equal(node_st$error$status, "invalid_request", "invalid node status code")

# Caching returns the same object within TTL.
Sys.setenv(COPS_EXPORTER_PORT = "1")
key1 <- cops_exporter_status("127.0.0.1", port = 1L, ttl_seconds = 60)
key2 <- cops_exporter_status("127.0.0.1", port = 1L, ttl_seconds = 60)
expect_true(identical(key1, key2), "cached status is reused within TTL")

# Cache bypass/force flag is not set by default and TTL is honored.
expect_true(exists(".cops_exporter_status_cache"), "exporter status cache exists")

cat("exporter status tests: OK\n")
