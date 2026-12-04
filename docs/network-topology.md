# Network Topology

> [← Back to README](../README.md)

The **Network Topology** workspace is a read-only view built primarily from current node-exporter network evidence plus inventory and BMC context.

The normal data source is verified-HTTPS Target Agent telemetry—not an SSH probe.

## Data flow

![Node exporter HTTP](infographics/network-topology-node-exporter-http-1.svg)

See [Data Acquisition and Command Execution](data-acquisition.md) for the exact local command set.

## Evidence priority

1. **Current node-exporter OS evidence** — interface/link/address/route/neighbor and related network facts collected locally on the node.
2. **BMC context** — BMC address/controller evidence where relevant.
3. **Inventory/configuration** — rack, cluster, node type, configured aliases and physical metadata.

Historical normalized fields may still carry names such as `ssh` because the data schema predates the agent migration. That does not mean topology collection opened an SSH session.

## Node-local network evidence

The exporter can use local evidence such as:

```bash
ip -brief link
ip -j address
ip -j route
ip -j -d link show
ip -j neigh
bridge -j link
bridge -j vlan
ethtool -i <iface>
ethtool <iface>
ethtool -S <iface>
nmcli ...
lldpcli show neighbors -f json
/sys/class/infiniband/*/ports/* — guid, lid, sm_lid, state, rate (IB ports)
```

It can also read `/sys/class/net`, `/proc/net/bonding/*`, `/etc/resolv.conf`, and hostname/FQDN data.

Optional commands are used only when present. Missing optional tooling must be represented as missing/unsupported evidence rather than fabricated topology.

## Model behavior

The normalized network model supports concepts such as:

- interfaces and MAC addresses;
- IPv4/IPv6 addresses and CIDRs;
- routes/default gateway;
- link state/speed/duplex/driver/firmware;
- bonds/teams;
- bridges and VLAN relationships;
- neighbor evidence;
- LLDP neighbor evidence where available;
- rack/cluster/node classification;
- findings derived from inconsistent or missing current evidence.

CPU, GPU, temperature, or unrelated scheduler changes should not force expensive network-model recomputation when network identity has not changed.

## Evidence provenance and freshness

Every edge in the topology is collected evidence, never inferred:

- **Subnet membership** comes from the interface's own collected
  IPv4/IPv6 CIDR assignments.
- **LLDP peer evidence** (`lldpcli show neighbors -f json`, where the
  exporter could run it) marks an interface as verified — the remote
  chassis/port advertised itself.  Interfaces without LLDP neighbors are
  shown as self-reported interface-table records.  No link is ever
  inferred from hostname or IP proximity.
- **IB subnet-map evidence** (`bin/cops-ib-collect` runs `ibnetdiscover`
  on a host with IB MAD access and writes `<collection_dir>/ib/fabric.json`;
  the merge resolves each NIC's sysfs-reported port GUID against the
  switch-authored links) marks an InfiniBand interface as verified —
  the switch/port binding comes from the fabric map, not the node.
  Hosts without IB MAD access record an honest `unavailable` status and
  keep the last-known fabric map.
- **Staleness** comes from collection freshness: a host whose latest
  snapshot carries no fresh agent evidence (`ssh_status` other than
  `reachable`, or a `stale` source state) is marked `stale` in the tree
  and flow views with its last collection time in the tooltip/detail.

The structural fingerprint used to key the network-model and flow caches
excludes volatile per-NIC telemetry — LLDP neighbour `age`, byte/packet
counters — so a rolling LLDP timer or traffic counter does not rebuild
the model.  Reachability/layout changes still invalidate the table/tree
model; the structure-only flow cache keeps the NOC view stable while
freshness indicators are injected per request at node-expansion time.

## Switch/PDU/UPS SNMP status

The dedicated management-side SNMP collector (`bin/cops-snmp-poll`,
`R/services/snmp_service.R`) polls declared infrastructure assets —
switches, PDUs, UPSs, environmental — using `snmp_assets.csv` plus
credential refs resolved from `site$snmp_creds_file`.

Therefore:

- topology claims switch evidence only where an SNMP snapshot actually
  exists for the asset; configured assets without snapshots stay
  inventory, not live telemetry;
- node LLDP evidence may identify an upstream switch/port but is still
  node-side evidence;
- SNMPv2c/v3 secrets live only in `snmp_creds_file`, keyed by
  `snmp_credential_ref` — never in general config or rack CSVs.

![Provider layer incl. SnmpProvider](infographics/network-topology-nodeprovider-node-exporter-htt-2.svg)

## Fabric explorer

The **Fabric** tab renders the normalized topology graph
(`R/network_topo_graph.R`) through a hierarchical Cytoscape explorer
(`www/topo-explorer.js`): aggregated fabrics → racks → switches by
default, per-switch host groups on lazy expansion, plus connectivity
matrix, port inventory, path and health-overlay modes.  See
[Fabric Explorer](network-topology-explorer.md) for the architecture,
view-mode and scale details.

## Read-only boundary

Network Topology is an observation/modeling feature. Rendering or expanding the tree must not run arbitrary network-device configuration commands.

Future switch/PDU actions, if ever added, should be a separate provider/action service with independent authorization and audit—not hidden inside topology rendering.

## Caching

The topology code maintains normalized-model/flow caches so UI expansion/search does not rebuild the entire fleet network model for unrelated metric changes.

Client expansion should request stable-ID children and preserve zoom/pan/selection state where possible.

## Related documentation

- [Fabric Explorer](network-topology-explorer.md)
- [Data Acquisition and Command Execution](data-acquisition.md)
- [Architecture](architecture.md)
- [Data Flow](data-flow.md)
- [Collectors](collectors.md)
- [Rack View](rack-view.md)
