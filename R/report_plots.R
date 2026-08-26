# report_plots.R — interactive plotly charts for the Data Center Report

library(plotly)
library(ggplot2)

# Consistent COPS semantic palette
.cops_report_palette <- list(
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

cops_rep_theme <- function(plt) {
  plt +
    theme_minimal() +
    theme(
      plot.background = element_rect(fill = "#1E2125", colour = NA),
      panel.background = element_rect(fill = "#252A2E", colour = NA),
      panel.grid.major = element_line(colour = .cops_report_palette$grid, size = 0.2),
      panel.grid.minor = element_blank(),
      text = element_text(colour = .cops_report_palette$text),
      axis.text = element_text(colour = .cops_report_palette$text),
      axis.title = element_text(colour = .cops_report_palette$text),
      legend.text = element_text(colour = .cops_report_palette$text),
      legend.title = element_text(colour = .cops_report_palette$text),
      plot.title = element_text(colour = .cops_report_palette$text, size = 14, face = "bold"),
      plot.subtitle = element_text(colour = .cops_report_palette$text, size = 10)
    )
}

cops_plot_rec_severity <- function(recs_dt) {
  if (nrow(recs_dt) == 0) return(plotly::plot_ly(type = "bar") %>% layout(title = "No recommendations"))
  counts <- recs_dt[, .(n = .N), by = severity][order(-n)]
  counts$color <- c("CRITICAL" = .cops_report_palette$critical,
                    "HIGH" = .cops_report_palette$high,
                    "MEDIUM" = .cops_report_palette$medium,
                    "LOW" = .cops_report_palette$low,
                    "INFORMATIONAL" = .cops_report_palette$info)[as.character(counts$severity)]
  plot_ly(counts, x = ~severity, y = ~n, type = "bar",
          marker = list(color = ~color), text = ~n, textposition = "outside") %>%
    layout(title = "Recommendation Severity",
           xaxis = list(title = "", color = .cops_report_palette$text),
           yaxis = list(title = "Count", color = .cops_report_palette$text),
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .cops_report_palette$text),
           margin = list(t = 40))
}

cops_plot_rec_by_rack <- function(rack_dt, top = 15) {
  if (nrow(rack_dt) == 0) return(plotly::plot_ly(type = "bar") %>% layout(title = "No rack data"))
  d <- rack_dt[order(-rec_critical, -rec_count)][seq_len(min(top, .N))]
  d$rack <- factor(d$rack, levels = d$rack[order(d$rec_critical + d$rec_high)])
  plot_ly(d, y = ~rack, x = ~rec_critical, type = "bar", name = "Critical",
          marker = list(color = .cops_report_palette$critical),
          text = ~rec_critical, textposition = "inside") %>%
    add_trace(x = ~rec_high, name = "High", marker = list(color = .cops_report_palette$high),
              text = ~rec_high, textposition = "inside") %>%
    add_trace(x = ~rec_medium + rec_low, name = "Other", marker = list(color = .cops_report_palette$low),
              text = ~rec_medium + rec_low, textposition = "inside") %>%
    layout(barmode = "stack",
           title = "Recommendations by Rack",
           xaxis = list(title = "Recommendations", color = .cops_report_palette$text),
           yaxis = list(title = "", color = .cops_report_palette$text),
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .cops_report_palette$text),
           margin = list(t = 40),
           legend = list(orientation = "h", y = -0.15))
}

cops_plot_rack_heatmap <- function(rack_dt) {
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
          colorbar = list(title = "%", tickfont = list(color = .cops_report_palette$text))) %>%
    layout(title = "Rack Reachability Heatmap",
           xaxis = list(title = "", color = .cops_report_palette$text),
           yaxis = list(title = "", color = .cops_report_palette$text),
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .cops_report_palette$text),
           margin = list(t = 40))
}

cops_plot_type_distribution <- function(nodes_dt) {
  if (nrow(nodes_dt) == 0) return(plotly::plot_ly(type = "pie") %>% layout(title = "No data"))
  counts <- nodes_dt[, .(n = .N), by = type][order(-n)]
  plot_ly(counts, labels = ~type, values = ~n, type = "pie",
          hole = 0.4, marker = list(colors = RColorBrewer::brewer.pal(min(8, max(1, nrow(counts))), "Set2"))) %>%
    layout(title = "Device Type Distribution",
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .cops_report_palette$text),
           margin = list(t = 40),
           showlegend = TRUE,
           legend = list(orientation = "v", x = 1, y = 0.5))
}

