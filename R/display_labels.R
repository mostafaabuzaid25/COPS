# R/display_labels.R — human-readable label registry (display layer only).
#
# Backend keys are NEVER mutated by this layer: COPS_DISPLAY_LABELS maps a
# raw key (snake_case, kebab-case, or internal id) to the label humans see,
# and cops_display_label() resolves a key to its curated label with a
# humanizer fallback that strips separators and preserves acronyms.
# The JS twin lives in www/display-labels.js (CopsLabels.humanize).

# Acronyms preserved verbatim by the fallback humanizer (shared contract
# with CopsLabels.ACRONYMS in www/display-labels.js).
COPS_LABEL_ACRONYMS <- c(
  api = "API", bmc = "BMC", cidr = "CIDR", cpu = "CPU", gpu = "GPU",
  io = "I/O", ip = "IP", ldap = "LDAP", pdu = "PDU", ru = "RU",
  sel = "SEL", smtp = "SMTP", snmp = "SNMP", sol = "SOL", ssh = "SSH",
  uid = "UID", gid = "GID", ups = "UPS", vnc = "VNC", hpc = "HPC",
  rcci = "RCCI", cops = "COPS", mtls = "mTLS", ttl = "TTL",
  slurm = "Slurm")

# Curated key → label map.  Keep keys verbatim (they mirror backend field
# names, profile ids, feed names, and enum values); keep labels
# sentence-case and free of "_" / "-".
COPS_DISPLAY_LABELS <- c(
  # --- audit / activity fields -------------------------------------------
  target_user = "Target user",
  source_ip = "Source IP",
  session_id = "Session ID",
  updated_at = "Updated",
  updated_by = "Updated by",
  created_at = "Created",
  created_by = "Created by",
  actor = "Actor",
  action = "Action",
  reason = "Reason",
  result = "Result",
  event_type = "Event type",
  checked_at = "Checked at",
  asset_id = "Asset ID",
  job_id = "Job ID",
  request_id = "Request ID",
  error_message = "Error message",

  # --- delivery / mail transports ----------------------------------------
  local_sendmail = "Local Sendmail",
  smtp_relay = "SMTP relay",
  webhook = "Webhook",
  email = "Email",

  # --- canonical profile ids (sync with R/profile_registry.R) ------------
  `cluster-head` = "Cluster head",
  `cluster-login` = "Cluster login",
  rack_pdu = "Rack PDU",
  dtn = "DTN",
  oob = "OOB",
  pdu = "Vertical PDU",
  ups = "UPS",

  # --- common config keys -------------------------------------------------
  settings_file = "Settings file",
  filesystem_used_pct = "Filesystem utilization",
  allowed_subnets = "Allowed subnets",
  internal_proxy_port = "Internal proxy port",
  agent_port = "Agent port",
  mgmt_edge = "Management edge",
  racks_file = "Racks file",
  bmc_map_file = "BMC map file",
  sendmail_path = "Sendmail path",
  display_timezone = "Display timezone",
  test_recipient = "Test recipient",
  from_name = "From name",
  from_address = "From address",

  # --- notification feeds (16 rules keys in notification_config.R) -------
  critical_alerts = "Critical alerts",
  high_alerts = "High alerts",
  warning_digest = "Warning digest",
  recovery_alerts = "Recovery alerts",
  sel_alerts = "SEL alerts",
  slurm_alerts = "Slurm alerts",
  slurm_activity = "Slurm activity",
  maintenance_actions = "Maintenance actions",
  power_actions = "Power actions",
  hardware_alerts = "Hardware alerts",
  security_alerts = "Security alerts",
  collection_alerts = "Collection alerts",
  audit_alerts = "Audit alerts",
  workload_alerts = "Workload alerts",
  daily_digest = "Daily digest",
  weekly_report = "Weekly report")

#' Resolve a backend key to its human-facing label.  Curated registry hit
#' wins; otherwise a humanizer strips `_`/`-`, title-cases tokens, and
#' preserves the acronym map.  Never returns a string containing "_" or
#' "-": separators are always consumed by the fallback.  Input is never
#' mutated — this is a pure display-layer function.
cops_display_label <- function(x) {
  if (is.null(x) || length(x) == 0L) return("")
  key <- as.character(x[1])
  if (!nzchar(key)) return("")
  hit <- unname(COPS_DISPLAY_LABELS[key])
  if (!is.na(hit)) return(hit)
  toks <- strsplit(gsub("[-_]+", " ", trimws(key)), "\\s+")[[1]]
  toks <- toks[nzchar(toks)]
  if (!length(toks)) return("")
  # Sentence case: first word capitalized, the rest lowercase — acronyms
  # keep their registry casing either way.
  toks <- vapply(seq_along(toks), function(i) {
    t <- toks[[i]]
    low <- tolower(t)
    if (low %in% names(COPS_LABEL_ACRONYMS)) return(COPS_LABEL_ACRONYMS[[low]])
    if (i == 1L) paste0(toupper(substr(t, 1, 1)), tolower(substr(t, 2, nchar(t))))
    else low
  }, character(1))
  paste(toks, collapse = " ")
}

#' Vectorized convenience — labels for a character vector of keys.
cops_display_labels <- function(x) {
  vapply(as.character(x), cops_display_label, character(1), USE.NAMES = FALSE)
}
