# Architecture

> [← Back to README](../README.md)

COPS — Cluster Operations Platform & Services uses a **three-layer
architecture**: `kslpower` is the Frontend / Access Layer, `hpcmgmt1` is the
Application / Operations / Collection Layer, and the BMCs, compute nodes, and
Slurm heads are the Managed Infrastructure Layer.  The frontend reads only a
local merged snapshot, and all infrastructure commands run locally on
hpcmgmt1 or via SSH to Slurm head nodes.  `kslpower` adds **no collection
hop** — it only terminates browser traffic.

```text
Presentation / Access          kslpower
        |
Application / Operations       hpcmgmt1 (COPS Shiny, actions, consoles)
        |
Collection                     ipmitool / pdsh / SSH collectors
        |
Normalization / Cache          /etc/ksl-hpc-ops/collection/ + merge
        |
Managed Infrastructure         BMCs, compute nodes, Slurm heads
```

## Topology

```mermaid
graph TD
    Browser["Browser (operator)"]
    Front["kslpower — Frontend / Access Layer<br/>nginx :3838 → 127.0.0.1:3837"]
    AppHost["hpcmgmt1 — Application / Operations Layer<br/>COPS Shiny 127.0.0.1:3838 (loopback ONLY)<br/>RHEL 8.10, R 4.3.3"]
    BMC["BMC / IPMI<br/>lanplus per-node"]
    HeadNode["Slurm Head Nodes<br/>markov01 / hpc11 / hpcmaster1<br/>sinfo / scontrol / squeue"]
    Compute["Compute Nodes<br/>pdsh telemetry + nvidia-smi"]

    Browser -->|HTTP :3838| Front
    Front -->|reverse SSH tunnel, initiated by hpcmgmt1| AppHost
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
    kslpower                    hpcmgmt1
       |                           |
Browser :3838 -- SSH tunnel --> localhost:3838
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
| **Frontend / Access** | kslpower (Ubuntu) | Browser-facing TCP `:3838` (nginx), SSH reverse-tunnel termination on `127.0.0.1:3837`. Runs NO collectors, NO infrastructure commands, is NOT a compute jump host. |
| **Application / Operations / Collection** | hpcmgmt1 (RHEL 8.10) | Runs the Shiny frontend on `127.0.0.1:3838` ONLY, orchestrates collection, reads/writes the local merged snapshot. Direct access to BMC subnets for local `ipmitool`, local `pdsh` to compute nodes, SSH to Slurm head nodes, tmux/SOL consoles, audit log. |
| **Slurm head nodes** | markov01, hpc11, hpcmaster1 | Receive SSH commands from hpcmgmt1. Run `sinfo`, `scontrol`, `squeue` for scheduler data. |
| **BMC / compute** | Per-node BMCs and OS instances | IPMI RMCP+ for power/SDR/FRU/SEL (via local `ipmitool` on hpcmgmt1); pdsh/SSH for OS telemetry, hardware inventory, and `nvidia-smi`. |

The Slurm head node for each cluster is configuration-driven:
MARKOV → markov01, MARKOV03 → hpc11, PIONEER → hpcmaster1.

## Deployment and remote access

The Shiny application runs as a `systemd` service (`ksl-hpc-ops-shiny`) on
`hpcmgmt1`, bound to `127.0.0.1:3838` **only**.  There is no direct browser
exposure of hpcmgmt1: no `0.0.0.0` binding, no hpcmgmt1 nginx vhost (the old
proxy conf is disabled), no routable listener.

Remote access is exclusively through `kslpower`:

1. `ksl-hpc-ops-tunnel.service` on **hpcmgmt1** initiates a reverse SSH
   tunnel to kslpower: `-R 127.0.0.1:3837:127.0.0.1:3838`
   (`BatchMode`, `ExitOnForwardFailure`, `ServerAliveInterval=30`,
   `Restart=always`).
2. `nginx` on **kslpower** listens on `:3838` and proxies to
   `127.0.0.1:3837` with WebSocket `Upgrade` headers.
3. Operators browse:

```text
http://kslpower.utech.case.edu:3838/
```

The end-to-end path contains no `hpcmgmt1` URL — the only link is the SSH
tunnel, initiated by hpcmgmt1.  SSH trust direction is `hpcmgmt1 → kslpower`
only; COPS-specific passwordless access from kslpower to hpcmgmt1 was removed.
The tunnel key's authorized_keys entry on kslpower carries
`no-agent-forwarding,no-X11-forwarding`.

The collection refresh loop (`ksl-hpc-ops-refresh.service`) also runs under
`systemd`, collecting Slurm every ~20 s and IPMI+SSH+Slurm every ~15 min.

**Verification:**

```bash
# hpcmgmt1
systemctl status ksl-hpc-ops-shiny ksl-hpc-ops-refresh ksl-hpc-ops-tunnel
ss -lntp | grep ':3838'            # must show 127.0.0.1:3838 only
curl -I http://127.0.0.1:3838/     # 200

# kslpower
ss -lntp | grep -E ':3838|:3837'   # nginx :3838, sshd 127.0.0.1:3837
curl -I http://127.0.0.1:3838/     # 200

# anywhere
curl -I http://kslpower.utech.case.edu:3838/   # 200
```

## Data source separation

COPS has **three independent collectors**, each with its own storage, state
file, and staleness window. A failure in one collector never stops the others,
and previously collected data is never overwritten by a failed run.

| Collector | Path | Stores to | State file |
|---|---|---|---|
| **IPMI** | hpcmgmt1 → local `ipmitool -I lanplus <BMC>` | `collection/ipmi/<hostname>.json` | `collection/state/ipmi.json` |
| **SSH** | hpcmgmt1 → local `pdsh`/`ssh <target>` | `collection/ssh/<hostname>.json` | `collection/state/ssh.json` |
| **Slurm** | hpcmgmt1 → SSH → head node → `sinfo`/`scontrol`/`squeue` | `collection/slurm/<cluster>/slurm.json` | `collection/state/slurm.json` |

After any combination of collectors finishes, the merge engine
(`ksl_merge_collection()`) combines per-source node files into:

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

1. `bin/ksl-refresh` runs in the background, collecting and merging on a
   configurable cadence (fast Slurm cycle ~20 s, full IPMI/SSH cycle ~15 min).
2. The merged snapshot is written atomically to
   `collection/merged/all.json`.
3. Shiny polls the file's mtime/size; only when it changes does it re-parse
   and re-render. A content hash prevents redundant re-renders when the file
   is rewritten with identical data.

## Key invariants

- hpcmgmt1 has direct access to BMC subnets and runs `ipmitool` locally.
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

## Infographic

![Architecture Overview](infographics/architecture-overview.svg)

![Feature Overview](infographics/feature-overview.svg)

## SSH terminal connection sequence

```mermaid
sequenceDiagram
    participant U as User (Admin)
    participant S as Shiny Server
    participant T as tmux (ksl-ssh-{node})
    participant N as Compute Node

    U->>S: Click "Open SSH Terminal"
    S->>S: ksl_guard(admin)
    S->>S: Resolve node Slurm name
    S->>T: tmux new-session "ssh -tt compt349"
    T->>N: SSH connect (local from hpcmgmt1)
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
