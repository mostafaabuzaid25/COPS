# Network Infrastructure Report working notes

## Source inventory

- Primary source: the precomputed COPS network model returned by `cops_network_build()` and used by the interactive Network Topology page.
- Observed domains: SSH-derived interfaces and addresses, normalized IPv4/IPv6 subnets, host routes, configured BMC addressing, node assignment groups, and evidence-backed network findings.
- Cohorts: configured nodes are the full merged-snapshot fleet; discovered nodes are the subset with usable network inventory in the model.
- Known absent evidence: authoritative IPAM leases, switch forwarding/ARP tables, LLDP/CDP adjacency, physical cabling, traffic counters, latency, packet loss, DNS validation, firewall policy, and historical time series.

## Report structure map

1. Technical summary and evidence boundary.
2. Static topology flow from COPS discovery to network class and subnet.
3. Scope, cohort and metric definitions.
4. Subnet distribution and compact inventory.
5. Interface state by network class and cluster/class matrix.
6. Active findings and data-quality diagnostics.
7. Routing and BMC observations.
8. Methodology, limitations, recommendations and further questions.
9. Summary appendix: interface-per-node intervals and assignment-group network coverage; exact registers remain in COPS tables and exports.

## Visual map

- Topology flow: discovered root to network classes to normalized subnets.
- Horizontal bars: unique discovered nodes by network class and subnet.
- Stacked bars: collected link state by network class.
- Heatmap: interface-row concentration by assignment group and network class.
- Severity bars: active model findings by severity.
- Tables: exact class/subnet totals plus grouped finding, route, BMC, interface-distribution and assignment-group evidence.

## Metric and modeling decisions

- Unique-node counts are deduplicated inside each class or subnet; multi-homed nodes may appear in more than one class.
- Interface, route and BMC totals count collected rows and retain their snapshot semantics.
- Link state is normalized to Up, Down or Unknown; Down is not automatically labeled as a failure.
- Discovered address density uses unique discovered nodes over usable IPv4 addresses. It is not authoritative allocation or utilization.
- Blank and `0.0.0.0` BMC addresses are treated as data-quality gaps.
- Findings remain evidence-backed diagnostics. Duplicate observations require validation against bonds, bridges, aliases and failover designs.
- Repeated finding rows are grouped by severity/category, route rows by destination/gateway/protocol/scope, and BMC rows by subnet/gateway/vendor.
- Long interface, route and BMC registers are intentionally not duplicated in the report; exact rows remain available through Network Topology and CSV/JSON exports.
- All conclusions are descriptive or diagnostic; no inferential, predictive or causal network-performance claims are made.

## Omitted or deferred metrics

- Bandwidth, congestion and error rates: no switch or interface counter time series.
- End-to-end availability, latency and packet loss: no active probe data.
- Physical topology: no switch inventory, LLDP/CDP or cabling source.
- Authoritative address occupancy: no IPAM/DHCP lease source.
- Change trends and incident correlation: no comparable historical network snapshots.

## QA checklist

- Confirm configured and discovered node denominators are visibly distinguished.
- Confirm domain and subnet tables reconcile to the prepared report object.
- Check each chart has a neutral title, denominator/scope context and adjacent interpretation.
- Confirm missing BMC/MAC/classification evidence is surfaced rather than converted to healthy data.
- Render a self-contained HTML file and inspect the summary, topology, subnet, findings, quality and appendix sections in a browser.
- Run `tests/test-network-report.R`, the network verification tests and `./bin/cops-sanity-check` before deployment.
