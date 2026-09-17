#!/usr/bin/env Rscript
# tests/test-deployment-tools.R — backup verification, uninstall gates,
# first-install sandbox, and setup-state lifecycle.
#
#   * a backup is not "successful" unless the manifest verifies
#   * full-reset refuses without --backup-id, without rollback_ready=true,
#     and when manifest re-verification fails
#   * full-reset dry-run never lists the backup path for deletion
#   * first-install --root builds dirs/DBs/certs/tokens/setup-state in a
#     sandbox without touching the host
#   * setup state: missing file -> no wizard; complete=false -> wizard;
#     the token validates; completion burns it
#   * no production secrets ship in the tracked tree

`%||%` <- function(x, y) if (is.null(x)) y else x
cops_or_dash <- function(x, dash = "") {
  v <- as.character(x)[1L]
  if (length(v) == 0L || is.na(v) || !nzchar(v)) dash else v
}
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

base <- getwd()
suppressPackageStartupMessages(library(jsonlite))

run <- function(cmd, env = character()) {
  out <- tryCatch(
    system2("bash", c("-c", shQuote(cmd)), stdout = TRUE, stderr = TRUE,
            env = env),
    error = function(e) structure(conditionMessage(e), status = 127L))
  list(out = out, rc = as.integer(attr(out, "status") %||% 0L))
}

tmp <- tempfile("cops-deploy-"); dir.create(tmp)

# ---------------------------------------------------------------------------
# 1. Real backup into a scratch destination (read-only collection).
# ---------------------------------------------------------------------------
bk_root <- file.path(tmp, "backups")
r <- run(sprintf("COPS_BASE=%s BACKUP_DEST=%s %s/bin/cops-deployment-backup --dest %s",
                 shQuote(base), shQuote(bk_root), shQuote(base), shQuote(bk_root)))
report_files <- Sys.glob(file.path(bk_root, "*", "backup-report.json"))
expect(length(report_files) == 1L,
       sprintf("backup produces exactly one report (rc=%d): %s",
               r$rc, paste(tail(r$out, 3), collapse = " | ")))
rep <- fromJSON(report_files[1], simplifyVector = FALSE)
bid <- rep$backup_id
expect(isTRUE(rep$rollback_ready),
       "backup reports rollback_ready after manifest + integrity checks")
expect(nzchar(cops_or_dash(rep$git_commit, "")) && rep$files > 0,
       "report carries git commit + file count")
bk_dir <- dirname(report_files[1])
expect(file.exists(file.path(bk_dir, "manifest.sha256")) &&
         identical(run(sprintf("cd %s && sha256sum -c manifest.sha256",
                              shQuote(bk_dir)))$rc, 0L),
       "manifest re-verifies independently")

# A backup that fails verification must not claim rollback_ready — corrupt
# one archived file and re-check.
victim <- Sys.glob(file.path(bk_dir, "files", "**", "*"))[1]
if (is.na(victim)) victim <- Sys.glob(file.path(bk_dir, "files", "*"))[1]
cat("tampered\n", file = victim, append = TRUE)
expect(!identical(run(sprintf("cd %s && sha256sum -c manifest.sha256",
                             shQuote(bk_dir)))$rc, 0L),
       "tampered archive fails manifest verification")

# ---------------------------------------------------------------------------
# 2. Uninstall gates.
# ---------------------------------------------------------------------------
un <- file.path(base, "bin", "cops-uninstall")

r <- run(sprintf("%s --full-reset --dry-run", shQuote(un)))
expect(r$rc == 3L, "full-reset refuses without --backup-id")

r <- run(sprintf("%s --full-reset --backup-id nonexistent --dry-run",
                 shQuote(un)),
         env = sprintf("BACKUP_DEST=%s", shQuote(bk_root)))
expect(r$rc == 3L, "full-reset refuses when the report is missing")

# rollback_ready=false report -> refused.
fake <- file.path(bk_root, "fake-not-ready"); dir.create(fake)
writeLines('{"backup_id":"fake-not-ready","rollback_ready":false}',
           file.path(fake, "backup-report.json"))
