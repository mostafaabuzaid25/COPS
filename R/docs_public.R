# docs_public.R — build the unauthenticated static documentation site.
#
# Only entries in cops_docs_catalog() are rendered. Runtime configuration,
# state, arbitrary repository paths, and Markdown source are not published.

cops_docs_public_root <- function() {
  root <- tryCatch(cops_site()$public_docs_dir, error = function(e) "")
  root <- if (is.null(root) || !length(root)) "" else as.character(root)[1]
  if (!nzchar(root)) root <- file.path(tempdir(), "cops-public-docs")
  normalizePath(root, winslash = "/", mustWork = FALSE)
}

cops_docs_public_is_symlink <- function(path) {
  link <- suppressWarnings(Sys.readlink(path))
  length(link) > 0L && !is.na(link[1L]) && nzchar(link[1L])
}

cops_docs_public_direct_child <- function(path, root) {
  parent <- suppressWarnings(normalizePath(dirname(as.character(path)[1L]),
                                            winslash = "/", mustWork = FALSE))
  root <- suppressWarnings(normalizePath(as.character(root)[1L],
                                         winslash = "/", mustWork = FALSE))
  !is.na(parent) && !is.na(root) && identical(parent, root)
}

cops_docs_public_validate_root <- function(root) {
  if (is.null(root) || !nzchar(root)) stop("Public documentation directory is empty")
  raw_root <- path.expand(as.character(root)[1L])
  # normalizePath() follows an existing link. Check the configured directory
  # first so later allowlist cleanup cannot traverse into an unrelated target.
  if (cops_docs_public_is_symlink(raw_root)) {
    stop("Public documentation directory must not be a symbolic link")
  }
  normalized <- normalizePath(raw_root, winslash = "/", mustWork = FALSE)
  app_root <- normalizePath(getwd(), winslash = "/", mustWork = TRUE)
  blocked <- unique(c("/", app_root, dirname(app_root)))
  if (normalized %in% blocked) stop("Refusing unsafe public documentation directory")
  normalized
}

cops_docs_public_atomic_write <- function(text, path) {
  parent <- dirname(path)
  if (!dir.exists(parent) && !dir.create(parent, recursive = TRUE, mode = "0755")) {
    stop("Unable to create public documentation directory: ", parent)
  }
  if (cops_docs_public_is_symlink(path)) unlink(path, force = TRUE)
  if (dir.exists(path)) stop("Public documentation target is not a regular file: ", path)
  staging <- tempfile(pattern = ".cops-public-docs-", tmpdir = parent)
  on.exit(if (file.exists(staging)) unlink(staging), add = TRUE)
  writeLines(enc2utf8(text), staging, useBytes = TRUE)
  Sys.chmod(staging, mode = "0644")
  if (!file.rename(staging, path)) {
    if (!file.copy(staging, path, overwrite = TRUE)) {
      stop("Unable to publish public documentation file: ", path)
    }
    unlink(staging)
  }
  invisible(path)
}

cops_docs_public_catalog <- function(docs = cops_docs_catalog()) {
  lapply(docs, function(doc) {
    list(
      id = doc$id,
      title = doc$title,
      path = doc$path,
      category = doc$category,
      audience = doc$audience,
      summary = doc$summary,
      keywords = doc$keywords,
      featured = isTRUE(doc$featured),
      article = paste0("articles/", doc$id, ".html")
    )
  })
}

cops_docs_public_article <- function(doc) {
  markdown <- paste(readLines(doc$path, warn = FALSE, encoding = "UTF-8"),
                    collapse = "\n")
  prepared <- cops_doc_prepare_markdown(markdown)
  rendered <- cops_doc_render_markdown(prepared$markdown)
  # The public site is mounted at the domain root (/documentation/), so asset
  # URLs must stay absolute there even though the app emits relative paths.
  for (attribute in c("src", "href")) {
    rendered <- gsub(paste0(attribute, '="./documentation-assets/'),
                     paste0(attribute, '="/documentation-assets/'),
                     rendered, fixed = TRUE)
  }
  stats <- cops_docs_file_stats(doc$path)
  updated <- if (is.null(stats$modified)) "Unknown" else format(stats$modified, "%b %d, %Y")
  escape <- htmltools::htmlEscape
  paste0(
    '<div class="cops-public-article" data-doc-id="', escape(doc$id),
    '" data-doc-path="', escape(doc$path), '">',
    '<div class="cops-doc-reader-meta">',
      '<div class="cops-doc-reader-meta-copy">',
        '<span class="cops-doc-reader-category">', escape(doc$category), '</span>',
        '<strong>', escape(doc$title), '</strong>',
        '<span>', escape(doc$path), '</span>',
      '</div>',
      '<div class="cops-doc-reader-stats">',
        '<span>', escape(doc$audience), '</span>',
        '<span>', stats$minutes, ' min read</span>',
        '<span>Updated ', escape(updated), '</span>',
      '</div>',
    '</div>',
    '<article class="cops-doc-markdown">', rendered, '</article>',
    '</div>'
  )
}

