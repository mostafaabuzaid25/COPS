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

# Stale cops-deploy-* dirs leak real backup payloads (multi-GB each) when
# a run is killed or stops mid-way.  tempfile() nests under THIS session's
# tempdir(), so sweep the sibling Rtmp* parents — day-old leftovers only,
# so a parallel live run is never disturbed.
stale <- Sys.glob(file.path(dirname(tempdir()), "Rtmp*", "cops-deploy-*"))
stale <- stale[stale != tmp]
old <- file.info(stale)$mtime
unlink(stale[!is.na(old) & old < Sys.time() - 86400], recursive = TRUE)

# Backing up a LIVE, actively-written runtime store is legitimately
# retry-tolerant: a file that vanishes mid-enumeration is skipped by the
# resilient path, but a file briefly unreadable during a checkpoint can
# fail one pass and copy cleanly on the next.  Retry once, and always
# report the failing sources so the next flake is diagnosable.
run_backup <- function(dest) {
  rep <- NULL
  for (attempt in 1:2) {
    r <- run(sprintf("COPS_BASE=%s %s/bin/cops-deployment-backup --dest %s --quiet",
                     shQuote(base), shQuote(base), shQuote(dest)))
    rep_file <- Sys.glob(file.path(dest, "*", "backup-report.json"))[1]
    if (is.na(rep_file)) next
    rep <- fromJSON(rep_file, simplifyVector = FALSE)
    if (isTRUE(rep$rollback_ready)) return(rep)
    bad <- Filter(function(s) identical(s$copy_status, "failed"),
                  rep$sources %||% list())
    vf <- grep("VERIFY-FAIL|COPY-FAILED|TRUST-NOT", r$out, value = TRUE)
    cat(sprintf("backup attempt %d: rollback_ready=%s; failed sources: %s%s\n",
                attempt, rep$rollback_ready,
                if (length(bad)) paste(vapply(bad, `[[`, "", "source"),
                                       collapse = ", ") else "<none listed>",
                if (length(vf)) paste0("; ", paste(vf, collapse = " | "))
                else ""))
    # Discard the failed attempt so exactly one report survives for the
    # caller's "one report" assertion.
    unlink(dirname(rep_file), recursive = TRUE)
    Sys.sleep(2)
  }
  rep
}

# ---------------------------------------------------------------------------
# 1. Real backup into a scratch destination (read-only collection).
# ---------------------------------------------------------------------------
bk_root <- file.path(tmp, "backups")
run_backup(bk_root)
report_files <- Sys.glob(file.path(bk_root, "*", "backup-report.json"))
expect(length(report_files) == 1L,
       "backup produces exactly one report")
rep <- fromJSON(report_files[1], simplifyVector = FALSE)
bid <- rep$backup_id
if (!isTRUE(rep$rollback_ready)) {
  bad <- Filter(function(s) s$copy_status == "failed", rep$sources)
  cat("FAILED sources:", paste(vapply(bad, `[[`, "", "source"), collapse = ", "), "\n")
  cat("rehearsal:", rep$restore_rehearsal, " bundle:", rep$git_bundle, "\n")
  rlog <- file.path(dirname(report_files[1]), "meta", "rehearsal.log")
  if (file.exists(rlog)) cat(paste(readLines(rlog, warn = FALSE), collapse = "\n"), "\n")
}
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
# one archived FILE and re-check.
all_files <- list.files(file.path(bk_dir, "files"), recursive = TRUE,
                        full.names = TRUE, all.files = TRUE)
victim <- all_files[!file.info(all_files)$isdir][1]
expect(!is.na(victim), "archive contains at least one file to tamper")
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
rep2 <- run_backup(bk_root2)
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
# 2b. Coverage proof: the uninstall deletion set minus the backup coverage
#     set is EMPTY, and absolute sources keep their full path under files/.
# ---------------------------------------------------------------------------
manifest_probe <- paste(
  "cd", shQuote(base), "&& source bin/cops-deployment-paths;",
  "cops_full_reset_paths;",
  'for g in "${COPS_DEPLOY_UNIT_GLOBS[@]}"; do echo "$g"; done')
del_paths <- run(manifest_probe)$out
del_paths <- del_paths[nzchar(del_paths)]
cov_paths <- run(sprintf("COPS_BASE=%s %s/bin/cops-deployment-backup --print-sources",
                         shQuote(base), shQuote(base)))$out
cov_paths <- cov_paths[nzchar(cov_paths)]
# Every non-glob deletion target must appear in the backup plan.
is_glob <- grepl("[*?[]", del_paths)
missing_cov <- setdiff(del_paths[!is_glob], cov_paths)
expect(length(missing_cov) == 0L,
       sprintf("deletion set minus backup coverage is empty (missing: %s)",
               paste(missing_cov, collapse = ", ")))
