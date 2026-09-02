# Architecture

> [← Back to README](../README.md)

COPS — Cluster Operations Platform & Services uses a **three-layer
architecture**: `<COPS_FND>` is the Frontend / Access Layer, `<COPS_MGMT>` is the
Application / Operations / Collection Layer, and the BMCs, compute nodes, and
Slurm heads are the Managed Infrastructure Layer.  The frontend reads only a
local merged snapshot, and all infrastructure commands run locally on
<COPS_MGMT> or via SSH to Slurm head nodes.  `<COPS_FND>` adds **no collection
hop** — it only terminates browser traffic.

```text
Presentation / Access          <COPS_FND>
        |
Application / Operations       <COPS_MGMT> (COPS Shiny, actions, consoles)
        |
Collection                     ipmitool / pdsh / SSH collectors
        |
Normalization / Cache          <COPS_COLLECTION_DIR>/ + merge
        |
Managed Infrastructure         BMCs, compute nodes, Slurm heads
```

## Topology

```mermaid
graph TD
    Browser["Browser (operator)"]
    Front["<COPS_FND> — Frontend / Access Layer<br/>nginx HTTPS :443 → 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>"]
    AppHost["<COPS_MGMT> — Application / Operations Layer<br/>COPS Shiny 127.0.0.1:<COPS_SHINY_PORT> (loopback only)"]
    BMC["BMC / IPMI<br/>lanplus per-node"]
    HeadNode["Slurm Head Nodes<br/>configured head nodes<br/>sinfo / scontrol / squeue"]
    Compute["Compute Nodes<br/>pdsh telemetry + nvidia-smi"]

    Browser -->|HTTPS / WebSocket :443| Front
    Front -->|reverse SSH tunnel, initiated by <COPS_MGMT>| AppHost
    AppHost -->|local ipmitool -I lanplus| BMC
    AppHost -->|local pdsh| Compute
    AppHost -->|SSH| HeadNode
    HeadNode -->|scontrol / sinfo / squeue| Compute
```

```text
                    COPS
                     |
       +-------------+-------------+
       |                           |
 Frontend Access               Application
    <COPS_FND>                    <COPS_MGMT>
       |                           |
Browser :<COPS_SHINY_PORT> -- SSH tunnel --> localhost:<COPS_SHINY_PORT>
                                   |
                         +---------+---------+
                         |         |         |
                       IPMI      pdsh      Slurm
                         |         |         |
                         v         v         v
                       BMCs      Nodes     Heads
```

## Layer responsibilities

| Layer | Host | Role |
|---|---|---|
| **Frontend / Access** | <COPS_FND> | Browser-facing HTTPS TCP 443 (Nginx), redirect-only HTTP TCP 80, and SSH reverse-tunnel termination on `127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>`. Runs no collectors or infrastructure commands and is not a compute jump host. |
| **Application / Operations / Collection** | <COPS_MGMT> | Runs Shiny on `127.0.0.1:<COPS_SHINY_PORT>` only, orchestrates collection, reads/writes the merged snapshot, reaches BMC subnets with local `ipmitool`, uses local `pdsh`/SSH for compute nodes, reaches Slurm heads, and owns console/audit/report/notification services. |
| **Slurm head nodes** | <COPS_SLURM_HEAD_EXAMPLE>, <COPS_SLURM_HEAD_EXAMPLE>, <COPS_SLURM_HEAD_EXAMPLE> | Receive SSH commands from <COPS_MGMT>. Run `sinfo`, `scontrol`, `squeue` for scheduler data. |
| **BMC / compute** | Per-node BMCs and OS instances | IPMI RMCP+ for power/SDR/FRU/SEL (via local `ipmitool` on <COPS_MGMT>); pdsh/SSH for OS telemetry, hardware inventory, and `nvidia-smi`. |

The Slurm head node for each cluster is configuration-driven:
Cluster A → <COPS_SLURM_HEAD_EXAMPLE>, Cluster B → <COPS_SLURM_HEAD_EXAMPLE>, Cluster C → <COPS_SLURM_HEAD_EXAMPLE>.

## Deployment and remote access

The Shiny application runs as a `systemd` service (`cops-hpc-ops-shiny`) on
`<COPS_MGMT>`, bound to `127.0.0.1:<COPS_SHINY_PORT>` **only**.  There is no direct browser
exposure of <COPS_MGMT>: no `0.0.0.0` binding, no <COPS_MGMT> nginx vhost (the old
proxy conf is disabled), no routable listener.

Remote access is exclusively through `<COPS_FND>`:

1. `cops-hpc-ops-tunnel.service` on **<COPS_MGMT>** initiates a reverse SSH
   tunnel to <COPS_FND>: `-R 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>:127.0.0.1:<COPS_SHINY_PORT>`
   (`BatchMode`, `ExitOnForwardFailure`, `ServerAliveInterval=30`,
   `Restart=always`).
