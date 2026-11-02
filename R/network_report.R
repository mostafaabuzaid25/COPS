# network_report.R — branded self-contained HTML report for Network Topology

library(data.table)

# Report path helpers live in R/utils.R; ensure they are available when this
# file is sourced stand-alone (e.g. in the network report unit test).
if (!exists("cops_report_root", mode = "function")) {
  source("R/utils.R")
}
if (!exists("cops_public_report_publish_if_canonical", mode = "function")) {
  source("R/report_public.R")
}

.cops_netrep_colors <- c(
  navy = "#0A304E", blue = "#2166D1", cyan = "#53A8E2", green = "#18864B",
  amber = "#B56B00", red = "#C91F37", gray = "#687789", light = "#E8EEF5"
)

cops_netrep_num <- function(x, default = 0) {
  value <- suppressWarnings(as.numeric(x)[1L])
  if (!length(value) || !is.finite(value)) default else value
}

cops_netrep_text <- function(x, default = "") {
  value <- if (is.null(x) || !length(x)) default else trimws(as.character(x)[1L])
  if (is.na(value) || !nzchar(value)) default else value
}

cops_netrep_interval <- function(values, digits = 1) {
  values <- suppressWarnings(as.numeric(values))
  values <- values[is.finite(values)]
  if (!length(values)) return("—")
  q <- stats::quantile(values, c(0.25, 0.5, 0.75), na.rm = TRUE, names = FALSE)
  format_value <- function(value) format(round(value, digits), nsmall = digits,
                                          big.mark = ",", trim = TRUE, scientific = FALSE)
  sprintf("%s [%s–%s]", format_value(q[2L]), format_value(q[1L]), format_value(q[3L]))
}

cops_netrep_empty_findings <- function() {
  data.table(Level = character(), Category = character(), Message = character(),
             Recommendation = character(), Node = character(), IP = character(), Interface = character())
}

