#!/usr/bin/env Rscript

suppressPackageStartupMessages({
  library(shiny)
  library(htmltools)
})

source("R/site.R")
source("R/docs_ui.R")
source("R/docs_public.R")

fail <- function(message) {
  cat("public documentation tests: FAIL\n")
  cat(" - ", message, "\n", sep = "")
  quit(save = "no", status = 1L)
}
assert <- function(condition, message) if (!isTRUE(condition)) fail(message)

root <- tempfile("cops-public-docs-test-")
on.exit(if (dir.exists(root)) unlink(root, recursive = TRUE), add = TRUE)

result <- cops_docs_build_public_site(root, version = "test")
assert(identical(normalizePath(result), normalizePath(root)),
       "builder returned the wrong public root")

index_path <- file.path(root, "index.html")
article_dir <- file.path(root, "articles")
docs <- cops_docs_catalog()
article_files <- list.files(article_dir, pattern = "\\.html$", full.names = TRUE)
assert(file.exists(index_path), "public index was not generated")
assert(length(article_files) == length(docs),
       "public article count must match the curated catalog")

expected_articles <- file.path(article_dir, paste0(
  vapply(docs, function(doc) doc$id, character(1)), ".html"))
assert(all(file.exists(expected_articles)), "one or more curated articles are missing")

index <- paste(readLines(index_path, warn = FALSE, encoding = "UTF-8"), collapse = "\n")
for (needle in c("COPS Public Documentation", "No COPS account is required",
                 "cops-public-doc-catalog", "/public-docs.css",
                 "/public-docs.js", "Copy link")) {
  assert(grepl(needle, index, fixed = TRUE), paste("public index missing", needle))
}
for (forbidden in c("cops_session_token", "COPS_AUTH_DB", "COPS_MASTER_KEY",
                    "shiny:connected", "websocket")) {
  assert(!grepl(forbidden, index, fixed = TRUE),
         paste("public index contains authenticated/runtime marker", forbidden))
}

catalog_match <- regexec(
  '<script id="cops-public-doc-catalog" type="application/json">(.*)</script>',
  index, perl = TRUE
)
catalog_parts <- regmatches(index, catalog_match)[[1]]
assert(length(catalog_parts) == 2L, "embedded public catalog JSON is missing")
public_catalog <- jsonlite::fromJSON(catalog_parts[2], simplifyVector = FALSE)
assert(length(public_catalog) == length(docs),
       "embedded public catalog does not match the curated guide count")

sample <- paste(readLines(file.path(article_dir, "user-guide.html"),
                          warn = FALSE, encoding = "UTF-8"), collapse = "\n")
for (needle in c("cops-public-article", "cops-doc-markdown", "cops-doc-anchor",
                 "/documentation-assets/")) {
  assert(grepl(needle, sample, fixed = TRUE), paste("public article missing", needle))
}
assert(!grepl("<script", sample, fixed = TRUE),
       "rendered article fragments must not contain scripts")
inventory_article <- paste(readLines(file.path(article_dir, "inventory-canonical.html"),
                                    warn = FALSE, encoding = "UTF-8"), collapse = "\n")
assert(grepl('href="/documentation-assets/inventory-placement-authority.svg?v=',
             inventory_article, fixed = TRUE),
       "full-size diagram anchors must resolve at the public asset root")

# A removed guide or stray build artifact must not remain anonymously
# reachable after the static catalog is rebuilt.
writeLines("stale secret", file.path(article_dir, "stale-secret.html"))
writeLines("stray secret", file.path(root, "stray-secret.txt"))
cops_docs_build_public_site(root, version = "test-rebuild")
assert(!file.exists(file.path(article_dir, "stale-secret.html")),
       "stale article survived a catalog rebuild")
assert(!file.exists(file.path(root, "stray-secret.txt")),
       "non-catalog root artifact survived a public-site rebuild")

unsafe_rejected <- inherits(try(cops_docs_public_validate_root("/"), silent = TRUE),
                            "try-error")
assert(unsafe_rejected, "public documentation builder must reject filesystem root")

link_fixture <- tempfile("cops-public-docs-link-test-")
dir.create(link_fixture)
on.exit(if (dir.exists(link_fixture)) unlink(link_fixture, recursive = TRUE,
                                             force = TRUE), add = TRUE)
outside_docs <- file.path(link_fixture, "outside")
dir.create(outside_docs)
outside_marker <- file.path(outside_docs, "must-survive.txt")
writeLines("do not delete", outside_marker)
linked_docs <- file.path(link_fixture, "public-docs-link")
if (isTRUE(file.symlink(outside_docs, linked_docs))) {
  assert(inherits(try(cops_docs_build_public_site(linked_docs, version = "test"),
                      silent = TRUE), "try-error"),
         "symlinked public documentation root was accepted")
  assert(file.exists(outside_marker),
         "public documentation validation modified the symlink target")
}

css <- paste(readLines("www/public-docs.css", warn = FALSE), collapse = "\n")
js <- paste(readLines("www/public-docs.js", warn = FALSE), collapse = "\n")
app <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE)), collapse = "\n")
auth_ui <- paste(readLines("R/auth_ui.R", warn = FALSE), collapse = "\n")
assert(grepl('data-theme="light"', index, fixed = TRUE),
       "public index must initialize the shared theme system")
for (needle in c("@media print", "cops-public-header", "var(--cops-text)")) {
  assert(grepl(needle, css, fixed = TRUE), paste("public CSS missing", needle))
}
for (needle in c("credentials: \"omit\"", "history", "navigator.clipboard",
                 "public-doc-search")) {
  assert(grepl(needle, js, fixed = TRUE), paste("public JavaScript missing", needle))
}
for (needle in c("cops_docs_build_public_site", 'addResourcePath("documentation"')) {
  assert(grepl(needle, app, fixed = TRUE), paste("public route wiring missing", needle))
}
assert(grepl('href = "/documentation/"', auth_ui, fixed = TRUE),
       "login page must link to public documentation")

cat(sprintf("public documentation tests: OK (%d curated guides)\n", length(docs)))
