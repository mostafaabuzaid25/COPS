#!/usr/bin/env Rscript

repo <- getwd()

# Load all helper modules (app.R is the Shiny server and must not be sourced here).
for (f in sort(list.files(file.path(repo, "R"), pattern = "\\.R$", full.names = TRUE))) {
  source(f)
}

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}
expect_lt <- function(actual, bound, message) {
  if (!isTRUE(actual < bound)) stop(message, ": got ", actual, ", expected < ", bound, call. = FALSE)
}

# Only run the live-snapshot checks when a merged snapshot exists.
snapshot <- cops_cache_read_full()  # full tier: flow/tree analysis needs network+inventory subtrees
if (is.null(snapshot) || is.null(snapshot$nodes) || length(snapshot$nodes) == 0) {
  cat("SKIP: no merged snapshot available\n")
  q("no", 0, FALSE)
}

# The tree/flow model is built from agent-reported NIC inventory.  A merged
# snapshot whose ssh domain failed collection (e.g. agent_ca_unavailable)
# carries no inventory$nics at all — there is no network data to verify.
has_nics <- any(vapply(snapshot$nodes, function(n)
  length(n$inventory$nics %||% list()) > 0L, logical(1)))
if (!has_nics) {
  cat("SKIP: merged snapshot carries no interface inventory\n")
  q("no", 0, FALSE)
}

cat("Snapshot nodes:", length(snapshot$nodes), "\n")

# Model build must complete in a reasonable time for a production snapshot.
build_time <- system.time(m <- cops_network_build(snapshot))
cat("cops_network_build() elapsed:", as.numeric(build_time["elapsed"]), "s\n")
expect_lt(as.numeric(build_time["elapsed"]), 15,
          "cops_network_build() should complete in under 15 seconds")
expect(!is.null(m$interfaces) && length(m$interfaces) > 0, "model must contain interfaces")
expect(!is.null(m$subnets) && length(m$subnets) > 0, "model must contain subnets")
expect(!is.null(m$tree_index), "model must contain a tree_index")
expect(!is.null(m$findings_by_subnet), "model must contain findings_by_subnet")

# Tree traversal: root -> cluster -> subnet -> host -> interface -> IP.
root <- cops_network_tree_root(m)
expect(length(root) > 0, "tree root must contain at least one zone")

find_path <- function(model, id, depth_left) {
  if (depth_left == 0) return(list(id))
  children <- cops_network_tree_children(model, id)
  if (length(children) == 0) return(NULL)
  for (ch in children) {
    sub <- find_path(model, ch$id, depth_left - 1)
    if (!is.null(sub)) return(c(ch$id, sub))
  }
  NULL
}

# Start at the first zone (depth 5 covers zone -> cluster -> subnet -> host -> interface -> ip).
first_zone <- root[[1]]$id
path <- find_path(m, first_zone, 5)
expect(!is.null(path) && length(path) >= 5,
       "must be able to traverse zone -> cluster -> subnet -> host -> interface -> ip")

detail <- cops_network_tree_node_detail(m, tail(path, 1)[[1]])
expect(!is.null(detail$type) && detail$type == "ip",
       "leaf detail must be of type ip")
expect(!is.null(detail$fields) && length(detail$fields) > 0,
       "ip detail must contain fields")

# Search indexes must cover hostnames, IPs, and CIDRs.  The hostname is
# taken from the live snapshot because agent-first identity normalizes
# inventory names (e.g. node361 -> node361t) — a hardcoded name goes stale.
known_host <- cops_net_or(m$interfaces[[1]]$hostname, "")
host_hits <- cops_network_tree_search(m, known_host)
expect(length(host_hits) > 0, "search for a known hostname must return hits")

# Find an IP leaf by searching for a dotted prefix.
ip_hits <- cops_network_tree_search(m, "192.168.210")
expect(length(ip_hits) > 0, "search for an IP prefix must return hits")

# CIDR search.
first_cidr <- names(m$subnets)[1]
cidr_hits <- cops_network_tree_search(m, first_cidr)
expect(length(cidr_hits) > 0, "search for a known CIDR must return hits")

# Lazy child payloads are small.
clusters <- cops_network_tree_children(m, root[[1]]$id)
clusters_json <- jsonlite::toJSON(clusters, auto_unbox = TRUE, null = "null")
expect_lt(length(charToRaw(as.character(clusters_json))), 50000,
          "a single child-level JSON payload should be < 50 KB")

# Expand-all returns a bounded tree (at most 5000 nodes by default).
full <- cops_network_tree_full(m)
expect(!is.null(full), "cops_network_tree_full() must return a list")

cat("network tree tests: OK\n")