cops_docs_public_index <- function(docs, version = "") {
  public_catalog <- cops_docs_public_catalog(docs)
  catalog_json <- jsonlite::toJSON(public_catalog, auto_unbox = TRUE,
                                   null = "null", pretty = FALSE)
  catalog_json <- gsub("</", "<\\/", catalog_json, fixed = TRUE)
  escape <- htmltools::htmlEscape
  guide_count <- length(docs)
  section_count <- length(unique(vapply(docs, function(doc) doc$category, character(1))))
  generated <- format(Sys.time(), "%Y-%m-%d %H:%M %Z")
  version_text <- if (nzchar(version)) paste("COPS", version) else "COPS"

  paste0(
    '<!doctype html>\n',
    '<html lang="en" data-theme="light">\n',
    '<head>\n',
    '  <meta charset="utf-8">\n',
    '  <style>html,body{margin:0;background:#0b1017;color:#f4f7fb}html[data-theme="light"],html[data-theme="light"] body{background:#f3f7fb;color:#172638}</style>\n',
    # Match the app shell's prepaint preference restoration. The shared
    # deferred theme script binds the control after this static page parses.
    '  <script>(function(){var theme="light";try{var saved=localStorage.getItem("cops-theme");if(saved==="light"||saved==="dark")theme=saved;}catch(e){}document.documentElement.setAttribute("data-theme",theme);})();</script>\n',
    '  <meta name="viewport" content="width=device-width, initial-scale=1">\n',
    '  <meta name="description" content="Public operating and technical documentation for COPS — Cluster Operations Platform & Services.">\n',
    '  <meta name="robots" content="index,follow">\n',
    '  <title>COPS Public Documentation</title>\n',
    '  <link rel="icon" type="image/svg+xml" href="/brand/favicon/favicon.svg">\n',
    '  <link rel="stylesheet" href="/design-system.css">\n',
    '  <link rel="stylesheet" href="/theme.css">\n',
    '  <link rel="stylesheet" href="/docs.css">\n',
    '  <link rel="stylesheet" href="/public-docs.css">\n',
    '  <script defer src="/theme.js"></script>\n',
    '  <script defer src="/public-docs.js"></script>\n',
    '</head>\n',
    '<body class="cops-public-docs">\n',
    '  <a class="cops-public-skip" href="#public-doc-content">Skip to documentation</a>\n',
    '  <header class="cops-public-header">\n',
    '    <a class="cops-public-brand" href="/documentation/" aria-label="COPS public documentation home">\n',
    '      <img src="/brand/logos/svg/cops-mark.svg" alt="">\n',
    '      <span><strong>COPS</strong><small>PUBLIC DOCUMENTATION</small></span>\n',
    '    </a>\n',
    '    <nav class="cops-public-header-actions" aria-label="Documentation actions">\n',
    '      <a class="cops-public-header-link" href="/">Open COPS</a>\n',
    '      <button id="cops-theme-toggle" type="button" class="cops-public-theme" aria-label="Toggle color theme"><span class="cops-theme-label">Light</span></button>\n',
    '    </nav>\n',
    '  </header>\n',
    '  <main class="cops-docs-workspace cops-public-workspace">\n',
    '    <section class="cops-docs-hero" aria-labelledby="public-doc-title">\n',
    '      <div class="cops-docs-hero-main">\n',
    '        <div class="cops-docs-eyebrow">COPS KNOWLEDGE BASE</div>\n',
    '        <h1 id="public-doc-title">Public Documentation</h1>\n',
    '        <p>Shareable operating procedures, architecture, administration, and troubleshooting guides. No COPS account is required.</p>\n',
    '        <div class="cops-docs-badges">\n',
    '          <span class="cops-docs-badge">', guide_count, ' guides</span>\n',
    '          <span class="cops-docs-badge">', section_count, ' sections</span>\n',
    '          <span class="cops-docs-badge cops-docs-badge-good">Public access</span>\n',
    '        </div>\n',
    '      </div>\n',
    '      <div class="cops-docs-hero-mark" aria-hidden="true"><div class="cops-docs-hero-ring">DOC</div></div>\n',
    '    </section>\n',
    '    <section id="public-doc-features" class="cops-doc-feature-grid" aria-label="Quick start"></section>\n',
    '    <div class="cops-docs-layout">\n',
    '      <aside class="cops-docs-sidebar">\n',
    '        <div class="cops-docs-search">\n',
    '          <span aria-hidden="true">⌕</span>\n',
    '          <label class="cops-public-sr-only" for="public-doc-search">Search documentation</label>\n',
    '          <input id="public-doc-search" class="form-control" type="search" placeholder="Search documentation…" autocomplete="off">\n',
    '          <button id="public-doc-clear" type="button" class="cops-doc-search-clear" aria-label="Clear search">×</button>\n',
    '        </div>\n',
    '        <div class="cops-docs-nav-head"><span>Library</span><span id="public-doc-count" class="cops-doc-result-count">', guide_count, '</span></div>\n',
    '        <nav id="public-doc-nav" aria-label="Documentation library"></nav>\n',
    '      </aside>\n',
    '      <section class="cops-docs-main" id="public-doc-content" tabindex="-1">\n',
    '        <div class="cops-docs-reader-toolbar">\n',
    '          <span id="public-doc-active">Documentation Center</span>\n',
    '          <div class="cops-docs-reader-actions">\n',
    '            <button id="public-doc-share" class="btn btn-sm btn-default" type="button">Copy link</button>\n',
    '            <button id="public-doc-print" class="btn btn-sm btn-default" type="button">Print</button>\n',
    '          </div>\n',
    '        </div>\n',
    '        <div class="cops-public-reader-grid">\n',
    '          <div id="public-doc-article" aria-live="polite"><div class="cops-docs-no-results"><strong>Loading documentation…</strong></div></div>\n',
    '          <aside id="public-doc-toc" class="cops-doc-toc" aria-label="On this page"></aside>\n',
    '        </div>\n',
    '      </section>\n',
    '    </div>\n',
    '  </main>\n',
    '  <footer class="cops-public-footer"><span>', escape(version_text), '</span><span>Generated ', escape(generated), '</span><span>Public product documentation only</span></footer>\n',
    '  <script id="cops-public-doc-catalog" type="application/json">', catalog_json, '</script>\n',
    '</body>\n',
    '</html>\n'
  )
}