cops_network_report_prepare <- function(model, version = "1.0.0", generated_at = NULL) {
  if (is.null(model)) stop("A network model is required")
  if (is.null(generated_at) || !nzchar(generated_at)) {
    generated_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  }

  interfaces <- as.data.table(copy(model$interfaces_df))
  if (!nrow(interfaces)) {
    interfaces <- data.table(Hostname = character(), Cluster = character(), Rack = character(),
                             Interface = character(), Type = character(), State = character(),
                             Speed = character(), MTU = numeric(), MAC = character(), IPv4 = character(),
                             Prefix = numeric(), Subnet = character(), IPv6 = character(), VLAN = character(),
                             Bond = character(), Bridge = character(), Driver = character(), Gateway = character(),
                             Uplink = logical())
  }
  for (column in c("Hostname", "Cluster", "Rack", "Interface", "Type", "State", "Speed", "MAC",
                   "IPv4", "Subnet", "IPv6", "Bond", "Bridge", "Driver", "Gateway")) {
    if (!(column %in% names(interfaces))) interfaces[, (column) := ""]
    set(interfaces, which(is.na(interfaces[[column]])), column, "")
  }
  if (!("Uplink" %in% names(interfaces))) interfaces[, Uplink := FALSE]
  interfaces[, `:=`(
    Hostname = fifelse(nzchar(Hostname), Hostname, "Unknown host"),
    Cluster = fifelse(nzchar(Cluster), Cluster, "Not assigned"),
    Rack = fifelse(nzchar(Rack), Rack, "Not assigned"),
    Type = fifelse(nzchar(Type), Type, "Unknown"),
    StateGroup = fifelse(tolower(State) == "up", "Up",
                         fifelse(tolower(State) == "down", "Down", "Unknown"))
  )]

  subnets <- as.data.table(copy(model$subnets_df))
  if (!nrow(subnets)) {
    subnets <- data.table(Network = character(), CIDR = character(), `Subnet Mask` = character(),
                          Gateway = character(), VLAN = character(), Classification = character(),
                          `Node Count` = integer(), `Interface Count` = integer(),
                          `Cluster Count` = integer(), `Usable Hosts` = numeric())
  }
  for (column in c("Network", "CIDR", "Subnet Mask", "Gateway", "Classification")) {
    if (!(column %in% names(subnets))) subnets[, (column) := ""]
    set(subnets, which(is.na(subnets[[column]])), column, "")
  }
  for (column in c("Node Count", "Interface Count", "Cluster Count", "Usable Hosts")) {
    if (!(column %in% names(subnets))) subnets[, (column) := 0]
    subnets[, (column) := suppressWarnings(as.numeric(get(column)))]
  }
  subnets[, Classification := fifelse(nzchar(Classification), Classification, "Unknown")]
  subnets[, `Discovered address density %` := fifelse(`Usable Hosts` > 0,
    round(100 * `Node Count` / `Usable Hosts`, 2), NA_real_)]

  findings <- if (length(model$findings)) {
    rbindlist(lapply(model$findings, function(finding) data.table(
      Level = toupper(cops_netrep_text(finding$level, "INFO")),
      Category = cops_netrep_text(finding$category, "General"),
      Message = cops_netrep_text(finding$message),
      Recommendation = cops_netrep_text(finding$recommendation),
      Node = cops_netrep_text(finding$node),
      IP = cops_netrep_text(finding$ip),
      Interface = cops_netrep_text(finding$interface)
    )), fill = TRUE)
  } else cops_netrep_empty_findings()

  subnet_findings <- if (length(model$findings_by_subnet)) {
    rbindlist(lapply(names(model$findings_by_subnet), function(cidr) {
      item <- model$findings_by_subnet[[cidr]]
      data.table(CIDR = cidr, Critical = cops_netrep_num(item$critical),
                 Warning = cops_netrep_num(item$warning), Info = cops_netrep_num(item$info))
    }), fill = TRUE)
  } else data.table(CIDR = character(), Critical = numeric(), Warning = numeric(), Info = numeric())
  subnets <- merge(subnets, subnet_findings, by = "CIDR", all.x = TRUE, sort = FALSE)
  for (column in c("Critical", "Warning", "Info")) set(subnets, which(is.na(subnets[[column]])), column, 0)
  subnets[, Findings := Critical + Warning + Info]

  domain_interfaces <- interfaces[, .(
    Nodes = uniqueN(Hostname), Interfaces = .N,
    Up = sum(StateGroup == "Up"), Down = sum(StateGroup == "Down"),
    Unknown = sum(StateGroup == "Unknown"), Uplinks = sum(Uplink %in% TRUE)
  ), by = .(Classification = Type)]
  domain_subnets <- subnets[, .(Subnets = .N, Findings = sum(Findings)), by = Classification]
  domains <- merge(domain_interfaces, domain_subnets, by = "Classification", all = TRUE)
  for (column in setdiff(names(domains), "Classification")) set(domains, which(is.na(domains[[column]])), column, 0)
  domains[, `Up %` := round(100 * Up / pmax(Interfaces, 1), 1)]
  setorder(domains, -Nodes, Classification)

  cluster_domain <- interfaces[, .(Interfaces = .N, Nodes = uniqueN(Hostname),
                                    Up = sum(StateGroup == "Up")),
                               by = .(Cluster, Classification = Type)]
  setorder(cluster_domain, Cluster, -Interfaces)

  routes <- as.data.table(copy(model$routes_df))
  if (!nrow(routes)) routes <- data.table(hostname = character(), destination = character(), gateway = character(),
                                          interface = character(), metric = numeric(), protocol = character(), scope = character())
  for (column in c("hostname", "destination", "gateway", "interface", "protocol", "scope")) {
    if (!(column %in% names(routes))) routes[, (column) := ""]
    routes[, (column) := fifelse(is.na(get(column)) | !nzchar(trimws(as.character(get(column)))),
                                  "Not reported", trimws(as.character(get(column))))]
  }
  if (!("metric" %in% names(routes))) routes[, metric := NA_real_]
  routes[, metric := suppressWarnings(as.numeric(metric))]

  bmc <- as.data.table(copy(model$bmc_df))
  if (!nrow(bmc)) bmc <- data.table(Hostname = character(), `BMC IP` = character(), Subnet = character(),
                                    Gateway = character(), Vendor = character(), Reachability = character())
  for (column in c("Hostname", "BMC IP", "Subnet", "Gateway", "Vendor", "Reachability")) {
    if (!(column %in% names(bmc))) bmc[, (column) := ""]
    set(bmc, which(is.na(bmc[[column]])), column, "")
  }

  finding_summary <- if (nrow(findings)) {
    findings[, .(
      Findings = .N,
      `Affected nodes` = uniqueN(Node[nzchar(Node)]),
      `Affected IPs` = uniqueN(IP[nzchar(IP)]),
      `Representative evidence` = {
        value <- Message[nzchar(Message)][1L]
        if (!length(value) || is.na(value)) "—" else value
      },
      `Recommended action` = {
        value <- Recommendation[nzchar(Recommendation)][1L]
        if (!length(value) || is.na(value)) "—" else value
      }
    ), by = .(Level, Category)]
  } else data.table(Level = character(), Category = character(), Findings = integer(),
                    `Affected nodes` = integer(), `Affected IPs` = integer(),
                    `Representative evidence` = character(), `Recommended action` = character())
  if (nrow(finding_summary)) {
    finding_summary[, rank := match(Level, c("CRITICAL", "WARNING", "INFO"))]
    setorder(finding_summary, rank, -Findings, Category)
    finding_summary[, rank := NULL]
  }

  route_summary <- if (nrow(routes)) {
    routes[, .(
      Records = .N,
      Nodes = uniqueN(hostname[hostname != "Not reported"]),
      Interfaces = uniqueN(interface[interface != "Not reported"]),
      `Metric, median [Q1–Q3]` = cops_netrep_interval(metric, 0)
    ), by = .(Destination = destination, Gateway = gateway, Protocol = protocol, Scope = scope)][order(-Records)]
  } else data.table(Destination = character(), Gateway = character(), Protocol = character(), Scope = character(),
                    Records = integer(), Nodes = integer(), Interfaces = integer(),
                    `Metric, median [Q1–Q3]` = character())

  bmc_summary <- if (nrow(bmc)) {
    bmc[, `:=`(
      SummarySubnet = fifelse(!nzchar(Subnet) | `BMC IP` %in% c("", "0.0.0.0"),
                              "Unassigned / placeholder", Subnet),
      SummaryGateway = fifelse(nzchar(Gateway), Gateway, "Not reported"),
      SummaryVendor = fifelse(nzchar(Vendor), Vendor, "Not reported"),
      ReachabilityGroup = fifelse(tolower(Reachability) %in% c("reachable", "up", "ok", "success"),
                                  "Reachable", "Unreachable / unknown")
    )]
    bmc[, .(
      Nodes = uniqueN(Hostname[nzchar(Hostname)]),
      Reachable = sum(ReachabilityGroup == "Reachable"),
      `Unreachable / unknown` = sum(ReachabilityGroup != "Reachable"),
      `Reachability %` = round(100 * mean(ReachabilityGroup == "Reachable"), 1)
    ), by = .(Subnet = SummarySubnet, Gateway = SummaryGateway, Vendor = SummaryVendor)][order(-Nodes)]
  } else data.table(Subnet = character(), Gateway = character(), Vendor = character(), Nodes = integer(),
                    Reachable = integer(), `Unreachable / unknown` = integer(), `Reachability %` = numeric())

  per_node_interfaces <- interfaces[, .(
    Interfaces = .N, Up = sum(StateGroup == "Up"), Down = sum(StateGroup == "Down")
  ), by = .(Classification = Type, Hostname)]
  interface_intervals <- if (nrow(per_node_interfaces)) {
    per_node_interfaces[, .(
      Nodes = .N,
      `Total interfaces` = sum(Interfaces),
      Minimum = as.numeric(min(Interfaces)),
      Q1 = as.numeric(stats::quantile(Interfaces, 0.25, names = FALSE)),
      Median = as.numeric(stats::median(Interfaces)),
      Q3 = as.numeric(stats::quantile(Interfaces, 0.75, names = FALSE)),
      Maximum = as.numeric(max(Interfaces)),
      `Up %` = round(100 * sum(Up) / pmax(sum(Interfaces), 1), 1)
    ), by = Classification][order(-Nodes)]
  } else data.table(Classification = character(), Nodes = integer(), `Total interfaces` = integer(),
                    Minimum = numeric(), Q1 = numeric(), Median = numeric(), Q3 = numeric(), Maximum = numeric(), `Up %` = numeric())

  cluster_summary <- interfaces[, .(
    Nodes = uniqueN(Hostname),
    `Network classes` = uniqueN(Type),
    Interfaces = .N,
    Up = sum(StateGroup == "Up"),
    Down = sum(StateGroup == "Down"),
    `Up %` = round(100 * sum(StateGroup == "Up") / .N, 1)
  ), by = .(`Assignment group` = Cluster)][order(-Nodes, `Assignment group`)]

  missing_nodes <- max(cops_netrep_num(model$coverage$total) - cops_netrep_num(model$coverage$discovered), 0)
  blank_mac <- sum(!nzchar(interfaces$MAC))
  unknown_domain <- interfaces[Type == "Unknown", .N]
  bmc_placeholder <- if ("BMC IP" %in% names(bmc)) sum(bmc[["BMC IP"]] %in% c("", "0.0.0.0")) else nrow(bmc)
  duplicate_findings <- findings[grepl("duplicate", Category, ignore.case = TRUE), .N]
  quality <- data.table(
    Severity = c("High", "High", "Medium", "Medium", "Low"),
    Check = c("Node discovery coverage", "BMC address validity", "Interface identity", "Network classification", "Duplicate-address findings"),
    Evidence = c(
      sprintf("%d of %d configured nodes have discovered network inventory (%.1f%%); %d are missing.",
              model$coverage$discovered, model$coverage$total, model$coverage$percent, missing_nodes),
      sprintf("%d of %d BMC rows contain a blank or 0.0.0.0 placeholder address.", bmc_placeholder, nrow(bmc)),
      sprintf("%d of %d discovered interface rows have no MAC address.", blank_mac, nrow(interfaces)),
      sprintf("%d interface rows remain in the Unknown classification.", unknown_domain),
      sprintf("%d active finding rows concern duplicate address observations.", duplicate_findings)
    ),
    Impact = c(
      "Topology and subnet counts under-represent nodes without SSH network inventory.",
      "BMC subnet and gateway conclusions are unreliable for placeholder rows.",
      "Missing MAC addresses weaken interface identity and duplicate detection.",
      "Unknown rows cannot be routed confidently into management, compute, storage or private domains.",
      "Some duplicates may be legitimate aliases or bonds, but unresolved duplicates can cause reachability failures."
    ),
    Action = c(
      "Restore SSH inventory collection and rerun a full refresh.",
      "Repair the BMC map and exclude placeholder addresses during ingestion.",
      "Recover link-layer inventory from SSH or switch telemetry.",
      "Review address-range classification rules and assign explicit ranges.",
      "Validate each observation against bond, bridge and alias configuration."
    )
  )

  largest_subnet <- if (nrow(subnets)) subnets[which.max(`Node Count`)] else NULL
  largest_domain <- if (nrow(domains)) domains[which.max(Nodes)] else NULL
  finding_levels <- findings[, .N, by = Level]
  critical_count <- finding_levels[Level == "CRITICAL", sum(N)]
  warning_count <- finding_levels[Level == "WARNING", sum(N)]
  key_findings <- c(
    sprintf("Network inventory is present for %d of %d configured nodes (%.1f%%).",
            model$coverage$discovered, model$coverage$total, model$coverage$percent),
    sprintf("COPS discovered %d interfaces across %d subnets; %d interfaces are currently reported active.",
            model$total_interfaces, model$subnet_count, model$active_interfaces),
    if (!is.null(largest_domain)) sprintf("%s is the largest network class with %d discovered nodes and %d interfaces.",
                                          largest_domain$Classification, largest_domain$Nodes, largest_domain$Interfaces) else NULL,
    if (!is.null(largest_subnet)) sprintf("%s is the largest discovered subnet with %d nodes across %d clusters.",
                                          largest_subnet$CIDR, largest_subnet[["Node Count"]], largest_subnet[["Cluster Count"]]) else NULL,
    sprintf("The current model contains %d findings: %d critical and %d warning.", nrow(findings), critical_count, warning_count),
    if (bmc_placeholder > 0) sprintf("BMC reporting needs cleanup: %d rows use a blank or 0.0.0.0 placeholder.", bmc_placeholder) else NULL
  )

  list(
    version = version, generated_at = generated_at,
    data_generated_at = cops_netrep_text(model$generated_at, generated_at),
    model = model, interfaces = interfaces, subnets = subnets, findings = findings,
    domains = domains, cluster_domain = cluster_domain, routes = routes, bmc = bmc,
    finding_summary = finding_summary, route_summary = route_summary,
    bmc_summary = bmc_summary, interface_intervals = interface_intervals,
    cluster_summary = cluster_summary,
    quality = quality, key_findings = Filter(Negate(is.null), key_findings),
    metrics = list(
      configured_nodes = cops_netrep_num(model$coverage$total), discovered_nodes = cops_netrep_num(model$coverage$discovered),
      coverage_pct = cops_netrep_num(model$coverage$percent), subnets = cops_netrep_num(model$subnet_count),
      interfaces = cops_netrep_num(model$total_interfaces), active_interfaces = cops_netrep_num(model$active_interfaces),
      ipv4 = cops_netrep_num(model$ipv4_count), ipv6 = cops_netrep_num(model$ipv6_count),
      bonds = cops_netrep_num(model$bond_count), gateways = cops_netrep_num(model$gateway_count),
      routes = nrow(routes), bmc_rows = nrow(bmc), findings = nrow(findings),
      critical_findings = critical_count, warning_findings = warning_count
    )
  )
}

