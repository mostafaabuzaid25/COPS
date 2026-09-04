#!/usr/bin/env Rscript
# Generate docs/infographics/collection-fanout.svg from the Collector fan-out
# sequence documented in docs/collectors.md.  Pure base R graphics; no extra
# packages required.

out_file <- file.path(dirname(dirname(getwd())), "infographics", "collection-fanout.svg")
if (Sys.getenv("COPS_INF_OUT") != "") out_file <- Sys.getenv("COPS_INF_OUT")

# Canvas coordinates
W <- 100
H <- 100
svg(out_file, width = 9, height = 7)
par(mai = c(0, 0, 0, 0))
plot.new()
plot.window(xlim = c(0, W), ylim = c(0, H), xaxs = "i", yaxs = "i")

# Participant positions (x axis)
participants <- list(
  K = list(x = 15, label = "<COPS_MGMT>"),
  W = list(x = 50, label = "Generation-scoped\nWorkers"),
  T = list(x = 85, label = "Targets\n(BMC/Nodes)")
)
px <- vapply(participants, function(p) p$x, numeric(1))

# Helper: centered rectangle with text
draw_participant <- function(x, y, label, w = 18, h = 7,
                             fill = "#f2f2f2", border = "#333333") {
  rect(x - w/2, y - h/2, x + w/2, y + h/2,
       col = fill, border = border, lwd = 1)
  lines <- strsplit(label, "\\n")[[1]]
  y_off <- (length(lines) - 1) * 1.2
  for (i in seq_along(lines)) {
    text(x, y + y_off/2 - (i - 1) * 2.4, lines[i],
         cex = 0.75, font = 1, adj = c(0.5, 0.5))
  }
}

# Helper: vertical dashed lifeline
draw_lifeline <- function(x, y_top, y_bottom = 5) {
  segments(x, y_top, x, y_bottom, lty = "dashed", col = "#555555", lwd = 0.8)
}

# Helper: horizontal arrow with label
draw_message <- function(x1, x2, y, label, return_arrow = FALSE, self = FALSE) {
  if (self) {
    # U-shaped self-message
    x_off <- 4
    y_drop <- 3.5
    segments(x1, y, x1 + x_off, y, col = "#333333", lwd = 0.8)
    segments(x1 + x_off, y, x1 + x_off, y - y_drop, col = "#333333", lwd = 0.8)
    arrows(x1 + x_off, y - y_drop, x1, y - y_drop,
           code = 2, length = 0.08, col = "#333333", lwd = 0.8)
    text(x1 + x_off + 1.5, y - y_drop/2, label,
         cex = 0.65, adj = c(0, 0.5), col = "#333333")
  } else {
    lty <- if (return_arrow) "dashed" else "solid"
    arrows(x1, y, x2, y, code = 2, length = 0.08,
           lty = lty, col = "#333333", lwd = 0.8)
    text((x1 + x2) / 2, y + 1.6, label,
         cex = 0.65, adj = c(0.5, 0), col = "#333333")
  }
}

# Draw participants and lifelines
y_participants <- 91
for (p in participants) {
  draw_participant(p$x, y_participants, p$label)
  draw_lifeline(p$x, y_participants - 3.5)
}

# Layout constants
y <- 81  # first message y

# K self: Read credentials
draw_message(px["K"], px["K"], y, "Read bmc_creds.json (root-only)", self = TRUE)
y <- y - 8

# K -> W: fan-out
draw_message(px["K"], px["W"], y, "bounded parallel fan-out with run ID")
y <- y - 6

# Parallel block: draw frame first, then messages inside
par_top <- y + 3
par_bottom <- y - 18
rect(px["W"] - 3, par_bottom, px["T"] + 3, par_top,
     border = "#777777", lty = "dotted", lwd = 1)
text(px["W"] - 2.5, par_top - 1.2, "par 24 parallel workers",
     cex = 0.65, adj = c(0, 1), col = "#555555")

messages <- c(
  "Redfish /redfish/v1/Systems power",
  "Redfish thermal + fans",
  "ipmitool sel elist last 50 (fallback)",
  "Redfish FRU / ipmitool fru (fallback)"
)
y <- par_top - 6  # start messages below the block label
for (m in messages) {
  draw_message(px["W"], px["T"], y, m)
  y <- y - 4.2
}
y <- par_bottom - 4

# Returns
draw_message(px["T"], px["W"], y, "Results", return_arrow = TRUE)
y <- y - 6
draw_message(px["W"], px["K"], y, "raw/run-id JSON per node", return_arrow = TRUE)
y <- y - 7

# Alt block
alt_top <- y + 2
alt_bottom <- y - 4.5
rect(px["K"] - 9, alt_bottom, px["K"] + 9, alt_top,
     border = "#777777", lty = "dashed", lwd = 1)
text(px["K"] - 8.5, alt_top - 1, "alt worker missing or parent timeout",
     cex = 0.65, adj = c(0, 1), col = "#555555")
draw_message(px["K"], px["K"], y - 1, "write explicit failure record; state = partial", self = TRUE)
y <- alt_bottom - 5

# K self: merge
draw_message(px["K"], px["K"], y, "cops_merge_collection()", self = TRUE)
y <- y - 8

# Note over K
note_text <- "Per-source state files updated\nProgress throttled at 350ms"
note_w <- 34
note_h <- 6
rect(px["K"] - note_w/2, y - note_h/2, px["K"] + note_w/2, y + note_h/2,
     col = "#fff8dc", border = "#777777", lwd = 0.8)
note_lines <- strsplit(note_text, "\\n")[[1]]
for (i in seq_along(note_lines)) {
  text(px["K"], y + (length(note_lines) - 1) - (i - 1) * 2.2, note_lines[i],
       cex = 0.65, adj = c(0.5, 0.5), col = "#333333")
}
# small folded corner for note style
segments(px["K"] + note_w/2 - 2, y + note_h/2,
         px["K"] + note_w/2, y + note_h/2 - 2,
         col = "#777777", lwd = 0.6)

dev.off()

# Base R's svg() device does not write an accessible <title>. Insert one so the
# documentation SVG accessibility test passes.
svg_lines <- readLines(out_file)
idx <- grep("^<svg ", svg_lines)
if (length(idx) > 0) {
  svg_lines <- append(svg_lines, "<title>Collector fan-out sequence</title>", after = idx[1])
  writeLines(svg_lines, out_file)
}

message("Wrote ", out_file)
