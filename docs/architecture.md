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
    Front["<COPS_FND> — Frontend / Access Layer<br/>nginx :<COPS_SHINY_PORT> → 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>"]
    AppHost["<COPS_MGMT> — Application / Operations Layer<br/>COPS Shiny 127.0.0.1:<COPS_SHINY_PORT> (loopback ONLY)<br/>RHEL 8.10, R 4.3.3"]
    BMC["BMC / IPMI<br/>lanplus per-node"]
    HeadNode["Slurm Head Nodes<br/>configured head nodes<br/>sinfo / scontrol / squeue"]
    Compute["Compute Nodes<br/>pdsh telemetry + nvidia-smi"]

    Browser -->|HTTP :<COPS_SHINY_PORT>| Front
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
| **Frontend / Access** | <COPS_FND> (Ubuntu) | Browser-facing TCP `:<COPS_SHINY_PORT>` (nginx), SSH reverse-tunnel termination on `127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>`. Runs NO collectors, NO infrastructure commands, is NOT a compute jump host. |
| **Application / Operations / Collection** | <COPS_MGMT> (RHEL 8.10) | Runs the Shiny frontend on `127.0.0.1:<COPS_SHINY_PORT>` ONLY, orchestrates collection, reads/writes the local merged snapshot. Direct access to BMC subnets for local `ipmitool`, local `pdsh` to compute nodes, SSH to Slurm head nodes, tmux/SOL consoles, audit log. |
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
2. `nginx` on **<COPS_FND>** listens on `:<COPS_SHINY_PORT>` and proxies to
   `127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>` with WebSocket `Upgrade` headers.
3. Operators browse:

```text
http://<COPS_FND>:<COPS_SHINY_PORT>/
```

The end-to-end path contains no `<COPS_MGMT>` URL — the only link is the SSH
tunnel, initiated by <COPS_MGMT>.  SSH trust direction is `<COPS_MGMT> → <COPS_FND>`
only; COPS-specific passwordless access from <COPS_FND> to <COPS_MGMT> was removed.
The tunnel key's authorized_keys entry on <COPS_FND> carries
`no-agent-forwarding,no-X11-forwarding`.

The collection refresh loop (`cops-hpc-ops-refresh.service`) also runs under
`systemd`, collecting Slurm every ~20 s and IPMI+SSH+Slurm every ~15 min.

**Verification:**

```bash
# <COPS_MGMT>
systemctl status cops-hpc-ops-shiny cops-hpc-ops-refresh cops-hpc-ops-tunnel
ss -lntp | grep ':<COPS_SHINY_PORT>'            # must show 127.0.0.1:<COPS_SHINY_PORT> only
curl -I http://127.0.0.1:<COPS_SHINY_PORT>/     # 200

# <COPS_FND>
ss -lntp | grep -E ':<COPS_SHINY_PORT>|:<COPS_TUNNEL_HTTP_REMOTE_PORT>'   # nginx :<COPS_SHINY_PORT>, sshd 127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>
curl -I http://127.0.0.1:<COPS_SHINY_PORT>/     # 200

# anywhere
curl -I http://<COPS_FND>:<COPS_SHINY_PORT>/   # 200
```

## Data source separation

COPS has **three independent collectors**, each with its own storage, state
file, and staleness window. A failure in one collector never stops the others,
and previously collected data is never overwritten by a failed run.

| Collector | Path | Stores to | State file |
|---|---|---|---|
| **IPMI** | <COPS_MGMT> → local `ipmitool -I lanplus <BMC>` | `collection/ipmi/<hostname>.json` | `collection/state/ipmi.json` |
| **SSH** | <COPS_MGMT> → local `pdsh`/`ssh <target>` | `collection/ssh/<hostname>.json` | `collection/state/ssh.json` |
| **Slurm** | <COPS_MGMT> → SSH → head node → `sinfo`/`scontrol`/`squeue` | `collection/slurm/<cluster>/slurm.json` | `collection/state/slurm.json` |

After any combination of collectors finishes, the merge engine
(`cops_merge_collection()`) combines per-source node files into:

- `collection/nodes/<hostname>.json` — one merged record per node
- `collection/merged/all.json` — combined snapshot consumed by Shiny

