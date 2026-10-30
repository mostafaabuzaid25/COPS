# Get Started — first-run setup and post-setup onboarding

COPS separates *installing software* from *activating a deployment*.  The
ISO/first-boot installer (`bin/cops-first-install`) installs packages,
seeds the ops-state directory, and prints a one-time **setup token**.
Everything after that is decided by one durable, versioned state file —
not by whether services happen to be running.

## The setup state file

Authoritative state lives at:

```
/var/lib/cops-ops-state/setup.json      # override: site.yml setup_state_file
                                        #           or COPS_SETUP_STATE_FILE
```

Schema (version 1):

```json
{
  "version": 1,
  "state": "UNCONFIGURED",
  "setup_token_sha256": "hex",
  "token_issued_at": "iso8601z",
  "token_expires_at": "iso8601z",
  "token_attempts": 0,
  "token_locked": false,
  "steps": { "<step>": {"done": true, "saved_at": "...", "...": "prefill"} },
  "completed_at": "iso8601z",
  "completed_by": "operator-or-helper"
}
```

### Lifecycle states

| state               | meaning |
|---------------------|---------|
| `UNCONFIGURED`      | state file exists; nothing configured yet |
| `CONFIGURING`       | operator unlocked the wizard and is working through it |
| `VALIDATING`        | review step — persisted values are presented for verification |
| `ACTIVATING`        | `bin/cops-setup-activate` is running |
| `READY`             | activation succeeded; setup is permanently closed |
| `RECOVERY_REQUIRED` | activation failed; the reason is recorded in `recovery_reason` and the wizard offers a retry |

Rules that never change:

* A **missing** state file means an *installed deployment* — the app never
  shows the wizard for a missing file.
* `cops_setup_required()` is true exactly when the file exists **and**
  `state != READY`.
* Legacy `{"complete": false, "setup_token_sha256": ...}` files migrate to
  `UNCONFIGURED` on first read (and `complete:true` to `READY`); the
  `complete` key is kept as a read mirror for older tooling.
* `SETUP_REQUIRED` (`/var/lib/cops-ops-state/SETUP_REQUIRED`) is a
  **derived** marker — it is synced by `cops_setup_sync_flag()` on every
  state write, present while state != `READY`, removed at `READY`.  It is
  the systemd `ConditionPathExists` gate; never edit it by hand.

## The setup token

* Printed once by the installer (or `cops-setup reopen`); only its
  SHA-256 is stored.
* Single-use — a successful `READY` write burns the stored hash.
* Expires +24h after issue (`setup_token_ttl_sec` in site.yml or
  `COPS_SETUP_TOKEN_TTL_SEC` override for tests).
* Wrong submits increment `token_attempts` durably; at 10 invalid
  attempts the token locks (`token_locked`), the state stays
  `UNCONFIGURED`, and the operator sees "run cops-setup reopen".
* First valid submit unlocks **that session only** and mints a
  server-side nonce — every mutating wizard call must echo it, so forged
  events and other tabs/sessions never reach the savers.

## The wizard (10 steps)

Rendered instead of the login page while setup is required.  Every step
persists non-secret progress into `steps{}`, so refresh/back/resume
replays the same values; secrets are write-only and never land in the
state file or the review summary.

1. **Welcome & preflight** — site name/description + real checks (state
   file, site.yml location, writable dirs, version, backend token).
2. **Deployment role** — `standalone` works; split roles are displayed
   disabled with their honest blocker (never selectable-yet-broken).
3. **Network & access** — `mgmt` hostname, `mgmt_ip`, `fnd` — the same
   site.yml keys the runtime consumes.
4. **Admin & auth** — one bootstrap administrator via
   `auth-setup-bootstrap` (API path, credentialed by the setup token);
   issues a temporary password shown once, forced change at sign-in.
   CAS/local providers and fallback are untouched.
5. **Storage & recovery** — verifies access and free space for the real
   data paths plus the chosen backup destination; nothing is fabricated.
6. **AI provider** — optional; writes through the existing
   `cops_ai_save_config()` path only.
7. **High availability** — informational; prerequisite checks are
   measured and unmet items keep HA unavailable.
8. **Integrations** — all optional, all through the existing savers:
   rack-inventory import preview/apply, SNMP (v2c + full v3 fields),
   the shared BMC credential component, Slurm cluster, alert email.
9. **Review & apply** — reads the real persisted stores, masks secrets,
   lists the intended activation actions.
10. **Ready & next steps** — **Complete setup** runs
    `bin/cops-setup-activate --role standalone` in the background; only
    exit 0 marks `READY`.  Any failure lands `RECOVERY_REQUIRED` with the
    helper output shown to the operator.

## Activation

`bin/cops-setup-activate` is a root-side, idempotent, phase-marked helper.
It installs/enables/starts the standalone unit set, verifies `is-active`,
locks the `cops-setup` bootstrap account, writes `state=READY` and drops
`SETUP_REQUIRED`.  Non-zero exit (or a missing helper) leaves the
deployment in `RECOVERY_REQUIRED`; fix the cause and press *Retry
activation* — activation is safe to re-run.

`COPS_DEV_INSTANCE=1` redirects every absolute path the helper touches
through `COPS_INSTALL_ROOT=<sandbox>` so fixtures never mutate real
systemd/passwd state.

## Maintenance

```
bin/cops-setup status    # lifecycle state, token expiry/attempts/lock,
                         # per-step progress, marker state
bin/cops-setup reopen    # mint a fresh token (+24h), reset attempts,
                         # state -> UNCONFIGURED (root only)
```

`reopen` is the escape hatch for expired/locked/burned tokens — it never
re-runs the installer and never touches trust material.

## After READY: the Get Started checklist

Once the deployment is `READY`, signed-in operators with `config:admin`
see a persistent, non-blocking **Get Started** card on the landing view.
It is resumable (dismissal is the only persisted preference —
`get-started.json` beside `setup.json`), and every item's done-state is
computed live from real configuration, so the card can never claim a
false "done":

* review fleet health (first collection snapshot exists)
* configure authentication (an auth provider is chosen)
* enroll the Target Agent (registry has agents)
* review unplaced assets / commission (no inventory row lacks rack/RU)
* add infrastructure monitoring (an SNMP credential exists)
* configure notifications (a real recipient is configured)
* configure the AI provider (optional — enabled providers only)
* configure deployment backups (a verified backup report exists)
* review HA prerequisites (same measured checks as the wizard)

Items link directly to the workspace where the work happens.  The card
disappears forever on *Dismiss*; `get-started.json` records who/when.