cops_plot_cluster_summary <- function(cluster_dt) {
  if (nrow(cluster_dt) == 0) return(plotly::plot_ly(type = "bar") %>% layout(title = "No cluster data"))
  d <- cluster_dt[order(-devices)]
  plot_ly(d, x = ~cluster, y = ~devices, type = "bar", name = "Devices",
          marker = list(color = .cops_report_palette$healthy),
          text = ~devices, textposition = "outside") %>%
    add_trace(y = ~online, name = "Online", marker = list(color = .cops_report_palette$low),
              text = ~online, textposition = "outside") %>%
    layout(barmode = "group",
           title = "Cluster Device Counts",
           xaxis = list(title = "", color = .cops_report_palette$text),
           yaxis = list(title = "Nodes", color = .cops_report_palette$text),
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .cops_report_palette$text),
           margin = list(t = 40),
           legend = list(orientation = "h", y = -0.15))
}

cops_plot_coverage <- function(coverage) {
  d <- coverage[order(pct)]
  d$color <- ifelse(d$pct >= 90, .cops_report_palette$healthy,
             ifelse(d$pct >= 50, .cops_report_palette$warning,
                    .cops_report_palette$critical))
  plot_ly(d, x = ~pct, y = ~field, type = "bar", orientation = "h",
          marker = list(color = ~color), text = ~paste0(pct, "%"), textposition = "outside") %>%
    layout(title = "Data Collection Coverage",
           xaxis = list(title = "Coverage %", range = c(0, 105), color = .cops_report_palette$text),
           yaxis = list(title = "", color = .cops_report_palette$text),
           paper_bgcolor = "#1E2125", plot_bgcolor = "#252A2E",
           font = list(color = .cops_report_palette$text),
           margin = list(t = 40, l = 160))
}

cops_plot_lifecycle_priority <- function(nodes_dt) {
  if (nrow(nodes_dt) == 0) return(plotly::plot_ly() %>% layout(title = "No data"))
  d <- as.data.frame(nodes_dt)
  d$util_score <- cops_an_numeric(d$cpu_pct)
  d$risk_score <- cops_an_numeric(100 - d$evaluation_score)
  d$power <- cops_an_numeric(d$power_w)
  d$hostname <- d$hostname
  d$retirement_class <- d$retirement_class
  d <- d[!is.na(d$util_score) & !is.na(d$risk_score), ]
  if (nrow(d) == 0) return(plotly::plot_ly() %>% layout(title = "No scored nodes"))

  class_colors <- c(
    "Retain" = "#10b981", "Monitor" = "#3b82f6",
    "Optimize" = "#f59e0b", "Consolidation Candidate" = "#f97316",
    "Plan Replacement" = "#dc2626", "High Retirement Priority" = "#991b1b"
  )
  d$color <- class_colors[d$retirement_class]
  d$color[is.na(d$color)] <- "#6b7280"

  plot_ly(d, x = ~util_score, y = ~risk_score, type = "scatter", mode = "markers",
          marker = list(size = ~pmin(pmax(power / 10, 8), 40), color = ~color, opacity = 0.8),
          text = ~paste("Host:", hostname, "<br>Class:", retirement_class, "<br>Power:", power, "W"),
          hoverinfo = "text") %>%
    layout(
      title = "Retirement Priority Matrix",
      xaxis = list(title = "Utilization (CPU %)", range = c(0, 100)),
      yaxis = list(title = "Lifecycle Risk (100 - Score)", range = c(0, 100)),
      shapes = list(
        list(type = "line", x0 = 50, x1 = 50, y0 = 0, y1 = 100, line = list(color = "#9ca3af", dash = "dash")),
        list(type = "line", x0 = 0, x1 = 100, y0 = 50, y1 = 50, line = list(color = "#9ca3af", dash = "dash"))
      ),
      margin = list(t = 40)
    )
}
