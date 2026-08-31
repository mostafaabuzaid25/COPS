# docs_ui.R — searchable local documentation center for the main navigation.
#
# Documentation is rendered from repository Markdown so the complete guide
# remains available without an external documentation service.

#' Return the curated documentation catalog exposed in the application.
cops_docs_catalog <- function() {
  docs <- list(
    list(id = "documentation-center", title = "Documentation Center",
         path = "docs/documentation-center.md", category = "Start Here",
         audience = "Everyone", icon = "compass", featured = TRUE,
         summary = "How to navigate, search, print, and maintain the COPS guides.",
         keywords = "index help guide search markdown"),
    list(id = "user-guide", title = "User Guide",
         path = "docs/user-guide.md", category = "Start Here",
         audience = "Operators", icon = "book-open", featured = TRUE,
         summary = "Task-oriented guide to the current COPS interface and workflows.",
         keywords = "login racks nodes topology reports config"),
    list(id = "feature-reference", title = "Feature Reference",
         path = "docs/feature-reference.md", category = "Start Here",
         audience = "Everyone", icon = "list-check", featured = TRUE,
         summary = "Current capabilities, data sources, limits, and operational tooling.",
         keywords = "features capabilities overview data sources"),

    list(id = "rack-view", title = "Rack View", path = "docs/rack-view.md",
         category = "Operations", audience = "Operators", icon = "server",
         summary = "Rack-unit layout, display modes, exports, and node selection.",
         keywords = "rack ru layout pdf node"),
    list(id = "node-viewer", title = "Node Viewer", path = "docs/node-viewer.md",
         category = "Operations", audience = "Operators", icon = "microchip",
         summary = "Drawer tabs, chassis topology, evidence, consoles, and actions.",
         keywords = "drawer topology hardware maintenance console sel"),
    list(id = "network-topology", title = "Network Topology",
         path = "docs/network-topology.md", category = "Operations",
         audience = "Network operators", icon = "diagram-project",
         summary = "Expandable domain, subnet, hardware/cluster, and node flow.",
         keywords = "network subnet interface route bmc flow"),
    list(id = "notifications", title = "Notifications",
         path = "docs/notifications.md", category = "Operations",
         audience = "Administrators", icon = "envelope",
         summary = "Metric and custom rules, batching, recovery, routing, and delivery.",
         keywords = "email rule custom csv trigger recovery sendmail"),
    list(id = "reports", title = "Reports", path = "docs/reports.md",
         category = "Operations", audience = "Operators", icon = "file-lines",
         summary = "Generate and interpret Data Center and Network reports.",
         keywords = "html pdf rmd lifecycle retirement network assessment"),
    list(id = "troubleshooting", title = "Troubleshooting",
         path = "docs/troubleshooting.md", category = "Operations",
         audience = "Operators", icon = "screwdriver-wrench",
         summary = "Symptom-based checks for collection, access, mail, and UI issues.",
         keywords = "failure error debug logs service stuck"),

    list(id = "gpu", title = "GPU Monitoring", path = "docs/gpu.md",
         category = "Infrastructure", audience = "Operators", icon = "display",
         summary = "NVIDIA telemetry, GRES evidence, health, and visualization.",
         keywords = "gpu nvidia dgx nvml gres temperature power"),
    list(id = "slurm", title = "Slurm Integration", path = "docs/slurm.md",
         category = "Infrastructure", audience = "Operators", icon = "layer-group",
         summary = "Scheduler collection, states, jobs, drain, and resume behavior.",
         keywords = "slurm cluster jobs sinfo scontrol drain resume"),
    list(id = "ipmi", title = "IPMI and BMC", path = "docs/ipmi.md",
         category = "Infrastructure", audience = "Administrators", icon = "plug",
         summary = "Out-of-band collection, sensors, SEL, power, and credentials.",
         keywords = "ipmi bmc oob sel power sensor psu"),
    list(id = "collectors", title = "Collectors", path = "docs/collectors.md",
         category = "Infrastructure", audience = "Maintainers", icon = "satellite-dish",
         summary = "Independent IPMI, SSH, and Slurm collectors and their state files.",
         keywords = "collect fetch ssh slurm ipmi fanout snapshot"),
    list(id = "data-flow", title = "Data Flow", path = "docs/data-flow.md",
         category = "Infrastructure", audience = "Maintainers", icon = "shuffle",
         summary = "Collection, normalization, merge, cache, report, and UI sequence.",
         keywords = "pipeline merge cache atomic snapshot refresh"),

    list(id = "configuration", title = "Configuration",
         path = "docs/configuration.md", category = "Administration",
         audience = "Administrators", icon = "sliders",
         summary = "Environment, inventory, clusters, notifications, reports, and HTTPS.",
         keywords = "config environment variables inventory yaml json"),
    list(id = "authentication", title = "Authentication and Access",
         path = "docs/auth.md", category = "Administration",
         audience = "Administrators", icon = "user-shield",
         summary = "Linux identity, access states, TOTP, roles, sessions, and CA trust.",
         keywords = "auth login totp role user access ca email"),
    list(id = "security", title = "Security", path = "docs/security.md",
         category = "Administration", audience = "Security reviewers", icon = "shield-halved",
         summary = "Trust boundaries, authorization, credentials, audit, and controls.",
         keywords = "security tls https proxy audit threat key"),
    list(id = "installation", title = "Installation", path = "docs/installation.md",
         category = "Administration", audience = "Deployers", icon = "download",
         summary = "Host preparation, deployment, systemd, HTTPS, and verification.",
         keywords = "install deploy systemd nginx packages setup"),

    list(id = "architecture", title = "Architecture", path = "docs/architecture.md",
         category = "Engineering", audience = "Maintainers", icon = "sitemap",
         summary = "Components, trust boundaries, process model, and dependencies.",
         keywords = "architecture components design service tunnel"),
    list(id = "development", title = "Development", path = "docs/development.md",
         category = "Engineering", audience = "Contributors", icon = "code",
         summary = "Local development, source layout, tests, and contribution workflow.",
         keywords = "development tests code source contributing"),
    list(id = "public-release", title = "Public Release Checklist",
         path = "docs/public-release-checklist.md", category = "Engineering",
         audience = "Release owners", icon = "clipboard-check",
         summary = "Security, documentation, packaging, and release readiness checks.",
         keywords = "release public checklist secrets validation"),
    list(id = "readme", title = "Project README", path = "README.md",
         category = "Project", audience = "Everyone", icon = "circle-info",
         summary = "Project overview, quick start, architecture, and documentation map.",
         keywords = "readme project overview quick start"),
    list(id = "changelog", title = "Changelog", path = "CHANGELOG.md",
         category = "Project", audience = "Everyone", icon = "clock-rotate-left",
         summary = "Versioned record of user-visible and operational changes.",
         keywords = "changes versions release history"),
    list(id = "contributing", title = "Contributing", path = "CONTRIBUTING.md",
         category = "Project", audience = "Contributors", icon = "code-pull-request",
         summary = "Development standards, verification, and contribution expectations.",
         keywords = "contribute pull request code tests"),
    list(id = "security-policy", title = "Security Policy", path = "SECURITY.md",
         category = "Project", audience = "Security reviewers", icon = "lock",
         summary = "Supported versions and private vulnerability reporting process.",
         keywords = "security vulnerability report disclosure"),
    list(id = "code-of-conduct", title = "Code of Conduct",
         path = "CODE_OF_CONDUCT.md", category = "Project",
         audience = "Contributors", icon = "people-group",
         summary = "Community participation standards and reporting process.",
         keywords = "community conduct participation")
  )

  docs <- Filter(function(x) file.exists(x$path), docs)
  lapply(docs, function(doc) {
    doc$featured <- isTRUE(doc$featured)
    doc
  })
}

