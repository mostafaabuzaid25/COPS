# tests/test-notification-templates.R — injection safety + wrapper + var audit

suppressPackageStartupMessages({
  library(shiny)
  source("R/site.R")
  source("R/utils.R")
  source("R/notification_config.R")
  source("R/notification_templates.R")
  source("R/zzz_brand_email.R")
})

fail <- function(message) stop(message, call. = FALSE)
expect <- function(cond, msg) if (!isTRUE(cond)) fail(msg)

hostile_scalar <- '<script>alert(1)</script>\r\nBcc: x@y {{"'
hostile <- function(names) stats::setNames(
  lapply(names, function(...) hostile_scalar), names)

samples <- cops_notify_template_samples()
expect(length(samples) > 0, "template samples missing")

for (name in names(COPS_NOTIFICATION_TEMPLATES)) {
  # Render with hostile values in every field the template can consume.
  data <- samples[[name]] %||% list()
  keys <- unique(c(names(data), unlist(regmatches(
    c(COPS_NOTIFICATION_TEMPLATES[[name]]$subject %||% "",
      COPS_NOTIFICATION_TEMPLATES[[name]]$text %||% "",
      COPS_NOTIFICATION_TEMPLATES[[name]]$html %||% ""),
    gregexpr("\\{\\{([A-Za-z0-9_]+)\\}\\}",
      c(COPS_NOTIFICATION_TEMPLATES[[name]]$subject %||% "",
        COPS_NOTIFICATION_TEMPLATES[[name]]$text %||% "",
        COPS_NOTIFICATION_TEMPLATES[[name]]$html %||% ""))))))
  keys <- gsub("\\{\\{|\\}\\}", "", keys)
  keys <- keys[nzchar(keys)]
  data[keys] <- hostile(keys)
  r <- cops_notification_render(name, data, html = TRUE)

  expect(!grepl("<script>", r$html %||% "", fixed = TRUE),
         sprintf("%s: raw <script> survived HTML escaping", name))
  expect(!grepl("[\r\n]", r$subject),
         sprintf("%s: CR/LF survived subject sanitization", name))
  # A literal "Bcc:" token on a single line is harmless — only CR/LF can
  # split it into a real header, and that is asserted above.
  if (!is.null(r$html)) {
    expect(grepl("cops", tolower(r$html), fixed = TRUE),
           sprintf("%s: brand wrapper missing from rendered HTML", name))
  }
  expect(!is.null(r$subject) && is.character(r$subject),
         sprintf("%s: subject render failed", name))
}

# Realistic samples render cleanly end-to-end.
for (name in names(COPS_NOTIFICATION_TEMPLATES)) {
  r <- cops_notification_render(name, samples[[name]] %||% list(), html = TRUE)
  expect(!grepl("\\{\\{", r$subject),
         sprintf("%s: unbound var left in subject of realistic sample", name))
}

# Only temporary_password may carry password-related variable tokens.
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

# The workload template must never surface argv/environment fields.
wl <- COPS_NOTIFICATION_TEMPLATES$workload_policy_alert
wl_all <- paste(c(wl$subject, wl$text, wl$html), collapse = " ")
for (bad in c("argv", "cmdline", "environment", "env_json", "environ")) {
  expect(!grepl(bad, wl_all, ignore.case = TRUE),
         sprintf("workload template references %s", bad))
}

cat("notification template tests: OK\n")
