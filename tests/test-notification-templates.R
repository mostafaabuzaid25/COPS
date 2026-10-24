# tests/test-notification-templates.R — design-system renderer: contract,
# injection safety, tone markers, size caps, and preview artifacts.

suppressPackageStartupMessages({
  library(shiny)
  source("R/site.R")
  source("R/utils.R")
  source("R/notification_config.R")
  source("R/notification_time.R")
  source("R/notification_templates.R")
  source("R/zzz_brand_email.R")
  source("R/notification_email.R")
})

fail <- function(message) stop(message, call. = FALSE)
expect <- function(cond, msg) if (!isTRUE(cond)) fail(msg)

preview_dir <- file.path("tests", "results", "email-previews")
dir.create(preview_dir, recursive = TRUE, showWarnings = FALSE)

samples <- cops_notify_template_samples()
expect(length(samples) > 0, "template samples missing")

# --- Every registered template renders through the structured pipeline ------
for (name in names(COPS_NOTIFICATION_TEMPLATES)) {
  builder <- get(paste0("cops_email_build_", name), mode = "function")
  msg <- builder(samples[[name]] %||% list())
  for (w in c(680L, 960L)) {
    r <- cops_email_render(msg, max_width = w)
    expect(nzchar(r$subject %||% ""), sprintf("%s: empty subject", name))
    expect(nzchar(r$html %||% ""), sprintf("%s: empty html", name))
    expect(nzchar(r$text %||% ""), sprintf("%s: empty text", name))
    expect(grepl("Case Western Reserve University", r$html, fixed = TRUE),
           sprintf("%s: brand wrapper missing", name))
    expect(grepl("cops-table|email-section|email-p", r$html),
           sprintf("%s: design-system markup missing", name))
    expect(!grepl("&amp;|&lt;|&gt;|&quot;", r$text),
           sprintf("%s: HTML entities leaked into text body", name))
    expect(!grepl("[\r\n]", r$subject),
           sprintf("%s: CR/LF survived subject sanitization", name))
  }
  r <- cops_email_render(msg, max_width = 680L)
  tone <- COPS_EMAIL_TONES[[msg$tone]]
  expect(grepl(tone$label, r$html, fixed = TRUE),
         sprintf("%s: tone label %s missing from HTML", name, tone$label))
  # Preview artifacts for human review.
  writeLines(r$html, file.path(preview_dir, paste0(name, ".html")),
             useBytes = TRUE)
  writeLines(r$text, file.path(preview_dir, paste0(name, ".txt")),
             useBytes = TRUE)
}
cat("all templates render at 680/960: OK\n")

# --- Injection: <script> in hostile fields never reaches raw HTML -----------
hostile_scalar <- '<script>alert(1)</script>\r\nBcc: x@y {{"'
for (name in names(COPS_NOTIFICATION_TEMPLATES)) {
  data <- samples[[name]] %||% list()
  for (k in setdiff(names(data), "metadata")) data[[k]] <- hostile_scalar
  r <- cops_notification_render(name, data, html = TRUE)
  expect(!grepl("<script>", r$html %||% "", fixed = TRUE),
         sprintf("%s: raw <script> survived HTML escaping", name))
  expect(!grepl("[\r\n]", r$subject),
         sprintf("%s: CR/LF survived subject sanitization", name))
}
cat("hostile-value injection: OK\n")

# Targeted: <script> in hostname, reason, script output, rule name.
hslurm <- samples$slurm_alert
hslurm$hostname <- 'n<script>alert(1)</script>1'
hslurm$details <- 'DRAIN<script>alert(1)</script>'
r <- cops_notification_render("slurm_alert", hslurm, html = TRUE)
expect(!grepl("<script>", r$html, fixed = TRUE) &&
       grepl("script", r$html, fixed = TRUE),
       "slurm_alert: hostile hostname/reason not escaped")
r <- cops_email_render(cops_email_build_custom_rule(
  list(name = 'r<script>alert(1)</script>', scope = "all"),
  list(status = "OK", output_type = "text", stdout = "<script>alert(1)</script>",
       output_text = "<script>alert(1)</script>",
       started_at = "2026-10-21T10:00:00Z", finished_at = "2026-10-21T10:01:00Z",
       success_count = 1L, failed_count = 0L), "node1"))