# Backward-compatible name retained for callers and tests.
cops_docs_list <- cops_docs_catalog

cops_docs_find <- function(value, docs = cops_docs_catalog()) {
  if (is.null(value) || length(value) == 0L || !nzchar(as.character(value)[1])) return(NULL)
  value <- as.character(value)[1]
  matches <- Filter(function(doc) identical(doc$id, value) || identical(doc$path, value), docs)
  if (length(matches)) matches[[1]] else NULL
}

cops_docs_search <- function(docs, query = "") {
  query <- trimws(tolower(if (is.null(query)) "" else as.character(query)[1]))
  if (!nzchar(query)) return(docs)
  terms <- strsplit(query, "[[:space:]]+", perl = TRUE)[[1]]
  Filter(function(doc) {
    haystack <- tolower(paste(doc$title, doc$summary, doc$category,
                              doc$audience, doc$keywords, doc$path))
    all(vapply(terms, function(term) grepl(term, haystack, fixed = TRUE), logical(1)))
  }, docs)
}

cops_docs_file_stats <- function(path) {
  lines <- tryCatch(readLines(path, warn = FALSE, encoding = "UTF-8"),
                    error = function(e) character())
  words <- if (length(lines)) {
    text <- gsub("[`#*|>_\\[\\]()]", " ", paste(lines, collapse = " "))
    tokens <- strsplit(trimws(text), "[[:space:]]+", perl = TRUE)[[1]]
    sum(nzchar(tokens))
  } else 0L
  info <- file.info(path)
  list(lines = length(lines), words = words,
       minutes = max(1L, as.integer(ceiling(words / 220))),
       modified = if (nrow(info) && !is.na(info$mtime[1])) info$mtime[1] else NULL)
}

