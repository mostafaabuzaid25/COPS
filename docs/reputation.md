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

## How credits move

Deductions happen only when a reviewer **confirms** a pending incident:

| Incident severity | Default deduction |
|---|---|
| INFO | 0 (informational notice) |
| WARNING | 2 |
| HIGH | 6 |
| CRITICAL | 12 |

A reviewed override is allowed but capped at **25 credits per incident**.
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

Profile data comes only from **read-only LDAP/SSSD lookups on the
protected node** via the agent's `user-lookup` API (`getent passwd`,
`id`, `id -nG` on that node). COPS never queries campus LDAP directly,
never guesses email addresses from a username, and never writes to the
directory. An email address must be **verified** before any warning can
be sent.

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
