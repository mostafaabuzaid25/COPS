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

# --- access_approved: SSO (CAS) vs local-auth variants -----------------------
# SSO configured -> login instructions only, NO certificate section and no
# attachment fields; local mode -> CA certificate section is rendered.
sso_steps <- c(
  "Open the COPS dashboard and choose \"Sign In with CWRU CAS\" — your CWRU network ID is your COPS identity.",
  "COPS never issues a separate password.")
r <- cops_notification_render("access_approved", list(
  username = "u1", sso = TRUE, next_steps = sso_steps,
  login_instructions = paste(sso_steps, collapse = "\n"),
  ca_filename = "SHOULD-NOT-RENDER.pem",
  ca_fingerprint = "AA:BB:CC", ca_expires = "2035-01-01"), html = TRUE)
expect(grepl("Sign In with CWRU CAS", r$text, fixed = TRUE) &&
       grepl("Sign In with CWRU CAS", r$html, fixed = TRUE),
       "sso: CAS login instructions missing from approval mail")
expect(!grepl("Server certificate|fingerprint|SHOULD-NOT-RENDER",
              r$html),
       "sso: certificate section leaked into the approval mail")
expect(!grepl("SHOULD-NOT-RENDER|fingerprint", r$text),
       "sso: certificate details leaked into the text body")

local_steps <- c(
  "Open the COPS dashboard and sign in with your COPS account.",
  "The server CA certificate is attached — verify the fingerprint above before installing it.")
r <- cops_notification_render("access_approved", list(
  username = "u1", next_steps = local_steps,
  login_instructions = paste(local_steps, collapse = "\n"),
  ca_filename = "cops-root-ca.pem", ca_fingerprint = "AA:BB:CC",
  ca_expires = "2035-01-01"), html = TRUE)
local_html <- gsub("&#8203;", "", r$html, fixed = TRUE)
expect(grepl("Server certificate", local_html, fixed = TRUE) &&
       grepl("cops-root-ca.pem", local_html, fixed = TRUE),
       "local: certificate section missing from approval mail")
expect(grepl("sign in with your COPS account", r$text, fixed = TRUE),
       "local: login instructions missing from text body")
expect(!grepl("Sign In with CWRU CAS", r$text, fixed = TRUE),
       "local: CAS instructions leaked into a non-SSO approval mail")
cat("access_approved sso/local variants: OK\n")

# --- Dashboard link: https + canonical public URL -----------------------------
r <- cops_notification_render("critical_alert", samples$critical_alert, html = TRUE)
expect(grepl(cops_public_url(), r$html, fixed = TRUE),
       "dashboard link is not cops_public_url()")
expect(!grepl("href=\"http://", r$html, fixed = TRUE),
       "insecure http:// link rendered")
cat("https dashboard link: OK\n")

# --- cops_public_url precedence ----------------------------------------------
# Bare values gain https://; a full URL passes through; a bare-IP fnd falls
# back to the CAS-registered service_url; an explicit public_url wins.
site_backup <- cops_site()
pub <- site_backup; pub$public_url <- "https://ops.example.edu"
COPS_SITE <- pub
expect(identical(cops_public_url(), "https://ops.example.edu"),
       "public_url override not honored")
pub$public_url <- ""
pub$fnd <- "cops.example.edu"
COPS_SITE <- pub
expect(identical(cops_public_url(), "https://cops.example.edu"),
       "fnd hostname not normalized")
pub$fnd <- "https://www.ops.example.edu/app/"
COPS_SITE <- pub
expect(identical(cops_public_url(), "https://www.ops.example.edu/app"),
       "fnd URL not passed through")
pub$fnd <- "192.0.2.10"
COPS_SITE <- pub
svc <- tryCatch(
  trimws(as.character(cops_auth_cfg("cas", "service_url") %||% "")[1L]),
  error = function(e) "")
expect(identical(cops_public_url(),
                 if (nzchar(svc)) sub("/+$", "", svc) else "https://192.0.2.10"),
       "bare-IP fnd did not fall back to the CAS service_url")
COPS_SITE <- site_backup
cat("cops_public_url precedence: OK\n")

