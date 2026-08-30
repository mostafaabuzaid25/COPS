# Network Topology

The **Network Topology** tab is a read-only, OS-first view of the cluster network.
It is built from the same collection and normalization philosophy as the rest of
COPS: SSH/OS data first, BMC/IPMI second, configuration/inventory as fallback.

## Data Flow

```text
SSH / OS
   ↓  (COPS_SSH_PROBE, ip/ethtool/bridge/bonding/nmcli/resolv.conf/hostname/lldp)
Network Collector
   ↓  (cops_parse_ssh_inventory, R/network.R)
Normalization
   ↓  (CIDR parsing, interface classification, route/gateway/VLAN/BMC/LLDP normalization)
Subnet / Interface / Route Model
   ↓  (per-node and global data frames, indexes, tree_index, findings maps)
Lightweight Flow Model
   ↓  (cached NOC flow, lazy subnet children, tables, health findings)
Dashboard + Topology + Tables + Reports
```

## Collection Priority

1. **OS / SSH first** — the authoritative source when a node is reachable.
2. **BMC second** — BMC IP and MAC are added from the node record.
3. **Configuration / inventory fallback** — rack, cluster, and node type from
   `config/racks.csv` and `config/clusters.json`.

## Collected Fields

- Hostname and FQDN
- Cluster, rack, node type, management role
- OS interfaces: name, type, MAC, state, carrier, MTU
- IPv4/IPv6 addresses and prefixes
- Calculated network, mask, broadcast, usable range, address count
- Default gateway and routing table
- DNS servers
- VLAN ID and parent interface
- Linux bridge and bond/team membership and slaves
- Interface speed, duplex, NIC driver, PCI/device info
- ARP/neighbor entries
- LLDP neighbors (when `lldpcli` is available)
- BMC/iDRAC IP, subnet, and MAC when available

## Provenance

Every network value in the UI and reports is labelled as:

| Label | Meaning |
|---|---|
| **discovered** | Observed directly on the node or BMC |
| **calculated** | Derived from discovered data, e.g. CIDR math |
| **inferred** | Deduced from context, e.g. interface classification |
| **unavailable** | Optional data missing or collection failed |

## Interface Classification

Classification is conservative. Interfaces are only assigned a class when there
is enough evidence; otherwise they are marked **Unknown**.

- **Loopback** — `lo` or `link_type == "loopback"`
- **HPC / Fabric** — `ib`, `opa`, `hsn`, or `is_uplink` on a production interface
- **Management** — name contains `ipmi`, `idrac`, `ilo`, `imm`, `bmc`, `oob`, `mgmt`, `em`
- **BMC / OOB** — IPv4 contains the node's BMC IP
- **Storage** — name contains `storage`, `iscsi`, `ceph`, `nfs`, `data`
- **Bond / Team** — `link_type == "bond"`, name contains `bond`/`team`, or master is a bond
- **Bridge** — `link_type == "bridge"`, name contains `br`/`bridge`, or master is a bridge
- **VLAN** — `link_type == "vlan"` or `name.NNN` format
- **Internal / Private** — regular `eno/enp/ens/eth` interfaces without other indicators
- **Unknown** — not enough evidence

## Subnet Calculations

CIDR math is performed using the `ipaddress` package when available, with a
manual IPv4 fallback. For every discovered address/prefix the engine computes:

- IP address
- Prefix length
- Subnet mask
- Network address
- Broadcast address
- First and last usable host
- Address count and usable host count

Prefixes from `/8` through `/32` are supported, as well as arbitrary valid IPv4
and IPv6 prefixes. The engine does **not** assume `/24`.

## Dashboard Sections

### Overview

Summary cards for nodes, interfaces, IP addresses, subnets, VLANs, gateways,
bonds, errors, duplicate IP/MAC warnings, and discovery coverage.

### Topology

The first sub-tab is a NOC-style flow from the central COPS root to discovered
Management, HPC / Compute, Storage, BMC / OOB, Internal / Private, and Unknown
domains. Orthogonal connectors lead to domain cards containing health state,
node/subnet/finding counts, and clickable subnet rows. Expanding a subnet loads
its node rows lazily without replacing the flow canvas.

### Subnet Dashboard

One row per discovered subnet showing CIDR, address count, discovered hosts,
gateways, VLANs, node membership, utilization, and mixed-MTU warnings.

### Interface / Link Dashboard

One row per interface with classification, state, speed/duplex, MTU, IPs,
subnet, VLAN, parent, bond/team, bridge, driver, errors, and provenance.

### Topology Controls

The mounted flow canvas supports zoom in/out, fit, scroll/pointer pan, class and
subnet emphasis, debounced hostname/IP/MAC/CIDR search, and subnet detail
modals. Empty classes are omitted rather than invented.

### Tables and Health

Sortable, searchable `DT` tables for nodes, interfaces, IPs, subnets, routes,
gateways, VLANs, BMC, neighbors, LLDP, and health findings.

### Export

- **CSV** interface export and **JSON** normalized-model export from the
  Network workspace.
