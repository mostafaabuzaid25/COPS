#!/usr/bin/env Rscript
# Public documentation integrity checks. This test is intentionally offline.

failures <- character()
fail <- function(message) failures <<- c(failures, message)

required <- c(
  "README.md", "LICENSE", "SECURITY.md", "CONTRIBUTING.md",
  "CODE_OF_CONDUCT.md", "docs/user-guide.md", "docs/feature-reference.md",
  "docs/documentation-center.md", "docs/reports.md",
  "docs/public-release-checklist.md",
  "docs/about-cops.md",
  "docs/release-codenames.md",
  "docs/infographics/architecture-overview.svg",
  "docs/infographics/data-flow.svg",
  "docs/infographics/network-topology-flow.svg",
  "docs/infographics/notification-pipeline.svg",
  "docs/infographics/report-center.svg"
)
for (path in required) if (!file.exists(path)) fail(paste("required file is missing:", path))

markdown <- list.files(".", pattern = "\\.md$", recursive = TRUE, full.names = TRUE)
# Archived material and generated browser evidence are not published source.
# Evidence may contain individual immutable dependency blobs whose sibling
# documents intentionally remain at their canonical repository paths.
markdown <- markdown[!grepl("^(?:\\./)?(?:archive|tests/ui/results)/", markdown)]
markdown <- unique(markdown[file.exists(markdown)])

link_pattern <- "!?\\[[^]]*\\]\\(([^)[:space:]]+)(?:[[:space:]]+['\"][^)]*['\"])?\\)"
for (document in markdown) {
  lines <- readLines(document, warn = FALSE, encoding = "UTF-8")
  text <- paste(lines, collapse = "\n")

  if (!length(lines) || !nzchar(trimws(text))) {
    fail(paste(document, "is empty"))
    next
  }

  raw <- readBin(document, what = "raw", n = file.info(document)$size)
  if (!length(raw) || raw[length(raw)] != as.raw(10L)) {
    fail(paste(document, "must end with a newline"))
  }

  in_fence <- FALSE
  heading_levels <- integer()
  for (line_number in seq_along(lines)) {
    line <- lines[line_number]
    if (grepl("^[[:space:]]*(```|~~~)", line, perl = TRUE)) {
      in_fence <- !in_fence
      next
    }
    if (in_fence) next
    if (grepl("^#{1,6}[^#[:space:]]", line, perl = TRUE)) {
      fail(sprintf("%s:%d heading marker must be followed by a space",
                   document, line_number))
    }
    if (!grepl("^#{1,6}[[:space:]]", line, perl = TRUE)) next
    level <- nchar(sub("[[:space:]].*$", "", line))
    heading_levels <- c(heading_levels, level)
    if (line_number > 1L && nzchar(lines[line_number - 1L])) {
      fail(sprintf("%s:%d heading must have a blank line before it",
                   document, line_number))
    }
    if (line_number < length(lines) && nzchar(lines[line_number + 1L])) {
      fail(sprintf("%s:%d heading must have a blank line after it",
                   document, line_number))
    }
  }
  if (in_fence) fail(paste(document, "has an unclosed fenced code block"))
  if (sum(heading_levels == 1L) != 1L) {
    fail(paste(document, "must contain exactly one level-one heading"))
  }
  if (length(heading_levels) > 1L && any(diff(heading_levels) > 1L)) {
    fail(paste(document, "skips a heading level"))
  }

  if (!requireNamespace("commonmark", quietly = TRUE)) {
    fail("commonmark package is unavailable")
  } else {
    rendered <- tryCatch(
      commonmark::markdown_html(text, smart = TRUE, extensions = TRUE),
      error = function(e) ""
    )
    if (!nzchar(rendered)) fail(paste(document, "did not render as CommonMark"))
  }

  matches <- gregexpr(link_pattern, text, perl = TRUE)
  links <- regmatches(text, matches)[[1L]]
  if (length(links) == 1L && identical(links, "")) links <- character()
  for (link in links) {
    target <- sub(link_pattern, "\\1", link, perl = TRUE)
    target <- utils::URLdecode(target)
    if (!nzchar(target) || startsWith(target, "#") ||
        grepl("^(https?|mailto|data):", target, ignore.case = TRUE)) next
    target <- sub("#.*$", "", target)
    target <- sub("^<|>$", "", target)
    resolved <- file.path(dirname(document), target)
    if (!file.exists(resolved)) fail(paste0(document, ": missing local link target ", target))
  }
}

public_docs <- c("README.md", list.files("docs", pattern = "\\.md$", full.names = TRUE))
for (document in public_docs) {
  text <- paste(readLines(document, warn = FALSE, encoding = "UTF-8"), collapse = "\n")
  if (grepl("infographics/regenerate/[^ )]+\\.svg", text)) {
    fail(paste(document, "references a regeneration placeholder instead of a published infographic"))
  }
}

svgs <- list.files("docs/infographics", pattern = "\\.svg$", full.names = TRUE)
for (path in svgs) {
  text <- paste(readLines(path, warn = FALSE, encoding = "UTF-8"), collapse = "\n")
  if (!grepl("<svg(?:[[:space:]>])", text) || !grepl("</svg>[[:space:]]*$", text)) {
    fail(paste("invalid SVG envelope:", path))
  }
  if (!grepl("<title(?:[[:space:]>])", text)) fail(paste("SVG has no accessible title:", path))
  if (requireNamespace("xml2", quietly = TRUE)) {
    tryCatch(xml2::read_xml(path), error = function(e) {
      fail(paste0("malformed SVG XML: ", path, " (", conditionMessage(e), ")"))
    })
  }
}

if (length(failures)) {
  cat("documentation tests: FAIL\n")
  cat(paste0(" - ", unique(failures), "\n"), sep = "")
  quit(save = "no", status = 1L)
}

cat(sprintf("documentation tests: OK (%d Markdown files, %d SVGs)\n",
            length(markdown), length(svgs)))
