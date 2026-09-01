#!/usr/bin/env Rscript

# Regression tests for the consolidated cops_validate_* helpers.

repo <- normalizePath(file.path(dirname(commandArgs(FALSE)[grep("^--file=", commandArgs(FALSE))]), ".."),
                      mustWork = FALSE)
if (!dir.exists(file.path(repo, "R"))) repo <- normalizePath(getwd())

for (file in sort(list.files(file.path(repo, "R"), pattern = "\\.R$", full.names = TRUE))) source(file)

expect <- function(value, message) if (!isTRUE(value)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!isTRUE(all.equal(actual, expected))) stop(message, ": got ", deparse(actual),
                                                 ", expected ", deparse(expected), call. = FALSE)
}

# ---------------------------------------------------------------------------
# cops_validate_node
# ---------------------------------------------------------------------------

expect_equal(cops_validate_node("node01"), "node01",
             "cops_validate_node lower-cases and trims a valid name")
expect_equal(cops_validate_node("  NODE01  "), "node01",
             "cops_validate_node trims and lower-cases whitespace")
expect(is.null(cops_validate_node(NULL)), "NULL is invalid")
expect(is.null(cops_validate_node(NA_character_)), "NA is invalid")
expect(is.null(cops_validate_node(c("node01", "node02"))), "vector is invalid")
expect(is.null(cops_validate_node("node 01")), "spaces are invalid")

# ---------------------------------------------------------------------------
# cops_validate_jobid
# ---------------------------------------------------------------------------

expect_equal(cops_validate_jobid("12345"), "12345",
             "numeric job id is valid")
expect_equal(cops_validate_jobid("12345_1"), "12345_1",
             "array job id is valid")
expect(is.null(cops_validate_jobid("abc")), "letters are invalid")
expect(is.null(cops_validate_jobid("12345_12345_1")), "too many steps are invalid")
expect(is.null(cops_validate_jobid("123456789012345678901")), "too many digits are invalid")

# ---------------------------------------------------------------------------
# cops_validate_bmc_ipv4
# ---------------------------------------------------------------------------

expect(cops_validate_bmc_ipv4("192.168.1.1"), "valid IPv4 is accepted")
expect(!cops_validate_bmc_ipv4("0.0.0.0"), "0.0.0.0 is rejected")
expect(!cops_validate_bmc_ipv4("root"), "non-IP is rejected")
expect(!cops_validate_bmc_ipv4("192.168.1.256"), "out-of-range octet is rejected")
expect(!cops_validate_bmc_ipv4("192.168.1"), "incomplete quad is rejected")

# ---------------------------------------------------------------------------
# cops_validate_slurm_cluster_name
# ---------------------------------------------------------------------------

expect_equal(cops_validate_slurm_cluster_name("cluster-01"), "cluster-01",
             "simple cluster name is valid")
expect_equal(cops_validate_slurm_cluster_name("cluster_01"), "cluster_01",
             "underscore is valid")
expect(is.null(cops_validate_slurm_cluster_name("../escape")), "path traversal is invalid")
expect(is.null(cops_validate_slurm_cluster_name("name with space")), "spaces are invalid")

# ---------------------------------------------------------------------------
# cops_validate_drain_reason
# ---------------------------------------------------------------------------

expect_equal(cops_validate_drain_reason("memory upgrade"), "memory upgrade",
             "plain text reason is valid")
expect_equal(cops_validate_drain_reason(""), "",
             "empty string is valid but empty")
expect(is.null(cops_validate_drain_reason("; rm -rf /")), "shell metacharacters are rejected")
expect(is.null(cops_validate_drain_reason("`whoami`")), "backticks are rejected")

cat("validator tests: OK\n")