# --- Digest tables render severity as tone badges -----------------------------
ev <- data.frame(
  event_id = "EV-B1", event_type = "SEL", category = "HARDWARE",
  severity = "CRITICAL", status = "OPEN", hostname = "comp221",
  summary = "PSU fault", current_value = "DOWN",
  first_seen = format(Sys.time() - 600, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
  resolved_at = NA_character_, stringsAsFactors = FALSE)
r <- cops_email_render(cops_email_build_digest(
  ev, "critical_alerts", Sys.time() - 3600, Sys.time()))
expect(grepl('data-label="Severity"[^>]*>[^<]*<span[^>]*>[^<]*<span[^>]*badge|data-label="Severity"', r$html),
       "severity column missing")
expect(grepl("CRITICAL", r$html, fixed = TRUE) &&
       grepl("border-radius:999px", r$html, fixed = TRUE),
       "digest severity cell is not a tone badge")
expect(grepl("font-family:Consolas", r$html, fixed = TRUE),
       "node cell lost the mono identity")
cat("digest badge cells: OK\n")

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
  'data-label="Time \\(UTC\\)"[^>]*>[^<]*(<span[^>]*>[^<]*</span>)*\\s*<span class="cops-cell-value">[^<]+', r$html))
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

# --- Mono sections render their body exactly once ---------------------------
sel <- cops_notification_render("sel_alert", samples$sel_alert, html = TRUE)
expect(startsWith(sel$subject, "[COPS][HIGH][HARDWARE]"),
       "SEL immediate email must use the hardware alert subject scope")
expect(identical(cops_notify_feed_label("sel_alert"), "Hardware Alert · SEL") &&
       identical(cops_notify_feed_label("sel_alerts"), "Hardware Alerts · SEL (legacy)"),
       "SEL template and legacy delivery labels must identify hardware alerts")
# Real normalized events keep their evidence in metadata. Both live lists and
# JSON from persisted rows must render the same evidence as legacy top-level
# template callers, including the source event timestamp.
sel_event <- samples$sel_alert
sel_evidence <- list(
  sel_raw = "DIMM_B2 | Correctable ECC <asserted> & test",
  sel_explanation = "Correctable memory error on DIMM_B2.",
  bmc_ip = "192.0.2.22", event_timestamp = "2026-10-21T13:04:00Z")
sel_event[c("sel_raw", "sel_explanation", "bmc_ip", "event_timestamp")] <- NULL
sel_event$summary <- "New system event log entry"
for (metadata in list(sel_evidence, jsonlite::toJSON(sel_evidence, auto_unbox = TRUE))) {
  sel_event$metadata <- metadata
  evidence_mail <- cops_notification_render("sel_alert", sel_event, html = TRUE)
  expect(grepl(sel_evidence$sel_raw, evidence_mail$text, fixed = TRUE) &&
         grepl(cops_escape_html(sel_evidence$sel_raw), evidence_mail$html, fixed = TRUE) &&
         grepl(sel_evidence$sel_explanation, evidence_mail$text, fixed = TRUE) &&
         grepl(sel_evidence$bmc_ip, evidence_mail$text, fixed = TRUE),
         "SEL metadata evidence was lost or escaped incorrectly in hardware email")
  evidence_message <- cops_email_build_sel_alert(sel_event)
  expect(identical(evidence_message$meta[["Event timestamp"]],
                   cops_email_time(sel_evidence$event_timestamp)),
         "SEL email must preserve the BMC event timestamp from metadata")
}
sel_event$sel_raw <- "Legacy top-level SEL evidence"
expect(identical(cops_email_build_sel_alert(sel_event)$sections[[1]]$body,
                 sel_event$sel_raw),
       "Legacy top-level SEL fields must remain supported")
raw_line <- "SEL raw"  # section title from the builder
expect(length(gregexpr("sel_entry", sel$html, fixed = TRUE)[[1]]) <= 1L ||
       !grepl("<p class=\"email-p\"[^>]*>.*sel", sel$html),
       "mono body leaked into a paragraph duplicate")
# Direct section render: mono body must appear only inside <pre>.
sec_html <- cops_email_section_html(
  cops_email_section("Raw", body = "line A\nline B", mono = TRUE), NULL)
expect(!grepl("<p class=\"email-p\"", sec_html, fixed = TRUE),
       "mono body also rendered as a paragraph")
expect(length(gregexpr("line A\nline B", sec_html, fixed = TRUE)[[1]]) == 1L,
       "mono body rendered more than once")

