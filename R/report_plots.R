# report_plots.R — print-safe figures and architecture diagram

library(ggplot2)
library(data.table)
library(htmltools)

.cops_report_colors <- c(
  navy = "#0A304E", blue = "#2166D1", cyan = "#53A8E2", green = "#18864B",
  amber = "#B56B00", red = "#C91F37", gray = "#687789", light = "#E8EEF5"
)

cops_rep_theme <- function(base_size = 11) {
  theme_minimal(base_size = base_size) +
    theme(
      plot.title = element_text(face = "bold", colour = .cops_report_colors[["navy"]], size = base_size + 3),
      plot.subtitle = element_text(colour = .cops_report_colors[["gray"]], size = base_size),
      axis.title = element_text(colour = "#25364A"),
      axis.text = element_text(colour = "#25364A"),
      panel.grid.minor = element_blank(),
      panel.grid.major.y = element_blank(),
      legend.position = "bottom",
      plot.caption = element_text(hjust = 0, colour = .cops_report_colors[["gray"]])
    )
}

cops_plot_empty <- function(title, detail = "No observed records for this view.") {
  ggplot() + annotate("text", x = 0, y = 0, label = detail, colour = .cops_report_colors[["gray"]]) +
    xlim(-1, 1) + ylim(-1, 1) + labs(title = title) + theme_void() +
    theme(plot.title = element_text(face = "bold", colour = .cops_report_colors[["navy"]]))
}

cops_plot_rec_severity <- function(recs_dt) {
  if (!nrow(recs_dt)) return(cops_plot_empty("Active recommendations"))
  d <- recs_dt[, .N, by = .(severity = as.character(severity))]
  levels <- c("CRITICAL", "HIGH", "MEDIUM", "LOW", "INFORMATIONAL")
  d[, severity := factor(severity, levels = rev(levels))]
  colors <- c(CRITICAL = .cops_report_colors[["red"]], HIGH = "#E66A30", MEDIUM = .cops_report_colors[["amber"]],
              LOW = .cops_report_colors[["blue"]], INFORMATIONAL = .cops_report_colors[["gray"]])
  ggplot(d, aes(N, severity, fill = severity)) + geom_col(width = 0.66, show.legend = FALSE) +
    geom_text(aes(label = N), hjust = -0.15, size = 3.5) +
    scale_fill_manual(values = colors, drop = FALSE) + scale_x_continuous(expand = expansion(mult = c(0, 0.12))) +
    labs(title = "Active recommendation severity", subtitle = sprintf("%s observed recommendations in the merged snapshot", sum(d$N)),
         x = "Recommendations", y = NULL) + cops_rep_theme()
}

cops_plot_rec_by_rack <- function(rack_dt, top = 15L) {
  if (!nrow(rack_dt)) return(cops_plot_empty("Recommendations by rack"))
  d <- copy(rack_dt)[order(-rec_count)][seq_len(min(.N, top))]
  long <- melt(d, id.vars = "rack", measure.vars = c("rec_critical", "rec_high", "rec_medium", "rec_low"),
               variable.name = "severity", value.name = "count")
  long[, rack := factor(rack, levels = rev(d$rack))]
  long[, severity := factor(severity, levels = c("rec_low", "rec_medium", "rec_high", "rec_critical"),
                            labels = c("Low", "Medium", "High", "Critical"))]
  ggplot(long, aes(count, rack, fill = severity)) + geom_col(width = 0.7) +
    scale_fill_manual(values = c(Low = .cops_report_colors[["blue"]], Medium = .cops_report_colors[["amber"]],
                                 High = "#E66A30", Critical = .cops_report_colors[["red"]])) +
    labs(title = "Recommendation concentration by rack", subtitle = sprintf("Top %s racks by total active findings", nrow(d)),
         x = "Recommendations", y = NULL, fill = "Severity") + cops_rep_theme()
}

cops_plot_rack_heatmap <- function(rack_dt) {
  if (!nrow(rack_dt)) return(cops_plot_empty("Rack reachability"))
  long <- melt(rack_dt, id.vars = "rack", measure.vars = c("online_pct", "ssh_pct", "bmc_pct"),
               variable.name = "path", value.name = "percent")
  long[, path := factor(path, levels = c("online_pct", "ssh_pct", "bmc_pct"),
                        labels = c("Power on", "SSH", "BMC"))]
  ggplot(long, aes(path, factor(rack), fill = percent)) + geom_tile(colour = "white", linewidth = 0.4) +
    geom_text(aes(label = sprintf("%.0f", percent)), size = 2.7) +
    scale_fill_gradient2(low = "#F3B5BE", mid = "#FFF1C2", high = "#BDE7CE", midpoint = 70,
                         limits = c(0, 100), na.value = "#E5EAF0") +
    labs(title = "Rack-level collection reachability", subtitle = "Percent of managed assets in each rack; power is an observed state, not service availability",
         x = NULL, y = "Rack", fill = "%") + cops_rep_theme(10)
}

