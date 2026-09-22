# =============================================================================
# R/profile_registry.R — the ONE asset classification registry
# =============================================================================
#
# `profile` is the single asset classification across COPS — agent roles and
# device roles (network/pdu/rack_pdu/infrastructure) alike.  There is no
# "node type", "hardware type", or competing detected/effective answer:
# the registry value IS the final resolved classification.  Detection is an
# internal mechanism; provenance fields (detected_profile, profile_mode,
# profile_source, profile_previous, desired_profile) ride along for audit
# but are never parallel classifications.  See
# .agents/skills/cops-profile-contract/SKILL.md.
#
# Every entry in COPS_PROFILES carries:
#   label  — operator-facing display label
#   kind   — rack slot geometry class (server/headnode/storage/switch/pdu/
#            rack_pdu/infrastructure)
#   agent  — TRUE when the profile may run the Target Agent
#   color  — default theme color (cop-default palette)
#   infra  — SNMP device class for non-server assets, NA otherwise

COPS_PROFILES <- list(
  gpu            = list(label = "GPU",            kind = "server",
                        agent = TRUE,  color = "#009E73", infra = NA),
  cpu            = list(label = "CPU",            kind = "server",
                        agent = TRUE,  color = "#0072B2", infra = NA),
  smp            = list(label = "SMP",            kind = "server",
                        agent = TRUE,  color = "#0072B2", infra = NA),
  `vm-guest`     = list(label = "VM Guest",       kind = "server",
                        agent = TRUE,  color = "#0072B2", infra = NA),
  hypervisor     = list(label = "Hypervisor",     kind = "server",
                        agent = TRUE,  color = "#0072B2", infra = NA),
  generic        = list(label = "Generic",        kind = "server",
                        agent = TRUE,  color = "#0072B2", infra = NA),
  headnode       = list(label = "Headnode",       kind = "headnode",
                        agent = TRUE,  color = "#D55E00", infra = NA),
  management     = list(label = "Management",     kind = "headnode",
                        agent = TRUE,  color = "#D55E00", infra = NA),
  `cluster-head` = list(label = "Cluster Head",   kind = "headnode",
                        agent = TRUE,  color = "#D55E00", infra = NA),
  `cluster-login`= list(label = "Cluster Login",  kind = "headnode",
                        agent = TRUE,  color = "#D55E00", infra = NA),
  login          = list(label = "Login",          kind = "headnode",
                        agent = TRUE,  color = "#D55E00", infra = NA),
  controller     = list(label = "Controller",     kind = "headnode",
                        agent = TRUE,  color = "#D55E00", infra = NA),
  dtn            = list(label = "DTN",            kind = "headnode",
                        agent = TRUE,  color = "#D55E00", infra = NA),
  storage        = list(label = "Storage",        kind = "storage",
                        agent = TRUE,  color = "#CC79A7", infra = NA),
  infrastructure = list(label = "Infrastructure", kind = "infrastructure",
                        agent = TRUE,  color = "#999999", infra = "other_snmp"),
  oob            = list(label = "OOB",            kind = "infrastructure",
                        agent = TRUE,  color = "#999999", infra = "other_snmp"),
  network        = list(label = "Network",        kind = "switch",
                        agent = TRUE,  color = "#56B4E9", infra = "switch"),
  switch         = list(label = "Switch",         kind = "switch",
                        agent = FALSE, color = "#E69F00", infra = "switch"),
  pdu            = list(label = "PDU",            kind = "pdu",
                        agent = TRUE,  color = "#F0E442", infra = "pdu"),
  rack_pdu       = list(label = "Rack PDU",       kind = "rack_pdu",
                        agent = TRUE,  color = "#F0E442", infra = "pdu")
)

#' Canonical profile keys — no aliases, no `auto` (auto is policy, not a
#' profile).
COPS_PROFILE_KEYS <- names(COPS_PROFILES)

#' Agent-capable profiles plus the `auto` install/apply policy — the only
#' values a profile selector may offer an agent.
COPS_AGENT_PROFILES <- c("auto", COPS_PROFILE_KEYS[
  vapply(COPS_PROFILES, function(p) isTRUE(p$agent), logical(1))])

#' Legacy/alias token -> canonical profile key.  The ONLY alias table —
#' applied through cops_profile_normalize() at every boundary.
COPS_PROFILE_ALIASES <- c(
  compute        = "cpu",
  vm_guest       = "vm-guest",
  cluster_head   = "cluster-head",
  cluster_login  = "cluster-login",
  `rack-pdu`     = "rack_pdu",
  rackpdu        = "rack_pdu",
  `rackmount pdu`= "rack_pdu",
  `rack-mounted pdu` = "rack_pdu",
  rds            = "storage",
  infra          = "infrastructure"
)