cops_netrep_theme <- function(base_size = 11) {
  ggplot2::theme_minimal(base_size = base_size) +
    ggplot2::theme(
      plot.title = ggplot2::element_text(face = "bold", colour = .cops_netrep_colors[["navy"]], size = base_size + 3),
      plot.subtitle = ggplot2::element_text(colour = .cops_netrep_colors[["gray"]], size = base_size),
      axis.text = ggplot2::element_text(colour = "#25364A"), axis.title = ggplot2::element_text(colour = "#25364A"),
      panel.grid.minor = ggplot2::element_blank(), panel.grid.major.y = ggplot2::element_blank(),
      legend.position = "bottom"
    )
}

cops_netrep_empty_plot <- function(title) {
  ggplot2::ggplot() + ggplot2::annotate("text", x = 0, y = 0, label = "No observed rows for this view.") +
    ggplot2::xlim(-1, 1) + ggplot2::ylim(-1, 1) + ggplot2::labs(title = title) + ggplot2::theme_void()
}

cops_netrep_plot_domains <- function(rp) {
  d <- copy(rp$domains)[order(Nodes)]
  if (!nrow(d)) return(cops_netrep_empty_plot("Discovered nodes by network class"))
  d[, Classification := factor(Classification, levels = Classification)]
  ggplot2::ggplot(d, ggplot2::aes(Nodes, Classification)) +
    ggplot2::geom_col(fill = .cops_netrep_colors[["blue"]], width = 0.68) +
    ggplot2::geom_text(ggplot2::aes(label = Nodes), hjust = -0.12, size = 3.3) +
    ggplot2::scale_x_continuous(expand = ggplot2::expansion(mult = c(0, 0.14))) +
    ggplot2::labs(title = "Discovered nodes by network class",
      subtitle = sprintf("%d nodes with network inventory; a node may appear in more than one class", rp$metrics$discovered_nodes),
      x = "Unique discovered nodes", y = NULL) + cops_netrep_theme()
}

