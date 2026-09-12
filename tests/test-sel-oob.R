#!/usr/bin/env Rscript

suppressPackageStartupMessages(library(jsonlite))

`%||%` <- function(x, y) if (is.null(x)) y else x
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

root <- tempfile("cops-sel-oob-test-")
dir.create(root, recursive = TRUE)
on.exit(unlink(root, recursive = TRUE), add = TRUE)

ipmitool <- file.path(root, "ipmitool")
writeLines(c(
  "#!/bin/bash",
  "printf '%s\\n' \"$*\" >> \"$COPS_TEST_IPMI_ARGS\"",
  "case \"$*\" in",
  "  *'sel clear') touch \"$COPS_TEST_SEL_CLEARED\"; echo 'Clearing SEL. Please allow a few seconds to erase.' ;;",
  "  *'sel elist')",
  "    if [ -e \"$COPS_TEST_SEL_CLEARED\" ]; then",
  "      echo '0002 | 08/31/2026 | 06:00:08 | Event Logging Disabled SEL | Log area reset/cleared | Asserted'",
  "    else",
  "      echo '0001 | 08/31/2026 | 05:00:00 | Temperature | Upper Critical going high | Asserted'",
  "    fi",
  "    ;;",
  "  *) exit 3 ;;",
  "esac"
), ipmitool)
Sys.chmod(ipmitool, "0755")

snapshot <- file.path(root, "all.json")
writeLines(toJSON(list(nodes = list(
  node01 = list(hostname = "node01", profile = "gpu", bmc_ip = "192.0.2.11"),
  node02 = list(hostname = "node02", profile = "network", bmc_ip = "192.0.2.12"),
  node03 = list(hostname = "node03", profile = "cpu", bmc_ip = "0.0.0.0")
)), auto_unbox = TRUE, pretty = TRUE), snapshot)

secret <- "unit-test-password-must-not-leak"
credentials <- file.path(root, "credentials.json")
writeLines(toJSON(list(
  profiles = list(list(id = "gpu", username = "operator", password = secret)),
  node_credentials = list(node01 = "gpu")
), auto_unbox = TRUE, pretty = TRUE), credentials)
Sys.chmod(credentials, "0600")

old_env <- Sys.getenv(c("COPS_IPMITOOL", "COPS_SEL_VERIFY_DELAY", "COPS_TEST_IPMI_ARGS",
                        "COPS_TEST_SEL_CLEARED"), unset = NA_character_)
on.exit({
  for (name in names(old_env)) {
    if (is.na(old_env[[name]])) Sys.unsetenv(name)
    else do.call(Sys.setenv, setNames(list(old_env[[name]]), name))
  }
}, add = TRUE)

args_log <- file.path(root, "ipmi.args")
clear_marker <- file.path(root, "cleared")
Sys.setenv(COPS_IPMITOOL = ipmitool, COPS_SEL_VERIFY_DELAY = "0",
           COPS_TEST_IPMI_ARGS = args_log, COPS_TEST_SEL_CLEARED = clear_marker)

script <- normalizePath("bin/cops-sel-oob")
refresh_json <- file.path(root, "refresh.json")
targets <- file.path(root, "targets")
refresh_output <- system2(script, c("--action", "refresh", "--snapshot", snapshot,
  "--credentials", credentials, "--output", refresh_json,
  "--targets-output", targets, "--workers", "2"), stdout = TRUE, stderr = TRUE)
expect_equal(attr(refresh_output, "status") %||% 0L, 0L, "refresh should succeed")
refresh <- fromJSON(refresh_json, simplifyVector = FALSE)
expect_equal(names(refresh$targets), "node01", "only eligible IPMI hardware should be selected")
expect(isTRUE(refresh$targets$node01$ok), "LANplus refresh should be verified")
expect(grepl("Upper Critical", refresh$targets$node01$raw, fixed = TRUE),
       "live SEL output should be retained")

clear_json <- file.path(root, "clear.json")
clear_output <- system2(script, c("--action", "clear", "--snapshot", snapshot,
  "--credentials", credentials, "--output", clear_json, "--node", "node01"),
  stdout = TRUE, stderr = TRUE)
expect_equal(attr(clear_output, "status") %||% 0L, 0L, "clear should succeed")
cleared <- fromJSON(clear_json, simplifyVector = FALSE)$targets$node01
expect(isTRUE(cleared$clear_verified), "clear must be followed by a verified LANplus read")
expect_equal(cleared$verification_attempts, 1L, "empty SEL should verify immediately")

arguments <- paste(readLines(args_log), collapse = "\n")
expect(grepl("-I lanplus", arguments, fixed = TRUE), "ipmitool must use LANplus")
expect(grepl("-E", arguments, fixed = TRUE), "password must be supplied through the environment")
expect(!grepl(secret, arguments, fixed = TRUE), "password must never appear in process arguments")
expect(!grepl(secret, paste(c(refresh_output, clear_output), collapse = "\n"), fixed = TRUE),
       "password must never appear in command output")

cat("SEL LANplus collector tests: OK\n")
