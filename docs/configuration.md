# Configuration

> [← Back to README](../README.md)

COPS separates repository templates from live operational configuration. Production inventory, credentials, tokens, databases, caches, reports, and logs should live outside the checkout.

The current runtime uses verified HTTPS Target Agents, management-side OOB FreeIPMI and read-only SNMP. Configuration names inherited from the older SSH collector remain for compatibility but must not be interpreted as the default transport.

See [Data Acquisition and Command Execution](data-acquisition.md).

## Canonical site configuration

`R/site.R` (`cops_site()`) is the single source of truth for
deployment/runtime configuration.  `config/site.yml` is the operator-facing
file: agent/API transport (`agent_port`, `api_base`, `api_token_file`,
`exporter_token_file`, `agent_registry`, `agent_ca_dir`, `ssh_ca_dir`,
`ssh_ca_principals`, `collector_command`), paths (`app_dir`, `cache_dir`,
`collection_dir`,
`lib_dir`, `config_dir`, `node_hosts_file`), management edge
(`mgmt`, `mgmt_edge`, `mgmt_priv_domain`), and the compatibility
`cluster_prefix_map`.  Implementation code reads `cops_site()$key` or an
accessor (`cops_agent_port()`, `cops_config_file()`, `cops_mgmt_edge()`,
`cops_registry_path()`); scattered `Sys.getenv()` defaults must not be
added outside `cops_site_env()`.

## Precedence

Typical precedence is:

1. built-in safe defaults (`COPS_SITE_DEFAULTS` in `R/site.R`);
2. `config/site.yml` (located by `COPS_SITE_CONFIG`, then
   `<cwd>/config/site.yml`, then `<app_dir>/config/site.yml`);
3. `COPS_*` environment variables loaded by systemd/site policy;
4. feature-specific live configuration/database state.

Give the service write access only to files it is expected to manage.

## Important environment groups

| Area | Examples |
|---|---|
| Site/identity | `COPS_MGMT`, `COPS_FND`, institutional domain/admin settings |
| Shiny/tunnel | `COPS_SHINY_HOST`, `COPS_SHINY_PORT`, `COPS_TUNNEL_*` |
| Inventory | `COPS_RACKS_FILE`, `COPS_RACK_PDUS_FILE`, `COPS_BMC_MAP_FILE` |
| Cluster/scheduler | `COPS_CLUSTERS_CONFIG`, `COPS_AGENT_PORT` (`COPS_EXPORTER_PORT` legacy alias), agent host/port fields |
| Hardware | `COPS_BMC_MAP_FILE` (metadata only — `bmc_ip` labels, no transport) |
| Collection | `COPS_COLLECTION_DIR`, `COPS_COLLECTION_FILE`, cache/history paths |
| Target Agent | `COPS_AGENT_PORT` (or legacy `COPS_EXPORTER_PORT`), `COPS_EXPORTER_TOKEN_FILE`, allow/token settings |
| Authentication/audit | `COPS_AUTH_DB`, `COPS_AUTH_MODE_FILE`, `COPS_AUDIT_LOG` |
| Notifications/reports | notification config, library/report directories, sender identity |

Keep Shiny behind the configured HTTPS proxy: loopback for conventional
same-host access, or an explicitly protected private address for Core LXC.
Do not expose the application listener directly to untrusted networks.

## Cluster configuration

`COPS_CLUSTERS_CONFIG` points to the live cluster JSON. A conceptual cluster entry is:

```json
{
  "name": "cluster1",
  "public_name": "Cluster 1",
  "head_node": "cluster1-head.example.edu",
  "login_node": "cluster1-head.example.edu",
  "exporter_host": "cluster1-head.example.edu",
  "exporter_port": 3835,
  "scheduler": "slurm",
  "enabled": true,
  "color": "#A6C8FF",
  "naming": {
    "before": "t",
    "after": ""
  }
}
```

### Exporter host

For normal Slurm collection/actions, `exporter_host`/`exporter_port` identify the HTTP agent endpoint. When omitted, code falls back to the configured head/login host plus `cops_agent_port()` (`COPS_AGENT_PORT`, legacy alias `COPS_EXPORTER_PORT`, site.yml `agent_port`, default `3835`).

`ssh_username` and related SSH fields may still exist for interactive/bootstrap/legacy paths. They are not the primary Slurm transport.

## Collector settings

A typical configuration may still contain sections such as:

```json
{
  "ipmi": {
    "execution": "local",
    "interface": "freeipmi_oob",
    "timeout_s": 10,
    "max_workers": 24
  },
  "ssh": {
    "max_workers": 32
  }
}
```

Interpretation:

- `ipmi.max_workers` controls bounded hardware-source concurrency in the
  collector pool (the work itself is local on each node via its agent).