2. `nginx` on **<COPS_FND>** listens on HTTPS TCP 443 and proxies to
   `127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>` with WebSocket `Upgrade` headers.
3. Operators browse:

```text
https://<COPS_FND>/
```

The end-to-end path contains no `<COPS_MGMT>` URL — the only link is the SSH
tunnel, initiated by <COPS_MGMT>.  SSH trust direction is `<COPS_MGMT> → <COPS_FND>`
only; COPS-specific passwordless access from <COPS_FND> to <COPS_MGMT> was removed.
The tunnel key's authorized_keys entry on <COPS_FND> carries
`no-agent-forwarding,no-X11-forwarding`.

The collection refresh loop (`cops-hpc-ops-refresh.service`) also runs under
`systemd`, collecting Slurm every ~2 min and IPMI+SSH+Slurm every ~15 min.

**Verification:**

```bash
# <COPS_MGMT>
systemctl status cops-hpc-ops-shiny cops-hpc-ops-refresh cops-hpc-ops-tunnel
ss -lntp | grep ':<COPS_SHINY_PORT>'            # must show 127.0.0.1:<COPS_SHINY_PORT> only
curl -I http://127.0.0.1:<COPS_SHINY_PORT>/     # 200

# <COPS_FND>
ss -lntp | grep -E ':80|:443|:<COPS_TUNNEL_HTTP_REMOTE_PORT>'
curl -I http://127.0.0.1:<COPS_SHINY_PORT>/     # 200

# anywhere
curl -I http://<COPS_FND>/                      # 308 to HTTPS
curl -I https://<COPS_FND>/                     # 200
```

## Data source separation

COPS has **three independent collectors**, each with its own storage, state
file, and staleness window. A failure in one collector never stops the others,
and each source keeps independent provenance. An incomplete current node
generation deliberately writes explicit failure records for missing workers so
an older success cannot be mistaken for a fresh healthy result.

| Collector | Path | Stores to | State file |
|---|---|---|---|
| **IPMI** | <COPS_MGMT> → local `ipmitool -I lanplus <BMC>` | `collection/ipmi/<hostname>.json` | `collection/state/ipmi.json` |
| **SSH** | <COPS_MGMT> → local `pdsh`/`ssh <target>` | `collection/ssh/<hostname>.json` | `collection/state/ssh.json` |
| **Slurm** | <COPS_MGMT> → SSH → head node → `sinfo`/`scontrol`/`squeue` | `collection/slurm/<cluster>/slurm.json` | `collection/state/slurm.json` |

After any combination of collectors finishes, the merge engine
(`cops_merge_collection()`) combines per-source node files into:

- `collection/nodes/<hostname>.json` — one merged record per node
- `collection/merged/all.json` — combined snapshot consumed by Shiny

The combined node fan-out writes transient results under
`collection/raw/<run-id>/`. Only files produced by that generation are
processed. The recurring daemon, full fetch, single-node refresh, and live SEL
collector participate in the same PID-owned collection lock so separate
writers cannot publish over one another. A timed-out or incomplete fan-out is
recorded as `partial`; workers that produce no result receive explicit current
IPMI/SSH failure records instead of inheriting a prior success.

### Service discovery and incident monitoring

Systemd monitoring has separate discovery and watch planes:

```text
Full bounded SSH inventory                  One-minute notification worker
  systemctl list-units/list-unit-files        enabled service rules
                 |                                      |
                 v                                      v
 merged node services                         one bounded pdsh fanout
                 |                            systemctl show (read-only)
                 v                                      |
 persistent SQLite service catalog                     v
                                          services/watched.json (atomic)
                                                        |
                                                        v
                                             persistent incident engine
```

The discovery plane retains historical units and is source-identity
deduplicated, so an unchanged full snapshot is not rewritten every minute. The
watch plane queries the union of services/scopes referenced by enabled rules;
it does not create one connection per rule or service. Remote work completes
before the notification worker begins its SQLite write transaction.

`R/incident_engine.R` evaluates cached metric/service evidence with durable
`NORMAL`, `PENDING`, `FIRING`, `RECOVERING`, `RESOLVED`, `UNKNOWN`, and
`SUPPRESSED` behavior. Trigger persistence, recovery persistence, notification
repeats, escalation, grouping, and aggregation are independent. Powered-off,
SSH-unreachable, and stale nodes suppress dependent service checks, preventing
one connectivity failure from becoming a service-alert storm. The single
worker lock plus transactional state and outbox dedupe prevent concurrent
workers or browser sessions from duplicating notifications.

### Why separation matters

