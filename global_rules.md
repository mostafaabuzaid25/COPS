# COPS Global Rules

Canonical user rules for this repository. `AGENTS.md` mirrors this file —
keep both in sync.

## Environment

This is a **production-test environment**. Be conservative with anything
that touches real infrastructure.

## Safety

- **Never reboot any server or VM.**
- **Never shut down or power-cycle any server or VM.**
- No wildcard `compt*`, no pdsh/xdsh/dsh, no broad probes against
  production. Live node work is functional validation only — never
  SSH/restart/reinstall/reprofile/update automatically; never combine
  change+restart+verify into one live command. When a real-node change
  is required: STOP, report `MANUAL LIVE TEST REQUIRED`, name exactly
  ONE node and wait for explicit approval.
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
approved live node` (one node at a time, manual gate).
Reboot/shutdown/reset/power-cycle: **mocks or dry-run only**.

The designated pre-release test nodes are `lab1`–`lab8` (eight-node
test lab; `lab9`/compt262 is provisioned but is **not** a designated
tester).  Former tester designations — `gpu034`/`gput034` (now the
`cops-mgm1` chassis) and the comp tester nodes (`comp340`/`compt340`,
`compt344`, `compt349`) — are no longer test targets; live actions on
them require the same explicit operator approval as any other fleet
node.

## Core rule

```text
COPS code change            → proceed
Read-only inspection        → proceed
Real infrastructure change  → ask permission
Reboot/shutdown             → never
Git commit/push             → never automatically
```

## Software-wide UI completion and approved URL visibility

- For Mission Control Pro and any full frontend redesign, apply a single
  polished, minimal, responsive light/dark design to **every** current
  COPS top-level tab (Racks, VMs, Clusters, Users & Workloads,
  Hardware Issues, Network Topology, Jobs, Documentation, Config),
  plus all nested views, Reports inside Config, login/setup, drawers,
  charts, tables, forms, alerts and modals. **Config-only is incomplete.**
- Preserve all fields, telemetry, states, status/provenance, permission
  gates, actions, search/sort/filter, exports, rack geometry and API
  contracts. Plain-English labels must not change machine keys.
- Provide per-screen light/dark screenshots, DOM/behavioral checks,
  data/interaction parity, mobile coverage and actual full-fixture
  regression results. Never mark an untested view complete.
- The operator must be able to inspect the **authorized deployed result**
  through https://cops.case.edu/ or a separately approved, configured app
  preview URL. Code and static mockups do not establish live delivery.
  Verify deployed revision, authentication, Shiny/WebSocket behavior,
  CSS cache invalidation and every tab in a read-only browser smoke run.
- All automated testing still runs on isolated fixtures in `main`.
  **Production deployment, restart or changes outside the repository
  remain separately permission-gated.** Do not infer deploy access or
  success from a repository write. If unavailable, report
  `URL DELIVERY BLOCKED` / `NOT DEPLOYED` and name the blocker; never
  say DONE/PRODUCTION READY.
- No real-node validation, fleet probing, canary, load test or unsafe
  control-plane operation is needed to prove a visual redesign.

Full authoritative contract: `RULE.md` §24. Implement through
`.agents/skills/cops-software-wide-deep-review/SKILL.md` and
`docs/prompts/COPS_SWE_SOFTWARE_WIDE_DEEP_REVIEW.md`.
