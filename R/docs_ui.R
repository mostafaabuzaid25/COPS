# docs_ui.R — Local documentation viewer for the Config > Documentation tab.
#
# All documentation is rendered from repository files so it remains usable
# without internet access. The tab now shows a single, scrollable book-style
# page instead of a dropdown.

#' Return the list of documentation files exposed in the Config tab.
ksl_docs_list <- function() {
  base <- list(
    list(id = "readme",         title = "README",             path = "README.md"),
    list(id = "changelog",      title = "Changelog",          path = "CHANGELOG.md"),
    list(id = "agents",         title = "Agent Notes",        path = "AGENTS.md"),
    list(id = "handover",       title = "Handover",           path = "HANDOVER.md"),
    list(id = "user-guide",     title = "User Guide",         path = "docs/user-guide.md"),
    list(id = "network-topo",   title = "Network Topology",   path = "docs/network-topology.md"),
    list(id = "collectors",     title = "Collectors",         path = "docs/collectors.md"),
    list(id = "architecture",   title = "Architecture",       path = "docs/architecture.md"),
    list(id = "configuration",  title = "Configuration",      path = "docs/configuration.md"),
    list(id = "installation",   title = "Installation",       path = "docs/installation.md"),
    list(id = "security",       title = "Security",           path = "docs/security.md"),
    list(id = "troubleshooting",title = "Troubleshooting",    path = "docs/troubleshooting.md")
  )
  # Keep only files that actually exist.
  Filter(function(x) file.exists(x$path), base)
}

#' UI for the Config > Documentation tab.
ksl_docs_ui <- function() {
  docs <- ksl_docs_list()

  if (length(docs) == 0L) {
    return(div(class = "ksl-empty", "No documentation files found."))
  }

  toc <- lapply(docs, function(d) {
    a(href = paste0("#doc-", d$id),
      class = "ksl-doc-toc-link",
      d$title)
  })

  sections <- lapply(docs, function(d) {
    md <- tryCatch(paste(readLines(d$path, warn = FALSE), collapse = "\n"),
                   error = function(e) "")
    html <- if (nzchar(md)) {
      tryCatch(commonmark::markdown_html(md),
               error = function(e) paste("<pre>", htmltools::htmlEscape(md), "</pre>"))
    } else {
      "<p>Empty documentation file.</p>"
    }
    div(
      h2(id = paste0("doc-", d$id), d$title),
      div(class = "ksl-doc-body", HTML(html))
    )
  })

  tagList(
    div(class = "ksl-docs-header",
      h2("COPS Documentation"),
      p(class = "ksl-muted", "Single-page local documentation rendered from repository markdown files. Click a link to jump to a section.")
    ),
    div(class = "ksl-doc-toc-bar",
      do.call(tagList, toc)
    ),
    div(class = "ksl-docs-bookdown",
      style = "max-height: 70vh; overflow-y: auto; padding-right: 12px; border: 1px solid var(--border, #30363d); border-radius: 4px; padding: 16px;",
      do.call(tagList, sections)
    )
  )
}