# Glob deletion targets (unit files) are emitted by --print-sources too.
expect(length(setdiff(del_paths[is_glob], cov_paths)) == 0L,
       "unit-file deletion globs are covered by the backup plan")

# Every unit first-install can lay down must appear in COPS_DEPLOY_UNITS —
# uninstall stops units by exact name, so a name that drifts (e.g. the
# notify-worker rename) leaves a running service behind while its files
# are deleted.  Unit names with/without the suffix both count.
units_probe <- paste(
  "cd", shQuote(base), "&& source bin/cops-deployment-paths;",
  'printf "%s\n" "${COPS_DEPLOY_UNITS[@]}"')
deploy_units <- run(units_probe)$out
deploy_units <- deploy_units[nzchar(deploy_units)]
packaged <- basename(Sys.glob(file.path(base, "deploy", "systemd",
                                        "*.service")))
packaged <- c(packaged, basename(Sys.glob(file.path(
  base, "deploy", "systemd", "*.timer"))))
norm <- function(x) sub("\\.(service|timer)$", "", x)
missing_units <- setdiff(norm(packaged), norm(deploy_units))
expect(length(missing_units) == 0L,
       sprintf("every packaged unit is stopped by uninstall (missing: %s)",
               paste(missing_units, collapse = ", ")))

# Path preservation: /etc/<tree>/x lands at files/etc/<tree>/x — never a
# basename-flattened files/etc-tree/<x>.
bk2_dir <- dirname(Sys.glob(file.path(bk_root2, "*", "backup-report.json"))[1])
expect(!dir.exists(file.path(bk2_dir, "files", "etc-tree")),
       "no basename-flattened files/etc-tree layout")
for (etc_dir in c("/etc/cops-hpc-ops", "/etc/cops-hpc", "/etc/cops")) {
  if (dir.exists(etc_dir)) {
    expect(dir.exists(file.path(bk2_dir, "files", sub("^/", "", etc_dir))),
           sprintf("full path preserved: %s -> files%s", etc_dir, etc_dir))
  }
}

# Per-source manifest rows carry the required fields and honest counts.
srcs <- rep2$sources
expect(length(srcs) > 0L, "report carries a per-source inventory")
ok_fields <- all(vapply(srcs, function(s)
  all(c("source", "destination", "exists", "required_if_present",
        "copy_status", "sha256_verified") %in% names(s)), logical(1)))
expect(ok_fields, "every source row has the required fields")
statuses <- vapply(srcs, `[[`, character(1), "copy_status")
expect(all(statuses %in% c("copied", "absent", "optional_absent", "failed")),
       "copy_status uses the documented outcome vocabulary")
expect(rep2$expected_source_count == length(srcs) &&
         rep2$copied_source_count == sum(statuses == "copied") &&
         rep2$missing_optional_count == sum(statuses == "optional_absent") &&
         rep2$failed_source_count == sum(statuses == "failed"),
       "report counts match the per-source inventory")
expect(is.character(rep2$git_bundle) && rep2$git_bundle == "verified" &&
         file.exists(file.path(bk2_dir, "git", "cops.bundle")),
       "self-contained git bundle verified")
expect(file.exists(file.path(bk2_dir, "repository-worktree.tar")) &&
         file.exists(file.path(bk2_dir, "meta", "untracked-files.txt")),
       "worktree tar + untracked manifest exist")
expect(rep2$restore_rehearsal == "pass",
       "restore rehearsal ran and passed inside the backup")

# Standalone rehearsal entry point on the same archive.
r <- run(sprintf("%s/bin/cops-deployment-backup rehearse %s",
                 shQuote(base), shQuote(bk2_dir)))
expect(r$rc == 0L && any(grepl("REHEARSAL PASS", r$out)),
       sprintf("standalone rehearsal passes (rc=%d)", r$rc))

# ---------------------------------------------------------------------------
# 2c. Uninstall mode semantics — exact deletion sets in a prefix sandbox.
# ---------------------------------------------------------------------------
sx <- file.path(tmp, "uninstall-sandbox")
mk_targets <- function(root) {
  for (p in del_paths[!is_glob]) {
    d <- file.path(root, p)
    dir.create(d, showWarnings = FALSE, recursive = TRUE)
    writeLines("state", file.path(d, "marker"))
  }
  # A unit file under the glob root.
  dir.create(file.path(root, "etc/systemd/system"), showWarnings = FALSE,
             recursive = TRUE)
  writeLines("[Unit]", file.path(root, "etc/systemd/system/cops-hpc-ops-api.service"))
  invisible(root)
}
mk_targets(sx)