# --- Event tables render identical evidence in HTML and plain text ----------
msg <- cops_email_message("t", "T", "warning", "s",
  sections = list(cops_email_section("Notable events",
    events = data.frame(severity = c("CRITICAL", "WARNING"),
                        node = c("comp1", "comp2"),
                        event = c("psu fault", "high load"),
                        stringsAsFactors = FALSE))))
r <- cops_email_render(msg)
expect(grepl("comp1", r$html) && grepl("psu fault", r$html) &&
       grepl("CRITICAL</span>", r$html), "events missing from HTML")
expect(grepl("comp1", r$text) && grepl("psu fault", r$text) &&
       grepl("CRITICAL", r$text) && grepl("WARNING", r$text),
       "events missing from plain text or severity words lost")
expect(grepl("Severity", r$text) && grepl("Node", r$text) &&
       grepl("Event", r$text), "text events table lacks its header row")

# --- Missing values normalize; real 0/FALSE survive --------------------------
msg <- cops_email_message("t", "T", "info", "s",
  sections = list(cops_email_section("T", table = data.frame(
    Node = c("a", "b", "c"),
    Value = c(NA, 0, NaN), stringsAsFactors = FALSE))))
r <- cops_email_render(msg)
expect(!grepl(">NA<|>NaN<|>NULL<", r$html), "placeholder leaked into HTML table")
expect(grepl(">—<|—</span>", r$html), "em-dash fallback missing in HTML table")
expect(grepl(">0<|>0</span>", r$html), "real zero lost in HTML table")
expect(!grepl("\\bNA\\b|\\bNaN\\b", r$text), "placeholder leaked into text table")
msg2 <- cops_email_message("t", "T", "info", "s",
  sections = list(cops_email_section("T", table = data.frame(
    Flag = c(FALSE, TRUE), stringsAsFactors = FALSE))))
r2 <- cops_email_render(msg2)
expect(grepl("FALSE", r2$text, fixed = TRUE), "FALSE value lost in text table")

# --- Column widths total exactly 100% ---------------------------------------
for (labs in list(c("Node","Event"), c("Time (UTC)","Node","Summary","Severity"),
                  c("a","b","c","d","e","f"))) {
  w <- cops_email_col_widths(labs)
  tot <- sum(as.numeric(sub("%", "", w)))
  expect(abs(tot - 100) < 0.05,
         sprintf("widths for %d cols total %.1f%%, not 100", length(labs), tot))
}
w <- cops_email_col_widths(c("Time (UTC)", "Node", "Summary", "Severity"))
expect(as.numeric(sub("%","",w[3])) > as.numeric(sub("%","",w[4])),
       "long-description column should outrank severity width")

# --- Size-shrink keeps accurate omitted counts in HTML and text -------------
big <- data.frame(Node = sprintf("n%04d", 1:200),
                  Event = paste(rep("x", 900), collapse = "y"),
                  stringsAsFactors = FALSE)
msg <- cops_email_message("t", "T", "info", "s",
  sections = list(cops_email_section("Big", table = big)),
  link = cops_email_link("https://example.edu"))
r <- cops_email_render(msg)
expect(grepl("… and ", r$html, fixed = TRUE),
       "oversized table lost its omitted-row note in HTML")
expect(grepl("… and ", r$text, fixed = TRUE),
       "oversized table lost its omitted-row note in text")
n_html <- as.integer(sub(".*… and ([0-9]+) more.*", "\\1",
                         regmatches(r$html, regexpr("… and [0-9]+ more", r$html))))
n_text <- as.integer(sub(".*… and ([0-9]+) more.*", "\\1",
                         regmatches(r$text, regexpr("… and [0-9]+ more", r$text))))
# 200 rows → size-shrink banks 100, row-cap banks 60 → 160 total, both bodies.
expect(n_html == n_text && n_html == 160L,
       sprintf("omitted counts differ or wrong: html=%s text=%s (want 160)",
               n_html, n_text))

# --- Multiline content preserves hard breaks --------------------------------
msg <- cops_email_message("t", "T", "info", "line one\nline two",
  action = "step one\nstep two\nstep three")
r <- cops_email_render(msg)
expect(grepl("line one\n", r$text, fixed = TRUE) && grepl("line two", r$text, fixed = TRUE),
       "multiline summary collapsed in text")
expect(grepl("step one", r$text) && grepl("step two", r$text) &&
       grepl("step three", r$text), "multiline action collapsed in text")
expect(grepl("pre-wrap", r$html), "summary lost white-space:pre-wrap in HTML")

cat("notification template tests: OK\n")
