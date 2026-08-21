#!/usr/bin/env Rscript
suppressPackageStartupMessages(library(jsonlite))
source("R/topology_ui.R")

catalog <- ksl_topology_load_catalog()
stopifnot(is.null(catalog$error))
stopifnot(length(catalog$topologies) >= 15)

ids <- vapply(catalog$topologies, function(x) x$id, character(1))
stopifnot(length(unique(ids)) == length(ids))

fake <- list(
  hardware = list(manufacturer = "Dell Inc.", model = "PowerEdge R760xa"),
  bmc = list(power_state = "on", temperatures = list(), fans = list()),
  gpu = list(devices = list())
)
resolved <- ksl_topology_resolve(fake, catalog)
stopifnot(!is.null(resolved), identical(resolved$id, "D21"))

# Important safety regression: GPU model alone must not cause a fake DGX match.
unknown_a100 <- list(
  hardware = list(manufacturer = "Unknown", model = "Unknown chassis"),
  gpu = list(model = "NVIDIA A100-SXM4-80GB", devices = list()),
  bmc = list(power_state = "on", temperatures = list(), fans = list())
)
stopifnot(is.null(ksl_topology_resolve(unknown_a100, catalog)))

# Every rendered zone must be horizontally disjoint from its neighbors.
for (topology in catalog$topologies) {
  layout <- ksl_topology_layout(topology)
  zones <- layout$zones
  if (length(zones) > 1) {
    ordered <- zones[order(vapply(zones, function(z) z$x, numeric(1)))]
    for (i in seq_len(length(ordered) - 1L)) {
      left <- ordered[[i]]
      right <- ordered[[i + 1L]]
      stopifnot(left$x + left$w < right$x)
    }
  }
  for (component in layout$components) {
    zone <- zones[[component$zone]]
    box <- component$layout
    stopifnot(box$x >= zone$x - 1e-6,
              box$y >= zone$y - 1e-6,
              box$x + box$w <= zone$x + zone$w + 1e-6,
              box$y + box$h <= zone$y + zone$h + 1e-6)
  }
}

cat(sprintf("Topology catalog OK: %d definitions\n", length(catalog$topologies)))
