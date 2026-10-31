# COPS Target Agent

> [← Back to README](../README.md)

The **COPS Target Agent** (`cops-agent` + `cops-updater` pip packages) is
the managed endpoint on every node.  It evolves the old `cops-exporter`:
same `/api/v1` telemetry surface on port 3835, plus identity discovery,
profiles, heartbeats, enrollment, and a fixed set of privileged
operations owned by `cops-updater` on :3837.

## Architecture

```
COPS / copmgmt
      │
      ├── Agent Registry (SQLite: assets, kinded aliases, provenance,
      ├── Agent Management API   (R/api/routes_agents.R)
      ├── Collection API         (existing cops-collect-http path)
      ├── Update API             (R/services/agent_update_service.R)
      ├── Host Action API        (R/services/host_action_service.R)
      ├── Slurm Provider         (authoritative identity maps)
      ├── BMC Provider           (physical power/SEL — OOB FreeIPMI)
      ├── Virt Host Collector    (VM inventory/control — virt evidence, not a profile)
      └── SSH Console            (interactive terminal only)
              │
              │ mTLS / HTTPS (port 3835)
              ▼
      COPS Target Agent  (pip: cops-agent + cops-updater)
              │
      ┌───────┴────────────┐
      │                    │
  cops-agent :3835    cops-updater :3837
     root                root
      │                    │
  collection           fixed privileged
  identity             operations + updates
  heartbeat                │
  API                      ├─ agent.update   (pip install --upgrade cops-agent)
      ▲                    ├─ updater.update (pip install --upgrade cops-updater)
      │                    ├─ host.reboot    (systemctl reboot)
  /api/self-update ────────┴─ host.shutdown  (systemctl poweroff)
  (delegates to updater)
```

## Components

### `cops-agent` (root)

Both units run as uid 0 — there is no `cops-agent` service account.  Node
images that purge local accounts left an unprivileged deployment dead, so
the package creates no user at all.

Modular Python package (`agent/cops_agent/`):

| Module | Purpose |
|---|---|
| `server.py` | HTTP API: legacy endpoints + agent endpoints |
| `collectors/system.py` | cpu/mem/storage/network/gpu/services/processes/users/utilization/inventory — same payload shapes as the exporter; the retired `api_sel` endpoint answers honest `unsupported` (SEL is OOB-only) |
| `collectors/identity.py` | OS/network/SSH/Slurm/virtualization identity |
| `collectors/slurm.py` | Slurm telemetry + authoritative `NodeName`/`NodeHostName`/`NodeAddr` identity map (controller profile) |
| `collectors/user_activity.py` | login-profile sessions/CPU/RAM/auth events (privacy-bounded) |
| `collectors/virt.py` | VM guest + hypervisor (libvirt provider) discovery |
| `collectors/hardware.py` | hardware capability API — OS-native sources only (`/proc`, `/sys`, DMI, hwmon); BMC-facing capabilities report honest unsupported — BMC data is served by the management-side FreeIPMI OOB collector |
| `mgmt_ca.py` | management-CA trust: peer-role classification + mgmt-CA fetch/persist |
| `scheduler.py` | local collection cache — FAST/MEDIUM/SLOW/SLURM cadences |
| `actions.py` | action request validation: auth, target binding, expiry, replay |
| `enroll.py` | `cops-agent setup` — profile + one-time-token enrollment, CSR |
| `heartbeat.py` | periodic management heartbeat (desired-state pickup) |
| `telemetry_push.py` | opt-in telemetry push loop (supplements the pull sweep) |
| `legacy.py` | `GET /`, `/slurm`, `/health`, `/telemetry` compatibility |

### `cops-updater` (root)

HTTPS+mTLS on `:3837` — the node's own enrolled certificate, peer certs
required for privileged endpoints.  Replaces `cops-privd`: the COPS
backend drives operations directly over the enrolled channel, and the
agent reaches the same API on loopback for `/api/self-update`.  Typed
ops, never a shell string.

Privileged operations require a **management-peer** certificate — a cert
issued by the management CA (`/etc/cops-hpc-ops/mgmt-ca/` on the
management host, distributed to nodes at `/etc/cops-agent/mgmt-ca.crt`).
An ordinary agent cert signed by the enrollment CA can heartbeat and
serve telemetry but is rejected for updater operations.  The updater
verifies the peer against a verify bundle containing BOTH CAs, then
classifies the caller by issuer CN and a configured fingerprint pin; a
peer that fails classification gets 403, not a fallback.

| Endpoint | Fixed operation |
|---|---|
| `POST /api/update-agent` | staged install; `clean=true` → uninstall + runtime-state purge + reinstall (reprovision); optional `profile` applied via `setup <profile>` post-install |
| `POST /api/update-updater` | `pip install --upgrade cops-updater` + self-restart |
| `POST /api/host-reboot` | `systemctl reboot` |
| `POST /api/host-shutdown` | `systemctl poweroff` |
| `POST /api/agent/set-profile` | clean reprovision: uninstall + state purge + reinstall current version, then `setup <profile>` |
| `POST /api/agent/uninstall` | detached self-removal: stops+disables the agent units, `pip uninstall` of both wheels, deletes `/etc/cops-agent`, `/var/lib/cops-agent`, `/var/lib/cops-updater`, the venv and `/etc/hosts` pins — management identity only, no completion callback (heartbeat silence is the signal) |
| `GET /api/job-status?request_id=` | persistent job record |
| `GET /api/health` `/api/version` | liveness + installed versions |