- historical `ssh.max_workers` is still consumed by compatibility/legacy paths and may also influence older node-collector concurrency code; it does not mean HTTP exporter collection establishes SSH sessions.
- future configuration should prefer neutral names such as `node.max_workers` when a versioned schema migration is introduced.

## Target Agent configuration

Use the installed `cops-agent` and `cops-updater` packages and their generated
configuration. Initial bootstrap is manual through Agent Management; normal
updates use the authenticated updater API. See [Target Agent](target-agent.md).
`cops_agent_port()` resolves the management client port; `COPS_EXPORTER_PORT`
is a legacy alias, not a separate collector.

Enrolled traffic uses verified HTTPS/mTLS. Missing trust or management identity
fails closed. Legacy action-token paths remain authenticated where supported;
they are not a reason to deploy a standalone exporter or plaintext agent.
There are no SSH collection fallback switches. The retired management
interface/CIDR policy is not a current source restriction; upstream ACLs own
network access.

## Deployment mapping

The current handover records Core inside LXC CT 100. Conventional systemd
templates and reverse tunnels remain available, but service names, addresses
and paths are site-specific. Host and Core checkouts are different deployment
locations. See [COPS OS & Deployment](deployment-architecture.md).
Do not assume the frontend proxy owns collection or that configuring
`data_service_url` converts every SQLite consumer.

The data-owner seam adds four site keys: `data_service_url` (typed endpoint,
loopback `http://` only — all other traffic requires verified `https://`),
`data_service_token_file` (owner-only 64-hex service credential),
`data_service_ca_file` (private CA for the fabric listener) and
`data_service_daemon_file` (owner-only `<name>:<token>` credential for
non-session callers — the owner's own `data_service_daemon_file` holds the
authorizing name→{token, capabilities} map). `data_service_url` must stay
empty until every writer of a store is behind the boundary; session-scoped
UI callsites, live-reconcile triggers and the collector maintenance pass are
wired, while the Python-edge heartbeat, retirement workflow and remaining
registry readers are not yet.

## Rack inventory

The registry owns identity, profile, BMC assignment and placement. The controlled
CSV import/export contains commissioned placement only:

```csv
hostname,KH,RU,H
node01,RACK-01,24,1
```

KH is rack, RU is the top rack unit, and H is height. Profiles, BMC addresses
and credentials are not CSV fields. Do not use the retired eight- or five-column
formats. Agent routes come from registered identity, never console aliases,
fabric conventions or transformed hostnames.

Profile vocabulary and aliases are centralized in `R/profile_registry.R`.
`auto` is a policy, not a profile; retired `vm-guest`, `hypervisor` and
`generic` classifications normalize to auto. Virtualization evidence independently
drives the VMs workspace. Hardware detection uses evidence, not hostname patterns.

### Placement truth and the racks.csv contract

Since registry schema v15, **rack placement lives in the database** —
`rack_placements` (one row per placed asset: `asset_id`, `rack`, `ru`,
`height`, `placed_by`, `placed_at`, `updated_at`, `source`) joined to
`assets`.  `inventory_rows` is a transactionally rebuilt *projection* of
that join plus registered empty racks — a read model, never the
authority.  `racks.csv` is a controlled **export/import artifact**:

    hostname,KH,RU,H

exactly four columns (KH = rack, RU = top rack unit, H = height), only
commissioned placements, deterministic order (rack natural order, RU
descending, hostname), written atomically (temp + rename, previous file
preserved as `racks.csv.prev`).

Every placement write funnels through `cops_inventory_mutate()`
(`R/inventory_live_sync.R`): it reads the canonical frame from the
registry, applies the caller's change, validates, writes the DB inside
one transaction — queuing a `csv_sync_events` outbox row in the same
commit — refreshes `inventory_rows`, then drains the outbox to
re-export the CSV.  Export failure is reported honestly — the result
carries `csv_exported = FALSE`, the event stays `failed`/`pending` for
retry by `bin/cops-inventory-reconcile --sync` or maintenance, and the
UI/CLI says `placement saved; racks.csv export FAILED: …` — never
claimed as full success.

- **Operator-owned fields** — `rack`, `ru`, `height`, `bmc_user`,
  `bmc_check`, and infra hostnames — are never auto-mutated.  Live sync
  (`cops_inventory_live_sync()`) writes **no** CSV rows for identity;
  agent facts (hostname/profile/BMC) already live on `assets` via
  heartbeat/enroll, and sync only refreshes the projection and
  re-exports when the export text actually changed.
- **RU overlap** — same-rack placements whose `[ru-height+1, ru]` spans
  overlap are rejected inside the write transaction.
