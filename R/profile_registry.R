# =============================================================================
# R/profile_registry.R — the ONE asset classification registry
# =============================================================================
#
# `profile` is the single asset classification across COPS — agent roles and
# infrastructure/SNMP device profiles alike.  There is no "node type",
# "hardware type", "category", or competing detected/effective answer: the
# registry value IS the final resolved classification.  Detection is an
# internal mechanism; provenance fields (detected_profile, profile_mode,
# profile_source, profile_previous, desired_profile) ride along for audit
# but are never parallel classifications.  See
# .agents/skills/cops-profile-contract/SKILL.md.
#
# There is NO category system — the UI model is simply
#   PROFILE KEY -> DISPLAY LABEL
# with no category field, grouped dropdown, or category logic.
#
# `auto` is a profile-selection/detection POLICY, never a stored or
# resolved asset profile: it lives in COPS_AGENT_PROFILES (selector) and
# passes through cops_profile_normalize(), but it is NOT in
# COPS_PROFILE_KEYS and must never land in an inventory `profile` cell.
#
# Every entry in COPS_PROFILES carries:
#   label  — operator-facing display label (exact contract wording)
#   kind   — rack slot geometry class: server (RU, BMC-carrying),
#            head (RU server with head-node styling), storage (RU,
#            BMC-carrying), network (RU device), device (RU
#            infrastructure), pdu (zero-U vertical side bay),
#            rack_pdu (RU-mounted PDU)
#   agent  — TRUE when the profile may be offered to the Target Agent
#            (server-class roles); infrastructure profiles are SNMP
#            assets and never appear in agent install selectors
#   color  — default theme color (cop-default palette)
#   infra  — SNMP device class for infrastructure assets, NA otherwise
#
# Canonical keys, in contract order:
#   gpu cpu smp cluster-head cluster-login
#   management controller dtn storage network pdu rack_pdu ups oob
#   environmental cooling
#
# Retired 2026-10 (profile/virtualization separation): `vm-guest`,
# `hypervisor` and `generic` are no longer canonical.  A node's profile
# is its OPERATIONAL role only — virtualization identity (guest /
# hypervisor-host / capability) is carried by virt discovery
# (assets.virt_json) and powers the VMS tab independently.  `generic`
# was the catch-all floor; the unresolved state is now `auto` (policy),
# which validation refuses as a stored profile.  Historical rows keep
# their value in audit/history; schema v17 recomputes stored effective
# profiles from detected_profile.
COPS_PROFILE_RETIRED <- c("vm-guest", "hypervisor", "generic")

COPS_PROFILES <- list(
  gpu            = list(label = "GPU",           kind = "server",
                        agent = TRUE,  color = "#009E73", infra = NA),
  cpu            = list(label = "CPU",           kind = "server",
                        agent = TRUE,  color = "#0072B2", infra = NA),
  smp            = list(label = "SMP",           kind = "server",
                        agent = TRUE,  color = "#5E3C99", infra = NA),
  `cluster-head` = list(label = "Cluster Head",  kind = "head",
                        agent = TRUE,  color = "#D55E00", infra = NA),
  `cluster-login`= list(label = "Cluster Login", kind = "head",
                        agent = TRUE,  color = "#C43C6E", infra = NA),
  management     = list(label = "Management",    kind = "head",
                        agent = TRUE,  color = "#8C510A", infra = NA),
  controller     = list(label = "Controller",    kind = "head",
                        agent = TRUE,  color = "#B8860B", infra = NA),
  dtn            = list(label = "DTN",           kind = "head",
                        agent = TRUE,  color = "#9467BD", infra = NA),
  storage        = list(label = "Storage",       kind = "storage",
                        agent = TRUE,  color = "#CC79A7", infra = NA),
  network        = list(label = "Network",       kind = "network",
                        agent = FALSE, color = "#56B4E9", infra = "switch"),
  pdu            = list(label = "Vertical PDU",  kind = "pdu",
                        agent = FALSE, color = "#F0E442", infra = "pdu"),
  rack_pdu       = list(label = "Rack PDU",      kind = "rack_pdu",
                        agent = FALSE, color = "#C2A800", infra = "pdu"),
  ups            = list(label = "UPS",           kind = "device",
                        agent = FALSE, color = "#E69F00", infra = "ups"),
  oob            = list(label = "OOB",           kind = "device",
                        agent = TRUE,  color = "#7A7A7A", infra = "other_snmp"),
  environmental  = list(label = "Environmental", kind = "device",
                        agent = FALSE, color = "#5B8C5A", infra = "environmental"),
  cooling        = list(label = "Cooling",       kind = "device",
                        agent = FALSE, color = "#4E8B94", infra = "cooling")
)

