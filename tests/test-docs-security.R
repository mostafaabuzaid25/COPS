#!/usr/bin/env Rscript
# Documentation rendering security regressions. This test is intentionally
# offline and does not publish into the configured public directory.

suppressPackageStartupMessages({
  library(shiny)
  library(htmltools)
})

source("R/docs_ui.R")
source("R/docs_public.R")

fail <- function(message) {
  cat("documentation security tests: FAIL\n")
  cat(" - ", message, "\n", sep = "")
  quit(save = "no", status = 1L)
}
assert <- function(condition, message) if (!isTRUE(condition)) fail(message)

unsafe_urls <- c(
  "javascript:alert(1)", "java&#x73;cript:alert(1)",
  "jav%61script:alert(1)", "data:text/html,boom", "vbscript:boom",
  "file:///etc/passwd", "//evil.example/path", "%2f%2fevil.example/path",
  "java%0ascript:alert(1)", "https:\\evil.example"
)
assert(all(!vapply(unsafe_urls, cops_doc_safe_url, logical(1))),
       "executable, opaque, or obfuscated URLs must be rejected")

safe_urls <- c(
  "https://example.com/guide?a=1&b=2", "http://example.com/guide",
  "mailto:security@example.com", "/documentation-assets/data-flow.svg",
  "../network-topology.md#flow", "#section"
)
assert(all(vapply(safe_urls, cops_doc_safe_url, logical(1))),
       "documented safe anchor URL forms must remain available")
assert(!cops_doc_safe_url("mailto:security@example.com", image = TRUE),
       "image sources must not accept mailto URLs")

malicious <- paste(
  "# Security fixture", "",
  "<script>alert('raw block')</script>", "",
  "<img src=x onerror=alert('raw image')>", "",
  "<svg><a xlink:href=\"javascript:alert(1)\">bad</a></svg>", "",
  "inline <span onclick=\"alert(1)\">unsafe HTML</span>", "",
  "[script URL](javascript:alert(1))", "",
  "[encoded URL](java&#x73;cript:alert(1))", "",
  "[data URL](data:text/html,boom)", "",
  "[protocol relative](//evil.example/path)", "",
  "[safe HTTPS](https://example.com/guide?a=1&b=2)", "",
  "[safe local](../network-topology.md#flow)", "",
  "![unsafe image](data:image/svg+xml,boom)", "",
  "![safe image](/documentation-assets/data-flow.svg)", "",
  "| Left | Right |", "|:--|--:|", "| one | two |", "",
  "```html", "<b onclick=\"still code\">code sample</b>", "```",
  sep = "\n"
)
prepared <- cops_doc_prepare_markdown(malicious)
rendered <- cops_doc_render_markdown(prepared$markdown)

for (forbidden in c("<script", "<svg", "<img src=x onerror=", "<span onclick=",
                    "href=\"javascript:", "href=\"data:",
                    "src=\"data:", "href=\"//")) {
  assert(!grepl(forbidden, rendered, fixed = TRUE),
         paste("active unsafe markup survived:", forbidden))
}
for (required in c(
  '<span id="security-fixture" class="cops-doc-anchor" aria-hidden="true">',
  '<a href="https://example.com/guide?a=1&amp;b=2">',
  '<a href="../network-topology.md#flow">',
  '<img src="/documentation-assets/data-flow.svg" alt="safe image" />',
  '<th align="left">', '<th align="right">',
  '&lt;b onclick=&quot;still code&quot;&gt;code sample&lt;/b&gt;'
)) {
  assert(grepl(required, rendered, fixed = TRUE),
         paste("safe Markdown behavior was lost:", required))
}
assert(grepl("&lt;img src=x onerror=alert", rendered, fixed = TRUE),
       "raw HTML must be displayed as text instead of silently trusted")

unicode_rendered <- cops_doc_render_markdown(
  'Unicode é漢🙂 <img src=x onerror="alert(1)"> remains readable'
)
assert(grepl("Unicode é漢🙂", unicode_rendered, fixed = TRUE),
       "UTF-8 text must survive source-range sanitization")
assert(grepl("&lt;img", unicode_rendered, fixed = TRUE) &&
       !grepl("<img src=x", unicode_rendered, fixed = TRUE),
       "source positions must be applied as UTF-8 byte offsets")

direct <- cops_docs_sanitize_html(paste0(
  '<p onclick="alert(1)">text</p>',
  '<iframe src="https://evil.example"></iframe>',
  '<a href="vbscript:alert(1)">bad</a>',
  '<img src="https://example.com/x.png" alt="ok" onerror="alert(1)">'
))
for (forbidden in c("<iframe", "<p onclick=", "<img src=\"https://example.com/x.png\" alt=\"ok\" onerror=",
                    "href=\"vbscript:")) {
  assert(!grepl(forbidden, direct, fixed = TRUE),
         paste("direct HTML sanitizer retained:", forbidden))
}

fixture <- tempfile(fileext = ".md")
on.exit(if (file.exists(fixture)) unlink(fixture), add = TRUE)
writeLines(malicious, fixture, useBytes = TRUE)
article <- cops_docs_public_article(list(
  id = "security-fixture", title = "Security fixture", path = fixture,
  category = "Test", audience = "Test", summary = "", keywords = ""
))
assert(!grepl("<script", article, fixed = TRUE),
       "public article rendering must use the shared sanitizer")
assert(!grepl('href="javascript:', article, fixed = TRUE),
       "public article rendering retained an executable link")

troubleshooting <- cops_docs_find("troubleshooting")
troubleshooting_article <- cops_docs_public_article(troubleshooting)
# Raw HTML (including <details>) is escaped by design — the doc pipeline
# cannot emit executable markup.  The remaining invariant is that the
# article still renders real troubleshooting content.
assert(grepl("cops-doc-markdown", troubleshooting_article, fixed = TRUE) &&
       grepl("exporter", tolower(troubleshooting_article), fixed = TRUE),
       "troubleshooting article must render sanitized content")
assert(!grepl("<details>", troubleshooting_article, fixed = TRUE),
       "raw HTML blocks must be escaped, not passed through")

public_js <- paste(readLines("www/public-docs.js", warn = FALSE), collapse = "\n")
app_js <- paste(readLines("www/docs.js", warn = FALSE), collapse = "\n")
for (needle in c("sanitizedArticleFragment", "safeUrl", "clearAttributes",
                 "noopener noreferrer")) {
  assert(grepl(needle, public_js, fixed = TRUE),
         paste("public browser sanitizer is missing", needle))
}
assert(!grepl("article.innerHTML = html", public_js, fixed = TRUE),
       "fetched public HTML must not be assigned directly to the live DOM")
for (needle in c("safeUrl", "removeAttribute(\"href\")", "noopener noreferrer")) {
  assert(grepl(needle, app_js, fixed = TRUE),
         paste("authenticated documentation link guard is missing", needle))
}

cat("documentation security tests: OK\n")
