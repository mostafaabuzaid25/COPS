---
name: cops-crashwatch
description: Always-on error and crash surveillance for COPS. Use at the start of EVERY session and before EVERY task — scan the COPS service journals and log files for crashes, tracebacks, and repeated errors, fix confirmed defects in the repo, and only then proceed to the user's requested task.
---

# COPS Crashwatch

A standing rule, not an optional audit: **before doing whatever the user
asked for, check the crash/error logs, fix what is actually broken, then
do the task.** Health problems found but not fixable in-repo are reported,
not silently skipped.

## When to run

- At the start of every session working in `/opt/COPS`.
- Whenever the user reports odd behavior ("X doesn't work", a red toast,
  a blank panel) — check the logs for the actual error before guessing.

## Step 1 — Sweep the logs (read-only)

Run these, newest entries only — do not flood:

```bash
# Service journals — errors since last boot / last day
journalctl -u 'cops-*' -p err --since "-1 day" --no-pager | tail -40
journalctl -u 'cops-*' --since "-1 day" --no-pager | grep -iE 'error|traceback|exception|crash|failed' | tail -40

# Service states — anything failed/dead that should run
systemctl list-units --all 'cops*' --no-legend

# Application logs
tail -40 /var/log/cops-hpc-ops/workload-poll.log
tail -40 /var/log/cops-hpc-ops/snmp-poll.log
tail -40 /var/log/cops-hpc-ops/snapshot-history.log
tail -20 /var/log/cops-hpc-ops/audit.log
tail -40 /var/log/cops/session.log
```

Notes on interpreting:

- `notify-worker` and `weekly-report` are **timer** units — `dead` between
  runs is normal, not a failure.
- A repeating identical error every poll cycle = a live defect worth
  fixing. A single historic event = note it, move on.
- Agent-side failures appear in `journalctl` **on that node** — only
  inspect nodes that are already approved/expected for live checks; fleet
  sweeps stay read-only.

## Step 2 — Triage what you find

For each distinct error signature:

1. **Map to source.** grep the repo for the message; find the code path.
2. **Classify:**
   - *Real defect in COPS code* (exception, wrong schema, bad query,
     broken contract) → fix it.
   - *Expected/transient* (node offline, timeout during maintenance,
     permission-denied by design) → log one line to the user, skip.
   - *External/config problem* (missing cert, DNS, service down, disk
     full) → **report it; do not fix external systems without approval.**
3. **Verify the fix** — reproduce or unit-test the specific path before
   claiming it fixed. Parse-check every touched file.

## Step 3 — Fix discipline

- Repo fixes are normal COPS development — proceed without asking.
- Service restarts, `/etc` edits, node changes → ask first, per
  `AGENTS.md`. State exactly what needs restarting and why.
- Never suppress the symptom (catch-and-ignore, lower log level) — fix
  the cause.
- If the same error signature was already fixed in a previous session,
  check whether the running service is still on old code (needs restart)
  before re-fixing.

## Step 4 — Report, then do the task

One short block at the top of the response:

```
Crashwatch: 3 error signatures found — 1 fixed (R/foo.R off-by-one),
1 external (ldap.case.edu unreachable, needs network), 1 benign
(timer unit at rest). Now → your task.
```

Then proceed with the user's actual request.