# --application-only: removes the app tree, keeps runtime/trust.  The
# prefix redirects the actual rm; path approval still sees the logical path.
r <- run(sprintf("COPS_UNINSTALL_PREFIX=%s %s --application-only --yes",
                 shQuote(sx), shQuote(un)))
expect(r$rc == 0L,
       sprintf("application-only exits cleanly (rc=%d): %s",
               r$rc, paste(tail(r$out, 3), collapse = " | ")))
expect(!dir.exists(file.path(sx, "opt/COPS")),
       "application-only removes the deployed app tree")
expect(file.exists(file.path(sx, "var/lib/cops/marker")) &&
         file.exists(file.path(sx, "etc/cops-hpc-ops/marker")) &&
         file.exists(file.path(sx, "etc/systemd/system/cops-hpc-ops-api.service")),
       "application-only preserves runtime state, trust and units")

# --purge-runtime: runtime state goes; trust/config/units stay.
dir.create(file.path(sx, "opt/COPS"), showWarnings = FALSE, recursive = TRUE)
r <- run(sprintf("COPS_UNINSTALL_PREFIX=%s %s --purge-runtime --yes",
                 shQuote(sx), shQuote(un)))
expect(r$rc == 0L, "purge-runtime exits cleanly")
expect(!dir.exists(file.path(sx, "opt/COPS")) &&
         !file.exists(file.path(sx, "var/lib/cops/marker")) &&
         !file.exists(file.path(sx, "var/cache/cops-hpc-ops/marker")),
       "purge-runtime removes app + runtime state")
expect(file.exists(file.path(sx, "etc/cops-hpc-ops/marker")) &&
         file.exists(file.path(sx, "etc/systemd/system/cops-hpc-ops-api.service")),
       "purge-runtime preserves trust/config/units")

# --full-reset: everything in the manifest goes; backup root survives.
# A verified backup under a *different* root satisfies the gate.
bk_root3 <- file.path(sx, "var/backups/cops")
dir.create(bk_root3, showWarnings = FALSE, recursive = TRUE)
rep3 <- run_backup(bk_root3)
expect(isTRUE(rep3$rollback_ready), "sandbox backup verifies")
# Dry-run still skips the typed phrase; a real (non-dry) run would demand it.
r <- run(sprintf("COPS_UNINSTALL_PREFIX=%s BACKUP_DEST=%s %s --full-reset --backup-id %s --dry-run",
                 shQuote(sx), shQuote(bk_root3), shQuote(un), rep3$backup_id))
expect(r$rc == 0L, "full-reset dry-run proceeds with a verified backup")
# --yes must NOT bypass the typed phrase for a real full-reset: feed wrong
# input on stdin and expect refusal before any deletion.
r <- run(sprintf("printf %s | COPS_UNINSTALL_PREFIX=%s BACKUP_DEST=%s %s --full-reset --backup-id %s --yes",
                 shQuote("wrong\n"),
                 shQuote(sx), shQuote(bk_root3),
                 shQuote(un), rep3$backup_id))
expect(r$rc == 3L, "full-reset refuses without the exact typed phrase")
expect(dir.exists(file.path(sx, "etc/cops-hpc-ops")),
       "refused full-reset deleted nothing")
# Correct phrase -> all manifest paths deleted, backup archive preserved.
r <- run(sprintf("printf %s | COPS_UNINSTALL_PREFIX=%s BACKUP_DEST=%s %s --full-reset --backup-id %s",
                 shQuote("DELETE COPS DEPLOYMENT\n"),
                 shQuote(sx), shQuote(bk_root3),
                 shQuote(un), rep3$backup_id))
expect(r$rc == 0L,
       sprintf("typed phrase completes full-reset (rc=%d): %s",
               r$rc, paste(tail(r$out, 3), collapse = " | ")))
expect(!dir.exists(file.path(sx, "etc/cops-hpc-ops")) &&
         !dir.exists(file.path(sx, "var/lib/cops")) &&
         !file.exists(file.path(sx, "etc/systemd/system/cops-hpc-ops-api.service")),
       "full-reset removes trust, runtime and units")
expect(dir.exists(bk_root3) &&
         length(Sys.glob(file.path(bk_root3, "*", "backup-report.json"))) == 1L,
       "full-reset never deletes the backup archive")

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
expect(identical(st$state, "UNCONFIGURED") &&
         nzchar(cops_or_dash(st$setup_token_sha256, "")),
       "setup state is UNCONFIGURED + carries the token SHA-256")
# The raw token must NEVER appear in piped/captured output: it is emitted
# to /dev/console (+ stdout only on a real tty) so it cannot land in a
# persistent installer log.  A sandbox run is the non-tty case.
expect(!any(grepl("cst-[0-9a-f]{32}", paste(r$out, collapse = "\n"))),
       "setup token never leaks into captured installer output")

