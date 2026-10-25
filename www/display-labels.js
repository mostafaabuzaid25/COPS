// display-labels.js — JS twin of R/display_labels.R (COPS_DISPLAY_LABELS +
// cops_display_label).  Display layer only: backend keys are never mutated.
//
//   CopsLabels.humanize("target_user")      -> "Target user"
//   CopsLabels.humanize("local_sendmail")   -> "Local Sendmail"
//   CopsLabels.humanize("api_key_id")       -> "API key id" (fallback)
//
// Part of the common (post-auth) bundle — registered in
// cops_asset_manifest() (R/cache.R).
(function () {
  "use strict";

  var ACRONYMS = {
    api: "API", bmc: "BMC", cidr: "CIDR", cpu: "CPU", gpu: "GPU",
    io: "I/O", ip: "IP", ldap: "LDAP", pdu: "PDU", ru: "RU",
    sel: "SEL", smtp: "SMTP", snmp: "SNMP", sol: "SOL", ssh: "SSH",
    uid: "UID", gid: "GID", ups: "UPS", vnc: "VNC", hpc: "HPC",
    rcci: "RCCI", cops: "COPS", mtls: "mTLS", ttl: "TTL",
    slurm: "Slurm"
  };

  // Keep in sync with COPS_DISPLAY_LABELS (R/display_labels.R).
  var LABELS = {
    target_user: "Target user",
    source_ip: "Source IP",
    session_id: "Session ID",
    updated_at: "Updated",
    updated_by: "Updated by",
    created_at: "Created",
    created_by: "Created by",
    actor: "Actor",
    action: "Action",
    reason: "Reason",
    result: "Result",
    event_type: "Event type",
    checked_at: "Checked at",
    asset_id: "Asset ID",
    job_id: "Job ID",
    request_id: "Request ID",
    error_message: "Error message",
    local_sendmail: "Local Sendmail",
    smtp_relay: "SMTP relay",
    webhook: "Webhook",
    email: "Email",
    "cluster-head": "Cluster head",
    "cluster-login": "Cluster login",
    rack_pdu: "Rack PDU",
    dtn: "DTN",
    oob: "OOB",
    pdu: "Vertical PDU",
    ups: "UPS",
    settings_file: "Settings file",
    filesystem_used_pct: "Filesystem utilization",
    allowed_subnets: "Allowed subnets",
    internal_proxy_port: "Internal proxy port",
    agent_port: "Agent port",
    mgmt_edge: "Management edge",
    racks_file: "Racks file",
    bmc_map_file: "BMC map file",
    sendmail_path: "Sendmail path",
    display_timezone: "Display timezone",
    test_recipient: "Test recipient",
    from_name: "From name",
    from_address: "From address",
    critical_alerts: "Critical alerts",
    high_alerts: "High alerts",
    warning_digest: "Warning digest",
    recovery_alerts: "Recovery alerts",
    sel_alerts: "SEL alerts",
    slurm_alerts: "Slurm alerts",
    slurm_activity: "Slurm activity",
    maintenance_actions: "Maintenance actions",
    power_actions: "Power actions",
    hardware_alerts: "Hardware alerts",
    security_alerts: "Security alerts",
    collection_alerts: "Collection alerts",
    audit_alerts: "Audit alerts",
    workload_alerts: "Workload alerts",
    daily_digest: "Daily digest",
    weekly_report: "Weekly report"
  };

  function humanize(x) {
    if (x === null || x === undefined) return "";
    var key = String(x);
    if (!key.length) return "";
    if (Object.prototype.hasOwnProperty.call(LABELS, key)) return LABELS[key];
    var toks = key.replace(/[-_]+/g, " ").trim().split(/\s+/)
      .filter(function (t) { return t.length; });
    if (!toks.length) return "";
    // Sentence case: first word capitalized, the rest lowercase —
    // acronyms keep their registry casing either way.
    toks = toks.map(function (t, i) {
      var low = t.toLowerCase();
      if (Object.prototype.hasOwnProperty.call(ACRONYMS, low)) {
        return ACRONYMS[low];
      }
      return i === 0
        ? t.charAt(0).toUpperCase() + t.slice(1).toLowerCase()
        : low;
    });
    return toks.join(" ");
  }

  window.CopsLabels = { humanize: humanize, LABELS: LABELS, ACRONYMS: ACRONYMS };
})();
