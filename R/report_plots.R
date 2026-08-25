

ksl_plot_lifecycle_priority <- function(nodes_dt) {
  if (nrow(nodes_dt) == 0) return(plotly::plot_ly() %>% layout(title = "No data"))
  d <- as.data.frame(nodes_dt)
  d$util_score <- ksl_an_numeric(d$cpu_pct)
  d$risk_score <- ksl_an_numeric(100 - d$evaluation_score)
  d$power <- ksl_an_numeric(d$power_w)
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
