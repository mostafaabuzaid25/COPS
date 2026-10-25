#!/usr/bin/env Rscript

# Display-label registry tests — curated mappings, fallback humanizer,
# acronym preservation, no-underscore invariant, input immutability.

`%||%` <- function(x, y) if (is.null(x)) y else x
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

repo <- getwd()
source(file.path(repo, "R", "display_labels.R"))

# --- curated mappings ----------------------------------------------------
expect(identical(cops_display_label("target_user"), "Target user"),
       "target_user maps to 'Target user'")
expect(identical(cops_display_label("source_ip"), "Source IP"),
       "source_ip maps to 'Source IP'")
expect(identical(cops_display_label("session_id"), "Session ID"),
       "session_id maps to 'Session ID'")
expect(identical(cops_display_label("updated_at"), "Updated"),
       "updated_at maps to 'Updated'")
expect(identical(cops_display_label("updated_by"), "Updated by"),
       "updated_by maps to 'Updated by'")
expect(identical(cops_display_label("local_sendmail"), "Local Sendmail"),
       "local_sendmail maps to 'Local Sendmail'")
expect(identical(cops_display_label("settings_file"), "Settings file"),
       "settings_file maps to 'Settings file'")
expect(identical(cops_display_label("filesystem_used_pct"),
                 "Filesystem utilization"),
       "filesystem_used_pct maps to 'Filesystem utilization'")

# --- profile ids ----------------------------------------------------------
expect(identical(cops_display_label("rack_pdu"), "Rack PDU"),
       "rack_pdu maps to 'Rack PDU'")
expect(identical(cops_display_label("cluster-head"), "Cluster head"),
       "cluster-head maps to 'Cluster head'")

# --- notification feeds ---------------------------------------------------
expect(identical(cops_display_label("critical_alerts"), "Critical alerts"),
       "critical_alerts maps to 'Critical alerts'")
expect(identical(cops_display_label("daily_digest"), "Daily digest"),
       "daily_digest maps to 'Daily digest'")

# --- workload policy ids ----------------------------------------------------
expect(identical(cops_display_label("login_cpu"), "Login node CPU usage"),
       "login_cpu maps to 'Login node CPU usage'")
expect(identical(cops_display_label("login_ai_workload"),
                 "Login node AI workload"),
       "login_ai_workload maps to 'Login node AI workload'")
# policy ids/types stay verbatim backend values — labels never mutate them
expect(identical(cops_display_label("cpu"), "CPU"),
       "policy type 'cpu' humanizes to 'CPU' unchanged")
expect(identical(cops_display_label("high"), "High"),
       "severity 'high' maps to 'High'")

# --- fallback humanizer ----------------------------------------------------
expect(identical(cops_display_label("some_backend_field"),
                 "Some backend field"),
       "fallback humanizes snake_case")
expect(identical(cops_display_label("kebab-case-key"), "Kebab case key"),
       "fallback humanizes kebab-case")

# --- acronym preservation ---------------------------------------------------
expect(identical(cops_display_label("bmc_ip_addr"), "BMC IP addr"),
       "fallback preserves BMC/IP acronyms")
expect(identical(cops_display_label("api_requests"), "API requests"),
       "fallback preserves API acronym")
expect(identical(cops_display_label("gpu_temp"), "GPU temp"),
       "fallback preserves GPU acronym")
expect(identical(cops_display_label("slurm_queue"), "Slurm queue"),
       "fallback renders Slurm correctly")
expect(identical(cops_display_label("pdu_rack"), "PDU rack"),
       "fallback preserves PDU acronym")

# --- no-underscore invariant -------------------------------------------------
keys <- c(names(COPS_DISPLAY_LABELS),
          "raw_audit_field", "some-key-here", "__weird__key__",
          "a_b_c_d_e", "trailing_", "_leading")
for (k in keys) {
  lab <- cops_display_label(k)
  expect(!grepl("_", lab, fixed = TRUE),
         sprintf("label for '%s' contains no underscore (got '%s')", k, lab))
  expect(!grepl("-", lab, fixed = TRUE) || k == "",
         sprintf("label for '%s' contains no hyphen (got '%s')", k, lab))
}

# --- edge cases ---------------------------------------------------------------
expect(identical(cops_display_label(""), ""), "empty key -> empty label")
expect(identical(cops_display_label(NULL), ""), "NULL -> empty label")
expect(identical(cops_display_label(character(0)), ""),
       "empty vector -> empty label")

# --- input immutability ---------------------------------------------------------
x <- "target_user"
lab <- cops_display_label(x)
expect(identical(x, "target_user"), "input key is not mutated")
expect(!identical(lab, x), "label differs from raw key")
vec <- c("actor", "action", "reason")
labs <- cops_display_labels(vec)
expect(identical(vec, c("actor", "action", "reason")),
       "vector input not mutated")
expect(identical(labs, c("Actor", "Action", "Reason")),
       "vectorized labels resolve")
expect(is.null(names(labs)), "vectorized labels carry no key names")

cat("display label tests: OK\n")
