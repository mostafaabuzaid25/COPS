#!/usr/bin/env Rscript
# Public documentation integrity checks. This test is intentionally offline.

failures <- character()
fail <- function(message) failures <<- c(failures, message)

required <- c(
  "README.md", "LICENSE", "SECURITY.md", "CONTRIBUTING.md",
  "CODE_OF_CONDUCT.md", "docs/user-guide.md", "docs/feature-reference.md",
  "docs/public-release-checklist.md",
  "docs/infographics/architecture-overview.svg",
  "docs/infographics/data-flow.svg",
  "docs/infographics/network-topology-flow.svg",
  "docs/infographics/notification-pipeline.svg",
  "docs/infographics/report-center.svg",
  "docs/infographics/device-enrollment.svg"
)
for (path in required) if (!file.exists(path)) fail(paste("required file is missing:", path))

markdown <- c("README.md", "CONTRIBUTING.md", "SECURITY.md", "CODE_OF_CONDUCT.md",
              list.files("docs", pattern = "\\.md$", recursive = TRUE, full.names = TRUE),
              "bootstrap/README.md")
markdown <- unique(markdown[file.exists(markdown)])

link_pattern <- "!?\\[[^]]*\\]\\(([^)[:space:]]+)(?:[[:space:]]+['\"][^)]*['\"])?\\)"
for (document in markdown) {
  lines <- readLines(document, warn = FALSE, encoding = "UTF-8")
  text <- paste(lines, collapse = "\n")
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
