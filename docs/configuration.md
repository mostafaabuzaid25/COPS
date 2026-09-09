# Configuration

> [← Back to README](../README.md)

COPS separates source templates from live operational state. Environment
variables in `/etc/cops/cops.env` override `config/site.yml`; production
inventory, credentials, databases, PKI, caches, reports, and logs should live
outside the checkout.

## Precedence and ownership

1. Built-in safe defaults in `R/site.R`.
2. Repository `config/site.yml` sample/base values.
3. `COPS_*` environment variables, normally loaded by systemd from
   `/etc/cops/cops.env`.
4. Feature-specific configuration and persistent databases.

The UI can save selected configuration such as notification routing, colors,
infrastructure groups, and inventory. Give the service write
access only to the specific live files it must manage.

## Site environment

Use `deploy/systemd/cops.env` as the complete template. Important groups are:

| Group | Variables |
|---|---|
| Identity/site | `COPS_MGMT`, `COPS_FND`, `COPS_INSTITUTIONAL_DOMAIN`, `COPS_ADMIN_EMAIL`, `COPS_SUPERUSERS`, `COPS_BOOTSTRAP_ADMINS` |
| Listener/tunnel | `COPS_SHINY_HOST`, `COPS_SHINY_PORT`, `COPS_TUNNEL_*`, `COPS_WEBSOCKIFY_PORT` |
| Data/config | `COPS_CLUSTERS_CONFIG`, `COPS_RACKS_FILE`, `COPS_RACK_PDUS_FILE`, `COPS_BMC_MAP_FILE`, `COPS_BMC_CREDS_FILE` |
| Collection/history | `COPS_COLLECTION_DIR`, `COPS_COLLECTION_FILE`, `COPS_IPMI_CYCLE_FILE`, `COPS_CACHE_DIR`, `COPS_SNAPSHOT_DB`, `COPS_SNAPSHOT_HEARTBEAT`, `COPS_SNAPSHOT_HISTORY_DAYS`, `COPS_SNAPSHOT_RESTORE_INTERVAL`, `COPS_SNAPSHOT_RESTORE_DAYS` |
| Authentication | `COPS_AUTH_DB`, `COPS_AUTH_MODE_FILE`, `COPS_AUDIT_LOG` |
| Notifications/reports/docs/assets | `COPS_NOTIFICATIONS_CONFIG`, `COPS_LIB_DIR`, `COPS_NOTIFY_SNAPSHOT`, `COPS_REPORTS_DIR`, `COPS_PUBLIC_DOCS_DIR`, `COPS_RETIRED_ASSETS_DIR`, `COPS_FROM_NAME`, `COPS_FROM_ADDRESS` |
| HTTPS | `COPS_TLS_HOSTNAME`, `SERVER_CA_CERT`, `SERVER_CERT`, `SERVER_KEY`, `COPS_PROXY_SECRET_FILE` |

In production, `COPS_SHINY_HOST` must remain `127.0.0.1`.

## Cluster configuration

`COPS_CLUSTERS_CONFIG` points to the live JSON file. The sample
`config/clusters.json` shows the supported structure:

```json
{
  "clusters": [
    {
      "name": "cluster1",
      "public_name": "Cluster 1",
      "head_node": "cluster1-head.example.edu",
      "login_node": "cluster1-head.example.edu",
      "exporter_host": "cluster1-head.example.edu",
      "exporter_port": 3835,
      "ssh_username": "root",
      "scheduler": "slurm",
      "enabled": true,
      "color": "#A6C8FF",
      "naming": {
        "before": "t",
        "after": ""
      }
    }
  ],
  "ipmi": {
    "execution": "local",
    "creds_file": "/etc/cops-hpc/bmc_creds.json",
    "interface": "lanplus",
    "timeout_s": 10,
    "max_workers": 24
  },
  "ssh": {"max_workers": 32},
  "bmc_map_file": "/etc/cops-hpc-ops/bmc_map.txt"
}
```

Cluster names are stable internal identifiers. `public_name` and `color` are
presentation values. `head_node` / `login_node` / `exporter_host` are used for
the HTTP exporter and legacy SSH paths; the default exporter port is `3835`
(`COPS_EXPORTER_PORT`). `naming` controls the legacy ↔ Slurm name transform.
Keep IPMI and SSH worker limits independent: BMCs are usually more
session-constrained than sshd.

## Rack inventory

`COPS_RACKS_FILE` is a CSV with this current schema:

```csv
hostname,rack,ru,height,cluster,high_bw,low_bw,ssh_host,type,bmc_ip,bmc_user,bmc_check
node01,RACK-01,24,1,CLUSTER1,node01,node01,node01,CPU,10.0.1.1,root,OK
```