### Why separation matters

- **IPMI** (BMC RMCP+) is slow and session-limited; **SSH** (sshd) is cheap
  and fast. They get independent parallelism knobs (`ipmi.max_workers` vs
  `ssh.max_workers`).
- **Slurm** refreshes on a fast cadence (~20 s) while IPMI/SSH run on a slower
  full sweep (~15 min). Independent state files let `Fetch Missing Data` run
  only the collectors whose data is actually stale.
- A BMC subnet outage does not destroy SSH or Slurm data. A Slurm head node
  going down does not affect hardware telemetry.

## Frontend read path

The Shiny frontend **never executes infrastructure commands while rendering**.
It reads the merged snapshot from disk on a 2-second poll timer:

1. `bin/cops-refresh` runs in the background, collecting and merging on a
   configurable cadence (fast Slurm cycle ~20 s, full IPMI/SSH cycle ~15 min).
2. The merged snapshot is written atomically to
   `collection/merged/all.json`.
3. Shiny polls the file's mtime/size; only when it changes does it re-parse
   and re-render. A content hash prevents redundant re-renders when the file
   is rewritten with identical data.

## Key invariants

- <COPS_MGMT> has direct access to BMC subnets and runs `ipmitool` locally.
- The frontend reads only the local cache; it never blocks on SSH.
- IPMI, SSH, and Slurm are independent — a failure in one must not stop the
  others.
- Previously collected data is never overwritten by a failed run.
- All commands use argv vectors (`system2()`), never shell strings.
- Credentials come from pre-shared SSH keys and root-only credential files —
  never from source code, command-line arguments, or browser responses.

## Related documentation

- [Installation](installation.md) — OS requirements, packages, systemd setup
- [Configuration](configuration.md) — `clusters.json`, `racks.csv`, env vars
- [Data Flow](data-flow.md) — collection sequence and merge pipeline
- [Collectors](collectors.md) — the three independent collectors in detail
- [Security](security.md) — SSH topology, credential protection, authorization

## Device certificate enrollment sequence

```mermaid
sequenceDiagram
    participant D as Unmanaged device
    participant N as Nginx (COPS_FND)
    participant B as Bootstrap (127.0.0.1:8090)
    participant S as Shiny (COPS_MGMT via tunnel)

    D->>N: GET http://cops.case.edu/setup
    N->>B: /setup
    B-->>D: Secure setup page
    D->>N: POST /setup/validate (username)
    N->>B: /setup/validate
    B->>B: getent passwd USER
    B-->>D: Enrollment token + CA + installer
    D->>D: Installer verifies CA fingerprint
    D->>D: Installer installs CA into OS trust store
    D->>N: POST https://cops.case.edu/api/enrollment/verify
    N->>B: /api/enrollment/verify
    B->>B: Validate token + trusted proxy context
    B-->>D: Transition token / complete_url
    D->>N: GET https://cops.case.edu/enrollment/complete?t=...
    N->>B: /enrollment/complete
    B->>B: Consume transition token
    B->>B: Set cops_device_trust HttpOnly Secure cookie
    B-->>D: Redirect to https://cops.case.edu/
    D->>N: GET /
    N->>S: Shiny app
    S->>S: Verify cops_device_trust cookie
    S-->>D: COPS login form (username + TOTP)
    D->>S: TOTP
    S-->>D: COPS dashboard
```

A managed/pretrusted device with a deployed `cops_device_trust` cookie skips
the setup/installer flow and reaches the login form directly.

## Infographic

![Architecture Overview](infographics/architecture-overview.svg)

![Feature Overview](infographics/feature-overview.svg)

## SSH terminal connection sequence

```mermaid
sequenceDiagram
    participant U as User (Admin)
    participant S as Shiny Server
    participant T as tmux (cops-ssh-{node})
    participant N as Compute Node

    U->>S: Click "Open SSH Terminal"
    S->>S: cops_guard(admin)
    S->>S: Resolve node Slurm name
    S->>T: tmux new-session "ssh -tt cpu-node-01"
    T->>N: SSH connect (local from <COPS_MGMT>)
    N-->>T: Shell prompt

    loop Every 500ms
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
