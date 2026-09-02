# Data Flow

> [← Back to README](../README.md)

This document describes the end-to-end collection sequence, from inventory
load through atomic publication, browser rendering, reports, and notifications.

## Collection sequence

```mermaid
graph LR
    A["Load inventory<br/>(racks.csv)"] --> B["IPMI power<br/>discovery"]
    B --> C["Classify<br/>power state"]
    C --> D["SSH validation<br/>(all except explicit off)"]
    D --> E["OS / hardware<br/>telemetry"]
    E --> F{"GPU node?"}
    F -->|yes| G["nvidia-smi<br/>telemetry"]
    F -->|no| H["Skip GPU"]
    G --> I["Slurm collection<br/>(head nodes)"]
    H --> I
    I --> J["Merge"]
    J --> K["Cache<br/>(all.json)"]
    K --> L["Render<br/>(Shiny)"]
```

### Step-by-step

#### 1. Load inventory

`cops_read_inventory()` reads `racks.csv` and filters to server-type rows
with a valid BMC IP. This defines the collection target set.

#### 2. IPMI power discovery

`cops_collect_nodes()` fans out `ipmitool chassis power status` to every BMC in
the inventory, either directly or via the per-node `bin/cops-collect-one-node`
worker. Each BMC is tried with configured credential profiles until one
succeeds; the matching profile ID is remembered for subsequent telemetry.

#### 3. Classify power state

Each BMC response is classified into one of:

| Power state | Meaning |
|---|---|
| `on` | `chassis power status` reports "Power is on" |
| `off` | Reports "Power is off" |
| `bmc_unreachable` | Timeout, no route, connection refused |
| `unknown` | Unclassifiable response |

**Hard rule:** An explicit `power=off` result is the only reason to suppress
SSH. Nodes with `on`, `unknown`, or `bmc_unreachable` power are attempted so a
failed or misconfigured BMC cannot hide a running operating system. SSH success
does not rewrite IPMI power; the two observations remain independent.

#### 4. SSH validation and probe

`cops_collect_nodes()` opens a single SSH session per eligible node through
`bin/cops-collect-one-node`. That session **both** proves reachability and
returns all telemetry in one round trip — no second session is opened. The
legacy `cops_validate_powered_on_ssh()` / `cops_collect_ssh()` path still exists
for non-combined runs. Eligibility includes every node except one explicitly
reported as powered off by IPMI.

The combined parent assigns one validated run ID and accepts transient results
only from `collection/raw/<run-id>/`. A bounded process-tree timeout prevents
abandoned descendants. When a worker never produces a result, the parent
writes current failed IPMI/SSH records for that target and marks the generation
`partial`; it does not leave a prior success looking current.

| SSH state | Meaning |
|---|---|
| `reachable` | SSH succeeded, telemetry collected |
| `authentication_failed` | Key rejected |
| `host_key_error` | Host key mismatch |
| `timeout` | Connection timed out |
| `unreachable` | No route, connection refused |
| `not_attempted_powered_off` | IPMI power=off — SSH correctly skipped |
| `not_attempted_power_unknown` | SSH could not be scheduled because a validation result was unavailable |

> `power=off` maps to `ssh=not_attempted_powered_off`. Unknown or failed BMC
> discovery remains visible even when SSH succeeds; it must never be described
> as "powered off."

#### 5. OS / hardware telemetry

The SSH probe (`COPS_SSH_PROBE`) is a static, base64-encoded script that
collects in a single session:

- Hostname verification
- OS release (`/etc/os-release`)
- CPU cores, memory (`free -m`), load average (`/proc/loadavg`)
- Filesystem usage (`df -h`)
- DMI hardware details (`/sys/class/dmi/id/*`)
- Failed systemd services
- Network interface addresses

#### 6. GPU telemetry (GPU nodes only)

The same probe runs `nvidia-smi --query-gpu` with a CSV format capturing per-GPU
metrics. GPU telemetry is only meaningful on nodes where Slurm's `Gres`
advertises GPUs — `nvidia-smi` is installed on CPU nodes and fails there
normally.