Physical chassis power/reset is an OOB control-plane operation on the management side (`cops_oob_exec` → `ipmipower` over remote IPMI 2.0 LAN to the bound BMC — the agent's `/api/v1/hardware/power` endpoint is retired); VM reset stays host-side — a node whose virt record marks it a guest never controls host VMs.

### Profiles

One wheel, one binary.  `cops-agent setup --profile <p>` or `profile:` in
`/etc/cops-agent/agent.yml` (default `auto`):

| Profile | Collector surface |
|---|---|
| `cpu`, `gpu`, `smp`, `storage` | full telemetry, GPU, local Slurm identity (`compute` set) |
| `cluster-login` | + `user_activity` (sessions, per-user CPU/RAM, auth events) |
| `cluster-head`, `controller` | + Slurm API surface incl. `/api/v1/slurm/identity-map` |
| `dtn` | network/storage-heavy surface, no scheduler or user-activity tracking |
| `management` | exporter-parity floor (unconfigured nodes keep working) |
| `oob`, `network`, `pdu`, `rack_pdu`, `ups`, `environmental`, `cooling` | out-of-band surface only: host health (infrastructure classifications — normally SNMP assets, not agent installs; SEL is served by the management OOB collector, never the agent) |

Profiles are **operational roles only** — `vm-guest`, `hypervisor` and
`generic` are retired classifications (schema v17).  Virtualization runs
a separate pipeline: the agent always collects `virt_guest`/`virt_host`
facts, the heartbeat `virtualization` block feeds the VM tab, and a
guest/host mark never changes the node's profile.  A node that cannot be
classified keeps `auto` (unresolved) — never a catch-all.  Operator
profile assignment is an explicit lock (`profile_mode: locked`) that the
agent never overrides; clearing it restores detection.

Legacy tokens in an old `agent.yml` (`compute`, `login`, `headnode`,
`switch`, `infrastructure`, …) resolve through `PROFILE_ALIASES` at the
config boundary — the stored profile is always canonical.

### Hardware API

`collectors/hardware.py` exposes per-capability hardware evidence under
`/api/v1/hardware/<capability>` (`health`, `inventory`, `sensors`,
`thermal`, `power`, `firmware`, `sel`, `fru`, `management`).

The provider chain is **OS-native only** (`OsNativeProvider`: `/proc`,
`/sys`, DMI, `lscpu`, `lsblk`, `lspci`, `dmidecode`, `hwmon`,
`nvidia-smi`, `ethtool`, machine-id) — it serves `inventory`, `sensors`,
and `thermal`.  The retired `IpmiInbandProvider` (`ipmitool -I open`
for SEL, FRU, SDR/sensors, and chassis power) is **removed**: the agent
runs zero IPMI, so BMC-facing capabilities (`sel`, `fru`, `power`,
`firmware`, `management`, chassis state) report honest `unsupported` and
are produced by the management-side FreeIPMI OOB collector instead.  The
hardware path has **no network transport at all** — no Redfish, no
LANplus, no `ipmitool -H`, no management-side BMC credentials.  Chassis
power actions (`POST /api/v1/hardware/power`, allowlisted
`on`/`off`/`cycle`/`reset`) ran `ipmitool -I open chassis power` — now
retired: the endpoint is gone and the path falls through to 404, while
power lives on the OOB control plane.  A powered-off
host is unreachable and honestly reports `agent_offline` /
`oob_not_configured`.  Every capability result carries `provider`,
`transport`, and provenance detail; a capability the host cannot serve
returns an explicit `ok = FALSE` result rather than disappearing, so the
management side can distinguish "unsupported" from "missing".  Results
are cached with a TTL and gated per profile by the `hardware` collector
capability.  A future dedicated out-of-band provider may plug into the
same `HardwareProvider` interface.

### Snapshot payload — utilization contract

Every `GET /` (exporter-compat) and `GET /api/v1/snapshot` response from
`legacy.py::collect_node()` carries a `utilization` block and a
top-level `cpu_status`:

```json
"utilization": {
  "cpu_utilization_pct": 42.5,
  "memory_used_pct": 33.0,
  "sampled_at": "2026-10-22T12:00:00Z",
  "warmup": false,
  "cpu_status": "ok"
},
"cpu_status": "ok"
```

- `cpu_utilization_pct` is a **real `/proc/stat` delta** computed inside
  the agent process: each call caches one baseline read in module state
  (`legacy._PREV_PROC_STAT`), so the second and later calls in the same
  process produce a true utilization number — the same math `/api/v1/cpu`
  has always used (`_cpu_util_delta()`, `collectors/system.py`).
- The **first** call in a process has no baseline yet and reports
  `cpu_status: "warming_up"` with `cpu_utilization_pct: null` and
  `warmup: true` — the payload never fabricates a `0.0`.
- An **invalid interval** (counter delta ≤ 0 — reboot reset or clock
  anomaly) yields `null` + `cpu_status: "error"`; a collector exception
  is also `"error"`.  `cpu_status` is always one of
  `ok` / `warming_up` / `error`.
- `memory_used_pct` is `100 × (1 − MemAvailable / MemTotal)` read from
  `/proc/meminfo` (`null` when unreadable); `sampled_at` is the ISO UTC
  evidence timestamp the merge stamps onto the metric envelope.

Management-side merge (`R/collect.R::cops_derive_node_metrics`) resolves
`os$cpu_pct`/`os$memory_pct` agent-first — agent block when `ok` on a
current OS record → Dell IPMI SDR `CPU Usage`/`MEM Usage` text → a stale
agent reading → the agent block's `warming_up`/`error` status → the IPMI
source state.  `modes$cpu$source` is `"agent"` or `"ipmi_sdr"`
accordingly, and `cops_metric_display()` (R/node_ui.R) normalizes every
envelope to `ok`/`stale`/`error`/`warming_up`/`null` for rendering —
`--`, `WARMUP`, `STALE`, `ERROR`, never a fake `0%`.  Agents older than
this contract simply lack the block and keep the SDR/`not_collected`
behavior; `bin/cops-telemetry-audit` reports them as `no_agent_metric` /
`ipmi_only`.

### Identity (management side)

`R/identity/` — the Identity Resolver replaces scattered naming logic:

- `identity_registry.R` — SQLite registry: `asset_id`, kinded aliases
  (a partial unique index gives each active alias exactly one owner),
  provenance, versioned fail-closed migrations.  `assets.profile` is the
  agent runtime profile (canonical key from `R/profile_registry.R` —
  `cops_profile_normalize()` resolves every legacy alias at the ingest
  boundary); `assets.physical_profile` is the inventory classification —
  the two never overwrite each other.
- `identity_resolver.R` — `cops_resolve_asset()`, plus field resolvers
  (`slurm_name`, `ssh_host`, `cluster`).  Only **active** aliases
  resolve.
- `identity_correlation.R` — strong-evidence correlation only
  (agent_id, machine_id_hash, IP/hostname/FQDN match, inventory row).
  Name similarity is never evidence.  A BMC IP may select an
  already-authoritatively-bound asset but can never trigger a merge by
  itself; `cops_asset_merge()` is transactional and history-preserving
  (the loser is `merged`, its aliases deactivated, history kept).
- Temporal asset history (`asset_history` table) records every
  current-state change — commission, rack/RU moves, hostname changes,
  removal, retirement, recommission — so Time Machine can reconstruct
  inventory at any timestamp.  racks.csv is the desired CURRENT state;
  `cops_inventory_reconcile()` applies it on every load.
- Agent-sourced values (heartbeat/enrollment/agent) are authoritative on
  first discovery and converge identity without manual resolution.
  Discovered values that lose precedence to a locked/authoritative field
  are skipped, never queued for operator adjudication.
- **BMC-IP live inventory synchronization** (`R/inventory_live_sync.R`):
  the agent reports `bmc_ip`/`bmc_ip_source`/`bmc_ip_detected_at` at
  enrollment and every heartbeat.  Detection is **cache-only**
  (`bmc_detect.py` — in-band IPMI is purged, so no local probe exists):
  a current agent reports empty fields honestly, and only a still-fresh
  `state_dir/bmc-ip.json` entry written by an older agent is honored
  until it expires.  Management stores it on `agent_bmc_ip` (never
  overwriting the inventory `bmc_ip` column) and binds each live agent
  to `racks.csv` rows on the **normalized BMC IP** — the sole
  live-binding key (never hostname/alias): matched rows keep operator
  placement while hostname/profile update to live truth; unmatched live
  agents are appended as unplaced rows (fully operational — metrics,
  updates, profile management all work); two live agents claiming the
  same normalized BMC IP → freshest heartbeat wins, collision audited.
  `assets.inventory_state` is a stale cache, never the truth: placement
  is decided by `cops_asset_is_racked()` / `cops_asset_placement()` —
  a bound `inventory_rows` row with non-empty rack+RU, bound via
  `inventory_rows.asset_id` or normalized BMC equality — and every
  unracked surface (API `scope=unracked`, commission search, state
  counts) uses that predicate while sync repairs the stale cache.
  Sync writes only through `cops_inventory_write()` (atomic,
  validated, `.prev` backup, every edit journaled to
  `identity_history`), coalesced via dirty-mark +
  `COPS_INV_SYNC_MIN_INTERVAL` so unchanged cycles never touch the
  file.  `rack`/`ru`/`height`/`bmc_user`/`bmc_check` stay
  operator-owned forever.  Unplaced agents appear in Active Inventory
  with a **Not placed** location and are commissioned through the
  commission modal's bounded row search.
- `identity_discovery.R` — agent identity pull + Slurm identity-map
  refresh; COPS-side SSH reachability selects `ssh_host`, never the agent.

Resolution order: `asset_id` → registry aliases → authoritative Slurm
identity → validated inventory.  Naming-convention transforms
(`cops_slurm_name()` / `cops_legacy_name()` / prefix heuristics) are
removed — an unknown name resolves to nothing rather than a guessed
name.  `cops_bmc_map_migrate()` binds historical bmc_map.txt entries to
stable assets so BMC resolution needs no transforms either.

### Enrollment + mTLS

```
/<hostname>_cops_agent/bin/pip install cops-agent cops-updater \
    --index-url https://cops:<repo-key>@<mgmt>:3836/pypi/simple
/<hostname>_cops_agent/bin/cops-agent setup compute --server https://<mgmt>:3836 \
    [--ca-cert /path/to/ca.crt]
```

`setup` generates the key/CSR on the node (private key never leaves), the
COPS CA signs it via `POST /api/v1/agents/enroll`, and the agent presents
the cert for mTLS.  Enrollment TLS **verifies by default**: `--ca-cert`
pins the enrollment CA (fetch it from `GET /api/v1/agents/ca` — a public
trust anchor — fetch it from `GET /api/v1/agents/ca` and verify its
SHA-256 fingerprint against Agent Management), the system trust store is
used otherwise, and there is **no** `--insecure`/`CERT_NONE` opt-out —
TLS verification is never disabled.  `setup` also writes `/etc/cops-agent/pip-repo.conf` with
`index_url=<keyed pypi index>` so the fixed `agent.update` op can resolve
packages from the management host.

Signed certificates carry DNS SANs for the hostname, FQDN and short
aliases (the CSR requests them; `cops_agent_sign_csr` copies them into the
cert via an openssl extfile).  After enrollment the agent serves **HTTPS
only** on 3835 — plain http connections reset, and every R-side call site
(collection, Slurm, VM, host actions, identity discovery) selects
`http`/`https` per asset via `cops_agent_scheme()` +
`cops_agent_url()`/`cops_agent_url_for_host()`.

Management POSTs (update / reboot / shutdown / VM) authenticate by TLS
peer certificate — there is no agent-side action token on enrolled nodes.
`cops_agent_mgmt_identity()` lazily issues a `CN=cops-mgmt` client cert
signed by the dedicated **management CA**
(`/etc/cops-hpc-ops/mgmt-ca/`, `COPS_MGMT_CA_DIR`) — trust is separated
from the enrollment CA so a stolen agent cert cannot perform privileged
operations.  Nodes obtain the management CA in the enrollment reply
(`mgmt_ca_certificate`) and can re-fetch it from
`GET /api/v1/agents/mgmt-ca`; it lives at `/etc/cops-agent/mgmt-ca.crt`
and is included in the agent/updater verify bundles.  The curl helpers
send `--cacert/--cert/--key` through `cops_agent_tls()`.  The shared
`X-COPS-Token` remains only as the migration-era fallback for
unenrolled exporters.

### Heartbeat

`POST /api/v1/agents/heartbeat` carries management state only (agent_id,
profile, versions, capabilities, cert fingerprint, health) — never bulk
telemetry.  The reply carries `desired_state` (e.g. a pending
`desired_version`), so an offline agent picks up its queued update through
the *same* API update flow when it reconnects.

The heartbeat is cryptographically bound to the claimed identity: the
edge compares the TLS peer certificate fingerprint against the asset's
enrolled `certificate_fingerprint` and rejects a mismatch with 403, so a
cert from one node cannot report as another.  Certificate-less beats are
accepted only for enrollment stubs presenting a valid repo key /
enrollment token, or under the deprecated
`COPS_AGENT_INSECURE_HEARTBEAT=1` migration flag.

Cadence: the agent default is `heartbeat_sec: 300` (config/env
`COPS_AGENT_HEARTBEAT_SEC`).  Each reply also carries the server-advised
`heartbeat_sec` (site.yml `agent_heartbeat_sec`, default 300), which the
agent adopts on the next beat — fleet cadence is tuned centrally without
editing per-node files.  Intervals are jittered ±25% and the first beat
after start is randomly spread over up to 60s, so a fleet-wide restart or
edge outage recovery cannot synchronize into a burst.  Management labels
assets Stale / Offline at `agent_stale_sec` / `agent_offline_sec`
(defaults 900 / 7200).  The heartbeat also persists the agent's reported
IPs into `routes_json.agent` — the signed cert covers them as IP SANs, so
they serve as last-resort routes when no registered name passes TLS
verification.

Self-heal: a `server:` value without an explicit port gets the edge port
`:3836` appended (bare `https://name` would otherwise hit 443 and never
reach the edge).  When the configured edge is unreachable the heartbeat
falls back to the edge recorded in `/etc/cops-agent/pip-repo.conf`
(the URL install.sh wrote at install time), adopts it when it answers,
and persists it back to `agent.yml` — a stale `server:` value therefore
cannot silence a node permanently.  Separately, if the agent's on-disk
cert/key pair is inconsistent (e.g. `KEY_VALUES_MISMATCH` after a partial
re-enroll), startup attempts one re-enrollment via `cops-agent setup`
with the stored repo key before failing — the same broken pair would also
break the mTLS heartbeat, so nothing would ever recover silently.
Updater job records live in `/var/lib/cops-updater/jobs` (never
`/run`), so they survive the service restart a successful `agent.update`
performs — reconcile can always read the real outcome.

Cost: the edge applies each heartbeat directly to the registry sqlite
(liveness + desired-state reply, ~1ms) instead of spawning an Rscript per
beat.  Only payloads whose identity fields changed are queued to
`heartbeat_queue` and deep-merged by `cops_identity_refresh` once per
refresh cycle — a batch, not a process per beat.  The R dispatch remains
as automatic fallback if the fast path errors.  Agent-side, the identity
snapshot is cached for `2 × heartbeat_sec` and the cert fingerprint is
cached by file mtime.

Desired-state convergence is bounded: the agent dispatches
`agent.update` to cops-updater under the deterministic request id
`desired-<version>`, skips while that job is queued/running/succeeded,
and backs off 300s after a failure.  On the management side a terminal
job failure (`FAILED`/`UNCONFIRMED`/`ROLLED_BACK`) clears
`desired_version`, stopping the push — retries require a new update job.

### Telemetry push (opt-in, off by default)

`POST /api/v1/agents/telemetry` accepts the SAME raw node record the
pull sweep's `GET /` fan-out produces, pushed by the agent itself.  It
exists to lower telemetry freshness below the pull-sweep ceiling —
push *supplements* the sweep, never replaces it: the sweep remains the
authoritative reconciliation path, and a dropped push is honest loss,
never silently fatal.

Both sides must opt in:

- **Management**: `COPS_AGENT_TELEMETRY_PUSH=1` (env, or site.yml
  `agent_telemetry_push`).  When off, the route returns the same 404
  `not_found` shape as any unserved edge route — the surface is
  invisible.
- **Node**: `telemetry_push: true` in `agent.yml` (env
  `COPS_AGENT_TELEMETRY_PUSH`) plus an optional `telemetry_push_sec`
  (env `COPS_AGENT_TELEMETRY_PUSH_SEC`, default 300, floor 60s — a full
  `collect_node()` runs OS-native probes + BMC detection, so it is real
  work, never a hot loop).  Push cadence is jittered ±25% like the
  heartbeat.

The push is bound by the same mTLS peer-fingerprint contract as the
heartbeat (a cert enrolled to asset A can never push as agent B; the
reported `certificate_fingerprint` must equal the TLS peer's); a
certificate-less push is accepted only for enrollment stubs presenting a
valid enrollment credential, exactly like the heartbeat.  Request bodies
are capped at 8 MiB (413).

Ingestion is decoupled from acceptance: the edge spools each accepted
record into `telemetry_queue` (agent-registry sqlite) and replies
`202 {ok, id}`.  `cops_agent_telemetry_drain()` — run each
`cops_identity_refresh` cycle, or standalone via
`bin/cops-collect agent-telemetry-drain` — pops the spool, validates
hostname/collected_at shape, and feeds each record through
`cops_process_raw_node_file()`, so `collection/ipmi/<host>.json` and
`collection/ssh/<host>.json` land through the identical splitter as the
pull path.  A queue row is deleted ONLY on successful processing — a
collector fault leaves the record queued with `attempts` bumped;
malformed payloads are dropped (and logged) since they can never
succeed.  After ≥1 record lands, the drain runs one merge publish under
the normal `.collect.lock.merge` lease with
`COPS_COLLECTION_ORIGIN=scheduled` (the UI badge stays LIVE); a
contended lease is never forced — applied domain files simply publish
on the next cycle.  Stale windows stamp from the record's
`collected_at`, never write time.

### Agent updates

`POST /api/v1/agents/<asset_id>/update` creates a registry job ATTEMPT
(`QUEUED → PREFLIGHT → DISPATCHED → ACCEPTED → DOWNLOADING → INSTALLING →
RESTARTING → VERIFYING → SUCCESS | FAILED | UNCONFIRMED`).  The flow is
deterministic and reproducible:

1. **Exact version** — `latest` resolves to the newest published wheel
   before the job exists; vague versions never reach the updater.
2. **Release gate** — the exact wheel must exist in the package index,
   and a registered release must be `AVAILABLE` (states:
   `BUILDING → VALIDATING → AVAILABLE | FAILED | RETIRED`).
3. **Already-current** — a fresh heartbeat already carrying the desired
   version reports already-current instead of minting a no-op attempt.
4. **PREFLIGHT** — the updater API is probed over the asset's *verified
   route endpoints* before anything is dispatched: TLS chain, SAN/hostname,
   management-client-cert acceptance, updater API version.  Failures
   settle `FAILED` with a stable `error_code` — pip never starts on a
   broken trust path.
5. **DISPATCH** — the request goes to the ONE preflight-verified
   endpoint.  The payload carries a **short-TTL repo key** minted per
   job, the canonical edge URL, and `edge_ip` — the install-proven
   management address the heartbeat persists on the asset
   (`network_json`).  The updater writes them into a root-only job
   environment file the staged script sources: the fresh key re-keys the
   recorded index URL, and `EDGE_IP` pins both the pip index host and
   the PEP503 curl fallback (`--resolve`/host rewrite) to a route known
   to answer — a stale/expired `pip-repo.conf` key or a stale `agent.yml`
   edge can never strand the package download (`PACKAGE_NOT_FOUND`
   class).  The key never appears in the UI or job detail.
6. **Execute** — the updater never runs pip in a request thread: it
   stages the update as a **transient systemd unit**
   (`cops-update-<request_id>`) that survives the service restart it
   performs: resolve the keyed `PIP_INDEX_URL` → `pip install --upgrade
   cops-agent[==<ver>]` → import check → restart `cops-agent` → liveness
   loop → write the terminal job record.
7. **VERIFY** — `SUCCESS` requires updater health + agent health + the
   running version == desired version + a **fresh post-dispatch
   heartbeat** carrying that version.  A stale pre-update beat never
   counts; a disappeared agent is `UNCONFIRMED`; an updater "success"
   whose agent still runs the old build is `VERSION_VERIFY_FAILED`.

**Route endpoints** separate *connect address* from *TLS server name*
(`cops_agent_route_endpoints`): enrolled identity names (os_hostname,
fqdn) come first, then each name pinned to the agent's self-reported IPs
via curl `--resolve` semantics (hostname verification stays ON), then
bare IP routes, then display aliases last — a `node340t` inventory alias
can no longer produce a curl(51) against a `node340` cert.  TLS
verification is never disabled to make a route work.

**Attempts and request_id**: every attempt mints a fresh `request_id`
(the updater's replay protection consumes it once); a retry creates a
NEW job row linked to the same `parent_id` chain with `attempt`+1 —
`POST agents.update_retry` or the Jobs-page Retry button.  Replay
protection is never weakened: a consumed request_id classifies
`UPDATE_REPLAY` and the retry simply uses a new one.

**Error codes** (stored on the job, surfaced in Jobs as `[CODE] msg`):
`UPDATE_REPLAY`, `UPDATE_TARGET_MISMATCH`, `TLS_NAME_MISMATCH`,
`TLS_UNKNOWN_CA`, `TRUST_MIGRATION_REQUIRED` (node needs one manual
`install.sh --migrate`), `TLS_HANDSHAKE_FAILED`, `UPDATER_UNREACHABLE`,
`UPDATER_API_ERROR`, `UPDATER_API_INCOMPATIBLE`,
`PACKAGE_RELEASE_UNAVAILABLE`, `PACKAGE_DOWNLOAD_FAILED`,
`PACKAGE_INSTALL_FAILED`, `SERVICE_RESTART_FAILED`,
`VERSION_VERIFY_FAILED`, `HEALTH_VERIFY_FAILED`,
`HEARTBEAT_VERIFY_FAILED`, `AGENT_UNAVAILABLE`, `UPDATER_JOB_FAILED`,
`INVALID_VERSION`.

**No SSH anywhere**: automatic SSH update/migration fallback is fully
removed — there is no `agent-update-manual` worker, no
`COPS_AGENT_UPDATE_SSH_FALLBACK` gate, and no fleet deploy tool.  A node
whose trust path is broken gets `TRUST_MIGRATION_REQUIRED` and the
operator repairs it once with `install.sh --migrate`; every later update
then flows through the authenticated updater API.

Fleet **Update-All** submits the standardized `agent.update_all` parent
job through the jobs engine: `cops_svc_agent_update_all` resolves the
release, submits the parent row, and returns in well under a second —
the chunked per-asset preflight/POST loop runs in the engine worker,
never on the Shiny event loop or the API dispatch thread.  An
idempotency key attaches a repeated click to the in-flight sweep
instead of forking a second one.  `agent-update-all-status` (or
`cops_svc_agent_update_all_status`) reads the engine row plus per-asset
`update_jobs` counts and reports `DISPATCHING`/`DONE`/`FAILED`/
`INTERRUPTED`; a legacy `upd-all-*` row left "running" by the retired
detached-worker path can only be a dead worker, so it reports
INTERRUPTED rather than a stale success.

Jobs are reconciled against updater records every refresh cycle
(`rollout-tick` → `cops_agent_update_jobs_reconcile`), oldest-open-job
first — beyond the 32-asset sweep cap the queue drains FIFO so no asset
starves — so a DISPATCHED job can no longer sit forever when nobody is
watching the Updates tab.  Updater job records live in
`/var/lib/cops-updater/jobs` (never `/run`), so they survive the service
restart a successful `agent.update` performs.

Serving-path reconcile is bounded: `cops_agent_update_jobs_refresh`
runs from the Shiny event loop and API handlers on every agent-detail
view and job-status poll.  Interactive callers evaluate heartbeat and
registry evidence **before** any agent HTTP, probe with a 3s timeout
under a 5s wall-clock budget (`COPS_AGENT_PROBE_BUDGET_S`), and an
asset whose probe round produced zero contact cools off for
`COPS_AGENT_PROBE_COOLDOWN_S` — during a fleet update (most agents
mid-reinstall and dark) repeated polls serve registry state instead of
stacking connect timeouts on the event loop.  The daemon sweep keeps
the full 8s/unbounded defaults — it remains the authoritative
reconciler; interactive calls are only a freshness accelerator.

`POST /api/v1/agents/<asset_id>/profile` (command `agent-set-profile`)
dispatches the fixed `agent.set_profile` op — the agent validates the
profile against its own allowlist, runs `cops-agent setup <profile>`,
and restarts.  Use `auto` to let the agent re-detect its profile.

Profile assignment is **desired-state**: the batch and single-asset
paths write `desired_profile` on the registry asset first (intent
survives an unreachable node), then journal a per-asset `profile_jobs`
row through `PROFILE_QUEUED → DISPATCHING → APPLYING → VERIFYING /
HEARTBEAT_WAIT → COMPLETED|FAILED`.  Completion is evidenced by the
agent's heartbeat-reported effective state — a locked profile completes
when `profile` matches desired, `auto` completes when the agent reports
`profile_mode=auto`; a job whose post-dispatch heartbeats never converge
fails `PROFILE_VERIFY_FAILED` after the verify deadline.  Identity-conflict
assets are skipped — never mutated.  Batch apply (checkboxes + toolbar on
Active Inventory, gated by `agent:profile:manage`)
fans out per-asset jobs under one `group_id` so an offline node fails
only itself.

The profile selectors on both the Fleet and Active Inventory tables
show `desired_profile` when set (falling back to the reported/effective
profile), so a saved-but-unapplied change stays visible across refresh.

**Release policy** lives in `R/services/agent_release_policy.R` — the one
authority every update surface resolves through.  **One channel exists:
`production`.**  Development happens on the Development git branch and
ships as `.devN` wheels; a registered release is production by
definition, and `cops_update_channel_normalize()` maps every spelling
back to `production`.
There are no channel pickers, no audience lattice, and no
channel-override path.  `latest` resolves to the newest registered
`AVAILABLE` release whose wheel exists in the package index — an
unregistered wheel is never the `latest` target, but it IS dispatchable
by exact version (the development escape hatch: build a `.devN` wheel
and push it to a node by name before registering the production
release).  Updates are always operator-driven — there are no
per-asset update policies; the stored `update_policy` column is inert
(schema back-compat only).

`cops_update_eligibility()` returns the verdict for every update
surface, in one semantics.  **Operator dispatch** (Update-All and
single-asset Update — the legacy `fleet`/`rollout` tokens fold here)
excludes classes a dispatch physically cannot reach: `no_agent`
and `status_ineligible` (enrollment_pending / inventory_only /
slurm_only).  An explicit command is itself the policy — a node
already at the target still dispatches (Update-All is a clean
reprovision; the node-side stager is the same-version authority:
healthy → ALREADY_CURRENT, corrupt → REPAIRING).  No unattended
dispatch exists — `cops-collect rollout-tick` reconciles job state
only.

**Channel pins still gate the fleet sweep.**  `update_channel` is
normalized to `production` at every service boundary, but a raw stored
value can carry a foreign token (legacy import, manual pin).  The
`agent.update_all` fleet plan excludes any asset whose stored channel
is set and differs from the release channel — reason
`channel_mismatch`, counted and reported as
`skipped_channel_mismatch` in the parent job result, never silently
dropped.  Blank/`auto`/unset stored channels follow the release
channel and stay eligible.  The pin binds only the unattended sweep:
a single-asset Update is itself the override and dispatches to a
pinned asset.
`cops_update_fleet_plan()` is the shared fleet enumeration — the
`agent.update_all` job handler, the rollout engine, and the
`agents.update_preview` API route all read the same eligible/excluded
split with per-reason counts; `counts$current` reports
how many eligible assets already carry the target (informational —
an operator sweep still reprovisions them).

Job reconciliation advances automatically: `cops-refresh` runs
`cops-collect rollout-tick` each cycle, which reconciles open
update/profile jobs and reaps stale journal rows — it never
dispatches.  Completion is evidenced by heartbeats
(`installed_version` + healthy), one attempt per asset per version —
a failed asset stays put for operator review instead of retrying.

**Rollout pause.**  The Updates workspace (`Release adoption` panel)
carries a Pause/Resume rollout control — also reachable as the
`agents.rollout_pause` API route (`paused` absent reads state) — that
writes a durable flag file `agent-rollout-paused` beside the agent
registry (`cops_agent_rollout_pause_path()` /
`cops_agent_rollout_paused()` in
`R/services/agent_update_service.R`).  While set, every dispatch
funnel short-circuits: `cops_svc_agent_update` and
`cops_svc_agent_update_all` return the structured
`list(ok = TRUE, paused = TRUE, dispatched = 0)` result, and an
in-flight `agent.update_all` sweep counts the remaining assets as
`paused` instead of dispatching them (a fully paused sweep fails
closed as `ROLLOUT_PAUSED` rather than waiting on children that were
never created).  Pause halts FUTURE dispatch only — update jobs
already DISPATCHED keep running and reconciling; the flag never
recalls or cancels in-flight work.  Both transitions are
`agent.update`-capability-gated and audited
(`agent_rollout_pause` / `agent_rollout_resume`), and the paused
state is always visible on the rollout status display.

**Rollout policy.**  Rollout dispatch targets only full release
versions — `.devN`/prerelease builds are development/canary artifacts
and are never fleet targets.  There is no canary staging sequence:
when the operator orders a rollout the sweep dispatches, and
verification compares outcomes after the fact.  Rollout reporting
lists failures with their reasons and contrasts failed nodes against
successful ones (version, environment, network deltas) for diagnosis —
failed nodes are reported, never auto-fixed.

#### Agent Updates workspace (Config → Agents → Updates)

One workspace drives the whole update flow, top to bottom:

- **Release & target** — a release picker listing every published wheel
  newest-first as `<version> · <state>` (unregistered wheels label
  `<version> · unregistered`), led by `Latest release`.  `latest`
  resolves to the newest AVAILABLE production release.  `Target` picks
  a single agent (asset picker) or `Fleet (Update All)`.  No channel or
  override controls exist — there is exactly one update route.
- **Eligibility preview** — a debounced (300 ms) call to
  `agents.update_preview` renders the resolved version, package
  availability, Eligible/Excluded/Already-current KPIs, an expandable
  per-reason exclusion list, and a bounded table of the first 50
  affected assets (hostname, profile, installed →
  target, reason).  A failed release gate (e.g.
  `PACKAGE_RELEASE_UNAVAILABLE`) shows the error and disables dispatch.
- **Dispatch** — one confirm-gated button (`Update agent` / `Update N
  agents`).  Both modes stage a nonce-confirmed action through the
  shared confirmation overlay and re-check `agent.update` at
  execution.  Fleet dispatch submits the `agent.update_all` parent job;
  every child dispatches a clean reinstall.
- **Rollout progress** — the newest AVAILABLE release with a
  fleet KPI (current/total, in-flight, failed).
- **Update jobs** — per-asset jobs with attempt, classified failure
  (`error_code`), and a retry control.

### Wheel build + index publish

```
bin/cops-repo-publish                      # build both wheels + index
bin/cops-repo-publish --dev 12             # stamp <base>.dev12
bin/cops-repo-publish --version 1.2.0      # release cut
# or POST /api/v1/releases/publish
```

Two pure-python wheels carry the node stack: `cops-agent` (agent API,
collectors, heartbeat, enrollment) and `cops-updater` (update controller
+ privileged ops; depends on `cops-agent`).  Versions come from
`packaging/pypi/<dist>/pyproject.toml`.  The wheel builder is
dependency-free — a wheel is a zip plus dist-info, so the build host
needs no setuptools/wheel.  `agent_version()` resolves the installed
dist metadata, so the reported `agent_version` always matches the
installed package.  Profiles are runtime-selectable — one wheel set for
every node role.

`cops-repo-publish` writes wheels into
`$COPS_AGENT_REPO_DIR/pypi/packages/` and regenerates the PEP 503 index
at `pypi/simple/` — no build toolchain dependency.  `bin/cops-api`
serves it **key-gated** at `GET /pypi/simple/<pkg>/` +
`/pypi/packages/<wheel>` (the key travels in the index URL userinfo:
`https://cops:<key>@<edge>:3836/pypi/simple`; pip sends it as HTTP
Basic).  Nodes pin the enrollment CA via `PIP_CERT`.

### Standardized install

The agent edge lives at **`http://hpcmgmt1:3836`** for first contact and
**`https://hpcmgmt1:3836`** for everything after enrollment (a.k.a.
`copsmgmt` once that name is in DNS — it is in the edge cert's SAN).  The
listener is dual-stack and sniffs each connection: a TLS ClientHello gets
the CA-signed server cert and full routing; a plaintext connection gets
the bootstrap lane only.  The sniff runs inside the worker thread, never
in the accept loop, and the listen backlog is sized for a fleet-wide
install burst — a stalled sender cannot serialize hundreds of nodes
probing and posting at once.  Burst capacity is protected three further
ways: the process raises its own `RLIMIT_NOFILE` soft limit to the hard
limit at startup (a systemd `LimitNOFILE=` written into `[Install]`
instead of `[Service]` is silently ignored — seen in production, where
`accept()` failed EMFILE at soft 1024 and clients saw `edge
unreachable`); `agent-bootstrap-progress` posts are journaled straight
into `jobs.sqlite` (the ~10-per-node stage updates would otherwise each
cost an Rscript spawn); and synchronous collector dispatch runs under a
bounded semaphore (`COPS_API_DISPATCH_CONCURRENCY`, default 2×cores) so
a burst queues in cheap client sockets instead of fork-storming
Rscript subprocesses.

**Fresh install is one tokenless HTTP command.**  Config > Infrastructure >
Agents → Enrollment renders **Install COPS Agent** with one static line —
no Generate step, no role picker, no credentials, flags, or signatures:

```bash
# ONE LINE — works with or without DNS (hostname first, management-IP
# fallback inside braces feeds the same pipe):
{ curl -fsSL http://cops-mgmt:3836/cops-agent.sh || \
    curl -fsSL http://10.0.0.5:3836/cops-agent.sh; } | sudo bash

# MIGRATION — legacy RPM-era nodes only (Advanced → Legacy Migration;
# identity + CA already staged; needs neither key nor token):
curl --cacert /etc/cops-agent/ca.crt -fsSL https://cops-mgmt:3836/install.sh | bash -s -- --migrate
```

The curl URL carries **no credential** — nothing leaks into shell history,
URL logs, proxy logs, or browser history.  The operator never copies a
repo key, enrollment token, CA fingerprint, package version, or profile.

**Installer attribution is server-side pre-registration.**  The panel's
optional *Pre-register a node* field journals a `WAITING_FOR_NODE`
install job carrying the operator as `actor`/`requested_by` (gated on
`agent.enroll`).  When the node's `bootstrap-begin` reports a matching
hostname it claims that job — `installed_by` resolves from the bound
job row, never from a wire claim, so a node cannot self-declare an
installer.  Unregistered installs stay unattributed (`agent-bootstrap`);
the edge audit line records the node source address either way.

**The agent installs into a per-host virtualenv.**  `install.sh` creates
`/<hostname>_cops_agent/` (`python3 -m venv`, Python ≥ 3.6) and installs
`cops-agent` + `cops-updater` there — never into the system site-packages.
Each node owns its package tree: a shared-NFS `/usr/local` can never
fleet-corrupt it, and an interrupted pip run damages only that node's own
venv.  Console scripts live at `/<hostname>_cops_agent/bin/cops-agent`
and `…/cops-updater`; both systemd units `ExecStart` those paths
directly.  `/etc/cops-agent/` (config, CA, keys) and
`/var/lib/cops-agent` / `/var/lib/cops-updater` (state, jobs) are
unchanged.  On install/upgrade the installer sweeps the legacy shared
`/usr/local` package trees (`cops_agent*`, `cops_updater*`, including
interrupted-pip `~`/`~~` orphans) into a quarantine dir under
`/var/lib/cops-updater/quarantine/` — nothing is deleted outright.
`COPS_AGENT_VENV` overrides the install root for tests.

**HTTP is the bootstrap lane only.**  Plaintext requests on the edge are
method- and path-allowlisted: `GET /cops-agent.sh`, `GET /install.sh`,
`GET /api/v1/agents/ca` (+ aliases) for CA trust establishment, and
`POST /api/v1/bootstrap/begin`.  Every other plaintext route — telemetry,
agent API, updater API, jobs, inventory, SNMP, credentials, management
API — fails closed with a route-shaped 404.  The lane is additionally
rate-limited per source on `begin`; `COPS_AGENT_EDGE_ALLOW_HTTP=0`
disables plaintext entirely.  Application-side CIDR policy is retired —
upstream network ACLs own source-prefix policy.  The initial installer fetch depends on the security of the
approved private management network — it is **not** cryptographically
authenticated; certificate enrollment is what establishes trust, and the
agent fails closed on certificate validation afterwards.

**Node-initiated enrollment.**  `install.sh` automatically
`POST /api/v1/bootstrap/begin` with hostname + candidate management
networks; the edge accepts the source on the listener binding (no
in-app CIDR check — upstream owns network policy), creates or binds the
`agent.install` job, and returns a short-lived job-scoped bootstrap token
in the response body (never in the URL).  The script fetches the agent CA,
switches `SERVER` to `https://`, then claims the token at
`POST /api/v1/bootstrap/claim` **over the CA-verified channel** — the edge
returns scoped minted material (repo key + one-time enrollment token)
valid for that job only.  The claim and every later call are TLS-only;
plaintext claim/enroll is refused.  No-DNS installs carry the
management name as a per-request curl `--resolve` hint, and the
installer appends one tagged `/etc/hosts` record
(`# cops-agent`) pinned to the proven edge address only when the name
cannot resolve at all — a working resolver is never shadowed, re-runs
refresh the record, and the agent keeps it current at runtime.

**Install modes are explicit, never inferred.**  The installer resolves
its mode once at startup: `one_command` (credential-free curl|bash —
bootstrap/begin is mandatory), `bootstrap_compat` (embedded/flagged
`bst-*` — claim only), `manual` (operator `repo-*`/`enr-*`), and
`upgrade`/`migrate`.  In `one_command` every bootstrap failure is a hard
stop with a typed status — `bootstrap_begin_failed` (transport/HTTP
error), `bootstrap_network_denied` (source refused by upstream network
policy), `bootstrap_invalid_response` (malformed reply or missing
session fields), `bootstrap_credentials_unavailable` (a completed
session that minted no repo key).  The operator-facing *"no repo key —
mint one in Agent Management"* hint is reachable only in `manual`/`upgrade`
modes — the one-command path can never fall through to it.

**Served-artifact integrity.**  `GET /cops-agent.sh` and `/install.sh`
never serve repository source directly — they serve the published copy
at `agent-repo/files/install.sh`, which `bin/cops-repo-publish` stamps
with `COPS_INSTALLER_GIT_SHA`/`COPS_INSTALLER_SHA256` and writes
atomically (temp → validate → rename).  cops-api compares the embedded
hash against the source at startup (self-healing one-shot republish)
and on every request; a stale, missing, or unstamped artifact returns
`503 installer_out_of_sync` rather than bootstrap code that predates
the running revision.  The installer itself is Bash — all `curl` calls
use argv arrays (`CURL_NET[@]`, `RESOLVE_ARGS[@]`, `CA_ARGS[@]`) and
management selectors are normalized to canonical comma-joined strings
before substitution, so a list-valued config can never split into
phantom curl hostnames.

Each stage reports to `POST /api/v1/bootstrap/progress` so the Jobs
journal walks `WAITING_FOR_NODE → NETWORK_VALIDATING → NETWORK_SELECTED →
BOOTSTRAP_STARTED → TRUST_VERIFIED → PREFLIGHT_COMPLETE →
PACKAGES_INSTALLING → PACKAGES_INSTALLED → PROFILE_DETECTING →
PROFILE_DETECTED → ENROLLING → CERTIFICATE_ISSUED →
SERVICES_CONFIGURED → SERVICES_STARTED → HEARTBEAT_WAITING → VERIFYING →
COMPLETED` (or `FAILED`).  The agent **private key is generated on the
node** and never leaves it — management sees only the CSR and public
identity facts, and returns the signed certificate + CA chain.
Enrollment consumes the token and binds the job to the issued
`agent_id`/`asset_id`; a replayed begin binds back to the open job — no
duplicate identity, job, or asset.  **Retry** on a failed install job
re-arms the same lineage for a fresh begin (the returned command is the
same static line — the token lives only in the begin response).

**After enrollment: HTTPS/mTLS only.**  Telemetry, heartbeats, actions,
the updater API, and every subsequent call require the issued client
certificate — HTTP is never an agent transport, and there is no
HTTPS→HTTP fallback anywhere.

**Deprecated compatibility.**  `GET /cops-agent.sh/<bst-hex>` still works
for already-issued URLs (the token moves to the claim call), and
`repo-*`/`enr-*` credential administration survives under **Advanced**
for exceptional cases (`cops-collect repo-key-create` /
`agent-enroll-token`); the same `repo-<hex>` string unlocks the pip index
(HTTP Basic userinfo in the index URL) — unlimited use, optional
`ttl_sec`, revocable via `repo-key-revoke`.  Neither appears in the
primary UI.

install.sh is platform-neutral — the only requirements are python3
(>=3.6), pip (bootstrapped via `python3 -m ensurepip` when absent), and
systemd.  `agent.update` works identically everywhere — pip replaces the
whole RPM/dnf/tarball split.  `--migrate` on an RPM-era node removes
`cops-target-agent` + `cops-privd` (preserving `/etc/cops-agent` and the
agent_id), installs the wheels, and switches to the `cops-updater`
service.

Install success is credited only when the RUNNING services prove it:
after `systemctl enable --now`, install.sh polls each service's own API
(`https://<node>:3835/api/v1/agent/version`, `:3837/api/version`) and
requires the running version to equal the installed build — a pip success
with stale in-memory code fails loudly.  Re-running install.sh on an
enrolled node is idempotent: an existing key+cert+CA+agent_id identity is
reused, `--version` on an installed node compares before skipping (a
different request becomes an in-place upgrade).

Roles: `auto` (default), `cpu`, `gpu`, `smp`, `cluster-head`,
`cluster-login`, `management`, `controller`, `dtn`, `storage`, `oob`
(legacy spellings like `compute`/`login`/`headnode` and retired
`vm-guest`/`hypervisor`/`generic` resolve through `PROFILE_ALIASES` —
the retired three fold to `auto`).  The credential resolves
from
`--key`, `COPS_REPO_KEY`, `/etc/cops-agent/repo.key` (staged by
install.sh), or legacy `--enrollment-token`.

**Auto-detection.**  `auto` (the default) defers to
`agent/cops_agent/profile_detect.py` — a deterministic, evidence-based
rules engine (detector schema v4).  It collects machine facts
(Slurm controller/worker/client package and daemon state, xCAT daemon
state, explicit `/etc/cops-agent/profile` marker, physical disk-bay
occupancy, accelerator hardware), evaluates every rule, records
candidates + evidence, then applies fixed precedence `cpu < storage <
gpu < management < cluster-login < cluster-head`; nothing firing leaves
`auto` (unresolved).  Virtualization signatures ride a separate
pipeline — guest/host/physical/unknown evidence in
`evidence.virtualization` and the heartbeat `virtualization` block —
never a classification candidate.  Hostnames are never a
signal — every role decision comes from package/process/configuration
shape:

- `cluster-head`: `slurmctld` **active**, or the controller package
  installed (`slurmctld` binary/service/rpm present) with `slurm.conf`
  and **no** `slurmd` — a standby/failover controller keeps its class
  while the daemon is down.
- `cluster-login`: `slurm.conf` + submission-client tools
  (`sbatch`/`sinfo`/Slurm client package) with no daemon anywhere —
  the submit-node shape.
- `management`: `xcatd` **active** (the xCAT head is the cluster's
  management machine); an installed-but-dead `xcatd` is no evidence.
- `cpu`: `slurmd` present or `slurm.conf` alone — the worker shape.

GPU evidence combines independent local providers — numeric sysfs PCI
(vendor + class, primary), numeric `lspci -Dn`, `nvidia-smi -L` +
`--query-gpu` enumeration, `/proc/driver/nvidia/gpus`, and NVIDIA
DGX/HGX DMI platform identity — deduplicated by normalized PCI bus ID
so one H200 seen four ways is still one GPU.  Compute class is required
(NVIDIA `0x10de` / AMD `0x1002` in `0x03xxxx`/`0x12xxxx`); NVSwitch,
bridges and NICs from the same vendor never classify, and
Matrox/ASPEED BMC graphics stay `display_devices` inventory.  Driver
health never demotes physical hardware — `nvidia-smi` is supplemental
evidence, not a gate.  A verified NVIDIA DGX platform classifies `gpu`
even when PCI enumeration fails, with `gpu_pci_inventory_unavailable`
reported instead of silently degrading to `cpu`.  When every GPU probe
fails, confidence drops to `low` and hysteresis protects a known-GPU
node across transient outages; a verified accelerator outranks
disk-bay occupancy (a full-NVMe DGX is `gpu`, not `storage`).
`DETECTOR_SCHEMA_VERSION` bumps invalidate persisted detection state —
stale results re-detect from live hardware, operator locks survive.
The guest sysfs fact requires a **populated** `/sys/hypervisor`
(attribute files such as `type`/`uuid`/`version`) — Xen-aware kernels
leave an empty kset directory on bare metal, which must not read as a
guest (this was the fleet-wide guest misdetection on physical PowerEdge
nodes).  A virtualized Slurm worker keeps its operational profile —
`slurm_local`, `policy`, `gpu`, and the os-native `hardware` surface
all stay on; `kind`/`is_guest` mark the virt record instead.
An explicit configured profile always wins over detection; the detected
hardware profile and the operational role remain separate fields, reported
at enrollment and on each heartbeat (`detected_profile`,
`detection_json`, `network_json` registry columns) and visible in Agent
Management/Jobs.  `cops-agent profile-detect` prints the evaluation.

All node→management traffic goes over the management name only (resolved
from `COPS_MGMT`, then `config/site.yml` `mgmt`, else the `copsmgmt`
fabric alias).  The edge cert carries the management-name SANs, so CA
fetch, keyed repo, enrollment, and heartbeats all verify under the stable
name regardless of which fabric IP a node fetched through.  Pinning is
per-request `--resolve` semantics; on nodes where the name cannot
resolve at all a single tagged `/etc/hosts` record additionally pins it
for non-agent consumers.

**Path selection is measured, not assumed.**  The management name can
resolve to several addresses (multi-fabric DNS, stale records) and a
node may sit on several fabrics — subnet membership alone can pick a
path that cannot actually connect (the fleet-wide begin/claim failure
mode).  The installer's embedded selector and the agent's
`agent/cops_agent/netselect.py` `probe_edge_path()` therefore TCP-probe
**every** resolved edge address through **every** eligible local source
address and let the PROVEN path win.  Eligibility has no
application-side policy: any UP non-loopback interface is a candidate —
Ethernet, fabric (InfiniBand-class), and storage NICs alike — and a
routed (off-subnet) edge address is valid when a source-bound connect
succeeds.  Upstream network ACLs own source policy.  Ranking is
deterministic: the already-pinned address first (hysteresis — a working
path never flaps on probe noise), then lowest connect latency, then a
stable interface/address tie-break — never DNS order.
`edge_unreachable` is a hard stop meaning no candidate could actually
connect — never a policy refusal.

**The proven path is pinned for the whole install and persisted.**  The
winning edge address rides every installer call as a per-request curl
`--resolve` (fetch → begin → claim → wheels → enrollment), so begin and
claim can never land on different fabrics when the name re-resolves
mid-install — the exact cause of `bootstrap claim FAILED — edge
unreachable` after a successful `begin`.  The pip index URL itself is
rewritten to the proven IP literal (the edge cert carries IP SANs, so
pip verifies the literal without touching the resolver).  The result is
journaled on the install Job (`NETWORK_SELECTED` records interface,
source IP, proven edge IP, MTU and latency) and persisted as
`edge_ip:` in `/etc/cops-agent/agent.yml`.

At runtime the enrolled agent re-probes the candidate set (every
resolved A record + the pinned address) on each heartbeat —
`cfg.edge_ip` follows the proven path and a new pin is written back to
`agent.yml`.  Heartbeats, the management-CA fetch and updater package
index all connect to the pinned literal while SNI/hostname verification
stay bound to the management name (`cops_agent/edgeconn.py` is the
urllib `--resolve` equivalent; `COPS_AGENT_EDGE_IP` is the env
override).  If the pinned path dies the next probe re-pins a live one;
if nothing is reachable the beat fails honestly and the pip-repo.conf
edge (recorded at install) remains as a last-resort fallback.

The installer writes the keyed index URL
(`https://cops:<key>@host:3836/pypi/simple` + `PIP_CERT` CA pinning),
pip-installs `cops-agent` + `cops-updater`, retires `cops-exporter`,
and starts `cops-agent` on :3835 + `cops-updater` on :3837.  Dev builds
use prerelease numbering
(`1.1.0.devN` — PEP 440).

Bulk enrollment tokens (`enr-`, `max_uses`/`ttl_sec`, renew via
`agent-enroll-renew`) remain supported as a legacy credential.

Fleet-wide update: `bin/cops-collect agent-update-all
'{"desired_version":"latest"}'` or the **Fleet (Update All)** target in
Agents → Updates.  Both return immediately with the parent `group_id`
(the `agent.update_all` engine job id); progress is polled via
`bin/cops-collect agent-update-all-status '{"group_id":"job-…"}'` or
the job row in the Jobs tab.
Version-derived fleet states (Updating /
Update Failed / Stale) are always surfaced — the former
`COPS_AGENT_VERSIONING` dev gate was removed.

Profile (re)assignment runs through the same privileged-action channel:
the inventory PROFILE cell and the fleet Role column render a dropdown
for enrolled agents; changing it calls
`cops_svc_agent_set_profile` → `POST /api/agent/set-profile` (:3837)
→ cops-updater `agent.set_profile` → `cops-agent setup <profile>` +
agent restart.  The next heartbeat reports
the new profile, which the identity registry records as an agent-sourced
fact (provenance-tracked; `racks.csv` itself is operator-owned desired
state and is never runtime-written).  API equivalents: `POST /api/v1/agents/<id>/profile` or
`bin/cops-collect agent-set-profile '{"asset_id":"…","profile":"gpu"}'`.
An enrolled agent that matches no inventory row stays **UNPLACED** in
the registry and Agent Management — it never appends itself to the
runtime racks.csv.  The operator explicitly commissions it (Config >
Racks > Commission), which assigns rack/RU placement and inventory
membership to the same durable asset_id.

Remote UI instances (OnDemand on other hosts) auto-detect an empty local
registry and read the fleet through the edge listener's read-only
command whitelist (`agent-list`, `agent-get`, `agent-resolve`);
`COPS_AGENT_API=<url>` forces the mode.

Installation is manual operator work — run `install.sh` on each node
(fetched over the keyed edge; Agent Management shows the exact command
with a fresh repo key).  `--migrate` performs the per-node RPM→pip
transition.  There is deliberately **no fleet deployment tool**: the
retired `bin/cops-agent-deploy` (parallel ssh/xargs) is gone and must
not be replaced — once enrolled, future upgrades flow through the
authenticated updater API, not SSH.

### Node images that purge local accounts

The agent unit runs as **root** (no `User=`): some classroom images purge
the `cops-agent` account mid-run, which killed the service and — worse —
made `_agent_id()` fall back to a machine-hash identity, so heartbeats
minted duplicate registry assets.  Root + empty `CapabilityBoundingSet`
means the agent has no DAC override, so `/var/lib/cops-agent` and
`/etc/cops-agent` must be traversable by uid 0 (tmpfiles keeps them
`root`-owned).

### Host actions

Graceful reboot/shutdown: `R/services/host_action_service.R` reuses the
`power_safety.R` fail-closed contract (fresh evidence + DRAINED + zero
jobs + one-shot actor/evidence-bound confirmation) and dispatches
`host.reboot`/`host.shutdown` to the cops-updater API (:3837), falling
back to the agent action endpoint on transition nodes.

## Files

```
agent/cops_agent/          agent package (py3.6, EL8-compatible)
bin/cops-agent             agent launcher
bin/cops-updater           update controller + privileged ops launcher
bin/cops-exporter          compatibility wrapper (transitional)
bin/cops-repo-publish      wheel builder + PEP 503 index publisher
packaging/pypi/            per-dist pyproject metadata (wheel source)
packaging/agent-repo/      install.sh — canonical node bootstrap (repo/files/)
R/identity/                registry, resolver, discovery, correlation
R/agent_store.R            enrollment tokens, CA, heartbeats, fleet, jobs, releases
R/services/agent_*.R       service layer (perm-gated)
R/api/routes_*.R           API dispatch
R/agent_ui.R               Agent Management admin page + drawer agent rendering
tests/test-agent-identity.R, test-agent-host-actions.R, test-agent-ui.R,
tests/test_agent.py
```

## Operator UI

The agent surfaces live inside the existing COPS experience — no separate
visual language:

- **Config > Infrastructure > Agents** — fleet table (status pills, role/cluster/
  filters, all-identity search, per-row Update button, installed/
  release columns), enrollment-token flow, dated update jobs, and
  compatibility-fallback
  telemetry.  There is no identity-conflict surface anywhere —
  agent discovery is authoritative and converges stale values on first
  contact.
- **Node drawer > Agent tab** — agent status/versions/certificate/update
  state, capabilities, and the identity card: Inventory Name, OS Hostname,
  FQDN, SSH Host, Slurm NodeName/NodeHostName/NodeAddr and Cluster shown as
  independent identities with provenance badges (Configured / Authoritative
  / Verified / Discovered).  Below it: an Aliases & Routes table
  (kinded aliases — FQDN, IP, Slurm names, management, old hostnames)
  and a History card (lifecycle events from asset_history).  A live
  agent outside racks.csv badges UNPLACED, never a conflict.
- **Profile-driven tabs** — `login` adds an Activity tab (aggregate session
  counters only — never command history or terminal content).  The
  Virtual Machines tab is driven by the pipeline-B virtualization
  record (`virt_json` host evidence — `kind: host` or `hv_active`),
  never by profile membership; guest identity surfaces as a card under
  the same evidence.
- **Node drawer > Maintenance** — the resolved SSH route (`ssh_host:port`,
  verified) plus an Operating System section for graceful reboot/shutdown
  through `host.*` agent actions.  The same DRAINED + zero-jobs + fresh
  evidence interlock as BMC power applies; physical reset stays OOB.
- **Issues** — agent offline/stale/certificate-expiring/update-failed
  records merge into the standard issues table, scoped by
  `cops_asset_scope()`: only in-inventory or live-agent assets that are
  not retired can alert — registry ghosts are silent.
- **Rack view** — a single compact agent-health dot per node; detail stays
  in the drawer.
- **Inventory** — agent-discovered values render as hints under empty
  configured cells (SSH host, cluster).  Configured values and
  rack/RU/height remain administrator-controlled.
- **Enrollment** — Config > Infrastructure > Agents > Enrollment mints a
  repo key or a one-time token and shows the bootstrap command
  (`agent:enroll` capability).  The retired SSH/SCP exporter installer is
  gone from the UI.
