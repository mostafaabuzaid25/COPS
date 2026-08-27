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
Topology Engine
   ↓  (lazy client-side tree, tables, health findings)
Dashboard + Tree + Tables + Reports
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

### Interactive Topology

A `visNetwork` graph built from the normalized model. Nodes represent hosts,
subnets, gateways, BMC/OOB networks, and LLDP neighbors. Edges represent
host-to-subnet, interface-to-subnet, gateway, LLDP, and ARP relationships.
The graph uses subnet grouping, filtering, and selected-subnet emphasis to
avoid an unreadable spider web.

### Subnet Dashboard

One row per discovered subnet showing CIDR, address count, discovered hosts,
gateways, VLANs, node membership, utilization, and mixed-MTU warnings.

### Interface / Link Dashboard

One row per interface with classification, state, speed/duplex, MTU, IPs,
subnet, VLAN, parent, bond/team, bridge, driver, errors, and provenance.

### Network Infographic

A data-driven SVG logical view of the network: BMC/OOB, Management,
Production/HPC, Storage/Fabric, Public/External. Sections with no discovered
members are shown as unavailable rather than invented.

### Tables and Health

Sortable, searchable `DT` tables for nodes, interfaces, IPs, subnets, routes,
gateways, VLANs, BMC, neighbors, LLDP, and health findings.

### Export

- **CSV exports** for each table
- **JSON snapshot** of the normalized network model
- **Text report** with executive summary, infographic, subnets, gateways,
  VLANs, nodes per subnet, interfaces, BMC, routes, bonding, MTU, link speeds,
  warnings, duplicate IP/MAC findings, missing data, recommendations, sources,
  and collection timestamp

## Health Findings

The engine generates findings with levels and recommendations:

- **CRITICAL** duplicate IPv4 or MAC address
- **WARNING** mixed MTU within a subnet, unreachable node, missing BMC
- **INFO** down interface with no IP, multi-homed node, missing default route,
  interfaces with errors

No finding ever triggers an automatic configuration change.

## Progressive Network Tree

The Network Topology tab now renders a client-side, progressively expandable tree as its primary view. It replaces the previous full-SVG infographic for day-to-day browsing while preserving the same underlying data and classifications.

### Hierarchy

The tree uses stable, deterministic IDs:

1. **Zone** — `zone/hpc`, `zone/management`, `zone/storage`, etc.
2. **Cluster** — `zone/hpc/cluster/smaster2`
3. **Subnet** — `.../subnet/129.22.100.128%2F26`
4. **Host** — `.../host/hpc4`
5. **Interface** — `.../iface/enp5s0f1np1`
6. **IP address** — `.../ip/129.22.100.162%2F26`

Only the visible level and its immediate children are loaded. Clicking a row expands or collapses it. The server sends one level at a time as a compact JSON payload; expansion state, search highlights, and selected-node details survive snapshot refresh and tab switches because they live in the browser and re-request the same IDs.

### Search and detail

- The **Search** box filters hostnames, IPs, CIDRs, MACs, and classification tokens with a 250 ms debounce.
- Matching nodes are highlighted and their ancestor path is auto-expanded.
- Selecting a node opens a detail panel with relevant fields (counts, CIDR, gateway, VLAN, MAC, MTU, speed, IPv4/IPv6 addresses) and any findings badges.
- A **breadcrumb** above the tree shows the full selected path (zone → cluster → subnet → host → interface → IP).
- **Zoom / pan:** hold `Ctrl` (or `Cmd`) and use the mouse wheel to zoom; the panel scrollbars provide pan. **Reset view** restores zoom and reloads the root.
- Toolbar buttons: **Expand all** (capped at 5000 nodes), **Collapse all**, **Reset view**, **Find**.

### Performance

The tree is built on a cached, indexed network model:

- `cops_network_build()` is cached per snapshot hash plus rack layout using `cachem::cache_mem` (`NETWORK_MODEL_CACHE`).
- A CIDR parse / containment memoization cache eliminates repeated `ipaddress` object creation.
- Interface normalization and findings are vectorized and precomputed.
- `R/network_tree.R` builds a flat `tree_index` once per model, with `host_to_ifaces`, `iface_to_subnets`, `ip_to_ifaces`, `ip_to_subnets`, `cidr_cache`, and precomputed `findings_by_subnet` / `findings_by_host` / `findings_by_iface`.
- Root and child payloads are typically < 2 KB each; search returns in < 50 ms for the 512-node production snapshot.

### Legacy views

The original `cops_network_infographic_ui()` SVG and `cops_network_vis()` `visNetwork` graph remain in `R/network.R` / `R/network_ui.R`; they are no longer rendered by default. The Subnets, Interfaces, Routes, BMC, and Health/Findings sub-tabs are unchanged.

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
| `R/network_tree.R` | Stable tree IDs, `tree_index`, search, lazy children, and detail helpers |
| `R/network_ui.R` | Shiny UI for the Network Topology tab, tree container, and detail panel |
| `R/collect.R` | SSH probe, parser, and network field extraction |
| `www/network-topology.js` | Client-side tree expand/collapse, select, search, and toolbar actions |
| `www/network-topology.css` | Tree and detail panel styling |
| `app.R` | Main tab wiring, `network_model` cache, tree observers |

## Testing

- `Rscript --vanilla -e 'res <- parse("R/network.R"); cat("network.R parses OK\n")'`
- `Rscript --vanilla -e 'res <- parse("R/network_tree.R"); cat("network_tree.R parses OK\n")'`
- `Rscript --vanilla -e 'res <- parse("R/network_ui.R"); cat("network_ui.R parses OK\n")'`
- `Rscript --vanilla -e 'res <- parse("app.R"); cat("app.R parses OK\n")'`
- `Rscript --vanilla tests/test-collection.R`
- `Rscript --vanilla tests/test-rule-engine.R`
- Smoke test: load the merged snapshot, `cops_network_build()`, then traverse `cops_network_tree_root()` → `cops_network_tree_children()` down to an IP leaf.
