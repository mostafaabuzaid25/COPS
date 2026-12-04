#!/usr/bin/env Rscript

# Topology explorer scale benchmark — synthetic 500/1k/5k/10k-endpoint
# fabrics (fixtures only; the fleet is never the load generator).
# Measures normalized-graph build time plus per-view payload build +
# serialization cost — the quantities that gate the explorer channel.

repo <- getwd()
for (f in sort(list.files(file.path(repo, "R"), pattern = "\\.R$", full.names = TRUE))) {
  if (identical(basename(f), "startup_guard.R")) cops_fixture_guard()
  source(f)
}
for (f in sort(list.files(file.path(repo, "R", "services"),
                          pattern = "\\.R$", full.names = TRUE))) {
  source(f)
}

suppressMessages(library(jsonlite))

mk_fabric <- function(n_hosts, n_leaf = 32L, ports_per_leaf = 64L) {
  # spine-leaf-ish: hosts spread across n_leaf leaf switches, 2 links each
  leaves <- sprintf("leaf%02d", seq_len(n_leaf))
  ifaces <- vector("list", n_hosts * 2L)
  k <- 0L
  for (i in seq_len(n_hosts)) {
    host <- sprintf("comp%05d", i)
    rack <- sprintf("KH%02d", ((i - 1L) %/% 42L) %% 24L + 1L)
    for (leg in 0:1) {
      leaf <- leaves[((i * 2L + leg) %% n_leaf) + 1L]
      k <- k + 1L
      ifaces[[k]] <- list(
        hostname = host,
        interface = sprintf("ens1f%d", leg),
        mac = sprintf("aa:bb:%02x:%02x:%02x:%02x",
                      i %% 256, (i %/% 256) %% 256, leg, i %% 97),
        state = "up", speed = 100000,
        classification = "HPC / Fabric", rack = rack, cluster = "HPCC",
        neighbor_macs = character(0),
        raw = list(lldp = list(list(
          local_if = sprintf("ens1f%d", leg),
          remote_system = paste0(leaf, ".case.edu"),
          port_id = sprintf("swp%d", ((i * 2L + leg) %/% n_leaf %% ports_per_leaf) + 1L))),
          ib = NULL))
    }
  }
  list(interfaces = ifaces)
}

bench <- function(n_hosts, n_leaf = 32L) {
  model <- mk_fabric(n_hosts, n_leaf)
  assets <- lapply(seq_len(n_leaf), function(i)
    list(asset_id = paste0("s", i), inventory_name = sprintf("leaf%02d", i),
         profile = "network"))

  t0 <- proc.time()[["elapsed"]]
  g <- cops_topology_graph(model, assets)
  t_build <- proc.time()[["elapsed"]] - t0

  t0 <- proc.time()[["elapsed"]]
  ov <- cops_topo_overview(g);   t_ov  <- proc.time()[["elapsed"]] - t0
  t0 <- proc.time()[["elapsed"]]
  mx <- cops_topo_matrix(g);     t_mx  <- proc.time()[["elapsed"]] - t0
  t0 <- proc.time()[["elapsed"]]
  sw <- cops_topo_switch(g, names(g$switches)[1]); t_sw <- proc.time()[["elapsed"]] - t0
  t0 <- proc.time()[["elapsed"]]
  pt <- cops_topo_ports(g, NULL); t_pt <- proc.time()[["elapsed"]] - t0
  hnames <- names(g$hosts)
  t0 <- proc.time()[["elapsed"]]
  pa <- cops_topo_path(g, hnames[1], hnames[length(hnames)])
  t_pa <- proc.time()[["elapsed"]] - t0
  t0 <- proc.time()[["elapsed"]]
  hl <- cops_topo_health(g);     t_hl  <- proc.time()[["elapsed"]] - t0
  t0 <- proc.time()[["elapsed"]]
  mp <- cops_topo_model_payload(g); t_mp <- proc.time()[["elapsed"]] - t0

  t0 <- proc.time()[["elapsed"]]
  js <- toJSON(mp, auto_unbox = TRUE, null = "null", na = "null")
  t_ser <- proc.time()[["elapsed"]] - t0
  js_full <- toJSON(cops_topo_graph_json(g), auto_unbox = TRUE,
                    null = "null", na = "null")
  swjs <- toJSON(cops_topo_view_payload(g, model,
    list(view = "switch", key = names(g$switches)[1], nonce = 1)),
    auto_unbox = TRUE, null = "null", na = "null")

  cat(sprintf("n=%-6d links=%-6d | build %6.2fs | ov %.2f mx %.2f sw %.2f pt %.2f pa %.2f hl %.2f mp %.2f | ser %.2fs model %5.1fKB full %5.1fKB sw-view %4.1fKB\n",
              n_hosts, length(g$edges), t_build,
              t_ov, t_mx, t_sw, t_pt, t_pa, t_hl, t_mp,
              t_ser, nchar(js)/1024, nchar(js_full)/1024, nchar(swjs)/1024))
  invisible(g)
}

cat("topo scale benchmark (synthetic fixtures)\n")
for (n in c(500, 1000, 5000, 10000)) bench(n)
cat("topo scale benchmark: done\n")