#' Import-tolerance spellings — loose operator vocabulary accepted ONLY at
#' the inventory-file boundary (racks.csv / import tools), where free-text
#' spelling is expected.  These are NOT service-boundary aliases:
#' `agent.set_profile` and friends validate after `cops_profile_normalize`
#' and never see this table.
COPS_PROFILE_IMPORT_SYNONYMS <- c(
  server         = "cpu",          node           = "cpu",
  cpunode        = "cpu",          compute        = "cpu",
  gpucompute     = "gpu",          gpunode        = "gpu",
  `head`         = "cluster-head", `head-node`    = "cluster-head",
  clusterhead    = "cluster-head",
  `login-node`   = "cluster-login", loginnode     = "cluster-login",
  mgmt           = "management",   `mgmt-node`    = "management",
  store          = "storage",      net            = "network",
  netdevice      = "network",      sw             = "network",
  `rack-pdu`     = "rack_pdu",     rackpdu        = "rack_pdu",
  rackmountpdu   = "rack_pdu",     rackmountedpdu = "rack_pdu",
  horizontalpdu  = "rack_pdu",     verticalpdu    = "pdu",
  vm             = "vm-guest",     vmguest        = "vm-guest",
  guest          = "vm-guest")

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
  p
}

#' TRUE when the token resolves to a canonical profile (after aliasing).
cops_profile_is_known <- function(x) {
  cops_profile_normalize(x) %in% COPS_PROFILE_KEYS
}

#' TRUE when the profile names an agent-managed asset — compute-ish kinds
#' (server/headnode/storage) that carry BMC fields — plus the `auto`
#' policy.  Infrastructure device classes are never "managed".
cops_profile_is_managed <- function(x) {
  p <- cops_profile_normalize(x)
  if (!nzchar(p)) return(FALSE)
  if (identical(p, "auto")) return(TRUE)
  meta <- COPS_PROFILES[[p]]
  !is.null(meta) && meta$kind %in% c("server", "headnode", "storage")
}

#' TRUE when the profile names an infrastructure device class — anything
#' carrying an SNMP `infra` class (switch/pdu/rack_pdu/infrastructure/oob).
cops_profile_is_infra <- function(x) {
  meta <- COPS_PROFILES[[cops_profile_normalize(x)]]
  !is.null(meta) && !is.na(meta$infra)
}

#' Operator-facing display label for a profile.  `auto` labels as policy
#' ("Auto") — callers must never render it as a resolved classification.
cops_profile_label <- function(x) {
  p <- cops_profile_normalize(x)
  if (!nzchar(p)) p <- "generic"
  if (identical(p, "auto")) return("Auto")
  meta <- COPS_PROFILES[[p]]
  if (!is.null(meta)) return(meta$label)
  tools::toTitleCase(gsub("[-_]", " ", p))
}

#' Rack slot geometry class for a profile (server/headnode/storage/switch/
#' pdu/rack_pdu/infrastructure).  Unknown/auto resolve to "server" — the
#' geometry of an ordinary rack-mounted node.
cops_profile_kind <- function(x) {
  p <- cops_profile_normalize(x)
  meta <- COPS_PROFILES[[p]]
  if (is.null(meta)) "server" else meta$kind
}

# --- Derived lookup vectors (built from the registry — no parallel maps) ------

#' profile -> rack kind, canonical keys plus alias/auto lookups for callers
#' that bypass normalize (compatibility superset).
COPS_PROFILE_KIND <- {
  keys <- c(COPS_PROFILE_KEYS, names(COPS_PROFILE_ALIASES), "auto")
  vapply(keys, function(k) cops_profile_kind(k), character(1))
}

#' profile -> SNMP device class.  Registry `infra` entries plus legacy
#' device-class tokens that appear in inventory but are not agent
#' profiles (router/ups/environmental/cooling/rack_sensor/fabric).
COPS_INFRA_CLASS_MAP <- c(
  vapply(COPS_PROFILE_KEYS, function(k) {
    v <- COPS_PROFILES[[k]]$infra
    if (is.na(v)) "" else v
  }, character(1)),
  c(router = "router", fabric = "fabric", ups = "ups",
    environmental = "environmental", env = "environmental",
    cooling = "cooling", rack_sensor = "rack_sensor",
    other_snmp = "other_snmp"))
COPS_INFRA_CLASS_MAP <- COPS_INFRA_CLASS_MAP[nzchar(COPS_INFRA_CLASS_MAP)]

#' Agent runtime roles that describe a physical machine kind and may
#' therefore update the file's `profile` cell — fabric/deployment roles
#' (oob, network, pdu, rack_pdu, infrastructure, switch) never overwrite
#' physical placement classification.
COPS_RUNTIME_PHYSICAL <- COPS_PROFILE_KEYS[
  vapply(COPS_PROFILES, function(p) p$kind, character(1)) %in%
    c("server", "headnode", "storage")]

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