cops_netrep_plot_subnets <- function(rp) {
  d <- copy(rp$subnets)[order(`Node Count`)]
  if (!nrow(d)) return(cops_netrep_empty_plot("Nodes by discovered subnet"))
  d[, CIDR := factor(CIDR, levels = CIDR)]
  ggplot2::ggplot(d, ggplot2::aes(`Node Count`, CIDR)) +
    ggplot2::geom_col(fill = .cops_netrep_colors[["cyan"]], colour = .cops_netrep_colors[["navy"]], linewidth = 0.25, width = 0.68) +
    ggplot2::geom_text(ggplot2::aes(label = `Node Count`), hjust = -0.12, size = 3.1) +
    ggplot2::scale_x_continuous(expand = ggplot2::expansion(mult = c(0, 0.14))) +
    ggplot2::labs(title = "Discovered nodes by subnet",
      subtitle = sprintf("%d normalized IPv4/IPv6 subnet records in the current snapshot", nrow(d)),
      x = "Unique nodes", y = NULL) + cops_netrep_theme(10)
}

cops_netrep_plot_interface_state <- function(rp) {
  d <- rp$interfaces[, .N, by = .(Classification = Type, State = StateGroup)]
  if (!nrow(d)) return(cops_netrep_empty_plot("Interface state by network class"))
  d[, Classification := factor(Classification, levels = rp$domains[order(Nodes)]$Classification)]
  ggplot2::ggplot(d, ggplot2::aes(N, Classification, fill = State)) + ggplot2::geom_col(width = 0.68) +
    ggplot2::scale_fill_manual(values = c(Up = .cops_netrep_colors[["blue"]], Down = .cops_netrep_colors[["light"]],
                                          Unknown = .cops_netrep_colors[["amber"]])) +
    ggplot2::labs(title = "Interface state by network class",
      subtitle = sprintf("%d interface records; state is the collection-time link state", nrow(rp$interfaces)),
      x = "Interfaces", y = NULL, fill = "Observed state") + cops_netrep_theme()
}