#' Canonical profile keys — no aliases, no `auto` (auto is policy, not a
#' profile).  Order here IS the operator-facing selector order.
COPS_PROFILE_KEYS <- names(COPS_PROFILES)

#' Rack slot geometry classes understood by the layout/parsers — an
#' internal geometry vocabulary, not a second classification: every kind
#' is produced from a canonical profile through cops_profile_kind() (or a
#' documented hostname rendering hint when no profile is stored).
COPS_RACK_KINDS <- c("server", "head", "storage", "network", "device",
                     "pdu", "rack_pdu", "empty", "unknown")

#' Agent-capable profiles plus the `auto` install/apply policy — the only
#' values a profile selector may offer an agent.  Infrastructure profiles
#' (network/pdu/rack_pdu/ups/environmental/cooling) are SNMP assets and
#' never appear here; `auto` is first, then canonical order.
COPS_AGENT_PROFILES <- c("auto", COPS_PROFILE_KEYS[
  vapply(COPS_PROFILES, function(p) isTRUE(p$agent), logical(1))])

#' Full operator-facing selector order including the `auto` policy —
#' "Auto" first, then every canonical profile in contract order.  Use for
#' surfaces where `auto` is a valid choice (agent assignment); inventory
#' placement selectors use COPS_PROFILE_KEYS (+ the "custom" escape).
COPS_PROFILE_SELECTOR <- c("auto", COPS_PROFILE_KEYS)

#' Legacy/alias token -> canonical profile key.  The ONLY alias table —
#' applied through cops_profile_normalize() at every boundary.
#'
#' Retired canonical profiles survive here ONLY as aliases so old
#' inventory/agent tokens keep resolving: login -> cluster-login,
#' headnode -> cluster-head, switch -> network.  `infrastructure`,
#' `infra` and `auto` are deliberately NOT aliased — they are policy
#' tokens / ambiguous legacy classifications that must be resolved by
#' evidence (bin/cops-inventory-migrate) or flagged for review, never
#' silently reclassified.
COPS_PROFILE_ALIASES <- c(
  compute        = "cpu",
  login          = "cluster-login",
  headnode       = "cluster-head",
  switch         = "network",
  # Retired classifications route to the unresolved policy token — the
  # end-check in cops_profile_normalize() maps them to "auto" anyway;
  # the targets stay "auto" so the alias lookup itself never surfaces a
  # retired key.
  vm_guest       = "auto",
  cluster_head   = "cluster-head",
  cluster_login  = "cluster-login",
  `rack-pdu`     = "rack_pdu",
  rackpdu        = "rack_pdu",
  rackmountpdu   = "rack_pdu",
  rackmountedpdu = "rack_pdu",
  `rackmount pdu`= "rack_pdu",
  `rack-mounted pdu` = "rack_pdu",
  `rackmount_pdu`= "rack_pdu",
  horizontalpdu  = "rack_pdu",
  `horizontal-pdu` = "rack_pdu",
  horizontal_pdu = "rack_pdu",
  verticalpdu    = "pdu",
  `vertical-pdu` = "pdu",
  vertical_pdu   = "pdu",
  rds            = "storage"
)