| Column | Meaning |
|---|---|
| `hostname` | Stable display/inventory identity |
| `rack`, `ru`, `height` | Physical placement and occupied rack units |
| `cluster` | Cluster/group association |
| `high_bw`, `low_bw` | Site naming/address aliases when applicable |
| `ssh_host` | Validated SSH/pdsh target |
| `type` | CPU, GPU, SMP, HEADNODE, STORAGE, or infrastructure type |
| `bmc_ip`, `bmc_user` | BMC address/user reference; password is never stored here |
| `bmc_check` | Inventory validation/collection state |

Run `bin/cops-validate-inventory` before collection. Avoid rack-unit overlap,
duplicate hostnames/addresses, unresolvable SSH targets, and credentials in CSV.

Rows with `type=PDU` are treated as zero-U vertical equipment. Every rack gets
four visual PDU bays (two left and two right), and legacy PDU rows are assigned
to open bays using their RU values only as ordering hints. Electrical metadata
is stored in `COPS_RACK_PDUS_FILE`; when unset it defaults to `rack_pdus.csv`
beside `COPS_RACKS_FILE`:

```csv
rack,slot,device,amps,voltage,phase,feed,label
KH12,1,pdu-kh12-a,30,208,3,UPS-A,Rear left A
KH12,2,pdu-kh12-b,60,208,3,UPS-B,Rear left B
```

Slots are numbered 1–2 on the left and 3–4 on the right. The Racks workspace
can create and update this file through an administrator-only PDU bay editor.
Blank electrical values remain explicitly unknown.

Rack-mounted power distribution units use `type=RACK_PDU`. They require a real
`RU` and `HEIGHT`, consume those rack units, participate in overlap validation,
and render in the main equipment column. `RACK PDU`, `RACK-MOUNT PDU`, and
`HORIZONTAL PDU` are accepted on import and normalized to `RACK_PDU`. Keep
plain `PDU` for vertical zero-U equipment only.

### Retired asset archive

`COPS_RETIRED_ASSETS_DIR` defaults to `<COPS_LIB_DIR>/retired-assets` and must
be a dedicated root-protected directory. Each retired asset is stored as one
mode-`0600` JSON record containing its inventory row, alias set, final
normalized snapshot, retirement timestamp, actor, reason, and schema version.
Sensitive key names are recursively redacted before persistence.

Retirement removes the corresponding row from `COPS_RACKS_FILE`. The collector
also reads the archive as a defense-in-depth exclusion list, so canonical,
high-bandwidth, low-bandwidth, and SSH aliases cannot be recollected while the
archive record is present. Back up the retired archive with other durable COPS
state; it is not a cache.

## BMC map and credentials

The BMC map is a simple node/address mapping used when inventory does not
provide an address. The credential file is separate, root-protected JSON with
one or more profiles and optional node/profile affinity. It must not be
committed or exposed to the UI.

Use `IPMI_PASSWORD`/`ipmitool -E`; never pass passwords with `-P`.

## Authentication and permissions

| File/state | Purpose |
|---|---|
| `config/auth.yml` | Non-secret authentication policy template |
| `config/permissions.yml` | Capability and role policy |
| `COPS_AUTH_DB` | Users, access states, password verifiers, sessions, invitations, audit metadata |
| `COPS_AUTH_MODE_FILE` | Operational authentication/maintenance mode |

Linux/SSSD establishes identity eligibility; COPS grants application access and
capabilities. Application configuration must not create system accounts.

## Notification configuration

`COPS_NOTIFICATIONS_CONFIG` selects the active routing file. Production should
set it to `/etc/cops-hpc-ops/notifications.yml`; development falls back to
`config/notifications.yml`. Start from `config/notifications.example.yml`.
The file contains:

- global enablement and sender identity;
- local sendmail path;
- built-in event-feed toggles;
- thresholds and collection-staleness policy;
- cooldown/repeat behavior;
- named recipient groups;
- retry limits and per-recipient flood caps.

Because the active file contains email addresses, never publish it. The
notification database under `COPS_LIB_DIR` stores rule state, transitions,
outbox records, attempts, custom rules, and report history; it is runtime data
and must not be published.

Custom-rule limits can be tuned with:

| Variable | Default | Bounds |
|---|---:|---:|
| `COPS_CUSTOM_RULE_TIMEOUT` | 60 seconds | 5–300 seconds |
| `COPS_CUSTOM_RULE_FANOUT` | 32 | 1–128 workers |

## Collection and freshness

Collection stores per-source records beneath `COPS_COLLECTION_DIR` and publishes
`COPS_COLLECTION_FILE` atomically. Each IPMI, SSH, and Slurm source has its own
state/freshness. Configure the refresh systemd service/timer or site cycle file;
do not use browser sessions as the background scheduler.

