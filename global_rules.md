# COPS Global Rules

Canonical user rules for this repository. `AGENTS.md` mirrors this file —
keep both in sync.

## Environment

This is a **production-test environment**. Be conservative with anything
that touches real infrastructure.

## Safety

- **Never reboot any server or VM.**
- **Never shut down or power-cycle any server or VM.**
- Approved live canary nodes: **`compt340`, `compt344`, `compt349`** — in
  that order, one at a time (a compt340 failure stops progression). All
  other production nodes are OUT OF SCOPE: no wildcard `compt*`, no
  pdsh/xdsh/dsh, no broad probes, no fleet-wide rollout or update-all
  against production.
- Live node work is **functional canary validation only** — never
  SSH/restart/reinstall/reprofile/update automatically; never combine
  change+restart+verify into one live command. When a real-node check is
  required: STOP, report `MANUAL LIVE TEST REQUIRED`, name exactly ONE
  canary.
- Load/scale testing is **synthetic fixtures only** (500/2,000/10,000
  nodes, 100k jobs, 1M job events) — the fleet is never the load
  generator.
- Do not run infrastructure-changing tests on other nodes unless
  explicitly approved.

## COPS repository

Normal development inside the COPS repository does **not** require
permission: edit source, create/remove files, refactor, fix bugs, add
features, modify tests, update API code, config/templates, docs, SVG
diagrams. Do not ask permission for normal COPS development work.

## External system changes

Ask permission **before changing anything outside the COPS development
repository**: restart/reload services, modify `/etc`, install/remove/
upgrade system packages, change systemd/firewall/SELinux, change Slurm,
xCAT, LDAP, Kerberos, SSO, nginx, Apache, network, storage, BMC, PDU,
switch, VM, or hypervisor configuration, deploy/replace software on
another server, or execute state-changing API calls against real
infrastructure. Read-only inspection is allowed.

## Git

Do not automatically `git commit` / `push` / `merge` / `rebase`. Make the
changes, show diff/status, leave the final commit to the user unless
explicitly requested.

## R development

- Use `pkgskill` and other relevant available coding skills.
- Follow existing COPS architecture and coding conventions.
- Keep functions modular and testable.
- Avoid blocking Shiny operations.
- Handle API errors, timeouts, and retries properly.
- Never hard-code credentials.
- Never hardcode strings — keep global variables for inputs.
- Echo a copy of terminal cmdline/stdin/stdout to
  `/var/log/cops/session.log`.

## Architecture

COPS is **API-first**. Do not reintroduce SSH-based monitoring or
collection when an API exists. SSH terminal functionality stays separate
from normal data collection.

## Reverse proxy

All web changes must work behind a reverse proxy: HTTPS termination,
WebSockets/Shiny WebSockets, forwarded headers, sub-path deployment,
auth redirects, cookies, API URLs. Do not assume `/` or ports 3838/3839.

## Documentation

Whenever behavior or architecture changes: update the relevant docs and
affected SVG architecture diagrams.

## Testing

`unit test → mock API → local/dev test → read-only integration →
compt340 → compt344 → compt349` (sequential canary, manual gate).
Reboot/shutdown/reset/power-cycle: **mocks or dry-run only**.

## Core rule

```text
COPS code change            → proceed
Read-only inspection        → proceed
Real infrastructure change  → ask permission
Reboot/shutdown             → never
Git commit/push             → never automatically
```
