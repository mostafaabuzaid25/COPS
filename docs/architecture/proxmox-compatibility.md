# Proxmox compatibility evidence

The source manifest is an audit snapshot, not a supported release bill of materials.
No base ISO checksum, package signatures, binary package closure, kernel, QEMU,
LXC template or storage-provider matrix has been validated yet.

| Source | Observed changelog head | Runtime compatibility |
|---|---|---|
| pve-installer | proxmox-installer 9.2.8 / trixie | NOT VALIDATED |
| pve-manager | pve-manager 9.2.26 / trixie | NOT VALIDATED |
| pve-container | pve-container 6.1.18 / trixie | NOT VALIDATED |
| pve-storage | libpve-storage-perl 9.1.13 / trixie | NOT VALIDATED |
| pve-cluster | pve-cluster 9.1.9 / trixie | NOT VALIDATED |
| pve-ha-manager | pve-ha-manager 5.2.5 / trixie | NOT VALIDATED |
| pve-access-control | libpve-access-control 9.2.0 / trixie | NOT VALIDATED |
| pve-common | libpve-common-perl 9.2.7 / trixie | NOT VALIDATED |
| pve-network | libpve-network-perl 1.6.8 / trixie | NOT VALIDATED |
| pve-docs | pve-docs 9.2.13 / trixie | NOT VALIDATED |

Versions are observed source changelog labels from immutable commits, not claims
that these packages are published or jointly installable. Exact commit IDs,
source URLs, capture timestamp and available tag metadata are in
`cops-os/upstream/source-manifest.json`. File hashes are in `inspection-evidence.json`.

Release promotion requires an official base ISO with independently verified digest
and signatures, signed package indexes and complete exact-version offline dependency
closure; rebuilt patched packages; UEFI and supported legacy boot tests; isolated
standalone provisioning; service isolation and persistent-volume replacement tests;
backup/restore and recovery tests; browser and existing COPS regression evidence.
Additional dependencies such as proxmox-widget-toolkit, Rust crates, Ext JS,
QEMU, kernel, firmware and Debian packages need pins, licenses and build provenance.

Local ZFS and local LVM-thin remain candidates, not certified backends. Capability
checks must come from actual selected storage. Two physical hosts do not prove
quorum resilience, database writer fencing or storage/service HA. No HA support
claim follows from this audit.
