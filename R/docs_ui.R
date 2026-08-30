# docs_ui.R — Local documentation viewer for the Config > Documentation tab.
#
# All documentation is rendered from repository files so it remains usable
# without internet access.

#' Return the list of documentation files exposed in the Config tab.
cops_docs_list <- function() {
  base <- list(
    list(id = "readme",         title = "README",             path = "README.md"),
    list(id = "changelog",      title = "Changelog",          path = "CHANGELOG.md"),
    list(id = "agents",         title = "Agent Notes",        path = "AGENTS.md"),
    list(id = "handover",       title = "Handover",           path = "HANDOVER.md"),
    list(id = "user-guide",     title = "User Guide",         path = "docs/user-guide.md"),
    list(id = "features",       title = "Feature Reference",  path = "docs/feature-reference.md"),
    list(id = "network-topo",   title = "Network Topology",   path = "docs/network-topology.md"),
    list(id = "notifications",  title = "Notifications",      path = "docs/notifications.md"),
    list(id = "device-certs",   title = "Device Enrollment",  path = "docs/DEVICE_CERTIFICATE_ENROLLMENT.md"),
    list(id = "collectors",     title = "Collectors",         path = "docs/collectors.md"),
    list(id = "architecture",   title = "Architecture",       path = "docs/architecture.md"),
    list(id = "configuration",  title = "Configuration",      path = "docs/configuration.md"),
    list(id = "installation",   title = "Installation",       path = "docs/installation.md"),
    list(id = "security",       title = "Security",           path = "docs/security.md"),
    list(id = "troubleshooting",title = "Troubleshooting",    path = "docs/troubleshooting.md"),
    list(id = "public-release", title = "Public Release",     path = "docs/public-release-checklist.md")
  )
  # Keep only files that actually exist.
  Filter(function(x) file.exists(x$path), base)
}

#' UI for the Config > Documentation tab.
cops_docs_ui <- function() {
  docs <- cops_docs_list()

  if (length(docs) == 0L) {
    return(div(class = "cops-empty", "No documentation files found."))
  }

  choices <- vapply(docs, function(d) d$path, character(1))
  names(choices) <- vapply(docs, function(d) d$title, character(1))

  tagList(
    cops_section("COPS Documentation",
      div(class = "cops-muted", "Select a document and click View to read it in a modal. All files are local to this COPS deployment."),
      br(),
      div(class = "cops-toolbar",
        div(class = "cops-toolbar-left",
          selectInput("docs_select", NULL, choices = choices, width = "300px"),
          actionButton("docs_open", "View", icon = icon("book"), class = "btn btn-sm btn-primary")
        )
      )
    )
  )
}

#' Render a documentation file to HTML for the modal.
cops_doc_reader <- function(path) {
  if (is.null(path) || !nzchar(path) || !file.exists(path)) {
    return(div(class = "cops-empty", "Documentation file not found."))
  }

  md <- tryCatch(paste(readLines(path, warn = FALSE), collapse = "\n"),
                 error = function(e) as.character(e))

  if (nzchar(md)) {
    html <- tryCatch(commonmark::markdown_html(md),
                     error = function(e) paste("<pre>", htmltools::htmlEscape(md), "</pre>"))
  } else {
    html <- "<p>Empty documentation file.</p>"
  }

  div(class = "cops-doc-modal",
    style = "max-height: 70vh; overflow-y: auto; padding-right: 12px;",
    HTML(html)
  )
}