expect(!grepl("<script>", r$html, fixed = TRUE),
       "custom_rule: hostile script output / rule name not escaped")
expect(grepl("<script>alert(1)</script>", r$text, fixed = TRUE),
       "custom_rule: text body lost raw characters")
expect(!grepl("&amp;|&lt;", r$text), "custom_rule: text body is escaped")
cat("targeted injection (hostname/reason/script output/rule name): OK\n")

# --- SECURITY tone is readable without color --------------------------------
r <- cops_notification_render("audit_alert", samples$audit_alert, html = TRUE)
expect(grepl("[SECURITY]", r$html, fixed = TRUE),
       "security tone: [SECURITY] badge text missing")
expect(grepl("double", r$html, fixed = TRUE),
       "security tone: double-rule pattern marker missing")
expect(grepl("[SECURITY]", r$text, fixed = TRUE),
       "security tone: label missing from text body")
cat("security tone markers: OK\n")

# --- Subject / preheader never carry secrets --------------------------------
pw_msg <- cops_email_build_temporary_password(list(
  username = "u1", temporary_password = "SECRET-TOKEN-123",
  expires_minutes = "30"))
r <- cops_email_render(pw_msg)
expect(!grepl("SECRET-TOKEN-123", r$subject, fixed = TRUE),
       "password leaked into subject")
expect(!grepl("SECRET-TOKEN-123", cops_or_dash(pw_msg$preheader, ""), fixed = TRUE),
       "password leaked into preheader")
expect(grepl("SECRET-TOKEN-123", r$text, fixed = TRUE),
       "temporary password missing from body (its purpose)")
expect(!grepl("fingerprint", tolower(r$subject)) &&
       !grepl("token", tolower(r$subject)),
       "sensitive identifier in subject")
cat("secret-free subjects/preheaders: OK\n")

# --- Dashboard link: https + configured host --------------------------------
r <- cops_notification_render("critical_alert", samples$critical_alert, html = TRUE)
host <- as.character(cops_site()$fnd)[1L]
expect(grepl(paste0("https://", host), r$html, fixed = TRUE),
       "dashboard link host is not cops_site()$fnd")
expect(!grepl("href=\"http://", r$html, fixed = TRUE),
       "insecure http:// link rendered")
cat("https dashboard link: OK\n")

