# Security

> [← Back to README](../README.md)

## SSH topology

All infrastructure communication uses **passwordless SSH keys**. No passwords
are passed on the command line or stored in source code.

```
<COPS_MGMT> (app + collection + IPMI host)
  ├── local ipmitool -I lanplus → BMCs
  ├── local pdsh / ssh → compute nodes
  └── ssh key → Slurm head nodes (configured head nodes)
        └── sinfo / scontrol / squeue
```

### Key properties

- **Pre-shared keys only** — `~/.ssh/id_ed25519` (or `id_rsa` / `id_ecdsa`)
  on <COPS_MGMT>, deployed via `ssh-copy-id`
- **`StrictHostKeyChecking` is never disabled** — host keys are accepted
  with `accept-new` on first connection, then pinned
- **BatchMode=yes** for all collection SSH — no interactive prompts
- The R `ssh` package manages sessions to Slurm head nodes
- Local commands (ipmitool, pdsh, tmux, cache writes) use `system2()` — no
  SSH to self
- `sshpass` (for initial key copy only) uses `-e` (env var), never `-p`
  (command line)

### Direct BMC access

<COPS_MGMT> has direct access to BMC subnets. IPMI commands run locally:

- IPMI commands: <COPS_MGMT> → local `ipmitool -I lanplus -H <BMC>`
- SSH telemetry: <COPS_MGMT> → local `pdsh`/`ssh <compute_node>`
- SOL console: <COPS_MGMT> → local `ipmitool sol activate`

## BMC credential protection

BMC credentials are the most sensitive secrets in the system. Multiple layers
of protection ensure they never leak:

### Storage

- Credentials live in a **root-only file** on <COPS_MGMT>
  (`<COPS_BMC_CREDS_FILE>`, mode `0600`), outside git
- The file is referenced by path from `clusters.json` — the password itself
  is never in the config

### Transport

- <COPS_MGMT> reads the credential file with Python (`json.load`)
- The password is exported as `IPMI_PASSWORD` environment variable
- `ipmitool` reads it with `-E` (environment)
- **Never `-P`** — that puts the secret in the process list (`ps` visible)

### What never contains credentials

| Location | Contains credentials? |
|---|---|
| R source code | No |
| Shiny UI / browser responses | No |
| Rack CSV | No |
| Git repository | No |
| Command-line arguments | No |
| Audit logs | No |
| Collection JSON records | No |
| Environment variables on <COPS_MGMT> | No (only transiently for `ipmitool -E`) |

## Authorization roles

COPS enforces **server-side authorization** on every mutation handler. UI
visibility is NOT authorization — direct Shiny input events are rejected
unless the session is authenticated and authorized.

| Role | Permissions |
|---|---|
| **viewer** | Read-only: racks, Slurm, jobs, hardware, node drawer (all tabs) |
| **operator** | All viewer permissions + refresh, drain/resume, SEL refresh |
| **admin** | All operator permissions + power control, SEL clear, config management, rack editing, inventory management |

### Enforcement

Every `observeEvent` that mutates state calls:

```r
cops_guard(authenticated, session_role, required_role, session)
```

If the guard fails, a notification is shown and the handler returns early.
The guard checks:

1. Session is authenticated (password verified with constant-time comparison)
2. Session role meets the required level (hierarchical: viewer < operator < admin)

### Role assignment

- `COPS_APP_PASSWORD` env var or `<COPS_AUTH_LEGACY_PASSWORD_FILE>` `role` field
- Default: `admin` (single-user deployment backward compatibility)
- Multi-user: set `COPS_APP_ROLE` or `auth.json` roles

## Authentication

- Password loaded from `COPS_APP_PASSWORD` env var or `<COPS_AUTH_LEGACY_PASSWORD_FILE>`
  (root-only, mode `0600`)
- **No hardcoded credentials** in source code
- Password comparison uses `digest::digest()` (SHA-256) for constant-time
  comparison to prevent timing attacks
- If no password is configured, the app runs in unauthenticated dev mode
  (viewer role) with a warning

