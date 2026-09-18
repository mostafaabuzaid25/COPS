# tests/test-capability-registry.R — UI completeness contract.
#
# Every user-facing backend capability must declare its UI surface in
# COPS_CAPABILITY_REGISTRY (R/capability_registry.R) and the declared
# control must exist in a UI source file.  A backend capability that a
# developer exposes without a UI control fails this suite — the feature is
# incomplete until the operator can see and reach it.

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

base <- Sys.getenv("COPS_BASE", getwd())
suppressPackageStartupMessages({
  source(file.path(base, "R/site.R"))
  source(file.path(base, "R/utils.R"))
  source(file.path(base, "R/auth/permissions.R"))
  source(file.path(base, "R/capability_registry.R"))
})

reg <- cops_capability_registry()
expect(length(reg) > 0, "capability registry must not be empty")

# UI sources scanned for declared control/output ids.
ui_files <- c(list.files(file.path(base, "R"), pattern = "\\.R$",
                         full.names = TRUE),
              list.files(file.path(base, "www"), pattern = "\\.js$",
                         full.names = TRUE))
ui_files <- ui_files[!grepl("capability_registry\\.R$", ui_files)]
ui_src <- paste(vapply(ui_files, function(f)
  paste(readLines(f, warn = FALSE), collapse = "\n"), character(1)),
  collapse = "\n")

perm_names <- names(COPS_PERMISSIONS)
perm_values <- unlist(COPS_PERMISSIONS, use.names = FALSE)

for (cap in reg) {
  expect(!is.null(cap$id) && nzchar(cap$id),
         "registry entry missing id")
  if (!isTRUE(cap$user_facing)) next

  for (field in c("permission", "ui_surface", "control", "browser_test")) {
    expect(nzchar(cops_or_dash(cap[[field]], "")),
           sprintf("capability '%s' missing %s", cap$id, field))
  }
  expect(cap$permission %in% perm_values || cap$permission %in% perm_names,
         sprintf("capability '%s' permission '%s' not in COPS_PERMISSIONS",
                 cap$id, cap$permission))
  expect(grepl(cap$control, ui_src, fixed = TRUE),
         sprintf("capability '%s' control '%s' has no UI source — orphan feature",
                 cap$id, cap$control))
}

# Reverse direction: every capability the OOB backend can report must be
# registered (no silent backend-only surface).  Backend names are generic —
# bmc.web.open / bmc.vnc.open have replaced the retired Dell-gated
# idrac.open/kvm.open ids; bmc.kvm.open survives only as a deprecated
# non-canonical grant alias.
oob_caps <- c("bmc.web.open" = "bmc.web.open", "bmc.vnc.open" = "bmc.vnc.open",
              "sol.open" = "oob.sol.open",
              "power.status" = "oob.power.status",
              "power.on" = "oob.power.on", "power.off" = "oob.power.off",
              "power.reset" = "oob.power.reset",
              "power.cycle" = "oob.power.cycle",
              "sel.list" = "oob.sel.read", "sel.clear" = "oob.sel.clear")
reg_ids <- vapply(reg, `[[`, "", "id")
for (c in names(oob_caps)) {
  expect(unname(oob_caps[[c]]) %in% reg_ids,
         sprintf("backend OOB capability '%s' is not in the registry", c))
}

# Every user-facing permission must gate at least one registered capability
# (a permission nothing surfaces is a dead grant).  The check compares
# against the `permission` field of registry entries — capability ids need
# not equal permission names (e.g. backup.manage gates both backup.create
# and backup.verify).  oob.idrac.open/oob.kvm.open remain declared only as
# deprecated grant aliases; bmc.read/bmc.control/sel.read/sel.clear are
# legacy LANplus-era names superseded by the oob.* permissions — all four
# stay grant-compatible but are not user-facing surfaces.
gated_perms <- unique(vapply(reg, function(c)
  cops_or_dash(c$permission, ""), character(1)))
oob_perms <- perm_names[grepl("^(oob|bmc|backup|inventory)\\.", perm_names)]
oob_perms <- setdiff(oob_perms, c("oob.idrac.open", "oob.kvm.open",
                                  "bmc.read", "bmc.control"))
for (p in oob_perms) {
  expect(p %in% gated_perms,
         sprintf("permission '%s' gates no registered capability", p))
}

cat("capability registry tests: OK\n")