# --- Feed digest: 8 PLANNED LOGGED slurm activity rows -----------------------
old_tz <- COPS_NOTIFICATION_CFG$display_timezone
COPS_NOTIFICATION_CFG$display_timezone <- "UTC"
digest_now <- as.POSIXct("2026-10-21 15:00:00", tz = "UTC")
ev <- data.frame(
  event_id = paste0("EV", 1:8), event_type = "SLURM_NODE_ACTIVITY",
  category = "SLURM", severity = "INFO", status = "LOGGED",
  hostname = paste0("comp", 100 + 1:8),
  summary = paste0("comp", 100 + 1:8, " planned MIXED+PLANNED"),
  current_value = "MIXED+PLANNED",
  first_seen = format(digest_now - 3600, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
  resolved_at = NA_character_, stringsAsFactors = FALSE)
r <- cops_email_render(cops_email_build_digest(
  ev, "slurm_activity", digest_now - 7200, digest_now))
expect(grepl("^\\[COPS\\]\\[INFO\\]\\[SLURM\\] 8 scheduler events \\| [A-Z][a-z]{2} \\d{1,2}$",
             r$subject),
       sprintf("digest subject mismatch: %s", r$subject))
rows_n <- length(gregexpr("data-label=\"Time (", r$html, fixed = TRUE)[[1]])
expect(rows_n == 8L, sprintf("digest table has %d rows, expected 8", rows_n))
# Same-day window: cells are bare clock times ("2:00 PM"), zone lives in the
# column header and the date lives in the eyebrow.
time_cells <- regmatches(r$html, gregexpr(
  'data-label="Time \\(UTC\\)"[^>]*>\\s*<span class="cops-cell-value">[^<]+', r$html))
expect(length(time_cells[[1]]) == 8L,
       sprintf("digest table has %d time cells, expected 8", length(time_cells[[1]])))
cell_vals <- gsub("&#8203;", "", sub(".*cops-cell-value\">", "", time_cells[[1]]),
                  fixed = TRUE)
expect(all(grepl("^\\d{1,2}:\\d{2} [AP]M$", cell_vals)),
       sprintf("digest time cells are not bare clock times: %s",
               paste(head(cell_vals), collapse = ", ")))
for (h in paste0("comp", 101:108)) {
  expect(length(gregexpr(h, r$html, fixed = TRUE)[[1]]) == 1L,
         sprintf("%s appears more than once in the digest mail", h))
}
expect(!grepl("WARNING", r$html, fixed = TRUE),
       "all-INFO digest contains a WARNING label")
expect(!grepl("[0-9]{2}:[0-9]{2}:[0-9]{2}Z", r$subject),
       "raw timestamp in digest subject")
writeLines(r$html, file.path(preview_dir, "feed_slurm_activity.html"), useBytes = TRUE)
writeLines(r$text, file.path(preview_dir, "feed_slurm_activity.txt"), useBytes = TRUE)
COPS_NOTIFICATION_CFG$display_timezone <- old_tz
cat("slurm activity digest: OK\n")

# --- Size cap: a 500-row digest stays under 200 KB ---------------------------
big <- data.frame(
  event_id = paste0("E", 1:500), event_type = "SLURM_NODE_ACTIVITY",
  category = "SLURM", severity = "INFO", status = "LOGGED",
  hostname = paste0("comp", 1:500), summary = "x",
  current_value = "MIXED+PLANNED",
  first_seen = "2026-10-21T10:00:00Z", resolved_at = NA_character_,
  stringsAsFactors = FALSE)
r <- cops_email_render(cops_email_build_digest(
  big, "slurm_activity", Sys.time() - 7200, Sys.time()))
expect(nchar(r$html, type = "bytes") < 200 * 1024,
       "500-row digest exceeds the 200 KB HTML cap")
expect(grepl("more —", r$html, fixed = TRUE) || grepl("and .* more", r$html),
       "digest truncation note missing")
cat("size cap: OK\n")

# --- Template registry shape -------------------------------------------------
for (name in names(COPS_NOTIFICATION_TEMPLATES)) {
  if (identical(name, "temporary_password")) next
  tmpl <- COPS_NOTIFICATION_TEMPLATES[[name]]
  body_vars <- regmatches(
    paste(c(tmpl$subject, tmpl$text, tmpl$html), collapse = " "),
    gregexpr("\\{\\{[^}]*\\}\\}",
      paste(c(tmpl$subject, tmpl$text, tmpl$html), collapse = " ")))[[1]]
  expect(!any(grepl("password", body_vars, ignore.case = TRUE)),
         sprintf("%s: references a password variable", name))
}
wl <- COPS_NOTIFICATION_TEMPLATES$workload_policy_alert
wl_all <- paste(c(wl$subject, wl$text, wl$html), collapse = " ")
for (bad in c("argv", "cmdline", "environment", "env_json", "environ")) {
  expect(!grepl(bad, wl_all, ignore.case = TRUE),
         sprintf("workload template references %s", bad))
}

# --- Daily digest: notable events render as a color-coded severity table ----
r <- cops_notification_render("daily_digest", samples$daily_digest, html = TRUE)
expect(grepl("cops-table", r$html, fixed = TRUE),
       "daily digest: notable events table missing")
expect(grepl(">CRITICAL</span>", r$html, fixed = TRUE) &&
       grepl(">WARNING</span>", r$html, fixed = TRUE),
       "daily digest: severity badges missing")
expect(grepl("#b91c1c", r$html, fixed = TRUE),
       "daily digest: critical severity colour missing")
expect(grepl("- [CRITICAL] comp118", r$text, fixed = TRUE),
       "daily digest: text fallback lost the notable events list")

cat("notification template tests: OK\n")
