# Configuration

> [← Back to README](../README.md)

COPS is configured through three files and a set of environment variables.
No credentials are hardcoded in source — everything sensitive lives in
root-only files outside the repository.

## clusters.json

The live config file is at the path specified by `KSL_CLUSTERS_CONFIG`
(default: `/etc/ksl-hpc/clusters/clusters.json`). The repo's
`config/clusters.json` is only a template.

### Structure

```json
{
  "clusters": [
    {
      "name": "cluster-a",
      "public_name": "Cluster A",
      "head_node": "login-a.example.edu",
      "login_node": "login-a.example.edu",
      "ssh_user": "root",
      "color": "#2F6E8F"
    }
  ],
  "ipmi": {
    "collector_host": "oob-host",
    "oob_execution_node": "oob-host",
    "creds_file": "/etc/ksl-hpc/bmc_creds.json",
    "interface": "lanplus",
    "fallback_inband": false,
    "timeout_s": 10,
    "max_workers": 24
  },
  "ssh": {
    "max_workers": 32
  },
  "bmc_map_file": "/opt/ksl-hpc-ops/config/bmc_map.txt"
}
```

### clusters array

| Field | Type | Description |
|---|---|---|
| `name` | string | Internal cluster identifier (used as snapshot key) |
| `public_name` | string | Display name shown in the UI |
| `head_node` | string | Slurm head/login node hostname for SSH |
| `login_node` | string | Login node (falls back to `head_node` if absent) |
| `ssh_user` | string | SSH user for Slurm collection (default: `root`) |
| `color` | string | Hex color (`#RRGGBB`) for cluster badges in the UI |

### ipmi section

| Field | Type | Default | Description |
|---|---|---|---|
| `collector_host` | string | — | Host that runs the collector (informational) |
| `oob_execution_node` | string | — | OOB jumphost for `ipmitool` fan-out. Empty or `"local"` means run locally. |
| `creds_file` | string | `/etc/ksl-hpc/bmc_creds.json` | Path to BMC credential file on the OOB host |
| `interface` | string | `lanplus` | IPMI interface type |
| `fallback_inband` | boolean | `false` | Fall back to in-band IPMI via pdsh |
| `timeout_s` | integer | `10` | Per-BMC IPMI timeout in seconds |
| `max_workers` | integer | `24` | Parallel `ipmitool` targets via `xargs -P` |

### ssh section

| Field | Type | Default | Description |
|---|---|---|---|
| `max_workers` | integer | `32` | Parallel SSH sessions to compute nodes |

> SSH inherits the IPMI worker count only if it was raised above the SSH
> default of 32. This keeps the knobs independent — BMC RMCP+ is slow and
> session-limited while sshd is cheap.

### bmc_map_file

Path to the legacy-name → BMC IP mapping file. Used for power control and SOL
console to resolve BMC addresses. Keyed by **legacy** node names (e.g.
`comp349`), not Slurm names (`compt349`).

## racks.csv

The rack layout CSV is the source of truth for physical placement. There is
no rack/RU data source on the cluster (no xCAT, no genders attributes), so
this file must be supplied by operators.

### Format

```csv
hostname,rack,ru,height,cluster,high_bw,low_bw,type,bmc_ip,bmc_user,bmc_check
node001,KH20,42,2,cluster-a,node001t,node001,GPU,10.0.0.1,root,-
node002,KH20,40,1,cluster-a,node002t,node002,CPU,10.0.0.2,root,-
switch01,KH20,41,1,,switch01,switch01,SWITCH,,,-
```

### Column reference

| Column | Required | Description |
|---|---|---|
| `hostname` | yes | Legacy node name (rack CSV key). Must match `bmc_map.txt`. |
| `rack` | yes | Rack name (e.g. `KH20`) |
| `ru` | yes | Rack unit position (top = highest number) |
| `height` | yes | Height in U (e.g. 2 for a 2U server). Critical for correct drawing. |
| `cluster` | no | Cluster internal name (static fallback if Slurm is unavailable) |
| `high_bw` | no | Slurm (high-bandwidth) name — the SSH target for telemetry |
| `low_bw` | no | Legacy/IPMI name — used for BMC lookups |
| `type` | no | Node type: `GPU`, `CPU`, `SMP`, `HEADNODE`, `SWITCH`, `PDU`, `RDS`, etc. |
| `bmc_ip` | no | BMC IP address. A valid IP defines a server as a collection target. |
| `bmc_user` | no | BMC username (default: `root`) |
| `bmc_check` | no | BMC check method (populated by collector: `lanplus`, `inband`, etc.) |

### Rules

- `hostname` for server-type rows is the **legacy** name (e.g. `comp349`).
  Slurm uses a different form (`compt349`); conversion is handled by
  `ksl_slurm_name()` / `ksl_legacy_name()`.
- `height` matters: an R760xa is 2U. Without it the drawing invents empty
  slots that do not exist in the room.
- A row with a valid `bmc_ip` and type `cpu`/`gpu`/`smp`/`headnode` is
  treated as a collection target. Other rows (switches, PDUs, panels) are
  rack furniture.
- The app does **not** fall back to the example file. With no `racks.csv`,
  the Racks view states "rack layout not configured."

## Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `KSL_RACKS` | `/opt/ksl-hpc-ops/config/racks.csv` | Path to the rack layout CSV |
| `KSL_CLUSTERS_CONFIG` | `/etc/ksl-hpc/clusters/clusters.json` | Path to the live cluster config |
| `KSL_APP_PASSWORD` | *(empty)* | App login password. If unset, falls back to `/etc/ksl-hpc/auth.json`. If neither is set, runs in unauthenticated dev mode. |
| `KSL_APP_ROLE` | `admin` | Default role for the session (`viewer`, `operator`, `admin`) |
| `KSL_POLL_MS` | `2000` | Shiny UI cache poll interval in milliseconds |
| `KSL_SSH_TIMEOUT` | `180` | Backend SSH command timeout in seconds |
| `KSL_COLLECTOR` | `/opt/ksl-hpc-api/bin/ksl-collect` | Collector script path |
| `KSL_API_BASE` | *(empty)* | Phase 6 FastAPI base URL (unused in current architecture) |
| `KSL_CACHE_DIR` | `/var/cache/ksl-hpc-ops` | Legacy compatibility cache directory |
| `KSL_AUDIT_LOG` | `/var/log/ksl-hpc-ops/audit.log` | Audit log file path |
| `KSL_REFRESH_INTERVAL` | `20` | Background refresh loop interval in seconds |
| `KSL_FULL_REFRESH_INTERVAL` | `900` | Full IPMI/SSH sweep interval in seconds |

### Staleness windows

Each source has an independent freshness window. Data older than the window
is relabelled `STALE` (value retained, not zeroed).

| Source | Default window | Env override |
|---|---|---|
| IPMI | 1200 s (20 min) | `KSL_IPMI_STALE_SECONDS` |
| SSH | 1200 s (20 min) | `KSL_SSH_STALE_SECONDS` |
| Slurm | 60 s (1 min) | `KSL_SLURM_STALE_SECONDS` |

## auth.json (optional)

If `KSL_APP_PASSWORD` is not set, the app reads `/etc/ksl-hpc/auth.json`
(mode `0600`, root-only):

```json
{
  "password": "changeme",
  "role": "admin"
}
```

## Related documentation

- [Installation](installation.md) — System setup and systemd service
- [Architecture](architecture.md) — Three-tier topology
- [Security](security.md) — Credential protection and authorization
