# Installation

> [← Back to README](../README.md)

## Supported operating systems

| Host | OS | Role |
|---|---|---|
| **<COPS_MGMT>** | RHEL 8.10 | Single application, collection, cache, IPMI, and orchestration host |
| **Slurm head nodes** | RHEL 8/9 (cluster-standard) | Runs `sinfo`, `scontrol`, `squeue` |

<COPS_MGMT> must have a public NIC reachable by operators, direct access to BMC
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
| `ipmitool` | <COPS_MGMT> | BMC power, SDR, SEL, FRU, MC info via lanplus |
| `pdsh` | <COPS_MGMT> | Parallel SSH for compute-node telemetry and bulk audits |
| `tmux` | <COPS_MGMT> | Detachable SOL and SSH terminal sessions |
| `ssh` | <COPS_MGMT> | SSH client for managed sessions to Slurm head nodes |
| `sshpass` | <COPS_MGMT> (setup only) | One-time key copy for passwordless SSH setup |

Install on RHEL 8.10 (<COPS_MGMT>):

```bash
sudo dnf install -y ipmitool pdsh tmux openssh-clients sshpass
```

## SSH key setup

All collection and command execution uses **passwordless SSH keys**. No
passwords are passed on the command line or stored in source code.

### 1. Generate a key on <COPS_MGMT>

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -N ""
```

### 2. Copy the public key to each Slurm head node

```bash
ssh-copy-id -o StrictHostKeyChecking=accept-new root@<COPS_SLURM_HEAD_EXAMPLE>
ssh-copy-id -o StrictHostKeyChecking=accept-new root@<COPS_SLURM_HEAD_EXAMPLE>
ssh-copy-id -o StrictHostKeyChecking=accept-new root@<COPS_SLURM_HEAD_EXAMPLE>
```

### 3. Verify

```bash
ssh -o BatchMode=yes root@<COPS_SLURM_HEAD_EXAMPLE> echo OK
ssh -o BatchMode=yes root@<COPS_SLURM_HEAD_EXAMPLE> echo OK
ssh -o BatchMode=yes root@<COPS_SLURM_HEAD_EXAMPLE> echo OK
```

All must print `OK` without prompting for a password. Ensure <COPS_MGMT>'s key
is also deployed to compute nodes for SSH telemetry collection.

## systemd service installation

The systemd unit files are provided in `deploy/systemd/` in the repository.

Copy them to the systemd directory:

```bash
cp deploy/systemd/cops-hpc-ops-shiny.service /etc/systemd/system/
cp deploy/systemd/cops-hpc-ops-refresh.service /etc/systemd/system/
cp deploy/systemd/cops-hpc-ops-tunnel.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now cops-hpc-ops-shiny cops-hpc-ops-refresh cops-hpc-ops-tunnel
```

The Shiny unit binds **loopback only** (`host='127.0.0.1'`).  Do not change it
to `0.0.0.0`: browser access goes exclusively through the <COPS_FND> frontend.

The background refresh loop (`cops-hpc-ops-refresh.service`) runs
`bin/cops-refresh` as a separate systemd unit.

### Frontend tunnel (<COPS_FND>)

`cops-hpc-ops-tunnel.service` on <COPS_MGMT> initiates the reverse SSH tunnel:

```text
-R 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>:127.0.0.1:<COPS_SHINY_PORT>  root@<COPS_FND>
```

Requirements on <COPS_FND> (one-time):

- <COPS_MGMT>'s `/root/.ssh/id_ed25519.pub` in `/root/.ssh/authorized_keys`,
  restricted with `no-agent-forwarding,no-X11-forwarding`
- nginx vhost listening on `:<COPS_SHINY_PORT>` proxying to `http://127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>`
  with WebSocket `Upgrade`/`Connection` headers and a long
  `proxy_read_timeout`

No SSH access from <COPS_FND> to <COPS_MGMT> is required or permitted.

Verification:

```bash
# <COPS_MGMT>
systemctl status cops-hpc-ops-shiny cops-hpc-ops-refresh cops-hpc-ops-tunnel
ss -lntp | grep ':<COPS_SHINY_PORT>'          # 127.0.0.1:<COPS_SHINY_PORT> only
curl -I http://127.0.0.1:<COPS_SHINY_PORT>/   # 200

# <COPS_FND>
ss -lntp | grep -E ':<COPS_SHINY_PORT>|:<COPS_TUNNEL_HTTP_REMOTE_PORT>' # nginx 0.0.0.0:<COPS_SHINY_PORT>, sshd 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>

# anywhere
curl -I http://<COPS_FND>:<COPS_SHINY_PORT>/   # 200
```

## Config directory structure

```
<COPS_APP_DIR>/                 # Application source (this repo)
├── app.R                         # Shiny entry point
├── R/                            # Backend logic
├── bin/                          # CLI scripts (cops-refresh, cops-fetch-missing, etc.)
├── config/                       # Template config (not used at runtime)
│   ├── clusters.json             # Template cluster config
│   ├── racks.csv                 # Operator-supplied rack layout
│   └── bmc_map.txt               # Legacy-name → BMC IP mapping
├── docs/                         # This documentation
└── tests/                        # R regression tests

<COPS_BMC_CREDS_FILE> directory/     # Runtime config (root-only)
├── <COPS_AUTH_LEGACY_PASSWORD_FILE>  # App password and role (mode 0600)
├── <COPS_BMC_CREDS_FILE>             # BMC credentials (mode 0600, on <COPS_MGMT>)
└── <COPS_CLUSTERS_CONFIG> directory/
    └── <COPS_CLUSTERS_CONFIG>        # Live cluster configuration

<COPS_COLLECTION_DIR>/                 # Collection cache (root-only)
├── ipmi/                     # Per-node IPMI records
├── ssh/                      # Per-node SSH records
├── slurm/<cluster>/          # Per-cluster Slurm records
├── nodes/                    # Merged per-node records
├── merged/
│   └── <COPS_COLLECTION_FILE>              # Combined snapshot (read by Shiny)
└── state/                    # Per-source state files

<COPS_CACHE_DIR>/           # Legacy compatibility cache
<COPS_LOG_DIR>/             # Audit log
```

> **Important:** The live config is `<COPS_CLUSTERS_CONFIG>`
> (set via `COPS_CLUSTERS_CONFIG`). The repo's `config/clusters.json` is only
> a template — editing it does not change runtime behaviour.

## Related documentation

- [Configuration](configuration.md) — `clusters.json`, `racks.csv`, env vars
- [Security](security.md) — Credential protection and SSH topology
- [Development](development.md) — Dev workflow and deployment
