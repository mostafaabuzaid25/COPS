#!/usr/bin/env Rscript
# Generate docs/infographics/network-topology-data-flow.svg from the
# network-topology.md "Data Flow" text diagram.  Pure base R graphics.

out_file <- file.path(dirname(dirname(getwd())), "infographics", "network-topology-data-flow.svg")
if (Sys.getenv("COPS_INF_OUT") != "") out_file <- Sys.getenv("COPS_INF_OUT")

steps <- list(
  list(title = "SSH / OS",
       desc = "COPS_SSH_PROBE, ip/ethtool/bridge/bonding/nmcli/resolv.conf/hostname/lldp"),
  list(title = "Network Collector",
       desc = "cops_parse_ssh_inventory, R/network.R"),
  list(title = "Normalization",
       desc = "CIDR parsing, interface classification, route/gateway/VLAN/BMC/LLDP normalization"),
  list(title = "Subnet / Interface / Route Model",
       desc = "per-node and global data frames, indexes, tree_index, findings maps"),
  list(title = "Lightweight Flow Model",
       desc = "cached NOC flow, lazy subnet children, tables, health findings"),
  list(title = "Dashboard + Topology + Tables + Reports",
       desc = "")
)

# Canvas dimensions (abstract coordinate space)
W <- 100
H <- 120

desc_width <- 48
line_height <- 2.2
pad_y <- 1.4
box_w <- 80
title_cex <- 0.9
desc_cex <- 0.65

wrap_text <- function(text, width = desc_width) {
  if (!nzchar(text)) return(character())
  strwrap(text, width = width)
}

box_height <- function(desc) {
  desc_lines <- wrap_text(desc)
  n_desc <- length(desc_lines)
  # title line + a small gap + description lines, plus padding top/bottom
  (1 + 0.4 + max(n_desc, 0.5)) * line_height + 2 * pad_y
}

heights <- vapply(steps, function(s) box_height(s$desc), numeric(1))
arrow_h <- 4

total_h <- sum(heights) + arrow_h * (length(steps) - 1)
y_top <- (H + total_h) / 2

svg(out_file, width = 8, height = 10)
par(mai = c(0, 0, 0, 0))
plot.new()
plot.window(xlim = c(0, W), ylim = c(0, H), xaxs = "i", yaxs = "i")

draw_box <- function(x, y, title, desc, fill = "#f2f2f2", border = "#333333") {
  desc_lines <- wrap_text(desc)
  h <- box_height(desc)
  rect(x - box_w/2, y - h/2, x + box_w/2, y + h/2,
       col = fill, border = border, lwd = 0.8)
  text(x, y + h/2 - pad_y - line_height/2, title,
       cex = title_cex, font = 2, adj = c(0.5, 0.5))
  if (length(desc_lines)) {
    for (i in seq_along(desc_lines)) {
      text(x, y + h/2 - pad_y - line_height * (1.5 + i),
           desc_lines[i], cex = desc_cex, adj = c(0.5, 0.5))
    }
  }
  h
}

x <- W / 2
y <- y_top
for (i in seq_along(steps)) {
  h <- draw_box(x, y, steps[[i]]$title, steps[[i]]$desc)
  if (i < length(steps)) {
    y_bottom <- y - h/2
    arrows(x, y_bottom, x, y_bottom - arrow_h,
           code = 2, length = 0.08, lwd = 0.8, col = "#333333")
    y <- y_bottom - arrow_h - heights[i + 1] / 2
  }
}

dev.off()

svg_lines <- readLines(out_file)
idx <- grep("^<svg ", svg_lines)
if (length(idx) > 0) {
  svg_lines <- append(svg_lines, "<title>Network topology data flow</title>", after = idx[1])
  writeLines(svg_lines, out_file)
}

message("Wrote ", out_file)