The common cache/report paths are derived from `COPS_CACHE_DIR` unless
overridden by `COPS_REFRESH_LOG`, `COPS_REPORTS_DIR`, `COPS_PUBLIC_DOCS_DIR`,
or `COPS_NOTIFY_SNAPSHOT`.

### Snapshot history and Time Machine

Each production collection entry point invokes `bin/cops-snapshot-record` after every successful
collection. The recorder deduplicates identical merged files, stores changed
per-node operational metrics plus a heartbeat, and periodically stores a
compressed full JSON restore point. Defaults are:

| Variable | Default | Purpose |
|---|---:|---|
| `COPS_SNAPSHOT_DB` | `/var/lib/cops/snapshot-history.sqlite` | SQLite history and compressed restore-point store |
| `COPS_SNAPSHOT_HEARTBEAT` | 300 seconds | Maximum interval between unchanged node-history points |
| `COPS_SNAPSHOT_HISTORY_DAYS` | 30 days | Metadata and node metric retention |
| `COPS_SNAPSHOT_RESTORE_INTERVAL` | 3600 seconds | Scheduled full-payload cadence |
| `COPS_SNAPSHOT_RESTORE_DAYS` | 7 days | Compressed full-payload retention |
| `COPS_SNAPSHOT_TIME_MACHINE_DIR` | beside the database | Root-protected mounted historical observation and pointer |

SQLite uses WAL and a busy timeout for refresh/Shiny concurrency. The database
and Time Machine directory are operational state: protect and back them up, but
do not publish them. Time Machine never overwrites `COPS_COLLECTION_FILE`; the
collector continues publishing live data while the application reads the
explicit historical override.

## Reports

`COPS_REPORTS_DIR` must be writable by the report worker and readable by the
Shiny static resource path. Stable published filenames are:

```text
COPS_Data_Center_Report_Latest.html
COPS_Data_Center_Report_Latest.pdf
COPS_Network_Report_Latest.html
COPS_Network_Report_Latest.pdf
```

Publishing uses staging files so users do not receive partial reports.

## HTTPS

The frontend presents one server certificate for the configured public
hostname. COPS does not use client certificates. `SERVER_CA_CERT` must identify
the public self-signed root certificate that signs the live HTTPS server; COPS
attaches this public file to access-approval and allowed-user resend emails.
Never point it at a private key or leaf certificate. Key settings include:

| Variable | Purpose |
|---|---|
| `COPS_TLS_HOSTNAME` | Exact public HTTPS hostname expected by Shiny |
| `SERVER_CA_CERT`, `SERVER_CERT`, `SERVER_KEY` | Public-server trust and leaf material |
| `COPS_PROXY_SECRET_FILE` | Shared secret proving trusted reverse-proxy context |

Keep the server private key and any CA signing key outside the repository with
the narrowest practical permissions. The browser authenticates the server;
users authenticate with Linux identity and a COPS password.

## Theme and colors

Color presets and per-category overrides live in the cluster configuration.
The Config UI previews changes immediately and saves explicit colors for Slurm
states, health states, hardware types, cluster palette, and topology components.
Verify both light and dark themes after changing colors.

## Documentation Center

The main **Documentation** workspace reads its curated catalog from
`R/docs_ui.R` and renders repository Markdown locally with CommonMark and
GitHub-style extensions. It does not require an external documentation service.
Only `docs/infographics/` is registered as a static resource path; arbitrary
repository files are not exposed by the reader.

At application startup, the same curated catalog is rendered into a static
site at `COPS_PUBLIC_DOCS_DIR` (default:
`<COPS_CACHE_DIR>/public-docs`). Shiny exposes that generated directory at
`/documentation/` without requiring a COPS session. The builder publishes only
cataloged guide HTML and references the published infographic path; it does not
copy Markdown sources, application configuration, runtime state, or arbitrary
repository files.

Add a maintained guide to the catalog with a stable ID, title, path, category,
audience, icon, summary, and search keywords. Keep historical implementation
notes out of the operational catalog. Validate formatting and local links with:

```bash
Rscript --vanilla tests/test-docs.R
```

## Validation

```bash
python3 -m json.tool "$COPS_CLUSTERS_CONFIG"
./bin/cops-validate-inventory
./bin/cops-sanity-check
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-notifications.R
Rscript --vanilla tests/test-https-security.R
Rscript --vanilla tests/test-https-ca-onboarding.R
```

## Related documentation

- [Installation](installation.md)
- [Collectors](collectors.md)
- [Notifications](notifications.md)
- [Security](security.md)
- [Troubleshooting](troubleshooting.md)