cops_plot_type_distribution <- function(nodes_dt) {
  if (!nrow(nodes_dt)) return(cops_plot_empty("Managed asset composition"))
  d <- nodes_dt[, .N, by = profile][order(N)]
  d[, profile := factor(profile, levels = profile)]
  d[, server_class := vapply(as.character(profile),
                             cops_profile_is_managed, logical(1))]
  ggplot(d, aes(N, profile, fill = server_class)) +
    geom_col(width = 0.68, show.legend = FALSE) + geom_text(aes(label = N), hjust = -0.15, size = 3.3) +
    scale_fill_manual(values = c(`TRUE` = .cops_report_colors[["blue"]], `FALSE` = .cops_report_colors[["gray"]])) +
    scale_x_continuous(expand = expansion(mult = c(0, 0.12))) +
    labs(title = "Managed asset composition", subtitle = sprintf("%s assets; blue denotes server-class types included in lifecycle screening", nrow(nodes_dt)),
         x = "Assets", y = NULL) + cops_rep_theme()
}

cops_plot_cluster_summary <- function(cluster_dt) {
  if (!nrow(cluster_dt)) return(cops_plot_empty("Server availability by assignment group"))
  d <- copy(cluster_dt)[order(servers)]
  d[, offline_or_unknown := pmax(servers - online, 0)]
  long <- melt(d, id.vars = "cluster", measure.vars = c("online", "offline_or_unknown"),
               variable.name = "state", value.name = "servers")
  long[, cluster := factor(cluster, levels = d$cluster)]
  long[, state := factor(state, levels = c("offline_or_unknown", "online"), labels = c("Not on / unknown", "On"))]
  ggplot(long, aes(servers, cluster, fill = state)) + geom_col(width = 0.68) +
    scale_fill_manual(values = c("On" = .cops_report_colors[["green"]], "Not on / unknown" = .cops_report_colors[["gray"]])) +
    labs(title = "Server power observation by assignment group", subtitle = "Counts include explicit off states and missing/unknown power observations",
         x = "Server assets", y = NULL, fill = NULL) + cops_rep_theme()
}

cops_plot_coverage <- function(coverage) {
  if (!nrow(coverage)) return(cops_plot_empty("Data coverage"))
  d <- copy(coverage)[order(pct)]
  d[, field := factor(field, levels = field)]
  d[, band := cut(pct, breaks = c(-Inf, 59.999, 79.999, Inf), labels = c("Below 60%", "60–79%", "80%+"))]
  ggplot(d, aes(pct, field, fill = band)) + geom_col(width = 0.68) +
    geom_text(aes(label = sprintf("%d/%d", present, total)), hjust = -0.08, size = 3) +
    scale_fill_manual(values = c("Below 60%" = .cops_report_colors[["red"]], "60–79%" = .cops_report_colors[["amber"]],
                                 "80%+" = .cops_report_colors[["green"]])) +
    scale_x_continuous(limits = c(0, 110), breaks = c(0, 25, 50, 75, 100)) +
    labs(title = "Inventory and telemetry coverage", subtitle = "Denominators differ by cohort and are shown on every bar",
         x = "Coverage (%)", y = NULL, fill = "Coverage") + cops_rep_theme(10)
}

cops_plot_cluster_capacity <- function(cluster_dt) {
  if (!nrow(cluster_dt)) return(cops_plot_empty("Observed capacity by assignment group"))
  long <- melt(copy(cluster_dt), id.vars = "cluster", measure.vars = c("cpu_cores", "memory_total_gb", "gpu_count"),
               variable.name = "capacity", value.name = "value")
  long[, capacity := factor(capacity, levels = c("cpu_cores", "memory_total_gb", "gpu_count"),
                            labels = c("CPU cores", "Memory (GB)", "GPUs"))]
  ggplot(long, aes(value, reorder(cluster, value), fill = capacity)) + geom_col(show.legend = FALSE, width = 0.67) +
    facet_wrap(~capacity, scales = "free_x", ncol = 1) +
    scale_fill_manual(values = c("CPU cores" = .cops_report_colors[["blue"]], "Memory (GB)" = .cops_report_colors[["cyan"]],
                                 "GPUs" = .cops_report_colors[["red"]])) +
    labs(title = "Observed server capacity by assignment group", subtitle = "Sums exclude missing inventory values; read each panel on its own scale",
         x = "Observed capacity", y = NULL) + cops_rep_theme(10)
}

cops_plot_cluster_telemetry <- function(nodes_dt) {
  d <- nodes_dt[retirement_eligible == TRUE]
  long <- melt(d, id.vars = c("hostname", "cluster"), measure.vars = c("cpu_pct", "memory_pct", "allocation_pct"),
               variable.name = "metric", value.name = "percent", na.rm = TRUE)
  counts <- long[, .N, by = .(cluster, metric)]
  keep <- counts[N >= 5, unique(cluster)]
  long <- long[cluster %in% keep]
  if (!nrow(long)) return(cops_plot_empty("Cross-sectional telemetry by assignment group"))
  long[, metric := factor(metric, levels = c("cpu_pct", "memory_pct", "allocation_pct"),
                          labels = c("CPU utilization", "Memory utilization", "Scheduler allocation"))]
  ggplot(long, aes(reorder(cluster, percent, median, na.rm = TRUE), percent, fill = metric)) +
    geom_boxplot(outlier.alpha = 0.25, linewidth = 0.35) + coord_flip() +
    facet_wrap(~metric, ncol = 1) + scale_fill_manual(values = c("CPU utilization" = .cops_report_colors[["blue"]],
      "Memory utilization" = .cops_report_colors[["cyan"]], "Scheduler allocation" = .cops_report_colors[["amber"]]), guide = "none") +
    labs(title = "Cross-sectional server telemetry", subtitle = "Groups with at least five observations; boxes show median and interquartile range",
         x = NULL, y = "Percent") + cops_rep_theme(10)
}