#### 7. Slurm collection (independent)

`cops_collect_slurm()` SSHes to each configured cluster's head node and runs:

- `sinfo -N -l -r` — node list with long format
- `scontrol show nodes` — detailed node state, resources, GRES
- `squeue` (expanded per-node) — running/completing jobs with per-node placement
- `sacct` — recent job history
- `scontrol show partition` — partition configuration

Slurm collection is independent of IPMI/SSH and runs on its own fast cadence.

#### 8. Merge

`cops_merge_collection()` combines per-source records into a single normalized
node record. For each node in the inventory:

1. Start from rack CSV fields (hostname, rack, RU, type, cluster, BMC IP)
2. Layer IPMI data (power state, SDR, sensors, FRU, SEL, MC info)
3. Layer SSH data (OS, hardware, GPU, filesystems)
4. Layer Slurm data (node state, flags, reason, jobs, resources, GRES)
5. Compute derived fields: health state, rack-mode metrics (temperature,
   power, CPU%, GPU%), `modes` envelope for the rack view
6. Write `collection/nodes/<hostname>.json`

Then write the combined snapshot to `collection/merged/all.json`.

#### 9. Cache

The merged snapshot is the cache. Shiny reads it on a 1-second poll timer,
checking path, mtime, and size to avoid unnecessary re-parsing. The process
retains a bounded LRU of parsed snapshots, allowing the live and mounted Time
Machine observations to coexist. A file content hash (`xxhash64`) is calculated
once per version and prevents redundant re-renders when the file is rewritten
with identical data.

#### 9a. Snapshot history

The history recorder derives a semantic fleet ID from validated JSON while
blanking only `generated_at` and `collected_at` bookkeeping values. Event and
operational timestamps remain part of identity. Timestamp-only rewrites inside
one restore interval reuse the metadata record, but changed node metrics and a
configured heartbeat still append node history. Semantic reuse is cohort-bound
so an unchanged fleet receives a later restore point, and an existing
compressed payload is never recompressed merely because it is requested again.

#### 10. Render

Shiny merges the cached snapshot with the local rack layout
(`cops_merge_local_racks()`) and renders Racks, the combined Clusters/Jobs workspace, Hardware Issues,
Network Topology, Reports, and Config. The node drawer is rendered on demand
when a node is clicked. The report worker and notification engine consume the
same published evidence without blocking UI rendering.

After the local layout merge and before any Shiny output, COPS applies the
session's server-side data scope. Fleet-view capabilities receive the complete
snapshot. Cluster-only `cluster:<name>:view`/`:operate` sessions receive only
matching nodes and rack slots; unrelated racks, facilities power, global
issues, and unknown top-level fields are removed. A non-data administrator
receives an empty operational snapshot.

The merged and scoped view is cached across sessions with a bounded lifetime.
Its key includes the snapshot hash, rack and PDU file versions, retired-asset
version, and the exact sorted capability set. This avoids rebuilding the fleet
view for equivalent sessions without allowing cached data to cross an
authorization boundary.

#### 11. Network model cache

The Network Topology tab uses separate normalized-model and flow-model caches:

```text
view_data()
    ├── model fingerprint changed → cops_network_build() → NETWORK_MODEL_CACHE
    └── flow fingerprint changed  → cops_network_flow_model() → NETWORK_FLOW_CACHE
                                      ↓
                         Mounted NOC flow + table data

unchanged fingerprint → no cache invalidation or flow DOM replacement
```

The model key projects node identity, cluster/rack/type, BMC address, SSH
reachability, and NIC inventory. The flow key omits rack/type/reachability fields
that do not affect the flow. CPU, memory, GPU, Slurm, fan, and temperature
updates therefore rebuild neither model nor flow. The
normalized model retains CIDR memoization, vectorized tables, flat tree/search
indexes, and precomputed `findings_by_subnet` / `findings_by_host` /
`findings_by_iface`.

#### 12. Network flow render

The first Network sub-tab is the client-rendered NOC flow:

- The initial message contains only the COPS root and compact domain/subnet
  summaries; detailed node/interface rows are excluded.
