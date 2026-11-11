#!/usr/bin/env Rscript

suppressPackageStartupMessages({
  library(shiny)
  library(htmltools)
})

source("R/docs_ui.R")

fail <- function(message) {
  cat("documentation UI tests: FAIL\n")
  cat(" - ", message, "\n", sep = "")
  quit(save = "no", status = 1L)
}
assert <- function(condition, message) if (!isTRUE(condition)) fail(message)

docs <- cops_docs_catalog()
ids <- vapply(docs, function(doc) doc$id, character(1))
paths <- vapply(docs, function(doc) doc$path, character(1))
categories <- unique(vapply(docs, function(doc) doc$category, character(1)))

assert(length(docs) >= 25L, "catalog does not expose the complete maintained guide set")
assert(!anyDuplicated(ids), "catalog IDs must be unique")
assert(!anyDuplicated(paths), "catalog paths must be unique")
assert(all(file.exists(paths)), "every catalog path must exist")
assert(all(c("Start Here", "Operations", "Infrastructure", "Administration",
             "Engineering", "Project") %in% categories),
       "documentation categories are incomplete")
assert(sum(vapply(docs, function(doc) isTRUE(doc$featured), logical(1))) == 3L,
       "exactly three quick-start guides should be featured")
assert(isTRUE(cops_docs_find("architecture", docs)$featured),
       "current architecture must be a quick-start guide")
for (id in c("deployment-architecture", "inventory-canonical", "target-agent",
             "workload-monitoring", "target-architecture", "database-isolation",
             "ai-service")) {
  doc <- cops_docs_find(id, docs)
  assert(!is.null(doc), paste("current architecture reference missing:", id))
  markup <- as.character(cops_doc_reader(doc$path, doc))
  assert(grepl("<h1", markup, fixed = TRUE),
         paste("new guide does not render:", id))
}
assert(any(vapply(cops_docs_search(docs, "proxmox"), function(doc)
                   doc$id == "deployment-architecture", logical(1))),
       "Proxmox search must expose the deployment boundary")
for (link in c("architecture/target-architecture.md",
               "architecture/database-isolation.md", "architecture/ai-service.md")) {
  assert(!is.null(cops_docs_resolve_link("docs/documentation-center.md", link, docs)),
         paste("documentation map link must resolve in both readers:", link))
}
assert(identical(cops_docs_resolve_link("docs/architecture/target-architecture.md",
                                       "../deployment-architecture.md", docs)$id,
                 "deployment-architecture"),
       "nested architecture guide must link back to the deployment overview")

about <- cops_docs_find("about-cops", docs)
assert(!is.null(about), "catalog must include about-cops")
assert(identical(about$title, "About COPS"), "about-cops title must match")
assert(identical(about$category, "Start Here"), "about-cops must live in Start Here")
assert(length(cops_docs_search(docs, "mission")) >= 1L,
       "search for 'mission' should find About COPS")

network_search <- cops_docs_search(docs, "subnet interface")
assert(any(vapply(network_search, function(doc) doc$id == "network-topology", logical(1))),
       "keyword search should find Network Topology")
assert(length(cops_docs_search(docs, "no-such-guide-token")) == 0L,
       "unknown search terms should return no guides")

ui_markup <- as.character(cops_docs_ui())
for (needle in c("cops-docs-workspace", "Documentation Center", "docs_search",
                 "docs_navigation", "docs_reader", "docs_download", "docs_print")) {
  assert(grepl(needle, ui_markup, fixed = TRUE), paste("missing UI element", needle))
}
assert(!grepl("docs_open", ui_markup, fixed = TRUE),
       "legacy modal-open control must not remain")

sample <- paste(
  "# Sample",
  "",
  "## First section",
  "",
  "```text",
  "## Not a heading",
  "```",
  "",
  "## First section",
  "",
  "![Diagram](infographics/feature-overview.svg)",
  sep = "\n"
)
prepared <- cops_doc_prepare_markdown(sample)
heading_ids <- vapply(prepared$headings, function(item) item$id, character(1))
assert(identical(heading_ids, c("sample", "first-section", "first-section-2")),
       "heading anchors must be stable, unique, and ignore fenced code")