- **IPMI** (BMC RMCP+) is slow and session-limited; **SSH** (sshd) is cheap
  and fast. They get independent parallelism knobs (`ipmi.max_workers` vs
  `ssh.max_workers`).
- **Slurm** refreshes on a fast cadence (~2 min) while IPMI/SSH run on a slower
  full sweep (~15 min). Independent state files let `Fetch Missing Data` run
  only the collectors whose data is actually stale.
- A BMC subnet outage does not destroy SSH or Slurm data. A Slurm head node
  going down does not affect hardware telemetry.

## Frontend read path

The Shiny frontend **never executes infrastructure commands while rendering**.
It reads the merged snapshot from disk on a 2-second poll timer:

1. `bin/cops-refresh` runs in the background, collecting and merging on a
   configurable cadence (fast Slurm cycle ~2 min, full IPMI/SSH cycle ~15 min).
2. The merged snapshot is written atomically to
   `collection/merged/all.json`.
3. Shiny polls the file's mtime/size; only when it changes does it re-parse
   and re-render. A content hash prevents redundant re-renders when the file
   is rewritten with identical data.

Before the snapshot reaches an output, the session's current capabilities are
applied server-side. Global data-view capabilities receive the complete
snapshot. A user with only `cluster:<name>:view` or `:operate` receives only
nodes and rack slots for the named cluster, with global issues and facilities
power removed. Capabilities unrelated to data viewing produce an empty
operational snapshot rather than implicitly granting fleet visibility.

The snapshot-history store has two bounded tiers. Node metrics are appended
when their value changes or when the configured heartbeat expires. Fleet
metadata and compressed restore payloads use a semantic identity that ignores
collector bookkeeping timestamps but retains operational/event timestamps;
identity reuse is bounded by the restore interval so an unchanged fleet still
receives periodic restorable cohorts. Time Machine mounts an observation as a
read-only display override and never replaces the collector's live file.

## Session and action boundary

Sensitive requests do not rely on a role cached when the WebSocket opened.
The server rechecks the current bearer-session row, binds it to the current
username, requires normal authentication mode, and makes an exact backend
capability decision. This boundary also applies to notification configuration,
downloads, remote custom rules, and interactive console launch.

Console grants include a one-way identifier derived from the authenticated
session. Logout, token invalidation, policy denial, and browser-session end
remove matching grants, terminate their helper processes, stop captured
telemetry, and clear node/action state. Opening SOL does not attach a prior
operator's pane.

## Key invariants

- <COPS_MGMT> has direct access to BMC subnets and runs `ipmitool` locally.
- The frontend reads only the local cache; it never blocks on SSH.
- IPMI, SSH, and Slurm are independent — a failure in one must not stop the
  others.
- An incomplete generation must be labeled `partial`, and a missing worker
  must not leave an older successful record looking current.
- Local privileged executors use validated targets and controlled argv/wrapper
  boundaries; remote scripts are confined to explicit collector or custom-rule
  paths.
- Credentials come from pre-shared SSH keys and root-only credential files —
  never from source code, command-line arguments, or browser responses.
- Historical Time Machine state is display-only and cannot authorize live
  maintenance, console, or BMC power actions.

## Related documentation

- [Installation](installation.md) — OS requirements, packages, systemd setup
- [Configuration](configuration.md) — `clusters.json`, `racks.csv`, env vars
- [Data Flow](data-flow.md) — collection sequence and merge pipeline
- [Collectors](collectors.md) — the three independent collectors in detail
- [Security](security.md) — SSH topology, credential protection, authorization

## Infographic

![Architecture Overview](infographics/architecture-overview.svg)

![Feature Overview](infographics/feature-overview.svg)

## SSH terminal connection sequence

```mermaid
sequenceDiagram
    participant U as Authorized User
    participant S as Shiny Server
    participant T as tmux (cops-ssh-{node})
    participant N as Compute Node

    U->>S: Click "Open SSH Terminal"
    S->>S: validate bearer owner + ssh:interactive
    S->>S: bind console grant to auth session
    S->>S: Resolve node Slurm name
    S->>T: tmux new-session "ssh -tt cpu-node-01"
    T->>N: SSH connect (local from <COPS_MGMT>)
    N-->>T: Shell prompt

    loop Every 500ms
        S->>S: recheck ssh:interactive
        S->>T: tmux capture-pane
        T-->>S: Terminal output
        S-->>U: sendCustomMessage("ssh_update")
    end

    U->>S: Type command + Enter
    S->>T: tmux send-keys -l
    T->>N: Shell input
    N-->>T: Shell output

    U->>S: Click "Disconnect"
    S->>T: tmux kill-session
    Note over T,N: SSH connection terminated<br/>tmux session destroyed
```
