# tests/preview-emails.R — offline preview battery for every mail producer.
# Renders HTML + plain text into tests/results/email-previews/ without
# touching sendmail, the outbox, or any live state.  Run:
#   Rscript --vanilla tests/preview-emails.R

suppressPackageStartupMessages(library(shiny))
source("R/site.R")
source("R/utils.R")
source("R/notification_config.R")
source("R/notification_time.R")
source("R/notification_templates.R")
source("R/zzz_brand_email.R")
source("R/notification_email.R")
source("R/user_warning_templates.R")

out_dir <- file.path("tests", "results", "email-previews")
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

emit <- function(name, rendered) {
  writeLines(rendered$html %||% "", file.path(out_dir, paste0(name, ".html")),
             useBytes = TRUE)
  writeLines(rendered$text %||% "", file.path(out_dir, paste0(name, ".txt")),
             useBytes = TRUE)
  invisible(name)
}

# --- Every registered template ------------------------------------------------
samples <- cops_notify_template_samples()
for (name in names(COPS_NOTIFICATION_TEMPLATES)) {
  emit(name, cops_notification_render(name, samples[[name]] %||% list(),
                                      html = TRUE))
}

# --- Feed digest (producer: cops_email_build_digest) ----------------------------
mk_events <- function(n, sev = "INFO") data.frame(
  severity = rep(sev, n), hostname = sprintf("comp%03d", seq_len(n)),
  current_value = rep("IDLE", n),
  summary = sprintf("synthetic %s event %d", sev, seq_len(n)),
  first_seen = rep("2026-10-24 08:00:00", n),
  resolved_at = rep(NA_character_, n), stringsAsFactors = FALSE)
emit("feed_digest_slurm",
     cops_email_render(cops_email_build_digest(
       mk_events(6, "HIGH"), "slurm_alerts", Sys.time() - 3600, Sys.time())))

# --- Rule engine producers ----------------------------------------------------
rule <- list(name = "CPU temperature guard", severity = "HIGH",
             condition_type = "metric_threshold", metric = "cpu_temp_c",
             operator = ">", threshold = "85", scope_type = "cluster",
             scope_value = "Pioneer", description = "CPU thermal limit")
rows <- data.frame(Hostname = c("comp101", "comp102"),
                   Value = c("91", "88"), Threshold = c("85", "85"),
                   Cluster = c("Pioneer", "Pioneer"), Rack = c("KH12", "KH12"),
                   State = c("TRIGGERED", "TRIGGERED"), stringsAsFactors = FALSE)
emit("rule_alert",
     cops_email_render(cops_email_build_rule_alert(
       rule, "[COPS][HIGH] CPU temperature guard", "2 nodes over threshold",
       rows = rows, hostname = "comp101", unit = "C")))
emit("rule_recovery",
     cops_email_render(cops_email_build_rule_recovery(
       rule, "[COPS][RECOVERED] CPU temperature guard", "nodes recovered",
       rows = NULL, hostname = "comp101", unit = "C")))
emit("rule_batch",
     cops_email_render(cops_email_build_rule_batch(
       rows, rule, "08:00", "09:00")))

# --- Custom rule (mono output + csv table paths) ------------------------------
emit("custom_rule_text",
     cops_email_render(cops_email_build_custom_rule(
       rule, list(status = "OK", output_text = "all nodes healthy\n0 anomalies",
                  started_at = "2026-10-24 08:00:00", finished_at = "2026-10-24 08:00:30",
                  success_count = 12L, failed_count = 0L, run_id = "RUN-1"),
       node_list = sprintf("comp%03d", 1:3))))
emit("custom_rule_csv",
     cops_email_render(cops_email_build_custom_rule(
       rule, list(status = "OK", output_type = "csv",
                  data = data.frame(Hostname = "comp101", Cores = 40,
                                    Used = 17, stringsAsFactors = FALSE),
                  started_at = "2026-10-24 08:00:00", finished_at = "2026-10-24 08:00:30",
                  success_count = 1L, failed_count = 0L, run_id = "RUN-2"))))

# --- User warnings (own converter + shared brand wrapper) ---------------------
warn_body <- paste(
  "Hello {{display_name}},", "",
  "RCCI is notifying you of a confirmed HPC usage policy violation.", "",
  "Incident details",
  "- Cluster: {{cluster}}", "- Node: {{hostname}}",
  "- User groups: {{user_groups}}",
  "- Detected workload: {{workload}}", "- Severity: {{severity}}", "",
  "Recommended action", "{{recommended_action}}", "",
  "Regards,", "RCCI Research Computing Operations", sep = "\n")
