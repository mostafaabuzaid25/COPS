# Run from repository root: Rscript tests/test-topology.R
suppressPackageStartupMessages(library(shiny))
suppressPackageStartupMessages(library(jsonlite))
source("R/topology_ui.R")

catalog <- ksl_topology_load_catalog()
stopifnot(is.null(catalog$error), length(catalog$topologies) >= 15)

r440 <- list(hardware = list(manufacturer = "Dell Inc.", model = "PowerEdge R440"),
             bmc = list(power_state = "on", temperatures = list(), fans = list()),
             gpu = list(devices = list()))
stopifnot(identical(ksl_topology_resolve(r440, catalog)$id, "D02"))

r730xd <- list(hardware = list(manufacturer = "Dell Inc.", model = "PowerEdge R730xd"),
               bmc = list(power_state = "on", temperatures = list(), fans = list()),
               gpu = list(devices = list()))
stopifnot(identical(ksl_topology_resolve(r730xd, catalog)$id, "D06"))

ui <- ksl_tab_topology(r440)
stopifnot(inherits(ui, "shiny.tag"))
cat("test-topology.R: PASS\n")