## Audit logging

All state-changing operations are logged to
`<COPS_AUDIT_LOG>`:

```json
{
  "timestamp": "2025-01-15T12:00:00+0000",
  "session_id": "s123456789",
  "actor": "user",
  "action": "power",
  "target": "cpu-node-01",
  "cluster": "pioneer",
  "reason": "off",
  "result": "initiated"
}
```

| Action | Logged for |
|---|---|
| `login` | Success and failure |
| `logout` | Session end |
| `power` | IPMI power on/off/reset (initiated + result) |
| `slurm_maintain` | Drain/resume (initiated + result) |
| `sel_clear` | Single-node SEL clear |
| `sel_clear_all` | Data-center-wide SEL clear |

**Never logged:** passwords, tokens, credential values, SSH keys.

## Drain interlock for power control

IPMI power commands (`on`, `off`, `reset`) are only permitted when Slurm has
intentionally removed the node from scheduling. This is enforced in **three
places**:

1. **UI** — the Maintenance tab shows locked buttons when the node is not
   in a DRAIN state
2. **`cops_node_power_control_allowed()`** — checks Slurm state before
   rendering power buttons
3. **`cops_ipmi_power()`** — re-checks Slurm state from the cache before
   executing the `ipmitool` command

This defense-in-depth approach ensures that even if the UI is bypassed, the
backend function refuses to power-cycle a node with active Slurm scheduling.

## Node name validation

Node names are validated by **allowlist** and against **trusted inventory**
before any command execution:

| Validation | Function | Rules |
|---|---|---|
| Hostname | `cops_valid_hostname()` | RFC 1123: letters, digits, dots, hyphens; no leading dash; max 253 chars |
| Node name | `cops_valid_node()` / `cops_valid_node_name()` | Letters, digits, hyphens, underscores; no leading dash; max 63 chars |
| Drain reason | `cops_valid_drain_reason()` | No shell metacharacters (`;$\|&<>!\"'{}()[]`); no control chars; max 128 chars |
| Rack name | `cops_valid_rack_name()` | Letters, digits, hyphens, underscores; max 32 chars |
| Color | `cops_valid_color()` | `#RRGGBB` hex format only |
| IP address | `cops_valid_ip()` | Valid IPv4 (0–255 per octet) |
| Job ID | `cops_valid_jobid()` | Numeric with optional array suffix |

All commands are built as **argv vectors** (`system2()`), never as shell
strings (`sprintf()`). This makes shell injection impossible by construction.

## Console session isolation

- Each Shiny session gets an isolated tmux session for SOL and SSH terminals
- Sessions are keyed on the **node name** (not the Shiny token), making them
  detachable (Proxmox-style)
- No global shared tmux session — operators cannot see each other's consoles
- Opaque server-generated tokens prevent cross-user access
- Closing the browser does not kill the session; only an explicit "Stop"
  tears it down

## Related documentation

- [Installation](installation.md) — SSH key setup and systemd service
- [IPMI](ipmi.md) — BMC credential handling in detail
- [Node Viewer](node-viewer.md) — Power control UI and drain interlock
- [Configuration](configuration.md) — auth.json and environment variables

## Infographic

![Security Model](infographics/security-model.svg)

![Console Flow](infographics/console-flow.svg)

## Authorization check sequence

```mermaid
sequenceDiagram
    participant U as User
    participant S as Shiny Server
    participant G as cops_guard()
    participant A as Audit Log
    participant I as Infrastructure

    U->>S: Click action button (power/drain/config)
    S->>G: cops_guard(authenticated, session_role, required_role)
    alt Authorized
        G-->>S: Pass
        S->>I: Execute action (IPMI/Slurm/Config)
        I-->>S: Result
        S->>A: Log action, actor, target, result
        S-->>U: Success/failure output
    else Unauthorized
        G-->>S: Block
        S-->>U: "Access denied"
        Note over S,A: No infrastructure command executed<br/>No audit entry (no action occurred)
    end
```