cops_docs_feature_card <- function(doc) {
  tags$button(
    type = "button", class = "cops-doc-feature", `data-doc-id` = doc$id,
    span(class = "cops-doc-feature-icon", icon(doc$icon)),
    span(class = "cops-doc-feature-copy",
      span(class = "cops-doc-feature-title", doc$title),
      span(class = "cops-doc-feature-summary", doc$summary)
    ),
    span(class = "cops-doc-feature-arrow", icon("arrow-right"))
  )
}

#' Full main-navigation Documentation workspace.
cops_docs_ui <- function() {
  docs <- cops_docs_catalog()
  if (length(docs) == 0L) {
    return(div(class = "cops-empty", "No documentation files found."))
  }

  featured <- Filter(function(doc) isTRUE(doc$featured), docs)
  categories <- unique(vapply(docs, function(doc) doc$category, character(1)))

  div(class = "cops-docs-workspace",
    div(class = "cops-docs-hero",
      div(class = "cops-docs-hero-main",
        div(class = "cops-docs-eyebrow", icon("book"), " COPS KNOWLEDGE BASE"),
        h2("Documentation Center"),
        p("Current operating procedures, architecture, administration, and troubleshooting—rendered directly from the repository."),
        div(class = "cops-docs-badges",
          span(class = "cops-docs-badge", icon("file-lines"),
               sprintf("%d guides", length(docs))),
          span(class = "cops-docs-badge", icon("layer-group"),
               sprintf("%d sections", length(categories))),
          span(class = "cops-docs-badge cops-docs-badge-good", icon("circle-check"),
               "Available offline")
        )
      ),
      div(class = "cops-docs-hero-mark", `aria-hidden` = "true",
        div(class = "cops-docs-hero-ring", icon("book-open"))
      )
    ),
    div(class = "cops-doc-feature-grid",
      lapply(featured, cops_docs_feature_card)
    ),
    div(class = "cops-docs-layout",
      tags$aside(class = "cops-docs-sidebar",
        div(class = "cops-docs-search",
          icon("magnifying-glass"),
          textInput("docs_search", NULL, placeholder = "Search documentation…"),
          tags$button(type = "button", class = "cops-doc-search-clear",
                      title = "Clear search", `aria-label` = "Clear documentation search",
                      icon("xmark"))
        ),
        div(class = "cops-docs-nav-head",
          span("Library"),
          uiOutput("docs_result_count", inline = TRUE)
        ),
        uiOutput("docs_navigation")
      ),
      tags$main(class = "cops-docs-main",
        div(class = "cops-docs-reader-toolbar",
          uiOutput("docs_active_label", inline = TRUE),
          div(class = "cops-docs-reader-actions",
            tags$a(href = "/documentation/", target = "_blank",
                   rel = "noopener noreferrer", class = "btn btn-sm btn-default",
                   icon("globe"), " Public link"),
            downloadButton("docs_download", "Markdown", class = "btn btn-sm btn-default"),
            tags$button(type = "button", id = "docs_print",
                        class = "btn btn-sm btn-default", icon("print"), " Print")
          )
        ),
        uiOutput("docs_reader")
      )
    )
  )
}

cops_docs_navigation_ui <- function(docs, active_id = "") {
  if (!length(docs)) {
    return(div(class = "cops-docs-no-results",
      icon("magnifying-glass"), strong("No matching guide"),
      span("Try a feature, workflow, or component name.")))
  }
  categories <- unique(vapply(docs, function(doc) doc$category, character(1)))
  tagList(lapply(categories, function(category) {
    category_docs <- Filter(function(doc) identical(doc$category, category), docs)
    div(class = "cops-doc-nav-group",
      div(class = "cops-doc-nav-category", category),
      lapply(category_docs, function(doc) {
        active <- if (identical(doc$id, active_id)) " is-active" else ""
        tags$button(
          type = "button", class = paste0("cops-doc-nav-button", active),
          `data-doc-id` = doc$id,
          span(class = "cops-doc-nav-icon", icon(doc$icon)),
          span(class = "cops-doc-nav-copy",
            span(class = "cops-doc-nav-title", doc$title),
            span(class = "cops-doc-nav-audience", doc$audience)
          )
        )
      })
    )
  }))
}

cops_doc_slug <- function(text, used = character()) {
  clean <- gsub("\\[([^]]+)\\]\\([^)]+\\)", "\\1", text, perl = TRUE)
  clean <- gsub("[`*_~<>]", "", clean, perl = TRUE)
  clean <- tolower(trimws(clean))
  clean <- gsub("[^[:alnum:]]+", "-", clean, perl = TRUE)
  clean <- gsub("(^-+|-+$)", "", clean, perl = TRUE)
  if (!nzchar(clean)) clean <- "section"
  candidate <- clean
  suffix <- 2L
  while (candidate %in% used) {
    candidate <- paste0(clean, "-", suffix)
    suffix <- suffix + 1L
  }
  candidate
}