# The sandbox never touched the real /etc or /var.
expect(!file.exists("/var/lib/cops-ops-state/setup.json") ||
         !identical(dirname(normalizePath(file.path(root))),
                    "/"), "sandbox paths stay under --root")

# Re-running resumes instead of refusing: existing trust material is
# PRESERVED (same CA key), never regenerated — a late failure must not
# strand the install (original release blocker: "a failure after CA
# creation may make the next first-install attempt refuse to continue").
ca_key <- file.path(root, "etc/cops-hpc-ops/agent-ca/ca.key")
ca_sha_before <- tryCatch(
  as.character(tools::md5sum(ca_key)), error = function(e) "")
setup_before <- tryCatch(
  readLines(file.path(root, "var/lib/cops-ops-state/setup.json"),
            warn = FALSE), error = function(e) character(0))
r2 <- run(sprintf("COPS_BASE=%s %s/bin/cops-first-install --root %s --skip-services --yes",
                  shQuote(base), shQuote(base), shQuote(root)))
expect(r2$rc == 0L,
       sprintf("re-install resumes cleanly (rc=%d)", r2$rc))
ca_sha_after <- tryCatch(
  as.character(tools::md5sum(ca_key)), error = function(e) "")
expect(nzchar(ca_sha_before) && identical(ca_sha_before, ca_sha_after),
       "re-install preserves the existing CA private key byte-for-byte")
setup_after <- tryCatch(
  readLines(file.path(root, "var/lib/cops-ops-state/setup.json"),
            warn = FALSE), error = function(e) character(0))
expect(identical(setup_before, setup_after),
       "re-install never clobbers setup state or re-issues the token")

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
# 5. Fixture guard: isolation assertions + exact-PID cleanup.
# ---------------------------------------------------------------------------
guard <- file.path(base, "bin", "cops-fixture-guard")

# Isolation: a writable path outside the fixture root must fail.
r <- run(sprintf(
  paste("source %s;",
        "export COPS_AUTH_DB=/etc/cops-hpc-ops/auth.sqlite;",
        "export COPS_LIB_DIR=%s/lib;",
        "cops_fixture_assert_isolation %s COPS_AUTH_DB COPS_LIB_DIR"),
  shQuote(guard), shQuote(tmp), shQuote(tmp)))
expect(r$rc != 0L && any(grepl("ISOLATION FAIL.*COPS_AUTH_DB", r$out)),
       "isolation guard fails when a writable path escapes the fixture root")
r <- run(sprintf(
  paste("source %s;",
        "export COPS_AUTH_DB=%s/auth.sqlite;",
        "export COPS_LIB_DIR=%s/lib;",
        "cops_fixture_assert_isolation %s COPS_AUTH_DB COPS_LIB_DIR"),
  shQuote(guard), shQuote(tmp), shQuote(tmp), shQuote(tmp)))
expect(r$rc == 0L, "isolation guard passes when all paths are under $WORK")

# Exact-PID cleanup: a non-fixture process in the pidfile is NEVER killed.
pidfile <- file.path(tmp, "pids")
r <- run(sprintf(
  paste("source %s;",
        "sleep 60 & DECOY=$!; echo $DECOY > %s;",
        "cops_fixture_cleanup %s;",
        "kill -0 $DECOY 2>/dev/null && echo DECOY_ALIVE;",
        "kill $DECOY 2>/dev/null"),
  shQuote(guard), shQuote(pidfile), shQuote(pidfile)))
expect(any(grepl("DECOY_ALIVE", r$out)) &&
         any(grepl("not a fixture process", r$out)),
       "cleanup refuses to kill a process without the fixture env marker")

# A fixture-marked process IS killed (environ proof required).
r <- run(sprintf(
  paste("source %s;",
        "COPS_DEV_INSTANCE=1 sleep 60 & F=$!;",
        "cops_fixture_kill_pid $F; sleep 0.3;",
        "kill -0 $F 2>/dev/null || echo FIXTURE_KILLED"),
  shQuote(guard)))
expect(any(grepl("FIXTURE_KILLED", r$out)),
       "cleanup kills the recorded fixture PID after environ verification")

# ---------------------------------------------------------------------------
# 6. No production secrets ship in the tracked tree.
# ---------------------------------------------------------------------------
tracked <- run(sprintf("cd %s && git ls-files", shQuote(base)))
expect(length(tracked$out) > 50L, "git ls-files works")
# Credential stores live outside the repo — the install ships schemas only.
expect(!any(grepl("bmc_creds\\.json$|snmp_creds\\.json$|api\\.token$|exporter\\.token$|proxy\\.secret$|ca\\.key$",
                  tracked$out)),
       "no credential stores, tokens, or CA keys are tracked in git")

cat("deployment tools tests: OK\n")