cops_docs_public_render_signature <- function() {
  files <- c("R/docs_ui.R", "R/docs_public.R",
             list.files("docs/infographics", pattern = "[.]svg$", full.names = TRUE))
  cops_doc_asset_fingerprint(files)
}

#' Build and return the static public documentation directory.
cops_docs_build_public_site <- function(root = cops_docs_public_root(), version = "") {
  root <- cops_docs_public_validate_root(root)
  docs <- cops_docs_catalog()
  if (!length(docs)) stop("No public documentation guides are cataloged")
  ids <- vapply(docs, function(doc) doc$id, character(1))
  if (anyDuplicated(ids) || any(!grepl("^[a-z0-9][a-z0-9-]*$", ids))) {
    stop("Public documentation catalog contains unsafe or duplicate IDs")
  }

  if (!dir.exists(root) && !dir.create(root, recursive = TRUE, mode = "0755")) {
    stop("Unable to create public documentation directory")
  }
  if (cops_docs_public_is_symlink(root) || !isTRUE(file.info(root)$isdir[1L])) {
    stop("Public documentation path is not a trusted directory")
  }

  articles_dir <- file.path(root, "articles")
  if (cops_docs_public_is_symlink(articles_dir)) {
    stop("Public documentation article directory must not be a symbolic link")
  }
  if (!dir.exists(articles_dir) &&
      !dir.create(articles_dir, recursive = TRUE, mode = "0755")) {
    stop("Unable to create public documentation article directory")
  }
  if (cops_docs_public_is_symlink(articles_dir) ||
      !isTRUE(file.info(articles_dir)$isdir[1L])) {
    stop("Public documentation article path is not a trusted directory")
  }
  Sys.chmod(root, mode = "0755")
  Sys.chmod(articles_dir, mode = "0755")

  # The whole directory is mapped as a public static route, so its on-disk
  # contents must match the catalog exactly. Remove stale articles and other
  # direct children left by an older build only after both dedicated roots have
  # passed the link/directory checks above.  The build manifest is the only
  # non-article file allowed at the root besides index.html.
  expected_articles <- paste0(ids, ".html")
  article_entries <- list.files(articles_dir, all.files = TRUE, no.. = TRUE,
                                full.names = TRUE)
  stale_articles <- article_entries[!(basename(article_entries) %in% expected_articles)]
  for (entry in stale_articles) {
    if (cops_docs_public_direct_child(entry, articles_dir)) {
      unlink(entry, recursive = TRUE, force = TRUE)
    }
  }
  root_entries <- list.files(root, all.files = TRUE, no.. = TRUE, full.names = TRUE)
  stale_root <- root_entries[!(basename(root_entries) %in%
                                 c("articles", "index.html", ".build-manifest.json"))]
  for (entry in stale_root) {
    if (cops_docs_public_direct_child(entry, root)) {
      unlink(entry, recursive = TRUE, force = TRUE)
    }
  }

  # Incremental build: markdown -> HTML rendering + sanitization is the single
  # biggest cost of process startup (~20s measured).  Skip articles whose
  # source content, metadata and version are unchanged since the last build —
  # the manifest is content-keyed so doc edits and upgrades always rebuild.
  manifest_path <- file.path(root, ".build-manifest.json")
  manifest <- tryCatch({
    m <- if (file.exists(manifest_path)) {
      jsonlite::fromJSON(paste(readLines(manifest_path, warn = FALSE),
                               collapse = "\n"),
                         simplifyVector = FALSE)
    }
    if (is.list(m)) m else list()
  }, error = function(e) list())
  articles_meta <- if (is.list(manifest$articles)) manifest$articles else list()
  render_signature <- cops_docs_public_render_signature()
  stamp_doc <- function(doc) {
    digest::digest(list(
      id = doc$id, title = doc$title, category = doc$category,
      audience = doc$audience, summary = doc$summary,
      keywords = doc$keywords, featured = isTRUE(doc$featured),
      version = version, renderer = render_signature,
      src = digest::digest(doc$path, file = TRUE, algo = "xxhash64")
    ), algo = "xxhash64")
  }

  built <- 0L
  for (doc in docs) {
    stamp <- stamp_doc(doc)
    out <- file.path(articles_dir, paste0(doc$id, ".html"))
    if (identical(as.character(articles_meta[[doc$id]]), stamp) &&
        file.exists(out)) next
    cops_docs_public_atomic_write(cops_docs_public_article(doc), out)
    articles_meta[[doc$id]] <- stamp
    built <- built + 1L
  }

  # The index embeds the catalog; rebuild it only when the catalog signature
  # or version changed (its "Generated" timestamp then reflects the last real
  # documentation change rather than every process restart).
  index_sig <- digest::digest(list(
    version = version,
    catalog = lapply(docs, function(d) c(d$id, d$title, d$category, d$audience,
                                         d$summary, d$keywords,
                                         isTRUE(d$featured))),
    stamps = unname(unlist(articles_meta[ids]))
  ), algo = "xxhash64")
  index_path <- file.path(root, "index.html")
  if (!identical(as.character(manifest$index), index_sig) ||
      !file.exists(index_path)) {
    cops_docs_public_atomic_write(cops_docs_public_index(docs, version),
                                  index_path)
  }

  manifest <- list(version = 1L, index = index_sig,
                   articles = articles_meta[ids])
  tryCatch(
    cops_docs_public_atomic_write(
      jsonlite::toJSON(manifest, auto_unbox = TRUE, null = "null"),
      manifest_path),
    error = function(e) NULL)
  if (built > 0L)
    message(sprintf("[cops] public docs: %d article(s) rebuilt", built))
  root
}