cops_plot_lifecycle_classes <- function(nodes_dt) {
  d <- nodes_dt[retirement_eligible == TRUE, .N, by = retirement_class][order(N)]
  if (!nrow(d)) return(cops_plot_empty("Lifecycle screening result"))
  colors <- c("Retain" = .cops_report_colors[["green"]], "Retain / Monitor" = .cops_report_colors[["blue"]],
              "Lifecycle Review" = .cops_report_colors[["amber"]], "Retirement Review" = .cops_report_colors[["red"]],
              "Remediate Before Lifecycle Decision" = "#E66A30", "Insufficient Evidence" = .cops_report_colors[["gray"]])
  d[, retirement_class := factor(retirement_class, levels = retirement_class)]
  ggplot(d, aes(N, retirement_class, fill = retirement_class)) + geom_col(width = 0.66, show.legend = FALSE) +
    geom_text(aes(label = N), hjust = -0.15, size = 3.3) + scale_fill_manual(values = colors) +
    scale_x_continuous(expand = expansion(mult = c(0, 0.14))) +
    labs(title = "Lifecycle decision-support screen", subtitle = "Classification is conservative; incomplete records are not scored as retirement candidates",
         x = "Server assets", y = NULL) + cops_rep_theme()
}

cops_plot_lifecycle_priority <- function(nodes_dt) {
  d <- nodes_dt[retirement_eligible == TRUE & is.finite(evaluation_score) & is.finite(allocation_pct)]
  if (!nrow(d)) return(cops_plot_empty("Lifecycle score and scheduler allocation"))
  ggplot(d, aes(allocation_pct, evaluation_score, colour = retirement_class, shape = sensitivity_stable)) +
    geom_point(alpha = 0.72, size = 2.1) +
    geom_hline(yintercept = c(45, 60, 75), linetype = "dashed", colour = "#B8C1CC", linewidth = 0.35) +
    scale_colour_manual(values = c("Retain" = .cops_report_colors[["green"]], "Retain / Monitor" = .cops_report_colors[["blue"]],
      "Lifecycle Review" = .cops_report_colors[["amber"]], "Retirement Review" = .cops_report_colors[["red"]],
      "Remediate Before Lifecycle Decision" = "#E66A30", "Insufficient Evidence" = .cops_report_colors[["gray"]])) +
    labs(title = "Lifecycle score versus current scheduler allocation", subtitle = sprintf("%s server observations with both fields; allocation is a point-in-time measure", nrow(d)),
         x = "Scheduler allocation in snapshot (%)", y = "Evidence-weighted retention score", colour = "Screen", shape = "Weight sensitivity") +
    cops_rep_theme(10)
}

cops_plot_descriptive_intervals <- function(descriptive_dt) {
  d <- descriptive_dt[is.finite(median)]
  if (!nrow(d)) return(cops_plot_empty("Observed telemetry medians"))
  d[, metric := factor(metric, levels = rev(metric))]
  ggplot(d, aes(median, metric)) + geom_errorbarh(aes(xmin = q1, xmax = q3), height = 0.22,
                                                  colour = .cops_report_colors[["cyan"]], linewidth = 2.2) +
    geom_errorbarh(aes(xmin = median_ci_low, xmax = median_ci_high), height = 0.12,
                   colour = .cops_report_colors[["navy"]], linewidth = 0.8) +
    geom_point(colour = .cops_report_colors[["red"]], size = 2.5) +
    labs(title = "Observed telemetry distribution summaries", subtitle = "Dot: median; thick line: interquartile range; thin line: bootstrap interval for the snapshot median",
         x = "Metric value (units differ by row)", y = NULL) + cops_rep_theme(10)
}

cops_report_architecture_ui <- function(rp) {
  node <- function(title, detail, class = "") div(class = paste("arch-node", class), strong(title), span(detail))
  browsable(div(class = "architecture-flow",
    div(class = "arch-column", node("IPMI / BMC", "power · thermals · SEL"), node("SSH inventory", "hardware · OS · utilization"), node("Slurm", "state · allocation · jobs")),
    div(class = "arch-arrow", HTML("&#8594;")),
    div(class = "arch-column", node("COPS merged snapshot", sprintf("%s assets · generated %s", rp$node_count, rp$data_generated_at), "primary")),
    div(class = "arch-arrow", HTML("&#8594;")),
    div(class = "arch-column", node("Fleet and cluster profile", "capacity · reachability · findings"), node("Lifecycle screen", "evidence · sensitivity · confidence"))
  ))
}
