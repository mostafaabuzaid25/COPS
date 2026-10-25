# Private fixture preparation/readback for the actual Workloads Save form.
# No workload evaluation, notification queue/delivery or infrastructure action.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) == 2L, args[[2L]] %in% c("prepare", "read"),
          identical(Sys.getenv("COPS_DEV_INSTANCE"), "1"))
work <- normalizePath(args[[1L]], mustWork = TRUE)
stopifnot(startsWith(work, "/tmp/cops-ui-verify."))
for (key in c("COPS_WORKLOAD_POLICIES_CONFIG", "COPS_NOTIFICATIONS_CONFIG",
              "COPS_WORKLOAD_DB", "COPS_AUDIT_LOG", "COPS_CONFIG_DIR"))
  stopifnot(startsWith(normalizePath(Sys.getenv(key), mustWork = FALSE), paste0(work, "/")))
source("R/utils.R"); source("R/site.R"); source("R/startup_guard.R")
cops_fixture_guard()
source("R/profile_registry.R"); source("R/workload_policy.R")
path <- normalizePath(cops_workload_policies_path(), mustWork = FALSE)
# The canonical notification accessor owns its fallback path; verify that
# resolved target rather than relying on an environment variable alone.
source("R/notification_config.R")
notify <- normalizePath(cops_notification_config_path(), mustWork = FALSE)
stopifnot(startsWith(path, paste0(work, "/")), startsWith(notify, paste0(work, "/")))
if (identical(args[[2L]], "prepare")) {
  cfg <- cops_workload_policies()$cfg
  cfg$enabled <- FALSE
  cfg$policies <- lapply(cfg$policies, function(policy) {
    policy$dry_run <- TRUE
    policy
  })
  stopifnot(isTRUE(cops_workload_policies_save(cfg, actor = "guarded-ui-fixture")$ok))
  notifications <- if (file.exists(notify)) yaml::read_yaml(notify) else list()
  notifications$enabled <- FALSE
  notifications$groups <- lapply(notifications$groups %||% list(), function(group) {
    group$enabled <- FALSE
    group$recipients <- list()
    group
  })
  yaml::write_yaml(notifications, notify)
  stopifnot(Sys.chmod(notify, "0600"))
}
loaded <- cops_workload_policies()
notifications <- yaml::read_yaml(notify)
stopifnot(isTRUE(loaded$ok), identical(loaded$cfg$enabled, FALSE),
          all(vapply(loaded$cfg$policies, function(policy) isTRUE(policy$dry_run), logical(1))),
          identical(notifications$enabled, FALSE))
jsonlite::write_json(list(path = path, policies = loaded$cfg,
  profile_keys = names(COPS_PROFILES),
  profile_labels = unname(vapply(COPS_PROFILES, function(profile) profile$label, character(1))),
  notifications_enabled = notifications$enabled,
  all_policies_dry_run = TRUE, file_mode = unname(as.character(file.info(path)$mode))),
  file.path(work, "policy-state-reference.json"), pretty = TRUE, auto_unbox = TRUE,
  null = "null", na = "null", digits = NA)
cat("Guarded Workloads policy state: private path; workload monitoring and notifications disabled; every policy dry-run.\n")