cops_doc_prepare_markdown <- function(markdown) {
  lines <- strsplit(markdown, "\n", fixed = TRUE)[[1]]
  headings <- list()
  used <- character()
  in_fence <- FALSE

  for (index in seq_along(lines)) {
    line <- lines[index]
    if (grepl("^[[:space:]]*(```|~~~)", line, perl = TRUE)) {
      in_fence <- !in_fence
      next
    }
    if (in_fence) next
    match <- regexec("^(#{1,6})[[:space:]]+(.+?)[[:space:]]*#*[[:space:]]*$",
                     line, perl = TRUE)
    parts <- regmatches(line, match)[[1]]
    if (!length(parts)) next
    level <- nchar(parts[2])
    label <- trimws(parts[3])
    slug <- cops_doc_slug(label, used)
    used <- c(used, slug)
    headings[[length(headings) + 1L]] <- list(level = level, label = label, id = slug)
    lines[index] <- paste0('<span id="', slug,
                           '" class="cops-doc-anchor" aria-hidden="true"></span>\n', line)
  }

  markdown <- paste(lines, collapse = "\n")
  markdown <- gsub("\\]\\((?:docs/)?infographics/", "](/documentation-assets/",
                   markdown, perl = TRUE)
  list(markdown = markdown, headings = headings)
}

cops_doc_toc_ui <- function(headings) {
  headings <- Filter(function(item) item$level %in% c(2L, 3L), headings)
  if (!length(headings)) return(NULL)
  tags$aside(class = "cops-doc-toc",
    div(class = "cops-doc-toc-title", "On this page"),
    lapply(headings, function(item) {
      tags$a(href = paste0("#", item$id),
             class = paste0("cops-doc-toc-link level-", item$level), item$label)
    })
  )
}

#' Render one cataloged Markdown file as an inline documentation article.
cops_doc_reader <- function(path, doc = NULL) {
  if (is.null(path) || !nzchar(path) || !file.exists(path)) {
    return(div(class = "cops-docs-no-results", icon("triangle-exclamation"),
               strong("Documentation file not found"),
               span("The catalog entry exists, but its Markdown source is unavailable.")))
  }

  markdown <- tryCatch(paste(readLines(path, warn = FALSE, encoding = "UTF-8"),
                             collapse = "\n"), error = function(e) "")
  if (!nzchar(markdown)) {
    return(div(class = "cops-docs-no-results", strong("Empty documentation file")))
  }

  prepared <- cops_doc_prepare_markdown(markdown)
  rendered <- tryCatch(
    commonmark::markdown_html(prepared$markdown, smart = TRUE, extensions = TRUE),
    error = function(e) paste0("<pre>", htmltools::htmlEscape(markdown), "</pre>")
  )
  stats <- cops_docs_file_stats(path)
  modified <- if (is.null(stats$modified)) "Unknown" else format(stats$modified, "%b %d, %Y")
  title <- if (is.null(doc)) basename(path) else doc$title
  audience <- if (is.null(doc)) "Reference" else doc$audience

  div(class = "cops-doc-reader", `data-doc-path` = path,
    div(class = "cops-doc-reader-meta",
      div(class = "cops-doc-reader-meta-copy",
        span(class = "cops-doc-reader-category", if (is.null(doc)) "Documentation" else doc$category),
        strong(title), span(path)
      ),
      div(class = "cops-doc-reader-stats",
        span(icon("user-group"), audience),
        span(icon("clock"), sprintf("%d min read", stats$minutes)),
        span(icon("calendar"), paste("Updated", modified))
      )
    ),
    div(class = "cops-doc-reader-grid",
      tags$article(class = "cops-doc-markdown", HTML(rendered)),
      cops_doc_toc_ui(prepared$headings)
    )
  )
}

cops_docs_resolve_link <- function(current_path, href, docs = cops_docs_catalog()) {
  if (is.null(href) || !nzchar(href)) return(NULL)
  href <- utils::URLdecode(sub("#.*$", "", href))
  if (!nzchar(href) || grepl("^(?:https?|mailto|data):", href, ignore.case = TRUE)) return(NULL)
  root <- normalizePath(getwd(), winslash = "/", mustWork = TRUE)
  target <- normalizePath(file.path(root, dirname(current_path), href),
                          winslash = "/", mustWork = FALSE)
  if (!identical(target, root) && !startsWith(target, paste0(root, "/"))) return(NULL)
  relative <- if (identical(target, root)) "." else substring(target, nchar(root) + 2L)
  cops_docs_find(relative, docs)
}