cops_netrep_plot_cluster_matrix <- function(rp) {
  d <- copy(rp$cluster_domain)
  if (!nrow(d)) return(cops_netrep_empty_plot("Cluster-to-network-class matrix"))
  ggplot2::ggplot(d, ggplot2::aes(Classification, Cluster, fill = Interfaces)) +
    ggplot2::geom_tile(colour = "white", linewidth = 0.5) +
    ggplot2::geom_text(ggplot2::aes(label = Interfaces), size = 3) +
    ggplot2::scale_fill_gradient(low = "#E8EEF5", high = .cops_netrep_colors[["blue"]]) +
    ggplot2::labs(title = "Cluster-to-network-class interface matrix",
      subtitle = "Cell values are discovered interface rows, not bandwidth or traffic volume",
      x = "Network class", y = "Cluster / assignment group", fill = "Interfaces") +
    cops_netrep_theme(10) + ggplot2::theme(axis.text.x = ggplot2::element_text(angle = 25, hjust = 1))
}

cops_netrep_plot_findings <- function(rp) {
  d <- rp$findings[, .N, by = Level]
  if (!nrow(d)) return(cops_netrep_empty_plot("Network findings by severity"))
  order <- c("INFO", "WARNING", "CRITICAL")
  d[, Level := factor(Level, levels = order)]
  colors <- c(INFO = .cops_netrep_colors[["gray"]], WARNING = .cops_netrep_colors[["amber"]], CRITICAL = .cops_netrep_colors[["red"]])
  ggplot2::ggplot(d, ggplot2::aes(N, Level, fill = Level)) + ggplot2::geom_col(width = 0.65, show.legend = FALSE) +
    ggplot2::geom_text(ggplot2::aes(label = N), hjust = -0.15, size = 3.4) +
    ggplot2::scale_fill_manual(values = colors, drop = FALSE) +
    ggplot2::scale_x_continuous(expand = ggplot2::expansion(mult = c(0, 0.15))) +
    ggplot2::labs(title = "Network findings by severity",
      subtitle = sprintf("%d evidence-backed findings in the generated network model", nrow(rp$findings)),
      x = "Findings", y = NULL) + cops_netrep_theme()
}

