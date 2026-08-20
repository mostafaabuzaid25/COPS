# Development

> [← Back to README](../README.md)

## Repository layout

```
/opt/ksl-hpc-ops/          # Shiny frontend (source of truth)
├── app.R                  # Shiny entry point
├── R/                     # Backend logic
│   ├── api_client.R       # Backend interface, power control, SOL, SSH terminal
│   ├── auth.R             # Authentication, authorization, input validation, audit
│   ├── cache.R            # Local snapshot cache and background refresh
│   ├── collect.R          # Three independent collectors + merge engine
│   ├── node_ui.R          # Node drawer tabs (Overview, Slurm, Jobs, GPU, Sensors, etc.)
│   ├── rack_config.R      # Local rack layout loading and merge
│   ├── rack_ui.R          # Rack view rendering, colors, legends
│   ├── rack_pdf.R         # PDF export for rack layouts
│   └── ssh.R              # Managed SSH connections (R ssh package)
├── bin/                   # CLI scripts
│   ├── ksl-refresh        # Background refresh loop
│   ├── ksl-fetch-missing  # Fetch Missing Data orchestrator
│   ├── ksl-collect        # Collection dispatcher
│   ├── ksl-sel-live       # Live SEL collection across all nodes
│   └── ...
├── config/                # Template config (not used at runtime)
├── docs/                  # This documentation
└── tests/                 # R regression tests
    └── test-collection.R  # Collection architecture regression test
```

## R syntax check

Run before starting the app to catch parse errors:

```bash
cd /opt/ksl-hpc-ops
for f in R/*.R app.R; do Rscript -e "invisible(parse('$f'))"; done
```

## Test commands

### R regression test

```bash
cd /opt/ksl-hpc-ops
Rscript tests/test-collection.R
```

This verifies the collection architecture invariants: IPMI-first ordering,
power-gated SSH, independent sources, and merge correctness.

### Python tests (legacy collector)

The legacy collector compatibility package lives at `/opt/ksl-hpc-api` on
kslpower. Its tests use captured real output from the cluster:

```bash
cd /opt/ksl-hpc-api
python3 -m unittest discover -s tests -q
```

86 tests, all must stay green. They cover CPU/GPU/idle/mixed/drained/down
nodes, SSH timeout, host-key failure, authentication failure, partial pdsh
failure, broken NVIDIA driver, missing `nvidia-smi`, missing DCGM, disabled
sensors, stale telemetry, malformed rack rows, and command-injection
attempts.

> **Test on hpcmaster1's interpreter, not only kslpower's.** hpcmaster1 has
> Python 3.6.8, which is much older than kslpower's 3.12. Code that works
> on 3.12 may fail on 3.6 (see Python constraint below).

### Backend self-check

```bash
ssh hpcmaster1 /opt/ksl-hpc-api/bin/ksl-collect health --pretty
```

## Running the frontend

```bash
cd /opt/ksl-hpc-ops
KSL_RACKS=/opt/ksl-hpc-api/config/racks.example.csv \
  R -e 'shiny::runApp(".", host="0.0.0.0", port=3838)'
```

Then browse to `http://localhost:3838`.

> The example racks CSV is for development only. Its RU positions are
> invented. Never use it in production.

## Python 3.6 constraint on hpcmaster1

hpcmaster1 ships **Python 3.6.8**. This constrains the legacy collector code:

| Feature | Available? | Alternative |
|---|---|---|
| `dataclasses` | No | Plain classes or dicts |
| Walrus operator (`:=`) | No | Separate assignment |
| f-string `=` (e.g. `f"{x=}"`) | No | `f"x={x}"` |
| `subprocess.run(capture_output=True)` | No | `subprocess.Popen(...).communicate(timeout=)` |
| `subprocess.run(timeout=)` | Yes (3.5+) | — |

Always test collector changes on hpcmaster1's interpreter, not only on
kslpower's Python 3.12.

## Deployment to hpcmaster1

The legacy collector package is developed in `/opt/ksl-hpc-api` on kslpower
(source of truth) and deployed to hpcmaster1 with rsync:

```bash
cd /opt/ksl-hpc-api
rsync -a --dry-run --itemize-changes --exclude '.git' --exclude '__pycache__' \
  ./ hpcmaster1:/opt/ksl-hpc-api/
```

**Review the output, get explicit user approval, then drop `--dry-run`:**

```bash
rsync -a --exclude '.git' --exclude '__pycache__' \
  ./ hpcmaster1:/opt/ksl-hpc-api/
```

> **hpcmaster1 write policy:** read-only commands are fine; any file write,
> install, or config change requires explicit user approval first.

## AGENTS.md conventions

`AGENTS.md` is the working-notes file for this project. Read it before
changing collectors or adding UI. Key conventions:

### Hosts and permissions

| Host | Role | Write policy |
|---|---|---|
| `kslpower` | Shiny frontend + collection orchestration | Full access |
| `hpcmaster1` | Legacy Python API host | Read-only; writes need approval |
| `hpcmgmt1` | OOB execution host | Receives commands from kslpower |

### Collection rules

- IPMI first, then SSH for `power=on` only, then independent Slurm, then merge
- `power=off` → `ssh=not_attempted_powered_off`; unknown → `not_attempted_power_unknown`
- IPMI, SSH, and Slurm are independent — a failure in one must not stop the others
- Previously collected data must never be overwritten
- Credentials from pre-shared SSH keys only; no passwords on command line
- BMC credentials via `IPMI_PASSWORD` env + `-E`, never `-P`

### Invariants to preserve

- Authentication enforced server-side on every mutation handler
- Authorization roles: viewer (read-only), operator (drain/resume), admin (power/SEL/config)
- No hardcoded credentials in source
- Drain reasons validated — shell metacharacters rejected
- Audit logging for all state-changing operations
- Console sessions isolated per Shiny session
- Missing telemetry is `null` + status, never `0`
- Every metric carries `value`/`status`/`source`/`collected_at`
- Stale data relabelled `STALE` with age (value retained)
- One node's failure must not break a rack or the snapshot
- Color is never the only signal; always render text
- Node names validated by allowlist and against trusted inventory
- Unimplemented features say "NOT ENABLED" explicitly

### Traps already fixed

See the "Traps already fixed" section in `AGENTS.md` for 11 specific bugs
that were debugged and fixed. Do not reintroduce them. Key ones:

1. SSH banner on stdout+stderr — parse only `#K|` sentinel lines
2. `pdsh /bin/sh -s` with stdin hangs — probes are base64-encoded
3. `sinfo -N %R` is the partition, not the reason (`%E`)
4. `mixed-` = `MIXED+PLANNED`, not draining
5. `nvidia-smi` installed on CPU nodes — use Slurm `Gres` as authority
6. Every Dell node has ≥1 SEL entry — don't warn on count alone
7. `DOWN+DRAIN` exists — DOWN wins for display
8. Job names contain `,` and `|` — keep `%j` last in squeue format
9. `ksl_or_dash()` returns character — use `%s`, never `%d`
10. `ipmitool fru` returns many FRU devices — only ID 0 is the server
11. Node names exist in two forms (Slurm vs legacy) — always convert with helpers

## Related documentation

- [Architecture](architecture.md) — Three-tier topology
- [Installation](installation.md) — System setup
- [Configuration](configuration.md) — Config files and env vars
- [Collectors](collectors.md) — Collection internals
