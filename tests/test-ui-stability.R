#!/usr/bin/env Rscript

css <- paste(readLines("www/styles.css", warn = FALSE), collapse = "\n")

expect <- function(ok, message) {
  if (!isTRUE(ok)) stop(message, call. = FALSE)
}

expect(grepl(":root {\n  --shiny-fade-opacity: 1;", css, fixed = TRUE),
       "the global Shiny invalidation fade must remain disabled")
expect(grepl(".shiny-bound-output.recalculating", css, fixed = TRUE) &&
       grepl(".shiny-html-output.recalculating", css, fixed = TRUE) &&
       grepl(".shiny-plot-output.recalculating", css, fixed = TRUE) &&
       grepl(".html-widget-output.recalculating", css, fixed = TRUE),
       "all primary Shiny output bindings must retain their rendered content while recalculating")
expect(grepl("[data-shiny-busy-spinners] .recalculating > *:not(.recalculating)",
             css, fixed = TRUE) &&
       grepl("visibility: visible !important;", css, fixed = TRUE),
       "Shiny busy indicators must not hide or fade output children")
expect(grepl("[data-shiny-busy-spinners] .recalculating::after", css, fixed = TRUE) &&
       grepl("[data-shiny-busy-pulse].shiny-busy::after", css, fixed = TRUE) &&
       grepl("display: none !important;", css, fixed = TRUE),
       "global Shiny spinner and page-pulse overlays must remain disabled")
expect(grepl(".modal-body .tab-content", css, fixed = TRUE) &&
       grepl("transition: none;", css, fixed = TRUE),
       "modal tab swaps must not animate opacity")
expect(grepl(".cops-config-panel:has(.selectize-control)", css,
             fixed = TRUE) &&
       grepl("overflow: visible;", css, fixed = TRUE),
       "config panels must not clip selectize dropdown menus")

cat("UI stability tests: OK\n")