cops_netrep_topology_ui <- function(rp) {
  domain_cards <- lapply(seq_len(nrow(rp$domains)), function(index) {
    domain <- rp$domains[index]
    subnet_rows <- rp$subnets[Classification == domain$Classification][order(-`Node Count`)]
    htmltools::div(class = "net-report-domain",
      htmltools::div(class = "net-report-domain-title", domain$Classification,
                     htmltools::span(sprintf("%d nodes", domain$Nodes))),
      htmltools::div(class = "net-report-domain-metrics",
                     sprintf("%d subnets · %d interfaces · %.1f%% up", domain$Subnets, domain$Interfaces, domain[["Up %"]])),
      htmltools::div(class = "net-report-subnets",
        lapply(seq_len(nrow(subnet_rows)), function(row) htmltools::div(class = "net-report-subnet",
          htmltools::strong(subnet_rows$CIDR[row]),
          htmltools::span(sprintf("%d nodes · %d clusters", subnet_rows[["Node Count"]][row], subnet_rows[["Cluster Count"]][row]))
        ))
      )
    )
  })
  htmltools::browsable(htmltools::div(class = "net-report-flow",
    htmltools::div(class = "net-report-root", htmltools::strong("COPS Network Discovery"),
                   htmltools::span(sprintf("%d nodes · %d interfaces · %d subnets",
                                           rp$metrics$discovered_nodes, rp$metrics$interfaces, rp$metrics$subnets))),
    htmltools::div(class = "net-report-connector"),
    htmltools::div(class = "net-report-domain-grid", domain_cards)
  ))
}

cops_netrep_table_domains <- function(rp, caption = NULL) {
  cops_table_html(rp$domains[, .(Classification, Nodes, Subnets, Interfaces, Up, Down, Unknown, `Up %`, Uplinks, Findings)], caption)
}

cops_netrep_table_subnets <- function(rp, caption = NULL) {
  cops_table_html(rp$subnets[, .(CIDR, Classification, Gateway, VLAN, `Node Count`, `Interface Count`,
                                  `Cluster Count`, `Usable Hosts`, `Discovered address density %`, Findings)][order(-`Node Count`)], caption)
}

cops_netrep_table_findings <- function(rp, caption = NULL, max_rows = 100L) {
  rank <- match(rp$findings$Level, c("CRITICAL", "WARNING", "INFO"))
  cops_table_html(rp$findings[order(rank)], caption, max_rows = max_rows)
}

cops_netrep_table_finding_summary <- function(rp, caption = NULL) {
  cops_table_html(rp$finding_summary, caption)
}

cops_netrep_table_route_summary <- function(rp, caption = NULL) {
  cops_table_html(rp$route_summary, caption)
}

cops_netrep_table_bmc_summary <- function(rp, caption = NULL) {
  cops_table_html(rp$bmc_summary, caption)
}

cops_netrep_table_interface_intervals <- function(rp, caption = NULL) {
  cops_table_html(rp$interface_intervals, caption)
}

cops_netrep_table_cluster_summary <- function(rp, caption = NULL) {
  cops_table_html(rp$cluster_summary, caption)
}

cops_netrep_table_routes <- function(rp, caption = NULL, max_rows = 150L) {
  cops_table_html(rp$routes, caption, max_rows = max_rows)
}

cops_netrep_table_bmc <- function(rp, caption = NULL, max_rows = 150L) {
  cops_table_html(rp$bmc, caption, max_rows = max_rows)
}

cops_netrep_table_interfaces <- function(rp, caption = NULL, max_rows = Inf) {
  d <- rp$interfaces[, .(Hostname, Cluster, Rack, Interface, `Network class` = Type,
                         `Link state` = State, Speed, MTU, MAC, IPv4, IPv6, Subnet,
                         VLAN, Bond, Bridge, Driver, Gateway, Uplink)]
  cops_table_html(d[order(Hostname, Interface)], caption, max_rows = max_rows)
}

cops_netrep_table_quality <- function(rp, caption = NULL) {
  cops_table_html(rp$quality, caption)
}