#' Import-tolerance spellings — loose operator vocabulary accepted ONLY at
#' the inventory-file boundary (racks.csv / import tools), where free-text
#' spelling is expected.  These are NOT service-boundary aliases:
#' `agent.set_profile` and friends validate after `cops_profile_normalize`
#' and never see this table.
COPS_PROFILE_IMPORT_SYNONYMS <- c(
  server         = "cpu",          node           = "cpu",
  cpunode        = "cpu",          gpucompute     = "gpu",
  gpunode        = "gpu",
  `head`         = "cluster-head", `head-node`    = "cluster-head",
  clusterhead    = "cluster-head",
  `login-node`   = "cluster-login", loginnode     = "cluster-login",
  mgmt           = "management",   `mgmt-node`    = "management",
  store          = "storage",      net            = "network",
  netdevice      = "network",      sw             = "network",
  router         = "network",      fabric         = "network",
  `rack-pdu`     = "rack_pdu",     rackpdu        = "rack_pdu",
  rackmountpdu   = "rack_pdu",     rackmountedpdu = "rack_pdu",
  horizontalpdu  = "rack_pdu",     verticalpdu    = "pdu",
  ups            = "ups",          power          = "ups",
  env            = "environmental", `env-sensor`  = "environmental",
  sensor         = "environmental", rack_sensor   = "environmental",
  `rack-sensor`  = "environmental",
  vm             = "auto",         vmguest        = "auto",
  guest          = "auto",         `vm-guest`     = "auto",
  hypervisor     = "auto",         generic        = "auto")

#' Legacy tokens that are explicitly NOT resolvable to a canonical profile
#' by spelling alone: `infrastructure`/`infra`/`auto` need evidence
#' (migration) or operator review — listing them here documents the
#' deliberate gap and gives the migrate tool one place to consult.
COPS_PROFILE_UNRESOLVABLE <- c("infrastructure", "infra", "auto")

#' Fallback colour for profiles outside the registry (forward-compatible
#' unknown tokens) — never an editable row.
COPS_PROFILE_UNKNOWN_COLOR <- "#6F7D90"

#' Normalize any profile token to its canonical key.
#'
#' The single boundary normalizer: heartbeat ingest, enrollment, inventory
#' import, API params, filters and colour lookup all call this — alias
#' handling never lives inline in callers.  Returns "" for blank input;
#' `auto` passes through (callers treat it as policy); unknown non-empty
#' tokens are preserved verbatim so a newer agent's profile survives a
#' downgrade rather than being rewritten to `generic`.
cops_profile_normalize <- function(x) {
  p <- tolower(trimws(cops_or_dash(as.character(x %||% "")[1], "")))
  if (!nzchar(p)) return("")
  if (identical(p, "auto")) return("auto")
  if (p %in% COPS_PROFILE_KEYS) return(p)
  if (p %in% names(COPS_PROFILE_ALIASES))
    return(unname(COPS_PROFILE_ALIASES[[p]]))
  # Separator-tolerant retry: cluster_head / cluster-head / cluster head.
  for (cand in c(gsub("[[:space:]_]+", "-", p),
                 gsub("[[:space:]-]+", "_", p))) {
    if (cand %in% COPS_PROFILE_KEYS) return(cand)
    if (cand %in% names(COPS_PROFILE_ALIASES))
      return(unname(COPS_PROFILE_ALIASES[[cand]]))
  }
  # Retired classifications resolve to the unresolved policy token: an
  # old agent reporting "generic" or a legacy row carrying "vm-guest" is
  # not a role — it is "no confident operational profile".
  if (p %in% COPS_PROFILE_RETIRED) return("auto")
  p
}

#' TRUE when the token resolves to a canonical profile (after aliasing).
cops_profile_is_known <- function(x) {
  cops_profile_normalize(x) %in% COPS_PROFILE_KEYS
}

#' TRUE when the profile names an agent-managed asset — compute-ish kinds
#' (server/head/storage) that carry BMC fields — plus the `auto` policy.
#' Infrastructure device classes are never "managed".
cops_profile_is_managed <- function(x) {
  p <- cops_profile_normalize(x)
  if (!nzchar(p)) return(FALSE)
  if (identical(p, "auto")) return(TRUE)
  meta <- COPS_PROFILES[[p]]
  !is.null(meta) && meta$kind %in% c("server", "head", "storage")
}

#' TRUE when the profile names an infrastructure device class — anything
#' carrying an SNMP `infra` class (network/pdu/rack_pdu/ups/oob/
#' environmental/cooling).
cops_profile_is_infra <- function(x) {
  meta <- COPS_PROFILES[[cops_profile_normalize(x)]]
  !is.null(meta) && !is.na(meta$infra)
}

