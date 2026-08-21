#!/usr/bin/env Rscript
required <- c("shiny", "jsonlite")
missing <- required[!vapply(required, requireNamespace, logical(1), quietly = TRUE)]
if (length(missing)) {
  cat("Missing topology dependencies:", paste(missing, collapse = ", "), "\n")
  quit(status = 1)
}
cat("Topology dependencies present:", paste(required, collapse = ", "), "\n")
