# Installation

> [← Back to README](../README.md)

## Supported operating systems

| Host | OS | Role |
|---|---|---|
| **App host** | Ubuntu 24.04 LTS | Runs the Shiny frontend and collection orchestration |
| **OOB management host** | RHEL 8 or 9 | Receives IPMI/SSH fan-out commands from the app host |
| **Slurm login nodes** | RHEL 8/9 (cluster-standard) | Runs `sinfo`, `scontrol`, `squeue` |

The app host must have a public NIC reachable by operators. It does **not**
need routable access to BMC subnets or cluster private networks — all such
traffic is proxied through the OOB host.

## R runtime

| Requirement | Minimum | Notes |
|---|---|---|
| R | 4.3.3 | Tested on Ubuntu 24.04's CRAN package |

Install on Ubuntu:

```bash
sudo apt update
sudo apt install -y r-base r-base-dev
```

## Required R packages

| Package | Purpose |
|---|---|
| `shiny` | Web framework for the dashboard UI |
| `jsonlite` | JSON parsing for snapshots, config, and state files |
| `digest` | Content hashing (cache dedup, constant-time password comparison) |
| `DT` | DataTables rendering for Slurm, Jobs, and Inventory tabs |
| `later` | Deferred callback scheduling for UI status cleanup |
| `ssh` | Managed SSH sessions to OOB host and Slurm login nodes |
| `htmltools` | HTML tag construction and rendering |

Install all at once:

```r
install.packages(c("shiny", "jsonlite", "digest", "DT", "later", "ssh", "htmltools"))
```

## Required system packages

| Package | Installed on | Purpose |
|---|---|---|
| `ipmitool` | OOB host | BMC power, SDR, SEL, FRU, MC info via lanplus |
| `pdsh` | App host (optional) | Parallel SSH for in-band IPMI and bulk audits |
| `tmux` | App host | Detachable SOL and SSH terminal sessions |
| `rsync` | App host | Directory synchronization for deployment |
| `ssh` | App host | SSH client for managed sessions and remote commands |
| `sshpass` | App host (setup only) | One-time key copy for passwordless SSH setup |

Install on Ubuntu (app host):

```bash
sudo apt install -y ipmitool pdsh tmux rsync openssh-client sshpass
```

Install on RHEL (OOB host):

```bash
sudo dnf install -y ipmitool openssh-clients
```

## SSH key setup

All collection and command execution uses **passwordless SSH keys**. No
passwords are passed on the command line or stored in source code.

### 1. Generate a key on the app host

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -N ""
```

### 2. Copy the public key to the OOB host

```bash
ssh-copy-id -o StrictHostKeyChecking=accept-new root@<oob-host>
```

### 3. Copy the public key to each Slurm login node

```bash
ssh-copy-id -o StrictHostKeyChecking=accept-new root@<login-node>
```

### 4. Verify

```bash
ssh -o BatchMode=yes root@<oob-host> echo OK
ssh -o BatchMode=yes root@<login-node> echo OK
```

Both must print `OK` without prompting for a password. If the OOB host needs
to SSH to compute nodes, ensure its key is also deployed to the compute fleet
or use ProxyJump from the app host.

## systemd service installation

Create `/etc/systemd/system/cops.service`:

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

Enable and start:

```bash
sudo systemctl daemon-reload
sudo systemctl enable cops
sudo systemctl start cops
```

The background refresh loop (`bin/ksl-refresh`) is started automatically by
the Shiny app on first load. No separate systemd unit is required for it.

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
├── bmc_creds.json                # BMC credentials (mode 0600, on OOB host)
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
