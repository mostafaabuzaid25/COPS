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
   ↓  (per-node and global data frames)
Topology Engine
   ↓  (visNetwork graph, SVG infographic, health findings)
Dashboard + Infographic + Reports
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
| `R/network.R` | Network model, CIDR math, classification, findings, graph, report |
| `R/network_ui.R` | Shiny UI for the Network Topology tab |
| `R/collect.R` | SSH probe, parser, and network field extraction |
| `app.R` | Main tab wiring and `visNetwork`/`ipaddress` package loading |

## Testing

- `Rscript --vanilla -e 'res <- parse("R/network.R"); cat("network.R parses OK\n")'`
- `Rscript --vanilla -e 'res <- parse("R/network_ui.R"); cat("network_ui.R parses OK\n")'`
- `Rscript --vanilla -e 'res <- parse("app.R"); cat("app.R parses OK\n")'`
- `Rscript --vanilla tests/test-collection.R`
- Live single-node validation on `cpu-legacy-01`/`cpu-node-01` with `bin/cops-collect-one-node`.
