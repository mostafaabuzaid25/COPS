# Network Topology

> [← Back to README](../README.md)

The **Network Topology** workspace is a read-only view built primarily from current node-exporter network evidence plus inventory and BMC context.

The normal data source is HTTP exporter telemetry—not an SSH probe.

## Data flow

```text
Node exporter HTTP
   |
   +-- /sys/class/net
   +-- ip address / route / link / neigh
   +-- bridge / bonding / VLAN
   +-- ethtool
   +-- nmcli
   +-- LLDP when available
   |
   v
Normalized node network evidence
   |
   +-- inventory rack/cluster/type
   +-- BMC address/context
   v
Network model -> topology / findings / report
```

See [Data Acquisition and Command Execution](data-acquisition.md) for the exact local command set.

## Evidence priority

1. **Current node-exporter OS evidence** — interface/link/address/route/neighbor and related network facts collected locally on the node.
2. **BMC context** — BMC address/controller evidence where relevant.
3. **Inventory/configuration** — rack, cluster, node type, configured aliases and physical metadata.

Historical normalized fields may still carry names such as `ssh` because the data schema predates the HTTP exporter migration. That does not mean topology collection opened an SSH session.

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

## Switch/PDU/UPS SNMP status

The current Development branch does **not** contain a production `SnmpProvider` that polls switches, PDUs, UPSs, or environmental devices.

Therefore:

- topology should not claim switch port state obtained through SNMP unless such evidence is actually present from a future provider;
- configured PDU/switch assets are inventory, not live SNMP telemetry;
- node LLDP evidence may identify an upstream switch/port but is still node-side evidence;
- SNMPv2c/v3 credentials should not be added to general config until a reviewed provider/secret-storage contract exists.

The planned architecture is:

```text
NodeProvider  -> node exporter HTTP
BmcProvider   -> Redfish / LANplus
SlurmProvider -> head exporter HTTP
SnmpProvider  -> switches / PDUs / UPSs / environment   [future]
```

## Read-only boundary

Network Topology is an observation/modeling feature. Rendering or expanding the tree must not run arbitrary network-device configuration commands.

Future switch/PDU actions, if ever added, should be a separate provider/action service with independent authorization and audit—not hidden inside topology rendering.

## Caching

The topology code maintains normalized-model/flow caches so UI expansion/search does not rebuild the entire fleet network model for unrelated metric changes.

Client expansion should request stable-ID children and preserve zoom/pan/selection state where possible.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Architecture](architecture.md)
- [Data Flow](data-flow.md)
- [Collectors](collectors.md)
- [Rack View](rack-view.md)
