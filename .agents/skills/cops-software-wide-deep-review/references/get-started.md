# First-run setup / get-started contract

Reference for `R/setup_state.R`, `R/setup_wizard.R`, `bin/cops-setup`,
`bin/cops-first-install`, `bin/cops-setup-tls`,
`packaging/iso/cops-first-boot.*`. Governs the `SETUP VERIFIED`
release-evidence stage. The installer side is under active change —
re-read the files before quoting specifics.

## Setup state schema

File resolution (`cops_setup_state_file()`): `COPS_SETUP_STATE_FILE` →
`site.yml:setup_state_file` → `/var/lib/cops-ops-state/setup.json`.

Two schema generations exist in the tree — know which one you read:

- **Reader schema (R/setup_state.R, current):**
  `{ "complete": false, "setup_token_sha256": "<sha256 hex>" }` written
  `0600`, atomic (tempfile + `chmod` + rename) by `cops_setup_write()`.
  Missing file → `.missing` sentinel → treated complete (an installed
  deployment never re-triggers the wizard); explicit `"complete":
  false` → wizard required; unreadable → `.error` sentinel → wizard
  path. `.`-sentinels are stripped on write so a persisted `.missing`
  can never permanently suppress setup.
- **Installer schema (bin/cops-first-install, v1 lifecycle):**
  `{version:1, state:"UNCONFIGURED", setup_token_sha256,
  token_issued_at, token_expires_at (+24 h), token_attempts:0,
  steps:{}, completed_at, completed_by}` — written atomically
  `0600` via a python3 tempfile+chmod+rename helper. Absent `complete`,
  the current R reader treats it as setup-required — compatible, but
  the `state`/lifecycle fields (`UNCONFIGURED → READY`,
  expiry, attempts, per-step records) are an in-flight contract the R
  side is expected to read identically; verify the reader before
  asserting lifecycle behavior.
- **`SETUP_REQUIRED`** (`/var/lib/cops-ops-state/SETUP_REQUIRED`) is a
  *derived* fast-path marker: present while `setup.json` state is not
  `READY`, removed by the activation path (`bin/cops-setup-activate`
  contract). The marker gates `cops-first-boot.service` /
  `cops-setup-tls.service` and every COPS service's activation check;
  `setup.json` is the authoritative state.

## Token lifecycle (one-time, hash-only storage)

1. **Mint** — `bin/cops-first-install` generates
   `cst-$(openssl rand -hex 16)` and stores only
   `setup_token_sha256`. Emission channels are **two only**:
   `/dev/console` (transient write — never journald, never a file) and
   stdout when the install runs on an interactive tty; under
   `cops-first-boot.sh` only `/dev/console` receives it, and
   `cst-*` is sed-redacted out of `first-boot.log`.
   `cops_setup_reopen()` (root-only `bin/cops-setup reopen`) mints a
   fresh `cst-<bin2hex(rand_bytes(16))>` the same way and audits
   `setup_reopen`. The installer schema additionally stamps
   `token_issued_at`/`token_expires_at` (24 h) and a `token_attempts`
   counter.
2. **Present** — wizard step 0 submits the token;
   `cops_setup_token_valid()` always hashes the candidate and compares
   lowercase hex — never stored, never logged.
3. **Burn** — `cops_setup_complete()` sets `complete`,
   `completed_at`, `completed_by` and **deletes**
   `setup_token_sha256` — the token can never be reused. Audit:
   `setup_complete`.
4. **Reopen** — root-only `bin/cops-setup reopen` (does not re-run the
   installer, does not touch trust material — it only re-enables the
   wizard surface and mints a new token).

## Forged-event guards

- The unlock flag is a **server-side `reactiveVal`** — a forged
  `setup_*` input event cannot unlock without
  `cops_setup_token_valid()` returning TRUE.
- The shared BMC-credentials component is gated by
  `authorized = function() isTRUE(unlocked()) && cops_setup_required()`
  — setup authority expires the moment setup completes.
- Administrator bootstrap never writes the auth DB from the UI: it goes
  through the API job `auth-setup-bootstrap`, **credentialed by the
  setup token itself**, and runs async
  (`cops_api_async_start` + 500 ms poll + `cops_send_action_state`
  busy/done/failed) so the Shiny loop never blocks.
- Every wizard write audits (`setup_site_write`,
  `setup_inventory_import`, `setup_snmp_cred`, `setup_cluster_save`,
  `setup_complete`, `setup_reopen`).
- The temporary admin password is shown once; forced change at first
  sign-in; never logged.
- The per-install `cops-setup` console credential is staged as a
  transient `0600` `.setup-console-credentials` file, printed once to
  `/dev/console` at first boot, then deleted — never persisted in the
  image, journal, or `/etc/issue`.

## Wizard contract (adaptive, honest)

Nine fixed sections (`COPS_SETUP_SECTIONS`): Site identity →
Management hostname/IP → Administrator bootstrap → Rack inventory
import → SNMP credentials → BMC credential profiles → Cluster/Slurm
definitions → Email/notifications → Final validation.

- Each section writes through the **same services/files the admin UI
  uses** — `cops_setup_site_write()` merges keys into `site.yml`
  preserving unknown keys; inventory import flows through
  `cops_inventory_import` + `cops_inventory_mutate` with QUARANTINE rows
  preserved in a `<racks>.quarantined.csv` sidecar (never guessed,
  never silently dropped); SNMP secrets land in the root-only `0600`
  atomic credential store; the BMC panel **is** the Config >
  Infrastructure > BMC Credentials component.
- **Empty sections skip honestly** (`skipped = TRUE`) — the wizard
  never fabricates configuration.
- Step 3 does not advance on create: the operator must see the one-time
  temporary password before continuing.
- Rendered **instead of** the login page only while
  `cops_setup_required()`; the wizard never sees a user session and
  never exposes stored secrets.

## Activation helper boundary

- `bin/cops-first-install --skip-services` materializes directories,
  service account, CA trust (incl. the `setup-tls` leaf), databases,
  and `setup.json` — secrets are generated/imported **after** OS
  install, never at ISO build. Phases are resumable via
  `$STATE_DIR/phases/` markers.
- `cops-first-boot.service` + `cops-setup-tls.service` are the **only**
  app-facing units the installer enables (both
  `ConditionPathExists=SETUP_REQUIRED`). The wizard listener binds
  **127.0.0.1:3838** only — `bin/cops-setup-tls` (stdlib socket+ssl,
  cert `/etc/cops-hpc-ops/setup-tls/server.{crt,key}`) terminates
  `https://<mgmt-ip>:443` and proxies to it. The setup-mode Shiny
  process runs as root — a documented known-limitation
  (`docs/privilege-separation.md`) retired when the setup role
  deactivates; TLS + the one-time token are the boundary.
- Normal COPS units activate only through the activation path
  (wizard-driven completion → `setup.json` `READY` → `SETUP_REQUIRED`
  removed; installer contract names `bin/cops-setup-activate` for the
  transition — verify it exists before citing it).
- `bin/cops-setup` (`status|reopen`) is the root-only maintenance
  boundary — no other path may reopen setup.
