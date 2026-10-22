#!/usr/bin/env Rscript

# Profile-contract guard (.agents/skills/cops-profile-contract +
# cops-ui-data-contract): the registry is the single classification
# source, `auto` is policy-not-profile, and operator surfaces never
# render the retired parallel concepts (Node Type / Detected /
# Effective / Mode columns).

repo <- sub("/tests$", "", getwd())
src <- function(f) source(file.path(repo, "R", f))
src("utils.R"); src("profile_registry.R"); src("inventory_migrate.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

# --- 1. Registry semantics ---------------------------------------------------

# Exact canonical set AND order — the contract list, no more, no less.
# vm-guest/hypervisor/generic retired (profile/virtualization
# separation): virtualization identity is discovery evidence (pipeline B),
# never an operational profile; `auto` is the unresolved state.
expect(identical(COPS_PROFILE_KEYS, c(
  "gpu", "cpu", "smp",
  "cluster-head", "cluster-login", "management", "controller", "dtn",
  "storage", "network", "pdu", "rack_pdu", "ups", "oob",
  "environmental", "cooling")),
  "canonical profile keys must match the contract exactly, in order")

# Exact display labels.
expected_labels <- c(
  gpu = "GPU", cpu = "CPU", smp = "SMP",
  `cluster-head` = "Cluster Head", `cluster-login` = "Cluster Login",
  management = "Management", controller = "Controller", dtn = "DTN",
  storage = "Storage", network = "Network", pdu = "Vertical PDU",
  rack_pdu = "Rack PDU", ups = "UPS", oob = "OOB",
  environmental = "Environmental", cooling = "Cooling")
for (k in names(expected_labels))
  expect(identical(cops_profile_label(k), unname(expected_labels[[k]])),
         paste("label mismatch for", k))
expect(identical(cops_profile_label("auto"), "Auto"),
       "auto labels as the Auto policy")

# Retired classifications: never canonical, never agent-selectable, and
# every spelling (canonical key, alias, separator variant) normalizes to
# the unresolved `auto` policy — validation rejects them by result.
expect(identical(COPS_PROFILE_RETIRED, c("vm-guest", "hypervisor",
                                         "generic")),
       "the retired set is declared once, in the registry")
for (dead in COPS_PROFILE_RETIRED) {
  expect(!(dead %in% COPS_PROFILE_KEYS),
         paste(dead, "is never a canonical key"))
  expect(!(dead %in% COPS_AGENT_PROFILES),
         paste(dead, "is never an operator-facing choice"))
  expect(identical(cops_profile_normalize(dead), "auto"),
         paste(dead, "normalizes to the unresolved auto policy"))
}
expect(identical(cops_profile_normalize("vm_guest"), "auto"),
       "the vm_guest alias lands on auto")
expect(identical(cops_profile_normalize("VM GUEST"), "auto"),
       "retired spellings are case/separator tolerant")
expect(!cops_profile_is_known("vm-guest"),
       "retired tokens fail is_known — assignment rejects them")

# Selector order: auto first, then canonical keys — no categories.
expect(identical(COPS_PROFILE_SELECTOR, c("auto", COPS_PROFILE_KEYS)),
       "operator selector order must be Auto then canonical order")

expect("auto" %in% COPS_AGENT_PROFILES, "auto is an agent policy choice")
expect(!("auto" %in% COPS_PROFILE_KEYS), "auto is never a profile key")
expect(!("auto" %in% COPS_PROFILE_DEFAULTS),
       "auto has no stored-profile colour default")

# Retired canonical profiles are gone from every runtime vocabulary.
for (dead in c("login", "headnode", "switch", "infrastructure", "compute",
               "infra", "rds", "verticalpdu", "horizontalpdu", "rackpdu",
               COPS_PROFILE_RETIRED)) {
  expect(!(dead %in% COPS_PROFILE_KEYS),
         paste(dead, "is never a canonical key"))
  expect(!(dead %in% COPS_AGENT_PROFILES),
         paste(dead, "is never an operator-facing choice"))
}

# Alias resolution — the one normalizer folds every legacy token.
alias_expect <- c(
  compute = "cpu", login = "cluster-login", headnode = "cluster-head",
  switch = "network", vm_guest = "auto", cluster_head = "cluster-head",
  cluster_login = "cluster-login", `rack-pdu` = "rack_pdu",
  rackpdu = "rack_pdu", rackmountpdu = "rack_pdu",
  rackmountedpdu = "rack_pdu", horizontalpdu = "rack_pdu",
  verticalpdu = "pdu", rds = "storage")
for (a in names(alias_expect))
  expect(identical(cops_profile_normalize(a), unname(alias_expect[[a]])),
         paste(a, "must normalize to", alias_expect[[a]]))

# `auto`, `infrastructure`, `infra` are deliberately UNRESOLVABLE — they
# pass through verbatim (never canonical) so evidence-based migration or
# operator review can handle them; they are never silently guessed.
expect(identical(cops_profile_normalize("auto"), "auto"),
       "auto passes through as policy")
expect(!(cops_profile_normalize("infrastructure") %in% COPS_PROFILE_KEYS),
       "infrastructure never silently resolves to a canonical profile")
expect(!(cops_profile_normalize("infra") %in% COPS_PROFILE_KEYS),
       "infra never silently resolves to a canonical profile")
expect(all(c("infrastructure", "infra", "auto") %in%
             COPS_PROFILE_UNRESOLVABLE),
       "unresolvable tokens are documented in one place")
expect(identical(cops_profile_normalize(""), ""),
       "blank stays blank")
expect(identical(cops_profile_normalize("totally-new-profile"),
                 "totally-new-profile"),
       "unknown non-blank tokens are preserved (downgrade survival)")
expect(all(vapply(COPS_PROFILES, function(p)
  isTRUE(nzchar(p$label)) && isTRUE(nzchar(p$kind)) &&
    isTRUE(nzchar(p$color)), logical(1))),
  "every registry entry has label/kind/color")
expect(all(vapply(COPS_PROFILES, function(p)
  p$kind %in% COPS_RACK_KINDS, logical(1))),
  "every registry kind is a known rack geometry class")
expect(all(names(COPS_PROFILE_DEFAULTS) %in% COPS_PROFILE_COLOR_KEYS),
       "profile colour defaults cover canonical keys + fallbacks")
expect(all(COPS_PROFILE_KEYS %in% names(COPS_PROFILE_DEFAULTS)),
       "every canonical profile has a default colour")

# Agent capability: infrastructure profiles are SNMP assets, never
# install-selector choices.  Server-class profiles stay agent-capable.
for (infra in c("network", "pdu", "rack_pdu", "ups", "environmental",
                "cooling"))
  expect(!(infra %in% COPS_AGENT_PROFILES),
         paste(infra, "is infrastructure — never an agent choice"))
for (srv in c("gpu", "cpu", "smp",
              "cluster-head", "cluster-login", "management", "controller",
              "dtn", "storage", "oob"))
  expect(srv %in% COPS_AGENT_PROFILES,
         paste(srv, "must remain an agent-capable profile"))

# SNMP infra class map covers every infra profile with a real class.
for (k in COPS_PROFILE_KEYS) {
  meta <- COPS_PROFILES[[k]]
  if (!is.na(meta$infra))
    expect(identical(unname(COPS_INFRA_CLASS_MAP[[k]]), meta$infra),
           paste(k, "infra class must come from the registry entry"))
}

# The label map served to JS/API contains exactly canonical keys + auto —
# no obsolete tokens, no extras.
lbl_map <- cops_profile_label_map()
expect(identical(sort(names(lbl_map)),
                 sort(c("auto", COPS_PROFILE_KEYS))),
       "profileLabels payload must be canonical keys + auto only")

# --- 1b. Migration machinery ---------------------------------------------------

expect(exists("cops_inventory_migrate_profiles") &&
         is.function(cops_inventory_migrate_profiles),
       "the canonical profile migration entry point must exist")

# Evidence resolution order — synthetic evidence bundle.
ev <- list(
  snmp = data.frame(asset_id = c("sw-01", "ups-01", "pdu-bay", "pdu-ru",
                                 "env-01", "cool-01", "oob-01"),
                    hostname = c("sw-01", "ups-01", "pdu-bay", "pdu-ru",
                                 "env-01", "cool-01", "oob-01"),
                    device_class = c("switch", "ups", "pdu", "pdu",
                                     "environmental", "cooling", "oob"),
                    bay = c("", "", "1.3", "", "", "", ""),
                    stringsAsFactors = FALSE),
  bays = data.frame(device = "bay-bound-pdu", rack = "R1", slot = "1.4",
                    stringsAsFactors = FALSE),
  registry = NULL)
expect(identical(
  cops_migrate_resolve_infra(list(hostname = "sw-01", ru = "40"), ev)$profile,
  "network"), "snmp switch class resolves to network")
expect(identical(
  cops_migrate_resolve_infra(list(hostname = "ups-01", ru = "2"), ev)$profile,
  "ups"), "snmp ups class resolves to ups")
expect(identical(
  cops_migrate_resolve_infra(list(hostname = "pdu-bay", ru = ""), ev)$profile,
  "pdu"), "snmp pdu + vertical bay resolves to pdu")
expect(identical(
  cops_migrate_resolve_infra(list(hostname = "pdu-ru", ru = "39"), ev)$profile,
  "rack_pdu"), "snmp pdu + RU mount resolves to rack_pdu")
expect(identical(
  cops_migrate_resolve_infra(list(hostname = "env-01", ru = "1"), ev)$profile,
  "environmental"), "snmp environmental class resolves to environmental")
expect(identical(
  cops_migrate_resolve_infra(list(hostname = "cool-01", ru = "1"), ev)$profile,
  "cooling"), "snmp cooling class resolves to cooling")
expect(identical(
  cops_migrate_resolve_infra(list(hostname = "oob-01", ru = "1"), ev)$profile,
  "oob"), "snmp oob class resolves to oob")
expect(identical(
  cops_migrate_resolve_infra(list(hostname = "bay-bound-pdu", ru = ""),
                             ev)$profile,
  "pdu"), "rack_pdus bay binding resolves to pdu")
expect(identical(
  cops_migrate_resolve_infra(list(hostname = "mystery", ru = "1.2"),
                             list(snmp = NULL, bays = NULL,
                                  registry = NULL))$profile,
  "pdu"), "a bay-shaped ru is itself vertical-PDU evidence")
amb <- cops_migrate_resolve_infra(list(hostname = "mystery", ru = "30"),
                                  list(snmp = NULL, bays = NULL,
                                       registry = NULL))
expect(is.null(amb$profile) && nzchar(amb$reason),
       "an evidence-free infrastructure row is flagged, never guessed")

# --- 2. Operator surfaces never render the retired concepts ------------------

ui_files <- c(
  file.path(repo, "R", "agent_ui.R"),
  file.path(repo, "R", "node_ui.R"),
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

# Operator surfaces must never present the retired classifications as
# selectable profiles or display labels.  (The JS keeps a title-case
# fallback for unknown tokens — it may NOT key on retired COPS values.)
# Retired-profile LABEL-map entries (key = "Label") — these shapes are
# unambiguous profile-vocabulary declarations; page-state keys like
# "login" = cops_login_ui() are unrelated auth flow.
retired_ui <- c('login = "Login"', 'headnode = "Headnode"',
                'headnode = "Head Node"', 'switch = "Switch"',
                'infrastructure = "Infrastructure"',
                'compute = "Compute"', '"login" = "Login"',
                '"infrastructure" = "Infrastructure"')
for (f in ui_files) {
  lines <- readLines(f, warn = FALSE)
  # Comments may legitimately mention legacy tokens (they document the
  # alias table) — strip them before checking operator-facing code.
  if (grepl("\\.R$", f)) lines <- lines[!grepl("^\\s*#", lines)]
  txt <- paste(lines, collapse = "\n")
  for (tok in retired_ui)
    expect(!grepl(tok, txt, fixed = TRUE),
           paste(basename(f), "must not surface retired profile token:", tok))
}
# No independent JS profile-label map — labels arrive via cfg.profileLabels.
js_txt <- paste(readLines(file.path(repo, "www", "cops-paged-table.js"),
                          warn = FALSE), collapse = "\n")
for (tok in c('login:', 'headnode:', 'switch:', 'infrastructure:',
              'compute:', '"Login"', '"Headnode"', '"Infrastructure"'))
  expect(!grepl(tok, js_txt, fixed = TRUE),
         paste("cops-paged-table.js must not carry a label-map entry:", tok))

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