assert(grepl("documentation-assets/feature-overview.svg", prepared$markdown, fixed = TRUE),
       "published infographic paths must be rewritten")
for (path in c("infographics/ai-service-container-layout.svg",
               "../infographics/ai-service-container-layout.svg",
               "docs/infographics/ai-service-container-layout.svg")) {
  nested <- cops_doc_prepare_markdown(paste0("![AI layout](", path, ")"))
  assert(grepl("](./documentation-assets/ai-service-container-layout.svg?v=",
               nested$markdown, fixed = TRUE),
         paste("root and nested guide diagrams must share the published asset route:", path))
}
asset_fixture <- tempfile("cops-doc-theme-assets-"); dir.create(asset_fixture)
light_asset <- file.path(asset_fixture, "diagram.svg")
dark_asset <- file.path(asset_fixture, "diagram-dark.svg")
writeLines("light", light_asset); writeLines("dark", dark_asset)
before_version <- cops_doc_asset_fingerprint(c(light_asset, dark_asset))
writeLines("changed dark", dark_asset)
assert(!identical(before_version, cops_doc_asset_fingerprint(c(light_asset, dark_asset))),
       "changing either SVG theme must refresh the shared asset version")
unlink(asset_fixture, recursive = TRUE)

guide <- cops_docs_find("user-guide", docs)
reader_markup <- as.character(cops_doc_reader(guide$path, guide))
for (needle in c("cops-doc-reader", "cops-doc-markdown", "cops-doc-toc",
                 "data-doc-path", "min read", "documentation-assets/")) {
  assert(grepl(needle, reader_markup, fixed = TRUE), paste("reader missing", needle))
}
assert(grepl("<table", reader_markup, fixed = TRUE),
       "GitHub-style Markdown tables must render as HTML tables")

resolved <- cops_docs_resolve_link("docs/user-guide.md", "network-topology.md", docs)
assert(!is.null(resolved) && identical(resolved$id, "network-topology"),
       "cross-document links must resolve inside the catalog")
resolved_readme <- cops_docs_resolve_link("docs/user-guide.md", "../README.md", docs)
assert(!is.null(resolved_readme) && identical(resolved_readme$id, "readme"),
       "parent-relative links must resolve inside the repository")
assert(is.null(cops_docs_resolve_link("docs/user-guide.md", "../../etc/passwd", docs)),
       "link resolution must reject paths outside the repository")

css <- paste(readLines("www/docs.css", warn = FALSE), collapse = "\n")
js <- paste(readLines("www/docs.js", warn = FALSE), collapse = "\n")
app <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE),
               readLines("R/cache.R", warn = FALSE)), collapse = "\n")
for (needle in c("var(--cops-bg)", "var(--cops-text)", "data-theme=\"light\"",
                 "@media print", "@media (max-width")) {
  assert(grepl(needle, css, fixed = TRUE), paste("documentation CSS missing", needle))
}
for (needle in c("docs_select_id", "docs_link", "cops:docs-selected", "window.print")) {
  assert(grepl(needle, js, fixed = TRUE), paste("documentation JavaScript missing", needle))
}
for (needle in c("docs.css", "docs.js", "documentation-assets", "docs_download")) {
  assert(grepl(needle, app, fixed = TRUE), paste("application wiring missing", needle))
}
jobs_nav <- regexpr('value = "Jobs"', app, fixed = TRUE)[1L]
documentation_nav <- regexpr('tabPanel("Documentation"', app, fixed = TRUE)[1L]
config_nav <- regexpr('tabPanel("Config"', app, fixed = TRUE)[1L]
assert(jobs_nav > 0L && jobs_nav < documentation_nav && documentation_nav < config_nav,
       "Documentation must be a main navigation tab directly after Jobs")
assert(grepl('tabPanel("Documentation", value = "Documentation"', app, fixed = TRUE),
       "Documentation must be a top-level tab, not nested in Config")

cat(sprintf("documentation UI tests: OK (%d guides, %d categories)\n",
            length(docs), length(categories)))