- **Lifecycle** — `assets.lifecycle_state` is `discovered`
  (registered, unplaced), `commissioned` (has a placement), or
  `decommissioned` (never exported, never auto-placed, only
  `cops_asset_recommission()` brings it back).  Legacy `retired`/`merged`
  markers are treated as parked synonyms.
- **Import** — `cops_racks_csv_import()` / `bin/cops-inventory-migrate`
  accept only the exact 4-column header; the retired 5-column file is
  rejected with `legacy_5col`, a legacy 8-column file with
  `legacy_schema` (convert it with the migration tool).  Rows are
  all-or-nothing: unmatched, ambiguous (duplicate asset hostname),
  decorated `KH<digits>` hostnames, invalid RU/height, or overlap errors
  abort the whole import.  Hostname binding is case-insensitive exact
  across canonical/os/inventory names + active aliases — the artifact
  carries no BMC field; BMC assignment lives on `assets` and is managed
  via `POST /api/v1/assets/<asset_id>/bmc` (`asset:bmc:manage`).
- **Migration** — `bin/cops-inventory-migrate` (dry-run on a temp copy
  by default; `--apply` writes) converts a v14 registry in one
  transaction: bound rows become `rack_placements`, unmatched rows
  become `infra` assets, blank-hostname rows register racks in `racks`,
  and vertical-PDU bay rows (`ru` `1.1`–`1.4`) are reported as
  `pdu_bay` — bay bindings stay authoritative in `rack_pdus.csv`.  A
  pre-migration backup lands at
  `<lib_dir>/migrations/agent-registry.pre-v15.sqlite` and a JSON report
  at `<lib_dir>/migrations/v15-placements-<ts>.json`.
  `bin/cops-inventory-reconcile` (read-only) diffs the registry and CSV.
- **No-BMC exception** — an agent reporting no BMC address binds an
  unplaced record by canonical hostname *only when both row and asset
  carry no BMC key*; hostname never substitutes for a BMC match and
  never binds a BMC'd agent.

Do not place credentials in this CSV.

## BMC map (metadata)

The BMC map provides node→`bmc_ip` metadata fallback when the rack CSV
lacks a usable address. `bmc_ip` is an inventory label for operator
reference — the OOB FreeIPMI plane opens BMC connections from the
management node; hardware access is never in-band on a managed node.

`bmc_creds.json` is read at runtime by the OOB control plane
(`R/services/oob_service.R`) while dispatching an explicit operator
FreeIPMI action, and by the read-only OOB collector. The site key `oob_lanplus`
(`COPS_OOB_LANPLUS`, default enabled) gates the provider; the credential
path is `site$bmc_creds_file` / `COPS_BMC_CREDS_FILE` /
`COPS_BMC_CREDS` (default `/etc/cops-hpc/bmc_creds.json`).

## PDU inventory and SNMP assets

Rack PDU metadata files describe assets, placement, and configured electrical ratings for the rack UI — inventory/configuration evidence.

Live PDU telemetry comes from the SNMP collector, configured separately:

- `snmp_assets.csv` (next to `racks.csv`, override `COPS_SNMP_ASSETS_FILE`)
  declares infrastructure assets: `asset_id`, `device_class`, `host`,
  `port`, `version`, `profile`, `snmp_credential_ref`, cadence class.
- `site$snmp_creds_file` (`COPS_SNMP_CREDS_FILE`, default
  `/etc/cops-hpc-ops/snmp_creds.json`) is the ONLY place community/SNMPv3
  material lives — keyed by `snmp_credential_ref`, resolved server-side
  into a private temp `snmp.conf` (dir `0700`, file `0600`, deleted after
  the poll). Keep secrets out of rack CSVs. The runtime file must be
  root-owned `0600` and never committed; `config/snmp_creds.example.json`
  is the placeholder template:

  ```json
  {
    "credentials": {
      "liebert_ro": {
        "version": "2c",
        "community": "<SNMP-COMMUNITY>",
        "user": "", "sec_level": "", "auth_proto": "",
        "auth_passphrase": "", "priv_proto": "", "priv_passphrase": ""
      }
    }
  }
  ```

  The SNMPv3 keys keep the schema forward-compatible — the same
  `snmp_credential_ref` architecture carries v3 material later. A
  Vertiv/Liebert asset row then references only the ID:

  ```text
  asset_id,hostname,management_ip,device_class,...,snmp_profile,snmp_version,snmp_credential_ref,enabled
  pdu-kh09,pdu-kh09,<PDU-IP>,pdu,...,vertiv_liebert,2c,liebert_ro,true
  ```
- Poll cadence classes: `snmp_poll_fast_sec` (60), `snmp_poll_normal_sec`
  (300), `snmp_poll_slow_sec` (1800).