cops_network_report_render <- function(model, output_file = NULL, version = "1.0.0") {
  app_dir <- if (exists("cops_site", mode = "function")) cops_site()$app_dir else Sys.getenv("COPS_APP_DIR", "/opt/COPS")
  if (is.null(app_dir) || !nzchar(app_dir)) app_dir <- Sys.getenv("COPS_APP_DIR", "/opt/COPS")
  reports_dir <- cops_report_root()
  if (is.null(output_file)) {
    output_file <- file.path(reports_dir,
      paste0("COPS_Network_Report_", format(Sys.time(), "%Y-%m-%d_%H%M%S"), ".html"))
  }
  output_file <- suppressWarnings(normalizePath(as.character(output_file)[1L], mustWork = FALSE))
  if (is.na(output_file) || !nzchar(output_file)) stop("Network report output file path is invalid")
  if (!cops_path_is_under(output_file, reports_dir) && !cops_path_is_under(output_file, tempdir())) {
    stop("Network report output file must be under the reports directory or a temporary directory")
  }
  output_dir <- dirname(output_file)
  if (!dir.exists(output_dir)) dir.create(output_dir, recursive = TRUE, mode = "0700")
  if (dir.exists(output_dir)) Sys.chmod(output_dir, "0700")
  if (!requireNamespace("rmarkdown", quietly = TRUE)) stop("The rmarkdown package is required")
  if (!rmarkdown::pandoc_available()) {
    bundled_pandoc <- "/opt/quarto-1.10.18/bin/tools/x86_64/pandoc"
    if (file.exists(bundled_pandoc)) Sys.setenv(RSTUDIO_PANDOC = dirname(bundled_pandoc))
  }
  if (!rmarkdown::pandoc_available()) stop("Pandoc is unavailable")
  template <- file.path(app_dir, "reports", "network_report.Rmd")
  if (!file.exists(template)) stop("Network report template not found: ", template)
  model_file <- tempfile("cops-network-report-", tmpdir = output_dir, fileext = ".rds")
  saveRDS(model, model_file, compress = TRUE)
  Sys.chmod(model_file, "0600")
  on.exit(unlink(model_file, force = TRUE), add = TRUE)
  generated_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  rendered <- tryCatch(rmarkdown::render(
    input = template, output_file = basename(output_file), output_dir = output_dir,
    params = list(model_path = model_file, version = version, generated_at = generated_at, repo_path = app_dir),
    envir = new.env(parent = globalenv()), quiet = TRUE, clean = TRUE
  ), error = function(error) {
    warning("Network report render failed: ", conditionMessage(error)); NULL
  })
  if (is.null(rendered) || !file.exists(output_file)) return(invisible(NULL))
  Sys.chmod(output_file, "0644")
  invisible(output_file)
}

# ---------------------------------------------------------------------------
# Cached network report download
#
# The network HTML report is pre-rendered after each full collection so the
# browser download only has to copy the already-finished file, just like the
# data-center report.  Staged rendering + an atomic rename keeps readers from
# ever seeing a partially knitted document.
# ---------------------------------------------------------------------------

cops_network_report_latest_path <- function() {
  file.path(cops_report_root(), "COPS_Network_Report_Latest.html")
}

cops_network_report_pdf_latest_path <- function() {
  file.path(dirname(cops_network_report_latest_path()), "COPS_Network_Report_Latest.pdf")
}

cops_network_report_pdf_publish_latest <- function(html_file, latest_file = NULL) {
  if (is.null(latest_file)) latest_file <- cops_network_report_pdf_latest_path()
  reports_dir <- cops_report_root()
  latest_file <- suppressWarnings(normalizePath(as.character(latest_file)[1L], mustWork = FALSE))
  html_file <- suppressWarnings(normalizePath(as.character(html_file)[1L], mustWork = FALSE))
  if (is.na(latest_file) || (!cops_path_is_under(latest_file, reports_dir) && !cops_path_is_under(latest_file, tempdir()))) {
    stop("Network PDF latest path must be under the reports directory or a temporary directory")
  }
  if (is.na(html_file) || (!cops_path_is_under(html_file, reports_dir) && !cops_path_is_under(html_file, tempdir()))) {
    stop("Network HTML source for PDF conversion must be under the reports directory or a temporary directory")
  }
  output_dir <- dirname(latest_file)
  if (!dir.exists(output_dir)) dir.create(output_dir, recursive = TRUE, mode = "0700")
  if (dir.exists(output_dir)) Sys.chmod(output_dir, "0700")
  if (!file.exists(html_file)) stop("Network HTML report not found: ", html_file)
  if (!requireNamespace("rmarkdown", quietly = TRUE)) stop("The rmarkdown package is required")
  if (!rmarkdown::pandoc_available()) {
    bundled_pandoc <- "/opt/quarto-1.10.18/bin/tools/x86_64/pandoc"
    if (file.exists(bundled_pandoc)) Sys.setenv(RSTUDIO_PANDOC = dirname(bundled_pandoc))
  }
  if (!rmarkdown::pandoc_available()) stop("Pandoc is unavailable")
  staging <- tempfile("cops-network-pdf-", tmpdir = output_dir, fileext = ".pdf")
  on.exit(if (file.exists(staging)) unlink(staging, force = TRUE), add = TRUE)
  # See cops_report_html_materialize_images: pandoc 2.x extracts zero-byte
  # media from `data:`-URI images; feed it a materialized copy instead.
  materialized <- cops_report_html_materialize_images(html_file, output_dir)
  on.exit({
    if (!is.null(materialized$media_dir) && dir.exists(materialized$media_dir))
      unlink(materialized$media_dir, recursive = TRUE, force = TRUE)
    if (!identical(materialized$file, html_file) && file.exists(materialized$file))
      unlink(materialized$file, force = TRUE)
  }, add = TRUE)
  rmarkdown::pandoc_convert(materialized$file, to = "pdf", output = staging,
                            options = c("--pdf-engine=pdflatex", "--quiet"))
  if (!file.exists(staging) || file.info(staging)$size < 1024) {
    stop("Network PDF conversion did not produce a complete document")
  }
  published <- file.rename(staging, latest_file)
  if (!isTRUE(published)) published <- file.copy(staging, latest_file, overwrite = TRUE, copy.mode = TRUE)
  if (!isTRUE(published) || !file.exists(latest_file) || file.info(latest_file)$size < 1024) {
    stop("Could not publish the latest network PDF")
  }
  Sys.chmod(latest_file, "0644")
  cops_public_report_publish_if_canonical(latest_file, reports_root = reports_dir)
  invisible(latest_file)
}

