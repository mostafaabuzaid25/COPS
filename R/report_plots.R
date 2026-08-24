# report_plots.R — interactive plotly charts for the Data Center Report

library(plotly)
library(ggplot2)

# Consistent COPS semantic palette
.ksl_report_palette <- list(
  critical = "#E74C3C",
  high = "#E67E22",
  medium = "#F1C40F",
  low = "#3498DB",
  info = "#7F8C8D",
  healthy = "#2ECC71",
  warning = "#F1C40F",
  unknown = "#95A5A6",
  text = "#EAEAEA",
  grid = "#3A3F44"
)

ksl_rep_theme <- function(plt) {
  plt +
    theme_minimal() +
    theme(
      plot.background = element_rect(fill = "#1E2125", colour = NA),
      panel.background = element_rect(fill = "#252A2E", colour = NA),
      panel.grid.major = element_line(colour = .ksl_report_palette$grid, size = 0.2),
      panel.grid.minor = element_blank(),
      text = element_text(colour = .ksl_report_palette$text),
      axis.text = element_text(colour = .ksl_report_palette$text),
      axis.title = element_text(colour = .ksl_report_palette$text),
      legend.text = element_text(colour = .ksl_report_palette$text),
      legend.title = element_text(colour = .ksl_report_palette$text),
      plot.title = element_text(colour = .ksl_report_palette$text, size = 14, face = "bold"),
      plot.subtitle = element_text(colour = .ksl_report_palette$text, size = 10)
    )
}

ksl_plot_rec_severity <- function(recs_dt) {
  if (nrow(recs_dt) == 0) return(plotly::plot_ly(type = "bar") %>% layout(title = "No recommendations"))
  counts <- recs_dt[, .(n = .N), by = severity][order(-n)]
  counts$color <- c("CRITICAL" = .ksl_report_palette$critical,
                    "HIGH" = .ksl_report_palette$high,
                    "MEDIUM" = .ksl_report_palette$medium,
                    "LOW" = .ksl_report_palette$low,
                    "INFORMATIONAL" = .ksl_report_palette$info)[as.character(counts$severity)]
  plot_ly(counts, x = ~severity, y = ~n, type = "bar",
          marker = list(color = ~color), text = ~n, textposition = "outside") %>%
    layout(title = "Recommendation Severity",
           xaxis = list(title = "", color = .ksl_report_palette$text),
           yaxis = list(title = "Count", color = .ksl_report_palette$text),
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .ksl_report_palette$text),
           margin = list(t = 40))
}

ksl_plot_rec_by_rack <- function(rack_dt, top = 15) {
  if (nrow(rack_dt) == 0) return(plotly::plot_ly(type = "bar") %>% layout(title = "No rack data"))
  d <- rack_dt[order(-rec_critical, -rec_count)][seq_len(min(top, .N))]
  d$rack <- factor(d$rack, levels = d$rack[order(d$rec_critical + d$rec_high)])
  plot_ly(d, y = ~rack, x = ~rec_critical, type = "bar", name = "Critical",
          marker = list(color = .ksl_report_palette$critical),
          text = ~rec_critical, textposition = "inside") %>%
    add_trace(x = ~rec_high, name = "High", marker = list(color = .ksl_report_palette$high),
              text = ~rec_high, textposition = "inside") %>%
    add_trace(x = ~rec_medium + rec_low, name = "Other", marker = list(color = .ksl_report_palette$low),
              text = ~rec_medium + rec_low, textposition = "inside") %>%
    layout(barmode = "stack",
           title = "Recommendations by Rack",
           xaxis = list(title = "Recommendations", color = .ksl_report_palette$text),
           yaxis = list(title = "", color = .ksl_report_palette$text),
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .ksl_report_palette$text),
           margin = list(t = 40),
           legend = list(orientation = "h", y = -0.15))
}

ksl_plot_rack_heatmap <- function(rack_dt) {
  if (nrow(rack_dt) == 0) return(plotly::plot_ly(type = "heatmap") %>% layout(title = "No rack data"))
  d <- rack_dt[order(rack)]
  # Normalize each metric to 0-100 for heatmap
  d$online_s <- round(d$online_pct, 1)
  d$ssh_s <- round(d$ssh_pct, 1)
  d$bmc_s <- round(d$bmc_pct, 1)

  mat <- as.matrix(d[, .(online_s, ssh_s, bmc_s)])
  rownames(mat) <- d$rack
  colnames(mat) <- c("Online %", "SSH %", "BMC %")

  plot_ly(z = mat, x = colnames(mat), y = rownames(mat), type = "heatmap",
          colors = c("#E74C3C", "#F1C40F", "#2ECC71"),
          colorbar = list(title = "%", tickfont = list(color = .ksl_report_palette$text))) %>%
    layout(title = "Rack Reachability Heatmap",
           xaxis = list(title = "", color = .ksl_report_palette$text),
           yaxis = list(title = "", color = .ksl_report_palette$text),
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .ksl_report_palette$text),
           margin = list(t = 40))
}

ksl_plot_type_distribution <- function(nodes_dt) {
  if (nrow(nodes_dt) == 0) return(plotly::plot_ly(type = "pie") %>% layout(title = "No data"))
  counts <- nodes_dt[, .(n = .N), by = type][order(-n)]
  plot_ly(counts, labels = ~type, values = ~n, type = "pie",
          hole = 0.4, marker = list(colors = RColorBrewer::brewer.pal(min(8, max(1, nrow(counts))), "Set2"))) %>%
    layout(title = "Device Type Distribution",
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .ksl_report_palette$text),
           margin = list(t = 40),
           showlegend = TRUE,
           legend = list(orientation = "v", x = 1, y = 0.5))
}

ksl_plot_cluster_summary <- function(cluster_dt) {
  if (nrow(cluster_dt) == 0) return(plotly::plot_ly(type = "bar") %>% layout(title = "No cluster data"))
  d <- cluster_dt[order(-devices)]
  plot_ly(d, x = ~cluster, y = ~devices, type = "bar", name = "Devices",
          marker = list(color = .ksl_report_palette$healthy),
          text = ~devices, textposition = "outside") %>%
    add_trace(y = ~online, name = "Online", marker = list(color = .ksl_report_palette$low),
              text = ~online, textposition = "outside") %>%
    layout(barmode = "group",
           title = "Cluster Device Counts",
           xaxis = list(title = "", color = .ksl_report_palette$text),
           yaxis = list(title = "Nodes", color = .ksl_report_palette$text),
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .ksl_report_palette$text),
           margin = list(t = 40),
           legend = list(orientation = "h", y = -0.15))
}

ksl_plot_coverage <- function(coverage) {
  d <- coverage[order(pct)]
  d$color <- ifelse(d$pct >= 90, .ksl_report_palette$healthy,
             ifelse(d$pct >= 50, .ksl_report_palette$warning,
                    .ksl_report_palette$critical))
  plot_ly(d, x = ~pct, y = ~field, type = "bar", orientation = "h",
          marker = list(color = ~color), text = ~paste0(pct, "%"), textposition = "outside") %>%
    layout(title = "Data Collection Coverage",
           xaxis = list(title = "Coverage %", range = c(0, 105), color = .ksl_report_palette$text),
           yaxis = list(title = "", color = .ksl_report_palette$text),
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .ksl_report_palette$text),
           margin = list(t = 40, l = 160))
}