- **Reports → Network Infrastructure Report** provides a cached, summarized
  report with network domains, subnet coverage, interface states, routes, BMC
  reachability, findings, provenance, and recommendations.
- The report can be regenerated and repeatedly opened/downloaded as
  self-contained HTML or printable PDF without tying up the Shiny session.

## Health Findings

The engine generates findings with levels and recommendations:

- **CRITICAL** duplicate IPv4 or MAC address
- **WARNING** mixed MTU within a subnet, unreachable node, missing BMC
- **INFO** down interface with no IP, multi-homed node, missing default route,
  interfaces with errors

No finding ever triggers an automatic configuration change.

## Optimized NOC Flow

The NOC flow is the primary `Topology` sub-tab. The internal tree index remains
available as optimized lookup infrastructure, but the filesystem-style Tree is
not exposed as a Network sub-tab.

### Hierarchy

1. **COPS root** — the central discovery service.
2. **Network domain** — Management, HPC / Compute, Storage, BMC / OOB,
   Internal / Private, or Unknown.
3. **Subnet** — stable CIDR row with node count, density, and findings.
4. **Hardware / cluster group** — labels the discovered node cohort when group
   evidence is available.
5. **Node** — loaded only when its subnet is expanded; selecting it opens the
   node drawer at Topology and continues to interface details.

Subnet detail remains separate from hierarchy expansion: select the subnet body
to open its modal; select its `+` control to load nodes inline.

![Network topology expansion](infographics/network-topology-flow.svg)

### Search and detail

- The shared **Search** box matches hostnames, IPs, CIDRs, and MACs after a
  250 ms debounce using the precomputed tree search index.
- Matching domains/subnets are emphasized; matching subnet branches expand and
  highlight the corresponding nodes.
- Subnet, node, and class dropdowns update emphasis without rebuilding the
  network or flow model.
- Zoom, fit, pointer pan, scroll position, expanded subnets, and selected tabs
  stay in browser state while the mounted topology remains unchanged.
- Subnet selection opens the existing CIDR/family/classification/density/host/
  interface detail modal.

### Performance

- `cops_network_snapshot_id()` and `cops_network_flow_snapshot_id()` provide
  separate model/flow keys. CPU, memory, GPU, job, fan, and temperature updates
  invalidate neither; rack-only edits can refresh table data without rebuilding
  the flow.
- `NETWORK_MODEL_CACHE` stores the optimized normalized model;
  `NETWORK_FLOW_CACHE` separately stores the compact flow projection.
- `COPS_CIDR_CACHE`, vectorized interface tables, precomputed host/interface/
  subnet indexes, and findings indexes remain in use.
- `tree_index$flow_rows` and aligned search-to-CIDR/host indexes avoid rescanning
  interfaces during flow creation or interaction.
- On the 512-node snapshot, warm flow creation is about 53 ms, server-side
  initial shell/payload preparation is about 23 ms, a representative
  4-domain/12-subnet Chromium DOM render is about 26 ms, and the initial payload
  is about 4.5 KB. The historical nested findings/infographic path measured about
  17.5 seconds on the same snapshot.

### Legacy views

The historical SVG implementation is retained as
`cops_network_infographic_legacy_ui()` for comparison, and the optimized tree
helpers remain internal. The Subnets, Interfaces, Routes, BMC, and
Health/Findings sub-tabs are unchanged.

## Safety

Network discovery is read-only. The UI and collection code never runs:

```text
ip addr add/del
ip route add/del
nmcli connection modify
ifup / ifdown
systemctl restart NetworkManager
switch configuration commands
BMC network configuration changes
```

## Files

| File | Purpose |
|---|---|
| `R/network.R` | Network model, CIDR math + memoized cache, classification, findings, graph, report |
| `R/network_tree.R` | Stable IDs, `tree_index`, flow projection, indexed search, lazy node lookup, and detail helpers |
| `R/network_ui.R` | Network tabs, NOC flow shell, historical infographic, and subnet detail panel |
| `R/collect.R` | SSH probe, parser, and network field extraction |
| `www/network-topology.js` | Client NOC flow, lazy subnet expansion, search emphasis, zoom/pan, and navigation persistence |
| `www/network-topology.css` | NOC flow, domain/subnet/node, connector, and retained tree styles |
| `app.R` | Main tab wiring, structural caches, flow messages, tables, and downloads |

## Testing

- `Rscript --vanilla -e 'res <- parse("R/network.R"); cat("network.R parses OK\n")'`
- `Rscript --vanilla -e 'res <- parse("R/network_tree.R"); cat("network_tree.R parses OK\n")'`
- `Rscript --vanilla -e 'res <- parse("R/network_ui.R"); cat("network_ui.R parses OK\n")'`
- `Rscript --vanilla -e 'res <- parse("app.R"); cat("app.R parses OK\n")'`
- `Rscript --vanilla tests/test-collection.R`
- `Rscript --vanilla tests/test-rule-engine.R`
- `Rscript --vanilla tests/test-network-tree.R`
- `Rscript --vanilla tests/test-network-flow.R`
- Smoke test: build the model and flow, search for a host/IP/CIDR, expand a subnet, and open its detail view.
