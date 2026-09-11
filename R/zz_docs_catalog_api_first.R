# API-first Documentation Center catalog reconciliation.
# Loaded after docs_ui.R by the repository's sorted R/*.R source order.
# Keep the underlying reader/rendering implementation in docs_ui.R unchanged.

if (!exists(".cops_docs_catalog_before_api_first", inherits = FALSE)) {
  .cops_docs_catalog_before_api_first <- cops_docs_catalog
}

cops_docs_catalog <- function() {
  docs <- .cops_docs_catalog_before_api_first()

  # Reconcile legacy catalog wording with the current provider/transport model.
  for (i in seq_along(docs)) {
    if (identical(docs[[i]]$id, "collectors")) {
      docs[[i]]$summary <- "HTTP node exporters, BMC Redfish/LANplus, Slurm exporters, source state, and explicit legacy fallback."
      docs[[i]]$keywords <- "collect exporter http api redfish lanplus bmc slurm legacy ssh fallback fanout snapshot"
    }
    if (identical(docs[[i]]$id, "architecture")) {
      docs[[i]]$summary <- "API-first runtime, provider boundaries, trust zones, process model, and explicit SSH exceptions."
      docs[[i]]$keywords <- paste(docs[[i]]$keywords, "exporter api provider redfish lanplus")
    }
  }

  if (file.exists("docs/data-acquisition.md") &&
      !any(vapply(docs, function(x) identical(x$id, "data-acquisition"), logical(1)))) {
    guide <- list(
      id = "data-acquisition",
      title = "Data Acquisition & Command Execution",
      path = "docs/data-acquisition.md",
      category = "Infrastructure",
      audience = "Maintainers",
      icon = "arrows-to-circle",
      featured = TRUE,
      summary = "Canonical map of what COPS reads, which API/provider is used, and where every command executes.",
      keywords = "api exporter http command execution cpu gpu linux slurm redfish ipmi lanplus ssh legacy snmp provider"
    )
    # Keep the canonical transport guide adjacent to Collectors/Data Flow.
    pos <- which(vapply(docs, function(x) identical(x$id, "collectors"), logical(1)))
    if (length(pos)) {
      docs <- append(docs, list(guide), after = pos[[1]])
    } else {
      docs[[length(docs) + 1L]] <- guide
    }
  }

  docs
}

# Keep the compatibility alias aligned with the overridden catalog.
cops_docs_list <- cops_docs_catalog