#' Operator-facing display label for a profile.  `auto` labels as policy
#' ("Auto") — callers must never render it as a resolved classification.
cops_profile_label <- function(x) {
  p <- cops_profile_normalize(x)
  if (!nzchar(p)) p <- "auto"
  if (identical(p, "auto")) return("Auto")
  meta <- COPS_PROFILES[[p]]
  if (!is.null(meta)) return(meta$label)
  tools::toTitleCase(gsub("[-_]", " ", p))
}

#' Rack slot geometry class for a profile — one of COPS_RACK_KINDS.
#' Unknown/auto resolve to "server" — the geometry of an ordinary
#' rack-mounted node.
cops_profile_kind <- function(x) {
  p <- cops_profile_normalize(x)
  meta <- COPS_PROFILES[[p]]
  if (is.null(meta)) "server" else meta$kind
}

#' key -> label map for API/JS payloads — canonical keys plus `auto`
#' (policy label), so the frontend never maintains its own profile map.
cops_profile_label_map <- function() {
  stats::setNames(
    c("Auto", vapply(COPS_PROFILE_KEYS, cops_profile_label,
                     character(1))),
    c("auto", COPS_PROFILE_KEYS))
}

# --- Derived lookup vectors (built from the registry — no parallel maps) ------

#' profile -> rack kind, canonical keys plus alias/auto lookups for callers
#' that bypass normalize (compatibility superset).
COPS_PROFILE_KIND <- {
  keys <- c(COPS_PROFILE_KEYS, names(COPS_PROFILE_ALIASES), "auto")
  vapply(keys, function(k) cops_profile_kind(k), character(1))
}

#' profile/device-class token -> SNMP device class.  Registry `infra`
#' entries plus SNMP-only classes that appear in snmp_assets.csv but are
#' not profiles (router/fabric/rack_sensor/other_snmp) and a few legacy
#' profile spellings kept ONLY so the infra resolver can still read an
#' un-migrated racks.csv (switch/infrastructure rows resolve to their
#' SNMP class until bin/cops-inventory-migrate rewrites them).
COPS_INFRA_CLASS_MAP <- c(
  vapply(COPS_PROFILE_KEYS, function(k) {
    v <- COPS_PROFILES[[k]]$infra
    if (is.na(v)) "" else v
  }, character(1)),
  c(router = "router", fabric = "fabric", env = "environmental",
    rack_sensor = "rack_sensor", other_snmp = "other_snmp",
    # Legacy file tolerance — not canonical profiles.
    switch = "switch", infrastructure = "other_snmp"))
COPS_INFRA_CLASS_MAP <- COPS_INFRA_CLASS_MAP[nzchar(COPS_INFRA_CLASS_MAP)]

#' Agent runtime roles that describe a physical machine kind and may
#' therefore update the file's `profile` cell — infrastructure profiles
#' (network/pdu/rack_pdu/ups/oob/environmental/cooling) never overwrite
#' physical placement classification.
COPS_RUNTIME_PHYSICAL <- COPS_PROFILE_KEYS[
  vapply(COPS_PROFILES, function(p) p$kind, character(1)) %in%
    c("server", "head", "storage")]

#' Default profile colours — canonical keys only (no `auto`/alias rows)
#' plus the two unclassified fallbacks operators can colour: `custom`
#' (an inventory "Other (custom)" device class) and `unknown` (any
#' unmapped token — COPS_PROFILE_UNKNOWN_COLOR's editable twin).
COPS_PROFILE_COLOR_KEYS <- c(COPS_PROFILE_KEYS, "custom", "unknown")
COPS_PROFILE_DEFAULTS <- c(
  vapply(COPS_PROFILE_KEYS, function(k) COPS_PROFILES[[k]]$color,
         character(1)),
  c(custom = "#999999", unknown = COPS_PROFILE_UNKNOWN_COLOR))

# --- Backward-compatibility aliases (deprecated — new code uses the
#     canonical names above) -------------------------------------------------

#' @deprecated Use COPS_PROFILE_DEFAULTS.
COPS_TYPE_DEFAULTS <- COPS_PROFILE_DEFAULTS