warn_data <- list(
  display_name = "Mostafa Abouzaid", cluster = "Pioneer", hostname = "hpc5",
  user_groups = "hpcstaff, rcci-interns", severity = "HIGH",
  workload = "Ollama inference server",
  recommended_action = paste(
    "Move computational work off the login node — run it on a compute node via Slurm:",
    "", "```", "srun --pty --time=01:00:00 bash     # interactive session",
    "sbatch <your-job-script>          # batch job", "```", "",
    "Partitions on this cluster — GPU/AI: aisc, cgpu | general compute: batch, amd.",
    sep = "\n"))
warn_text <- cops_render_template(warn_body, warn_data)
emit("user_warning",
     list(html = cops_email_html_wrap(cops_uwarn_text_to_html(warn_text),
            title = "[COPS][HIGH] Login AI Workload",
            preheader = "RCCI policy notice"),
          text = warn_text))

# Orientation — the real catalog body rendered with account-level (no
# incident) data; proves the template never references incident vars.
orient_data <- list(
  display_name = "Mostafa Abouzaid", username = "mxa1026",
  user_groups = "hpcstaff, rcci-interns",
  slurm_accounts = "hpcstaff",
  credit_after = 92L, credit_max = 100L, reputation_category = "Good",
  user_incidents_url = "https://cops.example.edu/#workloads/users/usr_1")
orient_text <- cops_render_template(
  COPS_USER_WARNING_DEFAULTS$user_orientation$body_text, orient_data)
emit("user_orientation",
     list(html = cops_email_html_wrap(
            cops_uwarn_text_to_html(orient_text),
            title = "[COPS][INFO] Account Orientation — Usage Policy & Credit",
            preheader = "RCCI account orientation"),
          text = orient_text))

# --- Test-email producer (cops_notify_send_test, bypasses template registry) --
emit("test_email",
     cops_email_render(cops_email_build_test_email(
       list(recipient = "operator@example.edu"))))

# --- Edge cases ---------------------------------------------------------------
emit("edge_empty_events",
     cops_email_render(cops_email_build_daily_digest(list(
       date = "2026-10-24", generated_at = "2026-10-24 08:00:00",
       nodes_total = "5", nodes_healthy = "5", nodes_down = "0",
       new_critical = "0", new_high = "0", new_warning = "0",
       alerts_resolved = "0",
       notable_events = data.frame(severity = character(0), node = character(0),
                                   event = character(0), stringsAsFactors = FALSE),
       daily_summary = "No open incidents."))))
emit("edge_missing_values",
     cops_email_render(cops_email_message("edge", "Missing-value check", "info",
       "NA / NaN / NULL / empty cells must render as one em dash; 0 and FALSE stay real.",
       sections = list(cops_email_section("Missing values", table = data.frame(
         Node = c("comp1", "comp2", "comp3", "comp4"),
         Value = c(NA, NaN, 0, "yes"),
         Flag = c(FALSE, TRUE, NA, FALSE), stringsAsFactors = FALSE))))))
emit("edge_long_values",
     cops_email_render(cops_email_message("edge", "Long-value check", "warning",
       "Unbroken tokens must stay inside their cells.",
       sections = list(cops_email_section("Long", table = data.frame(
         Node = "comp-very-long-hostname-with-extra-labels-0123456789",
         Event = paste0("very/long/path_", paste(rep("segment", 30), collapse = "_")),
         stringsAsFactors = FALSE))))))
emit("edge_multiline",
     cops_email_render(cops_email_message("edge", "Multiline check", "info",
       "line one\nline two\nline three",
       action = "first do A\nsecond do B\nthird do C",
       sections = list(cops_email_section("Diagnostics",
         body = "row one\nrow two\nrow three")))))
big <- data.frame(Node = sprintf("n%04d", 1:200),
                  Event = paste(rep("payload", 130), collapse = "-"),
                  stringsAsFactors = FALSE)
emit("edge_oversized_table",
     cops_email_render(cops_email_message("edge", "Oversized table", "info", "s",
       sections = list(cops_email_section("Big", table = big)),
       link = cops_email_link("https://cops.example.edu"))))

cat(sprintf("wrote %d preview pairs to %s\n",
            length(list.files(out_dir, pattern = "[.]html$")), out_dir))
