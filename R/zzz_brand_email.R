# R/zzz_brand_email.R — institutional email wrapper (sourced last among R/)
#
# The design-system renderer lives in R/notification_email.R; every mail
# body is a cops_email_message rendered through cops_email_render().  This
# file only wraps rendered content in the branded shell — there is no
# per-template fragment loader anymore.

# Wrap the message content in the branded shell.  The template contains
# {{preheader}}, {{title}}, {{max_width}}, {{cops_url}} and {{body}}
# placeholders; {{body}} must be substituted LAST since it may itself
# contain sequences that look like tokens.
cops_email_html_wrap <- function(content, max_width = 680L, preheader = "",
                                 title = "COPS notification") {
  wrapper_path <- file.path("www", "brand", "email", "cops-email-wrapper.html")
  html <- tryCatch({
    if (file.exists(wrapper_path)) readLines(wrapper_path, warn = FALSE, encoding = "UTF-8") else NULL
  }, error = function(e) NULL)
  if (is.null(html) || !length(html)) {
    # Minimal inline fallback only when the brand asset is absent.
    return(paste0("<!doctype html><html><head><meta charset=\"utf-8\"><title>",
      cops_escape_html(title), "</title></head>",
      "<body style=\"margin:0;background:#edf2f7;font-family:Arial,Helvetica,sans-serif\">",
      "<div style=\"max-width:", as.integer(max_width), "px;margin:24px auto;background:#fff;border:1px solid #dbe3ee;padding:20px\">",
      content, "</div></body></html>"))
  }
  html <- paste(html, collapse = "\n")
  if (exists("cops_site", mode = "function")) {
    cops_url <- tryCatch({
      fnd <- as.character(cops_site()$fnd)[1L]
      if (nzchar(fnd)) paste0("https://", fnd) else ""
    }, error = function(e) "")
  } else {
    cops_url <- ""
  }
  html <- gsub("{{preheader}}", cops_escape_html(cops_or_dash(preheader, "")),
               html, fixed = TRUE)
  html <- gsub("{{title}}", cops_escape_html(cops_or_dash(title, "COPS notification")),
               html, fixed = TRUE)
  html <- gsub("{{max_width}}", as.character(as.integer(max_width)), html, fixed = TRUE)
  html <- gsub("{{cops_url}}", cops_or_dash(cops_url, ""), html, fixed = TRUE)
  gsub("{{body}}", content, html, fixed = TRUE)
}
