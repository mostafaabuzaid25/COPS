# Privilege Separation — `cops-ui`

Status: **BLOCKED for publication** — the design below is decided and the
code paths are mapped, but the switch requires system changes that need
explicit operator approval (new user, file ownership, a fleet SSH key
rollout). This document is the approved-steps checklist; nothing here has
been applied to the live host.

## Goal

`cops-hpc-ops-shiny` runs as an unprivileged `cops-ui` account. The Shiny
process holds no CA signing keys, no BMC secrets, no root SSH keys, and no
`systemctl` rights. Privileged work flows through two narrower brokers:

- **`cops-api`** (already a separate service) — registry writes, cert
  signing (agent CA + management CA private keys), enrollment, audit.
  Shiny reaches it over `http://127.0.0.1:8000` with `X-COPS-Token` +
  `X-COPS-Session` / `X-COPS-Actor-Assertion` (see `docs/security.md`,
  actor binding). The management token authenticates the service only —
  user identity rides the validated session/assertion channel.
- **the local OS** — for the interactive console only: `ssh`, `tmux`,
  `Xvfb`, `x11vnc` spawned per operator request.

## What the Shiny process does today that needs root (or a new path)

| Dependency | Current | cops-ui plan |
|---|---|---|
| `/etc/cops-hpc-ops/api.token` | `0600 root` | group `cops`, `0640 root:cops`, `cops-ui` in group |
| Auth/session DB `COPS_AUTH_DB` | root-owned | `root:cops 0660` (or move under `/var/lib/cops/`) |
| Audit + session logs `/var/log/cops/` | root | `root:cops` group-write, or `cops-ui`-owned subdir |
| `config/racks.csv` + live `/etc/cops-hpc-ops/racks.csv` (edit-RU writes) | root | group `cops` writable |
| Registry `/var/lib/cops/*.sqlite` | root | stays `cops-api`-owned — Shiny must stop opening it directly (see below) |
| Agent/mgmt CA **private keys** | root | never on cops-ui — signing stays in `cops-api` |
| BMC creds `/etc/cops-hpc/bmc_creds.json` | root | power actions run `ipmitool` locally from Shiny-spawned jobs → group `cops`, `0640` |
| Console SSH keys (`ssh`, `tmux`, `Xvfb`, `x11vnc` from the Shiny process) | root's keys | **blocker**: needs a `cops-ui` keypair authorized on every node OR console moved behind a small root helper |
| Job/worker spawns (`cops_start_background`, update manual worker) | root ssh | manual SSH update worker is an operator recovery action — route through `cops-api`/refresh, not Shiny |

## Exact remaining root dependencies (must be resolved before unblock)

1. **Console SSH fleet access.** `R/zz_console.R` + `R/services/console_service.R`
   spawn `ssh`/`tmux`/`Xvfb`/`x11vnc` from the Shiny process using root's
   keyring. Two options, pick one at approval time:
   - deploy a dedicated `cops-ui` public key to all nodes' `authorized_keys`
     (fleet change — needs approval), or
   - add a tiny root-owned console broker (`cops-console-attach` already
     exists as a bin script) that Shiny invokes via sudoers for the fixed
     command set only.
2. **Direct registry opens in Shiny.** Any code path in the Shiny process
   that opens `agent-registry.sqlite` / jobs DB for *writes* must route to
   `cops-api` instead — audit `R/` for `cops_registry_exec`/`dbConnect`
   callers reachable from `app_server.R`. Read-mostly paths can share the
   DB read-only via group membership; writes must not.
3. **BMC credential file.** `ipmitool` is still invoked locally by
   Shiny-spawned background jobs (`R/services/bmc_service.R`). Either
   group-read `bmc_creds.json` (simplest) or move power actions behind
   `cops-api` like agent ops.
4. **Ownership pass.** `chgrp -R cops /var/lib/cops /var/log/cops
   /etc/cops-hpc-ops` + mode review — an `/etc` change requiring approval.

## Prepared changes (repo-side, safe to review now)

- `deploy/systemd/cops-hpc-ops-shiny.service` gains `User=`/`Group=` and a
  `SupplementaryGroups=cops` line — left **commented** until the four
  dependencies above are closed; uncommenting without them breaks login,
  console, and inventory edits.
- Actor binding (`X-COPS-Session` / `X-COPS-Actor-Assertion`) is already in
  place, so a non-root Shiny keeps full per-user authorization — the API
  never trusts a service token to pick a username.

## Approval checklist (then flip the switch)

- [ ] `useradd --system --no-create-home --shell /sbin/nologin cops-ui`
- [ ] `groupadd cops` + `usermod -aG cops cops-ui` (+ `cops-api` user if split)
- [ ] `chgrp`/`chmod` pass per the table above
- [ ] console path chosen + deployed (fleet key OR sudoers broker)
- [ ] `User=cops-ui` uncommented in the unit, `systemctl daemon-reload`
- [ ] restart + full live smoke (`bin/cops-ui-verify --live`)