- Expanding a subnet requests stable-ID children and appends hardware groups,
  cluster labels, and node rows without replacing the canvas.
- Clicking a node opens the node drawer at Topology; selecting an interface
  opens its detailed interface view.
- Search is debounced at 250 ms and uses aligned tree search/CIDR/host indexes.
- Filter messages emphasize matching domains, subnets, and nodes without model
  recomputation.
- Client state preserves zoom, pan, expanded subnets, `main_nav`, and
  `network_tabs`; repeated fingerprints are ignored.

## Fetch Missing Data

The **Fetch Missing Data** button triggers `bin/cops-fetch-missing`, which
checks the per-source state files and only runs collectors whose data is
missing or stale.

### How it works

1. Read state files from `collection/state/{ipmi,ssh,slurm}.json`
2. For each source, check if `state == "done"` and `updated_at` is within
   the staleness window
3. Run only the stale/missing sources via `cops_collect_all(sources = ...)`
4. The dispatcher enforces the dependency graph: requesting SSH implicitly
   requires a fresh IPMI pass (only explicit `off` suppresses SSH)
5. Merge and update the snapshot

### Source selection flags

| Flag | Sources run |
|---|---|
| `--all` | IPMI + SSH + Slurm |
| `--ipmi-only` | IPMI only |
| `--ssh-only` | IPMI (implicit) + SSH |
| `--slurm-only` | Slurm only |
| *(no flag)* | Slurm only (default) |

### Concurrency

A PID-owned lock directory (`collection/.collect.lock`) prevents overlapping
publishers. Full/recurring collection, single-node refresh, and live SEL paths
all participate in this protocol. If a run is already in progress,
`cops-fetch-missing` waits up to 30 seconds for it to finish rather than
starting a duplicate. A dead owner's abandoned lock can be reclaimed; a live
owner cannot be displaced.

Successful progress files use `done`. Normalized source records additionally
recognize `partial`, which means some current results were collected but the
intended generation did not complete. `partial` is not fresh-success evidence.

## Background refresh loop

`bin/cops-refresh` runs as a background daemon (started by Shiny on first
load):

- **Fast cycle** (~2 min): Slurm/jobs only via `cops-collect --slurm --force`
- **Full cycle** (~15 min): IPMI + SSH via `cops-collect --ipmi --ssh --force`
- Interactive requests (manual refresh, Fetch Missing Data) are deferred to
  avoid lock contention with the background loop

## Related documentation

- [Collectors](collectors.md) — The three independent collectors in detail
- [Architecture](architecture.md) — Single-host topology
- [Configuration](configuration.md) — Staleness windows and env vars

## Infographic

![Data Collection Flow](infographics/data-flow.svg)

## Full collection sequence

```mermaid
sequenceDiagram
    participant R as Refresh Daemon
    participant I as Node Collector (IPMI + SSH)
    participant L as Slurm Collector
    participant M as Merge Engine
    participant C as Cache (all.json)
    participant Sh as Shiny Frontend
    participant N as Notification Worker
    participant P as Report Worker

    R->>I: Start node collection (346 BMCs)
    R->>L: Start Slurm collection (per cluster)
    par Parallel
        I->>I: bounded run-id fan-out -> bin/cops-collect-one-node
        L->>L: ssh head-node; sinfo/scontrol/squeue
    end
    I-->>M: IPMI + SSH results (power, SDR, SEL, FRU, OS telemetry)
    alt node worker missing
        I->>I: write current failed records; generation = partial
    end
    L-->>M: Slurm results (state, jobs, GRES)
    M->>M: Classify power state and merge per source
    M->>M: Atomic publish with independent source state/timestamps
    M->>C: Write per-node + combined JSON
    Sh->>C: Poll cache (1s, mtime+hash check)
    C-->>Sh: Snapshot (only if changed)
    Sh->>Sh: Re-render rack view + tables
    C-->>N: Evaluate transitions and batch rule activity
    C-->>P: Regenerate cached HTML/PDF on request
    Note over Sh: Node drawer does NOT re-render<br/>(snapshot-based)
```
