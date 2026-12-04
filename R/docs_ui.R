# docs_ui.R — searchable local documentation center for the main navigation.
#
# Documentation is rendered from repository Markdown so the complete guide
# remains available without an external documentation service.

#' Return the curated documentation catalog exposed in the application.
cops_docs_catalog <- function() {
  docs <- list(
    list(id = "about-cops", title = "About COPS",
         path = "docs/about-cops.md", category = "Start Here",
         audience = "Everyone", icon = "circle-info", featured = FALSE,
         summary = "What COPS is, why it was created, and the mission and vision behind the project.",
         keywords = "about cops mission vision rcci cwru origin philosophy"),
    list(id = "documentation-center", title = "Documentation Center",
         path = "docs/documentation-center.md", category = "Start Here",
         audience = "Everyone", icon = "compass", featured = TRUE,
         summary = "Reading paths for application architecture, Proxmox/LXC, operations and engineering.",
         keywords = "index help guide search markdown"),
    list(id = "user-guide", title = "User Guide",
         path = "docs/user-guide.md", category = "Start Here",
         audience = "Operators", icon = "book-open", featured = TRUE,
         summary = "Task-oriented guide to the current COPS interface and workflows.",
         keywords = "login racks nodes topology reports config"),
    list(id = "feature-reference", title = "Feature Reference",
         path = "docs/feature-reference.md", category = "Start Here",
         audience = "Everyone", icon = "list-check", featured = FALSE,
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
    list(id = "network-topology-explorer", title = "Fabric Explorer",
         path = "docs/network-topology-explorer.md", category = "Operations",
         audience = "Network operators", icon = "sitemap",
         summary = "Hierarchical switch-fabric explorer: modes, evidence tiers, scale.",
         keywords = "switch fabric lldp infiniband topology explorer rack"),
    list(id = "notifications", title = "Notifications",
         path = "docs/notifications.md", category = "Operations",
         audience = "Administrators", icon = "envelope",
         summary = "Metric and custom rules, batching, recovery, routing, and delivery.",
         keywords = "email rule custom csv trigger recovery sendmail"),
    list(id = "reports", title = "Reports", path = "docs/reports.md",
         category = "Operations", audience = "Operators", icon = "file-lines",
         summary = "Generate and interpret Data Center and Network reports.",
         keywords = "html pdf rmd lifecycle retirement network assessment"),
    list(id = "reputation", title = "User Reputation & Credits",
         path = "docs/reputation.md", category = "Operations",
         audience = "Administrators", icon = "id-badge",
         summary = "HPC user profiles, reputation credit tiers, incident review, and warning notices.",
         keywords = "user reputation credit violation warning email ldap sssd incident review"),
    list(id = "slurm-job-guide", title = "Running Jobs — srun & sbatch",
         path = "docs/slurm-job-guide.md", category = "Users",
         audience = "Users", icon = "terminal",
         summary = "Interactive srun shells and sbatch submissions — picking the right partition and cluster for high-memory, AI, GPU, and general workloads.",
         keywords = "slurm srun sbatch partition gpu smp interactive job script cluster"),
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
    list(id = "ipmi", title = "Out-of-band BMC (FreeIPMI)", path = "docs/ipmi.md",
         category = "Infrastructure", audience = "Administrators", icon = "plug",
         summary = "Centralized out-of-band IPMI collection via GNU FreeIPMI — BMC identity, sensors, SEL, FRU, chassis and power over remote IPMI LAN.",
         keywords = "ipmi out-of-band oob freeipmi sel power sensor psu fru bmc lan remote"),
    list(id = "collectors", title = "Collectors", path = "docs/collectors.md",
         category = "Infrastructure", audience = "Maintainers", icon = "satellite-dish",
         summary = "Target Agent HTTP(S) collection, out-of-band BMC hardware, Slurm exporters, and source state.",
         keywords = "collect agent http api out-of-band freeipmi ipmi os-native slurm fanout snapshot"),
    list(id = "data-acquisition", title = "Data Acquisition & Command Execution",
         path = "docs/data-acquisition.md", category = "Infrastructure",
         audience = "Maintainers", icon = "arrows-to-circle", featured = FALSE,
         summary = "Canonical map of what COPS reads, which API/provider is used, and where every command executes.",
         keywords = "api agent http command execution cpu gpu linux slurm out-of-band ipmi freeipmi os-native provider"),
    list(id = "data-flow", title = "Data Flow", path = "docs/data-flow.md",
         category = "Infrastructure", audience = "Maintainers", icon = "shuffle",
         summary = "Collection, normalization, merge, cache, report, and UI sequence.",
         keywords = "pipeline merge cache atomic snapshot refresh"),

    list(id = "configuration", title = "Configuration",
         path = "docs/configuration.md", category = "Administration",
         audience = "Administrators", icon = "sliders",
         summary = "Canonical site configuration, registry placement, BMC/SNMP credentials and cluster endpoints.",
         keywords = "config environment variables inventory yaml json"),
    list(id = "authentication", title = "Authentication and Access",
         path = "docs/auth.md", category = "Administration",
         audience = "Administrators", icon = "user-shield",
         summary = "Linux identity, access states, password lifecycle, roles, sessions, and CA trust.",
         keywords = "auth login password temporary credential role user access ca email"),
    list(id = "security", title = "Security", path = "docs/security.md",
         category = "Administration", audience = "Security reviewers", icon = "shield-halved",
         summary = "Trust boundaries, authorization, credentials, audit, and controls.",
         keywords = "security tls https proxy audit threat key"),
    list(id = "admin-center", title = "Administration Center",
         path = "docs/admin-center.md", category = "Administration",
         audience = "Administrators", icon = "gears",
         summary = "Sectioned Config workspace — nav registry, draft/apply edits, display labels, tables, and state shells.",
         keywords = "admin center config section nav draft pending apply label table state feature flag"),
    list(id = "installation", title = "Installation", path = "docs/installation.md",
         category = "Administration", audience = "Deployers", icon = "download",
         summary = "Application/LXC deployment paths, setup, supported agent bootstrap and media boundaries.",
         keywords = "install deploy systemd nginx packages setup"),

    list(id = "architecture", title = "Architecture", path = "docs/architecture.md",
         category = "Engineering", audience = "Maintainers", icon = "sitemap", featured = TRUE,
         summary = "Current application runtime, Proxmox/LXC deployment, data authority and provider boundaries.",
         keywords = "architecture components design lxc proxmox api agent oob snmp sqlite"),
    list(id = "deployment-architecture",
         title = "COPS OS & Deployment",
         path = "docs/deployment-architecture.md",
         category = "Engineering",
         audience = "Deployers",
         icon = "cubes",
         summary = "Recorded Core LXC deployment, six service roles, first-boot readiness and release limits.",
         keywords = "proxmox lxc ct100 gateway core database telemetry workers deployment appliance ha"),
    list(id = "inventory-canonical",
         title = "Canonical Inventory",
         path = "docs/inventory-canonical.md",
         category = "Administration",
         audience = "Administrators",
         icon = "database",
         summary = "Registry-owned identity and placement, BMC assignment, projection and four-column CSV outbox.",
         keywords = "asset_id rack_placements inventory_rows hostname KH RU H bmc csv placement outbox"),
    list(id = "target-agent",
         title = "Target Agent",
         path = "docs/target-agent.md",
         category = "Infrastructure",
         audience = "Maintainers",
         icon = "satellite-dish",
         summary = "Agent/updater packages, enrollment, mTLS, local collection and exact-version updates.",
         keywords = "agent updater enrollment bootstrap install profile heartbeat mtls update"),
    list(id = "workload-monitoring",
         title = "Workload Monitoring",
         path = "docs/workload-monitoring.md",
         category = "Operations",
         audience = "Operators",
         icon = "users",
         summary = "Protected-node samples, policy findings, suppression and warning review.",
         keywords = "workload protected login processes findings policy warning user"),
    list(id = "target-architecture",
         title = "COPS OS Implementation Boundary",
         path = "docs/architecture/target-architecture.md",
         category = "Engineering",
         audience = "Maintainers",
         icon = "layer-group",
         summary = "Implemented appliance libraries and lab tooling versus remaining service and release gates.",
         keywords = "appliance target architecture planner controller firstboot lxc proxmox"),
    list(id = "database-isolation",
         title = "Database Isolation",
         path = "docs/architecture/database-isolation.md",
         category = "Engineering",
         audience = "Maintainers",
         icon = "database",
         summary = "Typed inventory-domain proof, local SQLite consumers and remaining isolation/recovery work.",
         keywords = "sqlite wal database domain isolation transaction schema backup recovery"),
    list(id = "ai-service",
         title = "AI Service Design",
         path = "docs/architecture/ai-service.md",
         category = "Engineering",
         audience = "Maintainers",
         icon = "microchip",
         summary = "Target AI LXC isolation, optional inference and current provider integration boundaries.",
         keywords = "ai kelvin model gpu inference provider ct140 lxc target"),

    list(id = "development", title = "Development", path = "docs/development.md",
         category = "Engineering", audience = "Contributors", icon = "code",
         summary = "Local development, source layout, tests, and contribution workflow.",
         keywords = "development tests code source contributing"),
    list(id = "production-readiness-review", title = "Production Readiness Review",
         path = "docs/PRODUCTION_READINESS_REVIEW.md", category = "Engineering",
         audience = "Release owners", icon = "shield-halved",
         summary = "Historical full-stack review; dated findings are not a current release certification.",
         keywords = "production readiness audit review risk performance verification"),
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

  category_order <- c("Start Here", "Operations", "Users", "Infrastructure",
                      "Administration", "Engineering", "Project")
  docs <- docs[order(match(vapply(docs, function(doc) doc$category, character(1)),
                           category_order))]
  docs <- Filter(function(x) file.exists(x$path), docs)
  lapply(docs, function(doc) {
    doc$featured <- isTRUE(doc$featured)
    doc
  })
}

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
    return(cops_ds_empty("No documentation files found."))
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
          tags$label(class = "sr-only", `for` = "docs_search", "Search documentation"),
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

cops_doc_asset_fingerprint <- function(paths) {
  paths <- paths[file.exists(paths)]
  if (!length(paths)) return("")
  # Cache identity only, not an authenticity/security decision. Hash both
  # variants so either theme changing refreshes the pair at stable URLs.
  substr(digest::digest(unname(tools::md5sum(paths)), algo = "xxhash64"), 1L, 12L)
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
  markdown <- gsub("\\]\\((?:docs/|\\.\\./)?infographics/", "](./documentation-assets/",
                   markdown, perl = TRUE)
  urls <- unique(regmatches(markdown, gregexpr(
    "\\./documentation-assets/[A-Za-z0-9_-]+[.]svg", markdown, perl = TRUE))[[1L]])
  for (url in urls) {
    name <- sub("-dark[.]svg$", ".svg", basename(url))
    paths <- file.path("docs", "infographics", c(name, sub("[.]svg$", "-dark.svg", name)))
    version <- cops_doc_asset_fingerprint(paths)
    if (nzchar(version)) {
      markdown <- gsub(paste0("](", url, ")"),
                       paste0("](", url, "?v=", version, ")"), markdown, fixed = TRUE)
    }
  }
  list(markdown = markdown, headings = headings)
}

# Decode the small entity subset that can affect URL scheme recognition. The
# Markdown renderer already resolves ordinary entities, but this remains
# deliberately defensive for callers that pass rendered HTML directly.
cops_doc_decode_url_entities <- function(value) {
  if (is.null(value) || !length(value)) value <- ""
  value <- as.character(value)[1]
  named <- c(
    "&colon;" = ":", "&tab;" = "\t", "&newline;" = "\n",
    "&sol;" = "/", "&bsol;" = "\\", "&amp;" = "&"
  )
  for (entity in names(named)) {
    value <- gsub(entity, named[[entity]], value, ignore.case = TRUE)
  }
  matches <- regmatches(
    value,
    gregexpr("&#(?:[xX][0-9A-Fa-f]+|[0-9]+);?", value, perl = TRUE)
  )[[1]]
  if (length(matches) == 1L && identical(matches, "")) matches <- character()
  for (entity in unique(matches)) {
    body <- sub("^&#", "", sub(";$", "", entity))
    codepoint <- if (grepl("^[xX]", body)) {
      suppressWarnings(strtoi(sub("^[xX]", "0x", body)))
    } else {
      suppressWarnings(strtoi(body))
    }
    replacement <- if (!is.na(codepoint) && codepoint >= 0L && codepoint <= 0x10ffffL) {
      tryCatch(intToUtf8(codepoint), error = function(e) "")
    } else ""
    value <- gsub(entity, replacement, value, fixed = TRUE)
  }
  value
}

# URL policy shared by the authenticated and public documentation renderers.
# Local paths/fragments plus explicit HTTP(S) links are allowed. Email links
# are permitted only for anchors. All executable, opaque, protocol-relative,
# control-character, and backslash-obfuscated destinations fail closed.
cops_doc_safe_url <- function(value, image = FALSE) {
  if (is.null(value) || !length(value)) return(FALSE)
  value <- cops_doc_decode_url_entities(value)
  for (attempt in seq_len(4L)) {
    decoded <- tryCatch(utils::URLdecode(value), error = function(e) value)
    if (identical(decoded, value)) break
    value <- decoded
  }
  value <- trimws(value)
  if (!nzchar(value)) return(!isTRUE(image))
  if (grepl("[[:cntrl:][:space:]\\\\]", value, perl = TRUE)) return(FALSE)

  probe <- tolower(value)
  if (startsWith(probe, "//")) return(FALSE)
  if (startsWith(probe, "#")) return(!isTRUE(image))
  if (grepl("^https?://", probe, perl = TRUE)) return(TRUE)
  if (!isTRUE(image) && grepl("^mailto:", probe, perl = TRUE)) return(TRUE)
  if (startsWith(probe, "/")) return(!startsWith(probe, "//"))
  if (grepl("^[a-z][a-z0-9+.-]*:", probe, perl = TRUE)) return(FALSE)
  TRUE
}

cops_doc_byte_substr <- function(value, start_column, end_column) {
  bytes <- charToRaw(enc2utf8(value))
  if (!length(bytes) || start_column > end_column || start_column > length(bytes)) return("")
  end_column <- min(end_column, length(bytes))
  rawToChar(bytes[seq.int(start_column, end_column)])
}

cops_doc_source_range_value <- function(lines, start_line, start_column,
                                        end_line, end_column) {
  if (start_line == end_line) {
    return(cops_doc_byte_substr(lines[start_line], start_column, end_column))
  }
  paste(c(
    cops_doc_byte_substr(lines[start_line], start_column,
                         nchar(lines[start_line], type = "bytes")),
    if (end_line - start_line > 1L) lines[(start_line + 1L):(end_line - 1L)],
    cops_doc_byte_substr(lines[end_line], 1L, end_column)
  ), collapse = "\n")
}

cops_doc_escape_interval <- function(line, start_column, end_column) {
  byte_length <- nchar(line, type = "bytes")
  before <- if (start_column > 1L) cops_doc_byte_substr(line, 1L, start_column - 1L) else ""
  value <- cops_doc_byte_substr(line, start_column, end_column)
  after <- if (end_column < byte_length) {
    cops_doc_byte_substr(line, end_column + 1L, byte_length)
  } else ""
  paste0(before, htmltools::htmlEscape(value), after)
}

# CommonMark exposes exact source ranges for raw HTML nodes. Escape those
# ranges before HTML rendering so arbitrary Markdown HTML never reaches the
# browser. The one exception is the exact anchor emitted above by COPS itself;
# its ID is generated from heading text and its complete attribute set is
# fixed here.
cops_doc_escape_raw_html <- function(markdown) {
  if (is.null(markdown) || !length(markdown)) markdown <- ""
  markdown <- paste(as.character(markdown), collapse = "\n")
  xml <- tryCatch(
    commonmark::markdown_xml(markdown, sourcepos = TRUE, extensions = TRUE),
    error = function(e) ""
  )
  if (!nzchar(xml)) return(htmltools::htmlEscape(markdown))

  pattern <- paste0(
    '<html_(?:block|inline)\\b[^>]*\\bsourcepos="',
    '([0-9]+):([0-9]+)-([0-9]+):([0-9]+)"[^>]*>'
  )
  matches <- gregexpr(pattern, xml, perl = TRUE)[[1]]
  if (length(matches) == 1L && matches[1] < 0L) return(markdown)
  tokens <- regmatches(xml, list(matches))[[1]]
  ranges <- lapply(tokens, function(token) {
    parts <- regmatches(token, regexec(pattern, token, perl = TRUE))[[1]]
    as.integer(parts[2:5])
  })
  ranges <- ranges[order(vapply(ranges, `[[`, integer(1), 1L),
                         vapply(ranges, `[[`, integer(1), 2L),
                         decreasing = TRUE)]
  lines <- strsplit(markdown, "\n", fixed = TRUE)[[1]]

  for (range in ranges) {
    start_line <- range[1]
    start_column <- range[2]
    end_line <- range[3]
    end_column <- range[4]
    if (anyNA(range) || start_line < 1L || end_line > length(lines) ||
        start_line > end_line) next
    raw <- cops_doc_source_range_value(
      lines, start_line, start_column, end_line, end_column
    )
    trusted_anchor <- grepl(
      '^<span id="[[:alnum:]-]+" class="cops-doc-anchor" aria-hidden="true">$',
      raw, perl = TRUE
    ) || identical(raw, "</span>")
    trusted_disclosure <- grepl(
      "^<details>\\n<summary>[^<>&\\r\\n]*</summary>$", raw, perl = TRUE
    ) || identical(raw, "</details>")
    if (trusted_anchor || trusted_disclosure) next

    if (start_line == end_line) {
      lines[start_line] <- cops_doc_escape_interval(
        lines[start_line], start_column, end_column
      )
      next
    }
    lines[end_line] <- cops_doc_escape_interval(lines[end_line], 1L, end_column)
    if (end_line - start_line > 1L) {
      for (line_number in seq.int(start_line + 1L, end_line - 1L)) {
        lines[line_number] <- htmltools::htmlEscape(lines[line_number])
      }
    }
    lines[start_line] <- cops_doc_escape_interval(
      lines[start_line], start_column, nchar(lines[start_line], type = "bytes")
    )
  }
  paste(lines, collapse = "\n")
}

cops_doc_sanitize_tag <- function(tag) {
  no_attribute <- paste0(
    "^(?:</?(?:h[1-6]|p|blockquote|ul|li|pre|em|strong|del|table|thead|tbody|tr|details|summary)",
    ">|</?(?:a|code|span)>|<hr />|<br />)$"
  )
  if (grepl(no_attribute, tag, perl = TRUE)) return(tag)
  if (grepl('^<code class="language-[A-Za-z0-9_-]+">$', tag, perl = TRUE)) return(tag)
  if (grepl('^</?(?:th|td)>$', tag, perl = TRUE) ||
      grepl('^<(?:th|td) align="(?:left|center|right)">$', tag, perl = TRUE)) {
    return(tag)
  }
  if (grepl('^</?ol>$', tag, perl = TRUE) ||
      grepl('^<ol start="[0-9]+">$', tag, perl = TRUE)) return(tag)
  if (grepl(
    '^<span id="[[:alnum:]-]+" class="cops-doc-anchor" aria-hidden="true">$',
    tag, perl = TRUE
  )) return(tag)
  if (grepl(
    '^<input type="checkbox"(?: checked="")? disabled="" />$',
    tag, perl = TRUE
  )) return(tag)

  link <- regmatches(
    tag,
    regexec('^<a href="([^"]*)"(?: title="([^"]*)")?>$', tag, perl = TRUE)
  )[[1]]
  if (length(link)) {
    return(if (cops_doc_safe_url(link[2], image = FALSE)) tag else "<a>")
  }
  image <- regmatches(
    tag,
    regexec(
      '^<img src="([^"]*)" alt="([^"]*)"(?: title="([^"]*)")? />$',
      tag, perl = TRUE
    )
  )[[1]]
  if (length(image)) {
    return(if (cops_doc_safe_url(image[2], image = TRUE)) tag else "")
  }
  htmltools::htmlEscape(tag)
}

# Conservative allowlist for the predictable HTML emitted by CommonMark.
# Unknown elements/attribute layouts are rendered as text, never trusted.
cops_docs_sanitize_html <- function(html) {
  if (is.null(html) || !length(html)) html <- ""
  html <- paste(as.character(html), collapse = "\n")
  # Byte offsets avoid rescanning UTF-8 prefixes for every tag. All split
  # boundaries are ASCII tag delimiters, so complete Unicode sequences stay
  # intact. Keep the same tag/URL policy and restore the input encoding.
  locations <- gregexpr("<[^>]*>", html, perl = TRUE, useBytes = TRUE)[[1]]
  if (length(locations) == 1L && locations[1] < 0L) return(html)
  lengths <- attr(locations, "match.length")
  bytes <- charToRaw(html)
  slice <- function(start, finish) {
    if (start > finish) "" else rawToChar(bytes[seq.int(start, finish)])
  }
  output <- character(2L * length(locations) + 1L)
  cursor <- 1L
  for (index in seq_along(locations)) {
    start <- locations[index]
    finish <- start + lengths[index] - 1L
    output[2L * index - 1L] <- slice(cursor, start - 1L)
    output[2L * index] <- cops_doc_sanitize_tag(slice(start, finish))
    cursor <- finish + 1L
  }
  output[length(output)] <- slice(cursor, length(bytes))
  result <- paste0(output, collapse = "")
  Encoding(result) <- Encoding(html)
  result
}

cops_doc_render_markdown <- function(markdown) {
  safe_markdown <- cops_doc_escape_raw_html(markdown)
  rendered <- tryCatch(
    commonmark::markdown_html(safe_markdown, smart = TRUE, extensions = TRUE),
    error = function(e) paste0("<pre>", htmltools::htmlEscape(markdown), "</pre>")
  )
  cops_docs_sanitize_html(rendered)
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
  rendered <- cops_doc_render_markdown(prepared$markdown)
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
  if (!cops_doc_safe_url(href, image = FALSE)) return(NULL)
  href <- utils::URLdecode(sub("#.*$", "", href))
  if (!nzchar(href) || grepl("^(?:https?|mailto):", href, ignore.case = TRUE)) return(NULL)
  root <- normalizePath(getwd(), winslash = "/", mustWork = TRUE)
  target <- normalizePath(file.path(root, dirname(current_path), href),
                          winslash = "/", mustWork = FALSE)
  if (!identical(target, root) && !startsWith(target, paste0(root, "/"))) return(NULL)
  relative <- if (identical(target, root)) "." else substring(target, nchar(root) + 2L)
  cops_docs_find(relative, docs)
}