- Vendor profiles are YAML in `config/snmp_profiles/` (OID maps, scales,
  indexed tables); `bin/cops-snmp-discover` aids profile authoring.
  Profile autodiscovery matches `sysObjectID` globs most-specific-first
  and `sysDescr`/`sysDescr_regex` for literal vs regex description
  matching — an explicit `snmp_profile` on the asset always wins.
- `./bin/cops-sanity-check` validates the credential file (exists,
  owner-only mode, parses), resolves every ref the inventory requires,
  loads the profiles, and checks Net-SNMP tools — printing only
  `<ref> configured` statuses, never secret material.

## Collection state and compatibility names

The data model still contains historical source names such as:

```text
ipmi
ssh
slurm
```

Under the HTTP default, `ssh` often means the normalized OS telemetry compatibility source—not an SSH transport.

This distinction applies to paths such as `collection/ssh/` and state such as `state/ssh.json` until a versioned source-schema rename is implemented.

## Snapshot/history configuration

Collection publishes atomic normalized snapshots beneath `COPS_COLLECTION_DIR` and `COPS_COLLECTION_FILE`. History/Time Machine paths are operational state and should be protected/backed up according to site policy.

Time Machine is display-only. Historical state never authorizes live power, scheduler, SEL, or console operations.

## Authentication and authorization

Keep application authorization policy separate from operating-system account creation. Sensitive handlers must make server-side decisions; browser visibility is not an authorization boundary.

Protect authentication/session/audit databases as runtime state and never publish them with source code.

## Notifications

The notification configuration controls routing, sender identity, incident policy, retry/flood limits, reports, and custom-rule settings. See [notifications.md](notifications.md) for the full reference.

Keys added by the notification refactor:

- `display_timezone` — Olson zone for rendered times and digest scheduling;
  falls back to `COPS_NOTIFY_DISPLAY_TZ`, then site `display_timezone`, then
  `America/New_York`. Selectable in Settings & Routing via a timezone picker.
- `slurm.maintenance_reason_patterns`, `slurm.planned_is_activity`,
  `slurm.reserved_is_activity`, `slurm.down_requires_reason` — Slurm
  state-classification policy (see notifications.md for the rule table).
- `rules.slurm_activity` — digest-only feed for LOGGED Slurm activity
  (default enabled, `repeat_hours = 2`).

Per-feed repeat intervals are stored as `repeat_days`/`repeat_hours`/
`repeat_minutes`; the UI exposes eight presets (Immediate … Weekly, plus
`Custom…`) that map onto the same keys — the file format is unchanged.

Watched Service Availability uses verified-HTTPS agent service endpoints on the normal path. There is no legacy pdsh/systemctl collection mode.

Custom remote-command rules are different: their purpose is explicitly to execute configured Bash/Python on scoped hosts, so they may intentionally use remote execution. Do not confuse custom-rule transport with the monitoring collector.

## Network and SNMP configuration status

Node network topology is derived from node exporter evidence such as interfaces, routes, bonds/bridges/VLANs, LLDP, and link statistics.

SNMP credentials use the reviewed `snmp_creds_file` contract above —
never place community strings or SNMPv3 secrets in general COPS config,
rack CSVs, or Jobs-visible fields.

### Management-network policy

COPS carries **no application-side management-network policy** — the
`mgmt_interfaces` / `mgmt_cidrs` site keys (and `COPS_MGMT_INTERFACES` /
`COPS_MGMT_CIDRS` env vars) are retired and ignored.  Any UP non-loopback
interface may carry agent↔edge traffic; `agent/cops_agent/netselect.py`
probes every resolved edge address through every candidate source
address and picks the path that actually connects (pinned address first,
then lowest connect latency).  A routed off-subnet edge is valid when
TCP-proven.  Source-prefix restrictions belong to upstream network ACLs.
`mgmt_ip` remains as an advertised-address hint only.  System routes are
never modified; `/etc/hosts` gets one tagged `# cops-agent` record only
when the management name cannot resolve at all (DNS-less nodes).

## Validation

Recommended configuration checks include:

```bash
python3 -m json.tool "$COPS_CLUSTERS_CONFIG"
./bin/cops-validate-inventory
./bin/cops-sanity-check
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-api-first-migration.R
Rscript --vanilla tests/test-docs.R
```

Also verify representative exporter URLs from `<COPS_MGMT>` and BMC connectivity independently.

## Related documentation

- [Data Acquisition and Command Execution](data-acquisition.md)
- [Installation](installation.md)
- [Architecture](architecture.md)
- [Collectors](collectors.md)
- [API-First Migration](api-migration.md)
- [Security](security.md)
- [Troubleshooting](troubleshooting.md)
