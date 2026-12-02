# User Reputation & Credits

COPS tracks a per-user **reputation credit** — an internal operational
score that summarizes how a researcher's HPC usage relates to confirmed
resource-policy violations. It exists to guide coaching and support,
**not** to rank or publicly compare users.

## The score

Every verified user starts at **100 credits**. Credits only ever move
when an authorized reviewer acts on an incident record — never from raw
telemetry, threshold crossings, or a process name alone.

| Reputation category | Credit range |
|---|---|
| **Good Standing** | 90–100 |
| **Advisory** | 75–89 |
| **Needs Guidance** | 50–74 |
| **Administrative Review** | 0–49 |

Categories are private operational indicators visible only to authorized
staff and the account owner. They are not a public leaderboard, and group
membership never moves an individual's score.

## Incident lifecycle

![Incident lifecycle](infographics/reputation-lifecycle.svg)

Only **confirmed** incidents move credits. Raw detection events, dry-run
or suppressed findings, unverified signatures, and unattributed telemetry
can never deduct. A dismissal requires a reason; an appeal can be filed
by the affected user (`reputation:incident:appeal`) or any reviewer;
upholding returns the incident to a confirmed-equivalent standing while
overturning restores credits exactly once.

## How credits move

Deductions happen only when a reviewer **confirms** an incident, scored
by configurable rules (`reputation:` block in site.yml):

```
points = severity_base × impact_multiplier × repeat_multiplier
```

| Severity | Base | | Impact class | × | | Repeat (30-day window) | × |
|---|---|---|---|---|---|---|---|
| INFO | 0 | | policy_breach_only | 1.0 | | first | 1.0 |
| WARNING | 2 | | measured_degradation | 1.5 | | second | 1.25 |
| HIGH | 6 | | confirmed_disruption | 2.0 | | third_or_more | 1.5 |
| CRITICAL | 12 | | | | | | |

The product is capped at `max_points_per_incident` (default **25**).
A reviewed override is allowed but still capped.
The change is written atomically: an immutable `credit_ledger` row and the
updated balance commit together. Re-confirming the same incident is
impossible — a per-incident dedupe key and an atomic status transition
prevent double deductions and double counting.

Credits are **restored** when a confirmed incident is overturned: a
reversing ledger entry is added (the original deduction stays in history).
A full or custom **Reset Credit** restores the balance to an authorized
value between 0 and 100, requires a mandatory reason and a confirmation
dialog, and is itself an immutable ledger row.

Credits never block access, cancel jobs, or change Slurm allocations.
Any account action follows normal university procedures separately.

## Identity

Two read-only sources, each with its own provenance:

- **Node agent `user-lookup`** (`getent passwd`, `id`, `id -nG` on the
  protected node) supplies the unix identity — uid, gid, primary group,
  group membership, Slurm context. This is the only NSS path; the
  management host's own NSS is a dev/test escape hatch behind
  `COPS_USERS_LOCAL_NSS`.
- **CWRU LDAP** (`ldap.case.edu`, server-side via `ldapsearch`; `tls:
  ldaps` | `ldap` | `starttls` — starttls upgrades ldap:// in flight
  with `-ZZ` for deployments where only port 389 is reachable) enriches
  the profile with `displayName`, `mail`, `title`, and
  `department`/`ou`. Anonymous bind serves the public attributes; if a
  bound search is ever required, set `COPS_LDAP_BIND_DN` /
  `COPS_LDAP_BIND_PASSWORD` — the secret travels on stdin (a byte-exact
  `-y` password file), never argv, and is never committed to the
  repository. Filters are RFC4515-escaped, responses are limited to the
  configured attribute allowlist, and results cache for
  `cache_ttl_seconds`.

Provenance rows (`user_identities`) record which source supplied what.
COPS never guesses email addresses: a `mail` attribute provided by the
directory is marked verified with its source; anything else must be
verified explicitly before any warning can be sent.

## Policy versioning & rollout

Every ledger row records the **policy version** — a hash of the active
rule set registered in `reputation_policies` — so historical deductions
can be reconstructed under the rules that produced them. The shipped
mode is `observe_only`: confirmations register an `observe` ledger row
recording the would-be deduction (`ref: would_deduct:-N`) without moving
the balance, for backtesting before written policy approval.

## Group reliability (optional dashboard)

`GET /api/v1/reputation/groups` aggregates confirmed incidents per
verified membership group as **incidents per member** — a scale-free
rate, since the fleet has no per-group job-hours denominator. Groups
with fewer than 5 members are reported suppressed; group performance is
operational context only and never moves an individual's credit.

## Warnings and notices

Confirmed incidents can generate a warning email from the Warning
Email catalog (Users & Workloads → Warning Center). Every credit-bearing
notice shows the deduction and the **exact remaining balance from the
credit ledger** — if the authoritative balance is unreadable, the notice
fails rather than guessing. Per-template automatic sending, observe-only
mode, cooldowns, and per-user daily limits are configurable; critical
incidents always require an administrator's confirmation before mail is
sent.

From the Violations table, **Notify user** registers a pending incident
for a finding and opens the user's profile, where review, confirm, and
send live. Clicking an attributed user name opens the same profile card.

## Rollback & backup

The store is a single SQLite file (`site$users_db`, default
`/var/lib/cops/users.sqlite`). **Backup:** `sqlite3 users.sqlite
".backup users.sqlite.$(date +%F)"` — safe on a live database.

Schema changes are additive (`ALTER TABLE … ADD COLUMN`, `CREATE TABLE
IF NOT EXISTS`) and idempotent — rolling the code back never requires a
data rollback. To revert schema additions on a restore: keep the backup,
`sqlite3 users.sqlite ".dump"` to SQL, drop the added columns/table,
re-import. The ledger is append-only — no migration ever rewrites it;
score reconstruction replays `credit_ledger` per user in commit order.
