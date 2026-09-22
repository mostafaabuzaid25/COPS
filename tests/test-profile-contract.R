#!/usr/bin/env Rscript

# Profile-contract guard (.agents/skills/cops-profile-contract +
# cops-ui-data-contract): the registry is the single classification
# source, `auto` is policy-not-profile, and operator surfaces never
# render the retired parallel concepts (Node Type / Detected /
# Effective / Mode columns).

repo <- sub("/tests$", "", getwd())
src <- function(f) source(file.path(repo, "R", f))
src("utils.R"); src("profile_registry.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

# --- 1. Registry semantics ---------------------------------------------------

expect("auto" %in% COPS_AGENT_PROFILES, "auto is an agent policy choice")
expect(!("auto" %in% COPS_PROFILE_KEYS), "auto is never a profile key")
expect(!("compute" %in% COPS_PROFILE_KEYS),
       "compute alias is never canonical")
expect(!("compute" %in% COPS_AGENT_PROFILES),
       "compute is never an operator-facing choice")
expect(identical(cops_profile_normalize("compute"), "cpu"),
       "compute normalizes to cpu")
expect(identical(cops_profile_normalize("vm_guest"), "vm-guest"),
       "vm_guest normalizes to vm-guest")
expect(identical(cops_profile_normalize("rack-pdu"), "rack_pdu"),
       "rack-pdu normalizes to rack_pdu")
expect(identical(cops_profile_normalize("auto"), "auto"),
       "auto passes through as policy")
expect(identical(cops_profile_normalize(""), ""),
       "blank stays blank")
expect(identical(cops_profile_normalize("totally-new-profile"),
                 "totally-new-profile"),
       "unknown non-blank tokens are preserved (downgrade survival)")
expect(all(vapply(COPS_PROFILES, function(p)
  isTRUE(nzchar(p$label)) && isTRUE(nzchar(p$kind)) &&
    isTRUE(nzchar(p$color)), logical(1))),
  "every registry entry has label/kind/color")
expect(all(names(COPS_PROFILE_DEFAULTS) %in% COPS_PROFILE_COLOR_KEYS),
       "profile colour defaults cover canonical keys + fallbacks")

# --- 2. Operator surfaces never render the retired concepts ------------------

ui_files <- c(
  file.path(repo, "R", "agent_ui.R"),
  file.path(repo, "R", "unracked_ui.R"),
  file.path(repo, "R", "app_server.R"),
  file.path(repo, "www", "cops-paged-table.js")
)
for (f in ui_files) {
  txt <- paste(readLines(f, warn = FALSE), collapse = "\n")
  expect(!grepl('label = "Role"|"Role" =|key = "role"', txt),
         paste(basename(f), "must not emit a Role column"))
  expect(!grepl('label = "DETECTED"|label = "Detected"', txt),
         paste(basename(f), "must not emit a Detected column"))
  expect(!grepl('label = "EFFECTIVE"|label = "Effective"', txt),
         paste(basename(f), "must not emit an Effective column"))
  expect(!grepl('label = "MODE"|key = "mode"', txt),
         paste(basename(f), "must not emit a Mode column"))
  expect(!grepl('list\\(name = "node_types"|"Node [Tt]ypes?"\\)', txt),
         paste(basename(f), "must not keep a Node types section"))
}

# --- 3. Single normalizer is the only alias table ----------------------------

normalize_calls <- grep("cops_profile_normalize",
  readLines(file.path(repo, "R", "profile_registry.R"), warn = FALSE),
  value = TRUE)
expect(length(normalize_calls) > 0, "normalizer must exist")
# No second alias map may exist outside the registry: no literal
# token->profile maps, no parallel synonym lists, no hand-written
# membership vectors for classification.
shadow_patterns <- c(
  'compute["\']?\\s*=\\s*["\']cpu["\']',       # alias table entry
  'synonyms\\s*<-\\s*c\\(',                    # local synonym map
  'COPS_INVENTORY_PROFILES\\s*<-',             # retired constant
  'COPS_PROFILE_KIND\\s*<-\\s*c\\(',           # literal kind map
  'COPS_RUNTIME_PHYSICAL\\s*<-',               # literal physical set
  'COPS_INFRA_CLASS_MAP\\s*<-\\s*c\\(',        # literal infra map
  'COPS_TYPE_PROFILE\\s*<-\\s*c\\('            # literal type fold
)
for (f in list.files(file.path(repo, "R"), pattern = "\\.R$",
                     recursive = TRUE, full.names = TRUE)) {
  if (grepl("profile_registry\\.R$", f)) next
  txt <- paste(readLines(f, warn = FALSE), collapse = "\n")
  for (pat in shadow_patterns) {
    expect(!grepl(pat, txt),
           paste(basename(f),
                 "must not re-declare profile tokens outside the registry:",
                 pat))
  }
}

cat("profile contract tests: OK\n")