cops_network_report_html_valid <- function(path, min_bytes = 1024L) {
  if (is.null(path) || !length(path) || !file.exists(path)) return(FALSE)
  size <- suppressWarnings(file.info(path)$size[1L])
  if (!is.finite(size) || size < min_bytes) return(FALSE)
  prefix <- tryCatch(paste(readLines(path, n = 12L, warn = FALSE), collapse = "\n"),
                     error = function(error) "")
  grepl("<!DOCTYPE html|<html", prefix, ignore.case = TRUE)
}

cops_network_report_publish_latest <- function(model, version = "1.0.0", latest_file = NULL) {
  if (is.null(latest_file)) latest_file <- cops_network_report_latest_path()
  reports_dir <- cops_report_root()
  latest_file <- suppressWarnings(normalizePath(as.character(latest_file)[1L], mustWork = FALSE))
  if (is.na(latest_file) || (!cops_path_is_under(latest_file, reports_dir) && !cops_path_is_under(latest_file, tempdir()))) {
    stop("Network report latest path must be under the reports directory or a temporary directory")
  }
  output_dir <- dirname(latest_file)
  if (!dir.exists(output_dir)) dir.create(output_dir, recursive = TRUE, mode = "0700")
  if (dir.exists(output_dir)) Sys.chmod(output_dir, "0700")
  staging <- tempfile("cops-network-latest-", tmpdir = output_dir, fileext = ".html")
  on.exit(if (file.exists(staging)) unlink(staging, force = TRUE), add = TRUE)
  rendered <- cops_network_report_render(model, staging, version)
  if (is.null(rendered) || !cops_network_report_html_valid(staging)) {
    stop("Network report pre-render did not produce a complete HTML document")
  }
  published <- file.rename(staging, latest_file)
  if (!isTRUE(published)) {
    published <- file.copy(staging, latest_file, overwrite = TRUE, copy.mode = TRUE)
  }
  if (!isTRUE(published) || !cops_network_report_html_valid(latest_file)) {
    stop("Could not publish the latest network report")
  }
  Sys.chmod(latest_file, "0644")
  cops_public_report_publish_if_canonical(latest_file, reports_root = reports_dir)
  invisible(latest_file)
}

cops_network_report_download <- function(model, file, version = "1.0.0", cache_file = NULL) {
  if (is.null(cache_file)) cache_file <- cops_network_report_latest_path()
  reports_dir <- cops_report_root()
  cache_file <- suppressWarnings(normalizePath(as.character(cache_file)[1L], mustWork = FALSE))
  file <- suppressWarnings(normalizePath(as.character(file)[1L], mustWork = FALSE))
  if (is.na(cache_file) || (!cops_path_is_under(cache_file, reports_dir) && !cops_path_is_under(cache_file, tempdir()))) {
    stop("Network report cache file must be under the reports directory or a temporary directory")
  }
  if (is.na(file) || (!cops_path_is_under(file, reports_dir) && !cops_path_is_under(file, tempdir()))) {
    stop("Network report download destination is outside the allowed directories")
  }
  if (!cops_network_report_html_valid(cache_file)) {
    cache_file <- cops_network_report_publish_latest(model, version, cache_file)
  }
  copied <- file.copy(cache_file, file, overwrite = TRUE, copy.mode = TRUE)
  if (!isTRUE(copied) || !cops_network_report_html_valid(file)) {
    stop("The cached network report could not be copied to the download")
  }
  invisible(file)
}
