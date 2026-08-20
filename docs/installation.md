# Installation

> [← Back to README](../README.md)

## Supported operating systems

| Host | OS | Role |
|---|---|---|
| **hpcmgmt1** | RHEL 8.10 | Single application, collection, cache, IPMI, and orchestration host |
| **Slurm head nodes** | RHEL 8/9 (cluster-standard) | Runs `sinfo`, `scontrol`, `squeue` |

hpcmgmt1 must have a public NIC reachable by operators, direct access to BMC
subnets for local `ipmitool`, and SSH access to Slurm head nodes.

## R runtime

| Requirement | Minimum | Notes |
|---|---|---|
| R | 4.3.3 | Tested on RHEL 8.10 |

Install on RHEL 8.10:

```bash
sudo dnf install -y R R-devel
```

## Required R packages

| Package | Purpose |
|---|---|
| `shiny` | Web framework for the dashboard UI |
| `jsonlite` | JSON parsing for snapshots, config, and state files |
| `digest` | Content hashing (cache dedup, constant-time password comparison) |
| `DT` | DataTables rendering for Slurm, Jobs, and Inventory tabs |
| `later` | Deferred callback scheduling for UI status cleanup |
| `ssh` | Managed SSH sessions to Slurm head nodes |
| `htmltools` | HTML tag construction and rendering |

Install all at once:

```r
install.packages(c("shiny", "jsonlite", "digest", "DT", "later", "ssh", "htmltools"))
```

## Required system packages

| Package | Installed on | Purpose |
|---|---|---|
| `ipmitool` | hpcmgmt1 | BMC power, SDR, SEL, FRU, MC info via lanplus |
| `pdsh` | hpcmgmt1 | Parallel SSH for compute-node telemetry and bulk audits |
| `tmux` | hpcmgmt1 | Detachable SOL and SSH terminal sessions |
| `ssh` | hpcmgmt1 | SSH client for managed sessions to Slurm head nodes |
| `sshpass` | hpcmgmt1 (setup only) | One-time key copy for passwordless SSH setup |

Install on RHEL 8.10 (hpcmgmt1):

```bash
sudo dnf install -y ipmitool pdsh tmux openssh-clients sshpass
```

## SSH key setup

All collection and command execution uses **passwordless SSH keys**. No
passwords are passed on the command line or stored in source code.

### 1. Generate a key on hpcmgmt1

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -N ""
```

### 2. Copy the public key to each Slurm head node

```bash
ssh-copy-id -o StrictHostKeyChecking=accept-new root@markov01
ssh-copy-id -o StrictHostKeyChecking=accept-new root@hpc11
ssh-copy-id -o StrictHostKeyChecking=accept-new root@hpcmaster1
```

### 3. Verify

```bash
ssh -o BatchMode=yes root@markov01 echo OK
ssh -o BatchMode=yes root@hpc11 echo OK
ssh -o BatchMode=yes root@hpcmaster1 echo OK
```

All must print `OK` without prompting for a password. Ensure hpcmgmt1's key
is also deployed to compute nodes for SSH telemetry collection.

## systemd service installation

The systemd unit files are provided in `deploy/systemd/` in the repository.

Copy them to the systemd directory:

```bash
cp deploy/systemd/ksl-shiny.service /etc/systemd/system/
cp deploy/systemd/ksl-refresh.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable ksl-shiny ksl-refresh
systemctl start ksl-shiny ksl-refresh
```

Example `ksl-shiny.service`:

```ini
[Unit]
Description=COPS — Cluster Operations Platform & Services
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/ksl-hpc-ops
Environment=KSL_APP_PASSWORD=changeme
Environment=KSL_RACKS=/opt/ksl-hpc-ops/config/racks.csv
Environment=KSL_CLUSTERS_CONFIG=/etc/ksl-hpc/clusters/clusters.json
ExecStart=/usr/bin/R -e "shiny::runApp('/opt/ksl-hpc-ops', host='0.0.0.0', port=3838)"
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
```

The background refresh loop (`ksl-refresh.service`) runs `bin/ksl-refresh`
as a separate systemd unit.

## Config directory structure

```
/opt/ksl-hpc-ops/                 # Application source (this repo)
├── app.R                         # Shiny entry point
├── R/                            # Backend logic
├── bin/                          # CLI scripts (ksl-refresh, ksl-fetch-missing, etc.)
├── config/                       # Template config (not used at runtime)
│   ├── clusters.json             # Template cluster config
│   ├── racks.csv                 # Operator-supplied rack layout
│   └── bmc_map.txt               # Legacy-name → BMC IP mapping
├── docs/                         # This documentation
└── tests/                        # R regression tests

/etc/ksl-hpc/                     # Runtime config (root-only)
├── auth.json                     # App password and role (mode 0600)
├── bmc_creds.json                # BMC credentials (mode 0600, on hpcmgmt1)
└── clusters/
    └── clusters.json             # Live cluster configuration

/etc/ksl-hpc-ops/                 # Collection cache (root-only)
└── collection/
    ├── ipmi/                     # Per-node IPMI records
    ├── ssh/                      # Per-node SSH records
    ├── slurm/<cluster>/          # Per-cluster Slurm records
    ├── nodes/                    # Merged per-node records
    ├── merged/
    │   └── all.json              # Combined snapshot (read by Shiny)
    └── state/                    # Per-source state files

/var/cache/ksl-hpc-ops/           # Legacy compatibility cache
/var/log/ksl-hpc-ops/             # Audit log
```

> **Important:** The live config is `/etc/ksl-hpc/clusters/clusters.json`
> (set via `KSL_CLUSTERS_CONFIG`). The repo's `config/clusters.json` is only
> a template — editing it does not change runtime behaviour.

## Related documentation

- [Configuration](configuration.md) — `clusters.json`, `racks.csv`, env vars
- [Security](security.md) — Credential protection and SSH topology
- [Development](development.md) — Dev workflow and deployment