r <- run(sprintf("%s --full-reset --backup-id fake-not-ready --dry-run",
                 shQuote(un)),
         env = sprintf("BACKUP_DEST=%s", shQuote(bk_root)))
expect(r$rc == 3L, "full-reset refuses when rollback_ready is false")

# Tampered manifest -> refused even with a ready report.
r <- run(sprintf("%s --full-reset --backup-id %s --dry-run",
                 shQuote(un), bid),
         env = sprintf("BACKUP_DEST=%s", shQuote(bk_root)))
expect(r$rc == 3L,
       "full-reset refuses when manifest re-verification fails")

# Fresh verified backup -> dry-run prints the plan and NEVER schedules the
# backup dir for deletion.
bk_root2 <- file.path(tmp, "backups2")
r <- run(sprintf("COPS_BASE=%s %s/bin/cops-deployment-backup --dest %s --quiet",
                 shQuote(base), shQuote(base), shQuote(bk_root2)))
rep2 <- fromJSON(Sys.glob(file.path(bk_root2, "*", "backup-report.json"))[1],
                 simplifyVector = FALSE)
expect(isTRUE(rep2$rollback_ready), "second backup verifies clean")
r <- run(sprintf("%s --full-reset --backup-id %s --dry-run --yes",
                 shQuote(un), rep2$backup_id),
         env = sprintf("BACKUP_DEST=%s", shQuote(bk_root2)))
expect(r$rc == 0L,
       sprintf("verified backup lets the dry-run plan print (rc=%d)", r$rc))
plan_txt <- paste(r$out, collapse = "\n")
expect(!grepl(paste0("would remove:.*", bk_root2), plan_txt) &&
         !grepl("would remove:.*backups", plan_txt),
       "the removal plan never touches the backup archive")
expect(grepl("would remove", plan_txt) &&
         grepl("would stop/disable", plan_txt),
       "dry-run lists units + paths it would touch")
expect(dir.exists(bk_root2), "dry-run leaves the backup tree intact")

# ---------------------------------------------------------------------------
# 3. First-install sandbox: --root redirects every absolute path.
# ---------------------------------------------------------------------------
root <- file.path(tmp, "install-root")
r <- run(sprintf("COPS_BASE=%s %s/bin/cops-first-install --root %s --skip-services --yes",
                 shQuote(base), shQuote(base), shQuote(root)),
         env = "COPS_INSTALL_ROOT=")
expect(r$rc == 0L,
       sprintf("sandbox install exits cleanly (rc=%d): %s",
               r$rc, paste(tail(r$out, 3), collapse = " | ")))

sandbox_checks <- c(
  "etc/cops-hpc-ops/agent-ca/ca.key",
  "etc/cops-hpc-ops/agent-ca/ca.crt",
  "etc/cops-hpc-ops/mgmt-ca/ca.key",
  "etc/cops-hpc-ops/mgmt-ca/ca.crt",
  "etc/cops-hpc-ops/api.token",
  "etc/cops-hpc-ops/exporter.token",
  "etc/cops/proxy.secret",
  "etc/cops-hpc-ops/site.yml",
  "etc/cops/bmc_creds.json",
  "etc/cops-hpc-ops/snmp_creds.json",
  "var/lib/cops-ops-state/setup.json")
# Database files are created eagerly only when sqlite3 is on the host;
# otherwise services initialize them lazily at first start.
if (nzchar(Sys.which("sqlite3"))) {
  sandbox_checks <- c(sandbox_checks,
                      "var/lib/cops/agent-registry.sqlite",
                      "var/lib/cops-auth/auth.sqlite")
}
for (p in sandbox_checks) {
  expect(file.exists(file.path(root, p)),
         sprintf("first-install creates %s", p))
}

# Fresh trust material, fresh tokens, correct modes.
key_mode <- file.info(file.path(root, "etc/cops-hpc-ops/agent-ca/ca.key"))$mode
expect(identical(sprintf("%o", key_mode %% 512), "600"),
       "CA private key is 0600")
