#!/usr/bin/env Rscript

# Canonical site configuration tests: precedence chain (defaults < site.yml
# < COPS_* env), derived paths, and the accessor surface that replaced
# scattered Sys.getenv()/hardcoded reads.

repo <- getwd()
tmp <- tempfile("cops-site-test-")
dir.create(tmp, recursive = TRUE)

# Point the loader at an isolated site.yml + environment.
site_yml <- file.path(tmp, "site.yml")
writeLines(c(
  'mgmt: "yaml-mgmt"',
  'fnd: "10.9.9.9"',
  'agent_port: 4999',
  'lib_dir: "%s"',
  'cluster_prefix_map:',
  '  testcluster: ["^testnode[0-9]+"]'
), site_yml)  # %s placeholder filled below via sprintf? keep simple:
writeLines(gsub("%s", file.path(tmp, "lib"),
                readLines(site_yml), fixed = TRUE), site_yml)

Sys.setenv(COPS_SITE_CONFIG = site_yml,
           COPS_FND = "env-fnd-override",
           COPS_AGENT_REGISTRY = file.path(tmp, "reg.sqlite"))
# Legacy alias must NOT win over the canonical variable.
Sys.setenv(COPS_EXPORTER_PORT = "4555")

source(file.path(repo, "R", "site.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected),
                                         call. = FALSE)
}

reset_site <- function() {
  if (exists("COPS_SITE", envir = .GlobalEnv))
    rm("COPS_SITE", envir = .GlobalEnv)
  invisible(cops_site())
}

# --- Precedence --------------------------------------------------------------
s <- reset_site()
expect_equal(s$mgmt, "yaml-mgmt", "site.yml overrides the built-in default")
expect_equal(s$fnd, "env-fnd-override",
             "COPS_FND env overrides the site.yml value")
expect_equal(s$agent_port, 4555L,
             "COPS_EXPORTER_PORT env overrides site.yml agent_port")
expect_equal(s$fnd_port, 3838L,
             "un-configured keys keep the built-in default")

# Derived paths follow the resolved base directories.
expect_equal(s$agent_registry, file.path(tmp, "reg.sqlite"),
             "explicit COPS_AGENT_REGISTRY wins")
expect_equal(s$config_dir, file.path(s$app_dir, "config"),
             "config_dir derives from app_dir when unset")

# --- Accessors ---------------------------------------------------------------
expect_equal(cops_agent_port(), 4555L, "cops_agent_port honours the env alias")
Sys.unsetenv("COPS_EXPORTER_PORT")
reset_site()
expect_equal(cops_agent_port(), 4999L,
             "cops_agent_port falls through to the site.yml value")
Sys.setenv(COPS_AGENT_PORT = "5999")
reset_site()
expect_equal(cops_agent_port(), 5999L, "COPS_AGENT_PORT beats site.yml")
Sys.unsetenv("COPS_AGENT_PORT")

# Defaults still hold when neither env nor site.yml set the value.
s2 <- reset_site()
expect_equal(s2$api_base, "http://127.0.0.1:8000", "api_base default")

# cluster_prefix_map is operator data — loaded from site.yml, not code.
expect_equal(s2$cluster_prefix_map$testcluster, "^testnode[0-9]+",
             "cluster prefix map comes from site.yml")

# config_file helper resolves inside the configured config dir.
expect_equal(cops_config_file("racks.csv"),
             file.path(s2$config_dir, "racks.csv"),
             "cops_config_file resolves under config_dir")

# Typed data-service settings follow the same deployment boundary.
expect_equal(s2$data_service_url, "", "remote data service is opt-in")
expect_equal(s2$data_service_timeout_s, 15L, "bounded default data-service timeout")
Sys.setenv(COPS_DATA_SERVICE_URL = "https://data.fixture.invalid/private",
           COPS_DATA_SERVICE_TOKEN_FILE = file.path(tmp, "service-token"),
           COPS_DATA_SERVICE_CA_FILE = file.path(tmp, "data-ca.pem"),
           COPS_DATA_SERVICE_TIMEOUT_S = "7")
s3 <- reset_site()
expect_equal(s3$data_service_url, "https://data.fixture.invalid/private", "data endpoint uses canonical env boundary")
expect_equal(s3$data_service_token_file, file.path(tmp, "service-token"), "credential reference is configurable")
expect_equal(s3$data_service_ca_file, file.path(tmp, "data-ca.pem"), "data TLS trust is configurable")
expect_equal(s3$data_service_timeout_s, 7, "data timeout env override parsed")
Sys.unsetenv(c("COPS_DATA_SERVICE_URL", "COPS_DATA_SERVICE_TOKEN_FILE",
               "COPS_DATA_SERVICE_CA_FILE", "COPS_DATA_SERVICE_TIMEOUT_S"))
reset_site()
cat("site configuration tests: OK\n")
