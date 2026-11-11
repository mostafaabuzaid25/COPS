#!/usr/bin/env Rscript
# A changed diagram must invalidate public HTML even when Markdown is unchanged.
suppressPackageStartupMessages({library(shiny);library(htmltools)})
source('R/site.R');source('R/docs_ui.R');source('R/docs_public.R')
work <- tempfile('cops-doc-asset-cache-');dir.create(work)
on.exit(unlink(work,recursive=TRUE),add=TRUE)
asset <- file.path(work,'diagram.svg');writeLines('<svg>before</svg>',asset)
# Inject a private renderer dependency; never modify a repository SVG in a test.
cops_docs_public_render_signature <- function() unname(tools::md5sum(asset))
root <- file.path(work,'public')
cops_docs_build_public_site(root,version='fixture')
article <- file.path(root,'articles','inventory-canonical.html')
writeLines('old cached HTML from the preceding diagram version',article)
writeLines('<svg>after</svg>',asset)
cops_docs_build_public_site(root,version='fixture')
html <- paste(readLines(article,warn=FALSE),collapse='\n')
stopifnot(grepl('cops-doc-markdown',html,fixed=TRUE))
cat('documentation asset cache tests: OK (diagram change invalidates unchanged-guide HTML)\n')