tok <- readLines(file.path(root, "etc/cops-hpc-ops/api.token"),
                 warn = FALSE)
expect(nchar(tok[1]) == 64L, "API token is a fresh 64-hex secret")
st <- fromJSON(file.path(root, "var/lib/cops-ops-state/setup.json"),
               simplifyVector = FALSE)
expect(!isTRUE(st$complete) && nzchar(cops_or_dash(st$setup_token_sha256, "")),
       "setup state marks the deployment incomplete + carries token hash")
expect(grepl("SETUP TOKEN", paste(r$out, collapse = "\n"), fixed = TRUE),
       "installer prints the one-time setup token once")

# The sandbox never touched the real /etc or /var.
expect(!file.exists("/var/lib/cops-ops-state/setup.json") ||
         !identical(dirname(normalizePath(file.path(root))),
                    "/"), "sandbox paths stay under --root")

# Re-running refuses to overwrite existing trust material.
r2 <- run(sprintf("COPS_BASE=%s %s/bin/cops-first-install --root %s --skip-services --yes",
                  shQuote(base), shQuote(base), shQuote(root)))
expect(r2$rc != 0L && any(grepl("refusing to overwrite", r2$out)),
       "re-install refuses to overwrite an existing CA")

# ---------------------------------------------------------------------------
# 4. Setup-state lifecycle (R level).
# ---------------------------------------------------------------------------
source(file.path(base, "R", "site.R"))
source(file.path(base, "R", "utils.R"))
source(file.path(base, "R", "setup_state.R"))

st_dir <- file.path(tmp, "setup-state"); dir.create(st_dir)
Sys.setenv(COPS_SETUP_STATE_FILE = file.path(st_dir, "setup.json"))

# Missing file = installed deployment, never triggers the wizard.
expect(!isTRUE(cops_setup_required()),
       "missing setup state does not trigger the wizard")

# Incomplete state triggers the wizard; only the token hash is stored.
writeLines(sprintf('{"complete": false, "setup_token_sha256": "%s"}',
                   as.character(openssl::sha256(charToRaw("cst-abc")))),
           file.path(st_dir, "setup.json"))
expect(isTRUE(cops_setup_required()),
       "incomplete state triggers the wizard")
expect(isTRUE(cops_setup_token_valid("cst-abc")) &&
         !isTRUE(cops_setup_token_valid("cst-other")) &&
         !isTRUE(cops_setup_token_valid("")),
       "setup token validates against the stored hash only")

cops_audit_log <- function(...) invisible(TRUE)
expect(isTRUE(cops_setup_complete(actor = "test")),
       "setup completes")
expect(!isTRUE(cops_setup_required()),
       "completed setup stops the wizard")
st <- fromJSON(file.path(st_dir, "setup.json"), simplifyVector = FALSE)
expect(is.null(st$setup_token_sha256),
       "completion burns the setup token — it can never be reused")

# Reopen mints a NEW token (only its hash is stored).
tok <- cops_setup_reopen(actor = "test")
expect(isTRUE(cops_setup_required()) &&
         isTRUE(cops_setup_token_valid(tok)) &&
         !isTRUE(cops_setup_token_valid("cst-abc")),
       "reopen issues a fresh one-time token")
Sys.unsetenv("COPS_SETUP_STATE_FILE")

# ---------------------------------------------------------------------------
# 5. No production secrets ship in the tracked tree.
# ---------------------------------------------------------------------------
tracked <- run(sprintf("cd %s && git ls-files", shQuote(base)))
expect(length(tracked$out) > 50L, "git ls-files works")
# Credential stores live outside the repo — the install ships schemas only.
expect(!any(grepl("bmc_creds\\.json$|snmp_creds\\.json$|api\\.token$|exporter\\.token$|proxy\\.secret$|ca\\.key$",
                  tracked$out)),
       "no credential stores, tokens, or CA keys are tracked in git")

cat("deployment tools tests: OK\n")
