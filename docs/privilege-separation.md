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
| Authorization DB `COPS_AUTH_DB` (`auth.sqlite`) | root-owned | stays `cops-api`-owned; `cops-ui` gets **read-only** (`root:cops 0640`). All writes (user allow/ban/remove, capability grants, invitations, session revocation) now flow through `cops-api` payload commands (`auth-admin`) — implemented. |
| Runtime auth DB `COPS_AUTH_RUNTIME_DB` (`runtime.sqlite`) | — | **new split** (implemented): sessions + login rate-limit counters live here, owned by `cops-ui`. This is the only auth file the UI writes. Residual risk: the UI is the session issuer, so a compromised UI can mint sessions — this is inherent to session-based auth and is why authorization is re-checked per command at `cops-api`. |
| Audit + session logs `/var/log/cops/` | root | `root:cops` group-write, or `cops-ui`-owned subdir |
| `config/racks.csv` + live `/etc/cops-hpc-ops/racks.csv` (edit-RU writes) | root | group `cops` writable — inventory editing stays a narrowly-scoped UI write (explicit exception) |
| Registry `/var/lib/cops/*.sqlite` | root | stays `cops-api`-owned — Shiny must not open it for writes. Asset lifecycle (`asset-retire`, `asset-recommission`) now flows through `cops-api` payload commands (implemented) |
| Agent/mgmt CA **private keys** | root | never on cops-ui — signing stays in `cops-api` |
| BMC creds `/etc/cops-hpc/bmc_creds.json` | root | read ONLY by the OOB control plane (`R/services/oob_service.R`) while dispatching an explicit operator OOB FreeIPMI action; the secret is written into a per-execution `0600` `freeipmi.conf` (inside a `0700` temp dir, deleted after exec), never argv. Telemetry never touches it |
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
2. ~~Direct registry opens in Shiny~~ — **done repo-side**: authorization-DB
   admin (`auth-admin`), password-change completion
   (`auth-password-change`), temporary-password requests
   (`auth-temporary-password`), and asset lifecycle (`asset-retire`,
   `asset-recommission`) all dispatch through `cops-api` as payload
   commands with per-command capabilities (`auth.admin`,
   `identity.manage`, payload-credentialed). Remaining audit: any other
   `dbConnect`/write caller reachable from `app_server.R` must route to
   `cops-api`; reads may share the DB read-only via group membership.
3. ~~BMC credential file~~ — **done repo-side, then retired**: in-band
   BMC transports are removed entirely; FreeIPMI runs only on the
   management host. No telemetry/collection path reads a creds file —
   the OOB store is read only inside `cops_oob_exec` dispatch;
   `cops-ui` never reads it.
4. **Ownership pass.** `chgrp -R cops /var/lib/cops /var/log/cops
   /etc/cops-hpc-ops` + mode review — an `/etc` change requiring approval.

## Prepared changes (repo-side, safe to review now)

- `deploy/systemd/cops-hpc-ops-shiny.service` gains `User=`/`Group=` and a
  `SupplementaryGroups=cops` line — left **commented** until the remaining
  dependencies above are closed; uncommenting without them breaks login,
  console, and inventory edits.
- **Authoritative backend authorization (implemented):** every management
  command in `bin/cops-api` declares a required capability; the API
  resolves the actor's capabilities server-side and denies + audits before
  dispatch. The management token authenticates the channel only.
- **Actor channels (implemented):** `X-COPS-Session` (validated against the
  runtime session DB), `X-COPS-Actor-Assertion` (HMAC-signed, bound to
  method/path/body hash, session-bound for humans, jti replay-protected),
  and `X-COPS-Actor: service:<name>` + `X-COPS-Service-Key` for configured
  service principals only — service identities cannot be invented.
- **Credential separation (implemented):** repo keys unlock only the
  package index; enrollment uses hashed, TTL-bounded, atomically-consumed
  enrollment tokens generated with a CSPRNG.
- **Privilege-separated writes (implemented):** auth-DB admin, password
  change, temporary-password, and asset lifecycle ops are `cops-api`
  payload commands — the UI calls `cops_api_auth_admin()` /
  `cops_api_asset_*()` helpers and never writes `auth.sqlite` or the
  registry itself.

## Approval checklist (then flip the switch)

- [ ] `useradd --system --no-create-home --shell /sbin/nologin cops-ui`
- [ ] `groupadd cops` + `usermod -aG cops cops-ui` (+ `cops-api` user if split)
- [ ] `chgrp`/`chmod` pass per the table above
- [ ] console path chosen + deployed (fleet key OR sudoers broker)
- [ ] `User=cops-ui` uncommented in the unit, `systemctl daemon-reload`
- [ ] restart + full live smoke (`bin/cops-ui-verify --live`)
