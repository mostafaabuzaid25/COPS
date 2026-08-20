# Architecture

> [← Back to README](../README.md)

COPS — Cluster Operations Platform & Services uses a **three-tier
architecture** in which the Shiny application host never touches cluster
private networks directly. All infrastructure commands are proxied through
dedicated management hosts, and the frontend reads only a local merged
snapshot.

## Topology

```mermaid
graph TD
    Browser["Browser (operator)"]
    AppHost["COPS App Host<br/>Shiny + collection orchestration<br/>Ubuntu 24.04, R 4.3.3"]
    OOB["OOB Management Host<br/>ipmitool / ssh fan-out<br/>RHEL 8/9"]
    BMC["BMC / IPMI<br/>lanplus per-node"]
    LoginNode["Slurm Login Node<br/>sinfo / scontrol / squeue"]
    Compute["Compute Nodes<br/>SSH telemetry + nvidia-smi"]

    Browser -->|HTTP| AppHost
    AppHost -->|R ssh package| OOB
    OOB -->|ipmitool -I lanplus| BMC
    OOB -->|ssh| Compute
    AppHost -->|R ssh package| LoginNode
    LoginNode -->|scontrol / sinfo / squeue| Compute
```

## Three-tier data path

| Tier | Host | Role |
|---|---|---|
| **App host** | COPS server (Ubuntu 24.04) | Runs the Shiny frontend, orchestrates collection, reads/writes the local merged snapshot. Has a public NIC only — cannot reach BMC subnets or cluster private networks directly. |
| **OOB management host** | Management node (RHEL 8/9) | Receives IPMI and SSH commands from the app host via the R `ssh` package. Fans out `ipmitool -I lanplus` to BMCs and `ssh` to compute nodes using `xargs -P` parallelism. |
| **BMC / compute** | Per-node BMCs and OS instances | IPMI RMCP+ for power/SDR/FRU/SEL; SSH for OS telemetry, hardware inventory, and `nvidia-smi`. |

A second path connects the app host directly to **Slurm login nodes** for
scheduler data (`sinfo`, `scontrol show nodes`, `squeue`). This path is
independent of the OOB host.

## Data source separation

COPS has **three independent collectors**, each with its own storage, state
file, and staleness window. A failure in one collector never stops the others,
and previously collected data is never overwritten by a failed run.

| Collector | Path | Stores to | State file |
|---|---|---|---|
| **IPMI** | App host → OOB host → `ipmitool -I lanplus <BMC>` | `collection/ipmi/<hostname>.json` | `collection/state/ipmi.json` |
| **SSH** | App host → OOB host → `ssh <target>` | `collection/ssh/<hostname>.json` | `collection/state/ssh.json` |
| **Slurm** | App host → login node → `sinfo`/`scontrol`/`squeue` | `collection/slurm/<cluster>/slurm.json` | `collection/state/slurm.json` |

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

- The app host cannot reach BMC subnets or cluster private nets directly.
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
    participant H as Head Node
    participant N as Compute Node

    U->>S: Click "Open SSH Terminal"
    S->>S: ksl_guard(admin)
    S->>S: Resolve cluster + head node
    S->>S: Read ssh_username from config
    S->>T: tmux new-session "ssh -tt -J user@head user@node"
    T->>H: SSH connect (ProxyJump)
    H->>N: SSH connect (via jump)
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
