#!/usr/bin/env Rscript
# Preserve Unicode document bytes and the existing tag/URL allowlist while
# exercising the large-article path that previously rescanned every prefix.
source("R/docs_ui.R")
checks <- 0L
expect <- function(ok, label) {
  checks <<- checks + 1L
  if (!isTRUE(ok)) stop(label, call. = FALSE)
}
expect(identical(cops_docs_sanitize_html(""), ""), "empty HTML remains empty")
plain <- enc2utf8("Plain 安全文档 é → α 😀")
expect(identical(cops_docs_sanitize_html(plain), plain), "plain Unicode text is preserved")
safe <- enc2utf8('<h2>安全 é</h2><p>α → 😀 &lt;raw&gt;</p><a href="https://example.invalid/安全">Guide</a>')
expect(identical(cops_docs_sanitize_html(safe), safe), "allowed Unicode tags and URL remain exact")
unsafe <- '<script>alert(1)</script><img src="javascript:alert(1)" alt="x" /><a href="javascript:alert(1)">bad</a>'
expected_unsafe <- '&lt;script&gt;alert(1)&lt;/script&gt;<a>bad</a>'
expect(identical(cops_docs_sanitize_html(unsafe), expected_unsafe),
       "script, unsafe image and unsafe link retain the conservative allowlist")
unknown <- '<b class="x">literal</b>'
expect(identical(cops_docs_sanitize_html(unknown), '&lt;b class="x"&gt;literal&lt;/b&gt;'),
       "unrecognized elements remain escaped text")
large <- paste0(rep(paste0(safe, unsafe), 4000L), collapse = "")
expected <- paste0(rep(paste0(safe, expected_unsafe), 4000L), collapse = "")
elapsed <- system.time(actual <- cops_docs_sanitize_html(large))[["elapsed"]]
expect(identical(actual, expected), "large mixed document retains every byte and security decision")
expect(identical(Encoding(actual), Encoding(expected)), "document encoding is retained")
expect(!grepl("<script>|javascript:", actual), "large document contains no executable unsafe tag or URL")
expect(elapsed < 60, "large article sanitization must not rescan every Unicode prefix")
cat("documentation sanitizer regression:", checks, "checks passed;",
    nchar(large, type = "bytes"), "input bytes in", elapsed, "seconds\n")
