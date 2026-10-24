# =============================================================================
# user_warning_templates.R — User Warning Email catalog.
#
# Thirteen editable templates (Phase 6 contract).  Defaults live here; the
# warning_templates table carries the effective copy (subject / plaintext /
# optional HTML override) with a version counter and last-modified actor.
# body_html empty → the rendered plaintext is converted into a branded HTML
# document automatically.
# =============================================================================

COPS_USER_WARNING_DEFAULTS <- list(

  user_orientation = list(
    name = "Account Orientation — Usage Policy & Credit", severity = "INFO",
    default_deduction = 0L, auto_mode = "manual",
    subject = "[COPS][INFO] Your HPC Account — Usage Policy, Violations & Reputation Credit",
    body_text = paste0(
"Hello {{display_name}},

This is an orientation notice from RCCI explaining how the shared HPC login nodes are governed, what counts as a policy violation, and how your reputation credit works.

No violation has been recorded against your account — this message is informational only.

Your account
- Username: {{username}}
- User groups: {{user_groups}}
- Slurm accounts: {{slurm_accounts}}
- Current credit balance: {{credit_after}} / {{credit_max}} ({{reputation_category}})

How login nodes may be used
The login nodes are shared entry points for preparing and submitting work.  Interactive editing, file transfer, job submission, and light compilation are acceptable use.

Anything that sustains heavy CPU, memory, GPU, or AI inference load belongs on the compute nodes through Slurm.

Run computational work on a compute node, not the login node:

```
srun --pty --time=01:00:00 bash     # interactive session
sbatch <your-job-script>          # batch job
```

What counts as a violation
- Sustained CPU use above the configured threshold on a login node
- Memory consumption above the configured threshold
- Long-running processes that should run under Slurm
- AI inference servers, agents, or LLM tooling running on login nodes (for example ollama, llama.cpp, vLLM, or similar)
- Aggregate per-user usage across sessions that exceeds the account limit

Violations are detected automatically, reviewed by an operator, and confirmed before any penalty applies.  You may request a review or appeal if a confirmed finding is incorrect.

How reputation credit works
- Every account starts at {{credit_max}} points.
- Informational notices and advisories deduct nothing.
- Your current balance is {{credit_after}} / {{credit_max}} ({{reputation_category}}).
- Sustained clean usage restores credit toward the maximum; repeated confirmed violations deduct further and may lead to an account review.

- Deductions apply only after operator confirmation — detection alone never costs credit.

Deduction schedule
{{deduction_schedule}}

Points return gradually with sustained policy-compliant usage.

If you believe a finding is incorrect, you may request an administrative review or appeal by replying to this notice or contacting RCCI.

Cluster documentation: https://sites.google.com/a/case.edu/hpcc/

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_usage_advisory = list(
    name = "Usage Advisory (Informational)", severity = "INFO",
    default_deduction = 0L, auto_mode = "manual",
    subject = "[COPS][INFO] HPC Resource Usage Advisory — {{hostname}}",
    body_text = paste0(
"Hello {{display_name}},

RCCI has identified resource activity associated with your HPC account that is approaching a configured operational threshold.

This is an informational advisory intended to help you avoid potential policy violations.

Resource information
- Cluster: {{cluster}}
- Node: {{hostname}}
- User groups: {{user_groups}}
- Slurm accounts: {{slurm_accounts}}
- Cluster partitions: {{partition_list}}
- Detected workload: {{workload}}
- Resource: {{resource_type}}
- Observed usage: {{measured_value}}
- Advisory threshold: {{threshold}}
- Observed at: {{incident_time}}

Reputation credit
- Severity: INFO
- Credit impact: {{credit_impact}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Account reputation: {{reputation_category}}

No policy violation has been confirmed, and no credits have been deducted.

Recommended action
{{recommended_action}}

Please review your resource usage and move computational workloads to an appropriate Slurm allocation when required by cluster policy.

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_first_warning = list(
    name = "First Formal Warning", severity = "WARNING",
    default_deduction = 2L, auto_mode = "manual",
    subject = "[COPS][WARNING] HPC Usage Policy Warning — {{hostname}}",
    body_text = paste0(
"Hello {{display_name}},

RCCI is notifying you of a confirmed HPC usage policy violation associated with your account.

This is a formal warning intended to explain the issue and help prevent similar incidents.

Violation details
- Policy: {{policy_display}}
- Cluster: {{cluster}}
- Node: {{hostname}}
- User groups: {{user_groups}}
- Slurm accounts: {{slurm_accounts}}
- Cluster partitions: {{partition_list}}
- Detected workload: {{workload}}
- Severity: WARNING
- Incident ID: {{incident_id}}
- Date and time: {{incident_time}}
- Description: {{violation_description}}


Process detected
- Detected process: {{process_name}} (PID {{process_pid}})
- Running for: {{process_duration}}
- Detection confidence: {{detection_confidence}}

Credit assessment
- Previous credit: {{credit_before}} / 100
- Credit impact: {{credit_impact}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Reputation category: {{reputation_category}}

Required corrective action
{{recommended_action}}

Please review the relevant HPC usage guidelines before continuing the affected activity.
If you believe this incident was classified incorrectly, you may request an administrative review.

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_cpu_violation = list(
    name = "Login-Node CPU Policy Violation", severity = "HIGH",
    default_deduction = 6L, auto_mode = "manual",
    subject = "[COPS][HIGH] Confirmed Login-Node CPU Policy Violation — {{hostname}}",
    body_text = paste0(
"Hello {{display_name}},

RCCI has recorded a confirmed violation of the HPC login-node CPU usage policy associated with your account.

Login nodes are shared infrastructure intended primarily for access, job submission, file management, and lightweight interactive activity.

Computationally intensive workloads should normally execute through Slurm allocations.

Incident details
- Cluster: {{cluster}}
- Login node: {{hostname}}
- User groups: {{user_groups}}
- Slurm accounts: {{slurm_accounts}}
- Cluster partitions: {{partition_list}}
- Detected workload: {{workload}}


- Policy: {{policy_display}}
- Process: {{process_name}}
- Measured CPU usage: {{measured_value}}
- Permitted threshold: {{threshold}}
- Observed duration: {{duration}}
- Confirmed impact: {{impact_summary}}
- Incident ID: {{incident_id}}

Process detected
- Detected process: {{process_name}} (PID {{process_pid}})
- Running for: {{process_duration}}
- Detection confidence: {{detection_confidence}}

Reputation credit
- Severity: HIGH
- Credit before incident: {{credit_before}} / 100
- Credit impact: {{credit_impact}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Current category: {{reputation_category}}

Recommended correction
Stop initiating unauthorized computational workloads on login nodes and use the appropriate Slurm partition for subsequent work.
Consult the HPC usage documentation for recommended submission procedures.

If the activity was authorized or the measurements are incorrect, you may request a review.

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_memory_violation = list(
    name = "Memory Usage Policy Violation", severity = "HIGH",
    default_deduction = 6L, auto_mode = "manual",
    subject = "[COPS][HIGH] Confirmed HPC Memory Usage Policy Violation — {{hostname}}",
    body_text = paste0(
"Hello {{display_name}},

RCCI has identified and confirmed memory usage associated with your account that violated the applicable shared-node resource policy.

Excessive memory consumption on shared login infrastructure can affect the performance and responsiveness available to other researchers.

Incident details
- Cluster: {{cluster}}
- Node: {{hostname}}
- User groups: {{user_groups}}
- Slurm accounts: {{slurm_accounts}}
- Cluster partitions: {{partition_list}}
- Detected workload: {{workload}}
- Policy: {{policy_display}}
- Memory observed: {{measured_value}}
- Permitted threshold: {{threshold}}
- Observation duration: {{duration}}
- Confirmed shared-system impact: {{impact_summary}}
- Incident ID: {{incident_id}}

Process detected
- Detected process: {{process_name}} (PID {{process_pid}})
- Running for: {{process_duration}}
- Detection confidence: {{detection_confidence}}

Reputation credit
- Severity: HIGH
- Credit impact: {{credit_impact}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Reputation category: {{reputation_category}}

Recommended action
Review the memory requirements of your workload and submit it through a Slurm job requesting an appropriate memory allocation.
Please avoid running memory-intensive analysis directly on shared login nodes unless specifically authorized.

You may request a review if you believe this determination is incorrect.

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_gpu_violation = list(
    name = "GPU Usage Policy Violation", severity = "HIGH",
    default_deduction = 6L, auto_mode = "manual",
    subject = "[COPS][HIGH] Confirmed GPU Usage Policy Violation — {{hostname}}",
    body_text = paste0(
"Hello {{display_name}},

RCCI has recorded a confirmed GPU resource usage policy violation associated with your HPC account.

GPU resources are shared research infrastructure and must be accessed according to the applicable Slurm allocation and cluster policies.

Incident details
- Cluster: {{cluster}}
- GPU node: {{hostname}}
- User groups: {{user_groups}}
- Slurm accounts: {{slurm_accounts}}
- Cluster partitions: {{partition_list}}
- Detected workload: {{workload}}
- Policy: {{policy_display}}
- GPU resource: {{gpu_identifier}}
- Recorded usage: {{measured_value}}
- Applicable allocation: {{allocation_reference}}
- Confirmed policy issue: {{violation_description}}
- Incident ID: {{incident_id}}

Process detected
- Detected process: {{process_name}} (PID {{process_pid}})
- Running for: {{process_duration}}
- Detection confidence: {{detection_confidence}}

Reputation credit
- Severity: HIGH
- Credit impact: {{credit_impact}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Reputation category: {{reputation_category}}

Recommended action
Use GPUs only through permitted reservations, partitions, or allocation procedures.
Verify the requested GPU count, runtime, and memory before submitting your next job.

If you have an approved exception or believe the allocation was incorrectly interpreted, request an administrative review.

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_ai_policy_violation = list(
    name = "AI Workload Policy Violation", severity = "HIGH",
    default_deduction = 6L, auto_mode = "manual",
    subject = "[COPS][HIGH] Confirmed HPC AI Workload Policy Violation — {{hostname}}",
    body_text = paste0(
"Hello {{display_name}},

RCCI is notifying you of a confirmed HPC usage policy violation involving an AI-related workload associated with your account.

AI tools, inference workloads, and computational agents may be permitted on the university's research computing infrastructure when used within the applicable resource, security, and allocation policies.

This notice concerns the specific policy described below, not AI usage in general.

Incident details
- Cluster: {{cluster}}
- Node: {{hostname}}
- User groups: {{user_groups}}
- Slurm accounts: {{slurm_accounts}}
- Cluster partitions: {{partition_list}}
- Detected workload: {{workload}}
- Policy: {{policy_display}}
- Workload classification: {{workload_classification}}
- Confirmed policy issue: {{violation_description}}
- Observed resource usage: {{measured_value}}
- Incident ID: {{incident_id}}

Process detected
- Detected process: {{process_name}} (PID {{process_pid}})
- Running for: {{process_duration}}
- Detection confidence: {{detection_confidence}}

Reputation credit
- Severity: HIGH
- Credit impact: {{credit_impact}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Reputation category: {{reputation_category}}

Recommended action
{{recommended_action}}

Please review the applicable AI workload and HPC usage requirements before resuming the affected activity.

You may request a review if the workload was authorized or the finding was incorrect.

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_repeat_violation = list(
    name = "Repeated Policy Violation", severity = "HIGH",
    default_deduction = 6L, auto_mode = "manual",
    subject = "[COPS][HIGH] Repeated HPC Policy Violation — Administrative Attention Recommended",
    body_text = paste0(
"Hello {{display_name}},

RCCI has recorded another confirmed HPC usage policy violation associated with your account.

Previous confirmed incidents and their corrective recommendations are available in your incident history.

This notice is intended to help resolve recurring operational issues and prevent further disruption to shared research infrastructure.

Current incident
- Cluster: {{cluster}}
- Node: {{hostname}}
- User groups: {{user_groups}}
- Slurm accounts: {{slurm_accounts}}
- Cluster partitions: {{partition_list}}
- Detected workload: {{workload}}
- Policy: {{policy_display}}
- Incident ID: {{incident_id}}
- Confirmed violations in the review window: {{repeat_count}}
- Severity: HIGH

Process detected
- Detected process: {{process_name}} (PID {{process_pid}})
- Running for: {{process_duration}}
- Detection confidence: {{detection_confidence}}

Reputation credit
- Previous credit: {{credit_before}} / 100
- Credit impact: {{credit_impact}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Reputation category: {{reputation_category}}

Recommended next steps
Please review the earlier notices, confirm that your workloads follow the appropriate Slurm usage procedures, and contact RCCI support if additional guidance is needed.
A staff member may review repeated incidents to determine whether training or other assistance would be useful.

You may request a review of any incident you believe was incorrectly recorded.

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_critical_violation = list(
    name = "Critical System Impact", severity = "CRITICAL",
    default_deduction = 12L, auto_mode = "manual",
    require_admin_confirm = TRUE,
    subject = "[COPS][CRITICAL] Confirmed HPC Usage Incident — Administrative Review",
    body_text = paste0(
"Hello {{display_name}},

RCCI is notifying you of a confirmed critical HPC policy incident associated with your account.

The incident involved documented impact on shared research computing services and has been classified for administrative review.

Incident information
- Cluster: {{cluster}}
- Affected node or service: {{hostname}}
- Policy: {{policy_display}}
- Severity: CRITICAL
- Incident reference: {{incident_id}}
- Confirmed operational impact: {{impact_summary}}
- Date and time: {{incident_time}}

Reputation credit
- Previous credit: {{credit_before}} / 100
- Credit impact: {{credit_impact}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Reputation category: {{reputation_category}}

Required action
{{recommended_action}}

Please avoid repeating the activity associated with this incident while it is being reviewed. Contact RCCI Research Computing if you need clarification or assistance using the appropriate resources.
This notice does not itself mean that your university or HPC account has been suspended. Any access decision is handled separately under applicable university procedures.

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_credit_adjustment = list(
    name = "Credit Adjustment Notification", severity = "INFO",
    default_deduction = 0L, auto_mode = "automatic",
    subject = "[COPS][INFO] Your HPC Reputation Credit Has Been Updated",
    body_text = paste0(
"Hello {{display_name}},

An approved reputation-credit adjustment has been recorded on your account.

Credit summary
- Adjustment type: {{adjustment_type}}
- Related incident: {{incident_id}}
- Reason: {{adjustment_reason}}
- Original incident severity: {{incident_severity}}
- Previous credit: {{credit_before}} / 100
- Credit change: {{signed_credit_change}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Reputation category: {{reputation_category}}

You can request the complete history and supporting reason for any credit transaction from RCCI.

If you believe this adjustment is incorrect, contact RCCI or use the available review process.

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_credit_reset = list(
    name = "Administrative Credit Reset", severity = "INFO",
    default_deduction = 0L, auto_mode = "automatic",
    subject = "[COPS][INFO] HPC Reputation Credit Reset Confirmation",
    body_text = paste0(
"Hello {{display_name}},

An authorized RCCI administrator has reset your HPC reputation-credit balance.

Credit reset summary
- Severity: INFO
- Previous credit: {{credit_before}} / 100
- Credit adjustment: {{signed_credit_change}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Reputation category: {{reputation_category}}
- Reset date: {{adjustment_time}}
- Reason: {{adjustment_reason}}

This reset updates your current credit balance. It does not erase historical incidents or audit records.
No action is required unless you have questions about the adjustment.

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_violation_overturned = list(
    name = "Violation Overturned / Credit Restored", severity = "INFO",
    default_deduction = 0L, auto_mode = "automatic",
    subject = "[COPS][INFO] HPC Violation Review Completed — Credit Restored",
    body_text = paste0(
"Hello {{display_name}},

The administrative review of your reported HPC policy incident has been completed.

The incident was overturned, and the associated credit deduction has been reversed.

Review details
- Original incident ID: {{incident_id}}
- Original severity: {{incident_severity}}
- Review outcome: OVERTURNED
- Resolution reason: {{review_reason}}

Updated reputation credit
- Credit before correction: {{credit_before}} / 100
- Credits restored: {{credits_restored}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Reputation category: {{reputation_category}}

The incident remains in the audit history with its corrected status.
No additional action is required.

Regards,
RCCI Research Computing Operations
Case Western Reserve University")),

  user_violation_resolved = list(
    name = "Violation Resolved", severity = "INFO",
    default_deduction = 0L, auto_mode = "automatic",
    subject = "[COPS][INFO] HPC Policy Incident Resolved — {{incident_id}}",
    body_text = paste0(
"Hello {{display_name}},

The HPC policy incident associated with your account has been marked as resolved.

Incident details
- Incident ID: {{incident_id}}
- Policy: {{policy_display}}
- Cluster: {{cluster}}
- Original severity: {{incident_severity}}
- Resolution date: {{resolved_at}}
- Resolution summary: {{resolution_summary}}

Current reputation credit
- Severity of this notice: INFO
- Credit impact: {{credit_impact}}
- Balance after this notice: {{credit_after}} / {{credit_max}} ({{reputation_category}})
- Reputation category: {{reputation_category}}

Resolution means the incident is no longer open. Any earlier credit deduction remains recorded unless it has been separately reversed or adjusted.

Thank you for addressing the issue and helping maintain reliable shared research computing services.

Regards,
RCCI Research Computing Operations
Case Western Reserve University"))
)

#' Seed the warning_templates table from the code defaults.  Existing
#' (possibly admin-edited) rows are never overwritten — versioned updates
#' go through cops_user_warning_template_save.
cops_user_warning_templates_seed <- function() {
  cops_users_init()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  for (id in names(COPS_USER_WARNING_DEFAULTS)) {
    d <- COPS_USER_WARNING_DEFAULTS[[id]]
    have <- DBI::dbGetQuery(con, paste0(
      "SELECT template_id, subject, body_text, version, updated_by ",
      "FROM warning_templates WHERE template_id = ?"), list(id))
    if (nrow(have)) {
      # Refresh only untouched seeds: no admin actor AND the stored copy
      # still differs from the shipped default (i.e. an older deploy's
      # seed).  Anything saved through the template editor (updated_by
      # set) is operator copy and is never overwritten; rows already
      # holding current defaults are left alone so fresh seeds keep
      # version 1.
      stale <- !identical(as.character(have$subject[1]), d$subject) ||
               !identical(as.character(have$body_text[1]), d$body_text)
      sys_row <- is.na(have$updated_by[1]) || !nzchar(have$updated_by[1]) ||
                 grepl("^system", have$updated_by[1])
      if (stale && sys_row) {
        DBI::dbExecute(con, paste0(
          "UPDATE warning_templates SET name=?, severity=?, ",
          "default_deduction=?, subject=?, body_text=?, version=2, ",
          "updated_at=?, updated_by='system' WHERE template_id=?"),
          list(d$name, d$severity, d$default_deduction, d$subject,
               d$body_text, cops_users_now(), id))
      }
      next
    }
    DBI::dbExecute(con, paste0(
      "INSERT INTO warning_templates (template_id, name, severity, ",
      "default_deduction, subject, body_text, body_html, manual_enabled, ",
      "auto_mode, require_admin_confirm, version, updated_at) ",
      "VALUES (?,?,?,?,?,?,?,?,?,?,1,?)"),
      list(id, d$name, d$severity, d$default_deduction, d$subject,
           d$body_text, "", 1L, d$auto_mode,
           as.integer(isTRUE(d$require_admin_confirm)),
           cops_users_now()))
  }
  invisible(TRUE)
}

cops_user_warning_template_get <- function(template_id) {
  cops_user_warning_templates_seed()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  row <- DBI::dbGetQuery(con,
    "SELECT * FROM warning_templates WHERE template_id = ?",
    list(template_id))
  if (nrow(row) == 0) return(NULL)
  as.list(row[1, , drop = FALSE])
}

cops_user_warning_template_list <- function() {
  cops_user_warning_templates_seed()
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  DBI::dbGetQuery(con, "SELECT * FROM warning_templates ORDER BY template_id")
}

cops_user_warning_template_save <- function(template_id, fields, actor = NULL) {
  tpl <- cops_user_warning_template_get(template_id)
  if (is.null(tpl)) return(NULL)
  allowed <- c("name", "subject", "body_text", "body_html", "auto_mode",
               "manual_enabled", "require_admin_confirm", "cooldown_hours",
               "max_per_day", "policy_id")
  fields <- fields[intersect(names(fields), allowed)]
  if (!length(fields)) return(tpl)
  if (!is.null(fields$auto_mode)) {
    fields$auto_mode <- match.arg(as.character(fields$auto_mode),
                                  c("manual", "automatic", "observe"))
  }
  sets <- paste0(names(fields), " = ?", collapse = ", ")
  con <- cops_users_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  args <- c(unname(fields),
            list(as.integer(tpl$version) + 1L, cops_users_now(),
                 cops_or_dash(actor, ""), template_id))
  DBI::dbExecute(con, paste0(
    "UPDATE warning_templates SET ", sets,
    ", version = ?, updated_at = ?, updated_by = ? WHERE template_id = ?"),
    args)
  cops_user_warning_template_get(template_id)
}

#' Deduction schedule derived from the catalog's default_deduction values —
#' the orientation notice always quotes the real penalties, so the text can
#' never drift from what templates actually deduct.  Renders as "- Tier:
#' N points" bullets (kv-styled in HTML).
cops_uwarn_deduction_schedule <- function() {
  defs <- COPS_USER_WARNING_DEFAULTS
  sev <- vapply(defs, function(d) cops_or_dash(d$severity, "INFO"),
                character(1))
  ded <- vapply(defs, function(d)
    suppressWarnings(as.integer(d$default_deduction %||% 0L)), integer(1))
  ded[is.na(ded)] <- 0L
  lbl <- c(INFO = "Informational notices",
           WARNING = "First formal warning",
           HIGH = "Confirmed policy violations",
           CRITICAL = "Critical-impact violations")
  out <- character(0)
  for (s in names(lbl)) {
    pts <- max(ded[sev == s] %||% 0L, 0L)
    out <- c(out, sprintf("- %s (%s): %d %s deducted", lbl[[s]], s, pts,
                          if (pts == 1L) "point" else "points"))
  }
  paste(out, collapse = "\n")
}

#' Convert a rendered plaintext body into branded inner HTML:
#' paragraphs on blank lines, "- item" lines become lists, and a lone
#' short title line directly above a list becomes a section heading.
#' "- Label: value" bullets render the label in a dim mono face so the
#' detail blocks scan like a definition list.
cops_uwarn_text_to_html <- function(text) {
  chunks <- strsplit(cops_or_dash(text, ""), "```", fixed = TRUE)[[1]]
  pre_style <- paste0("background:#0f172a;color:#e2e8f0;padding:12px 14px;",
    "border-radius:8px;overflow-x:auto;font-family:'JetBrains Mono',monospace;",
    "font-size:12px;line-height:1.5;white-space:pre-wrap;overflow-wrap:anywhere;",
    "margin:8px 0;")
  parts <- vapply(seq_along(chunks), function(i) {
    chunk <- chunks[i]
    if (i %% 2L == 0L) {
      code <- sub("^\\s*\n", "", chunk)
      code <- sub("\n\\s*$", "", code)
      if (!nzchar(trimws(code))) return("")
      return(paste0("<pre style=\"", pre_style, "\">",
                    cops_escape_html(code), "</pre>"))
    }
    cops_uwarn_prose_to_html(chunk)
  }, character(1))
  paste0("<div class=\"uwarn-body\" style=\"font-size:14px;line-height:1.55;color:#374151;\">",
         paste(parts, collapse = ""), "</div>")
}

cops_uwarn_prose_to_html <- function(text) {
  esc <- cops_escape_html(cops_or_dash(text, ""))
  paras <- strsplit(esc, "\n[ \t]*\n", perl = TRUE)[[1]]
  item_html <- function(ln) {
    body <- sub("^- ", "", ln)
    kv <- regmatches(body, regexpr("^[^:]{2,40}: ", body))
    if (length(kv)) {
      paste0("<li><span style=\"color:#6b7280;font-family:'JetBrains Mono',monospace;",
             "font-size:12px;\">", kv, "</span>",
             substring(body, nchar(kv) + 1L), "</li>")
    } else paste0("<li>", body, "</li>")
  }
  is_header <- function(p) {
    lns <- trimws(strsplit(p, "\n", fixed = TRUE)[[1]])
    length(lns) == 1L && nzchar(lns) && nchar(lns) <= 48L &&
      !grepl("[.!?]$", lns) && !grepl("^- ", lns) &&
      grepl("^[A-Z0-9(]", lns)
  }
  hstyle <- "margin:18px 0 6px;font-size:11px;font-weight:700;letter-spacing:.08em;text-transform:uppercase;color:#4b5563;border-bottom:1px solid #e5e7eb;padding-bottom:4px;"
  ustyle <- "margin:4px 0;padding-left:20px;line-height:1.7;"
  ul <- function(lns) paste0("<ul style=\"", ustyle, "\">",
    paste0(vapply(lns, item_html, character(1)), collapse = ""), "</ul>")
  render_para <- function(p) {
    lines <- strsplit(p, "\n", fixed = TRUE)[[1]]
    # strsplit("") yields character(0) and all(logical(0)) is TRUE — a
    # blank paragraph would otherwise emit an empty <ul>.
    if (!length(lines) || !any(nzchar(trimws(lines)))) return("")
    is_item <- grepl("^- ", lines)
    if (all(is_item)) return(ul(lines))
    if (!any(is_item))
      return(paste0("<p>", paste(lines, collapse = "<br>"), "</p>"))
    # Mixed paragraph: a single short lead line above items becomes the
    # section heading; consecutive "- " lines merge into one list.
    out <- character(0); buf <- character(0)
    flush <- function(items_follow) {
      if (!length(buf)) return(invisible(NULL))
      if (items_follow && length(buf) == 1L &&
          nchar(trimws(buf)) <= 48L && !grepl("[.!?]$", trimws(buf))) {
        out <<- c(out, paste0("<div style=\"", hstyle, "\">",
                              trimws(buf), "</div>"))
      } else {
        out <<- c(out, paste0("<p>", paste(buf, collapse = "<br>"), "</p>"))
      }
      buf <<- character(0)
    }
    i <- 1L
    while (i <= length(lines)) {
      if (is_item[i]) {
        flush(items_follow = TRUE)
        j <- i
        while (j <= length(lines) && is_item[j]) j <- j + 1L
        out <- c(out, ul(lines[i:(j - 1L)]))
        i <- j
      } else {
        buf <- c(buf, lines[i]); i <- i + 1L
      }
    }
    flush(items_follow = FALSE)
    paste(out, collapse = "")
  }
  html <- vapply(seq_along(paras), function(i) {
    p <- paras[[i]]
    nxt <- if (i < length(paras)) paras[[i + 1]] else ""
    if (is_header(p) && grepl("^- ", strsplit(nxt, "\n", fixed = TRUE)[[1]][1])) {
      return(paste0("<div style=\"", hstyle, "\">", trimws(p), "</div>"))
    }
    render_para(p)
  }, character(1))
  paste(html, collapse = "")
}

#' Render a warning template against canonical data.
#' Returns list(subject, text, html, template_id, version).
cops_user_warning_render <- function(template_id, data) {
  tpl <- cops_user_warning_template_get(template_id)
  if (is.null(tpl) || is.null(data)) return(NULL)
  subject <- cops_render_template(tpl$subject, data)
  text <- cops_render_template(tpl$body_text, data)
  html <- if (nzchar(cops_or_dash(tpl$body_html, ""))) {
    cops_render_template(tpl$body_html, data)
  } else {
    cops_uwarn_text_to_html(text)
  }
  sev <- toupper(cops_or_dash(data$notice_severity, tpl$severity))
  list(template_id = template_id,
       version = as.integer(tpl$version),
       subject = gsub("[\r\n]", " ", subject),
       text = text,
       html = cops_email_html_wrap(
         html,
         title = paste0("[COPS][", sev, "] ",
                        cops_or_dash(tpl$name, template_id)),
         preheader = gsub("[\r\n]", " ", subject)))
}
