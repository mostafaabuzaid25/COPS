---
name: cops-entire-software-deep-review
description: Entry point for a full-release audit of the entire COPS application — every reachable surface across all 9 top-level tabs, drawers, login/setup, reports, and role-dependent views. Executes through the canonical workflow in cops-software-wide-deep-review; this skill defines the audit SCOPE list and release-level acceptance, not the method.
---

# COPS Entire-Software Deep Review — Full-Release Audit Scope

The **method** is the canonical workflow:
`.agents/skills/cops-software-wide-deep-review/SKILL.md` — provenance,
coverage matrix, tracing, authorization, persistence, browser evidence,
staged release evidence. This skill defines **what "the entire software"
means** for a release-scope audit so no surface is skipped.

## Audit scope — every reachable surface (verify against live `app.R`)

Top-level workspaces (all nine): **Racks, VMs, Clusters, Users &
Workloads, Hardware Issues, Network Topology, Jobs, Documentation,
Config/Administration** — plus, as reachable:

- Reports **inside** Config/Admin (never re-add a retired top-level
  Reports tab);
- Node drawer, PDU drawer, VM/agent detail surfaces, maintenance,
  SEL, SOL, OPEN BMC, VNC console sessions;
- Login/CAS, first-run setup wizard, role-dependent subtabs for
  viewer/operator/admin fixture identities;
- Notifications, rules, templates, audit views, reports/exports
  (CSV/PDF/JSON), API error/empty/loading/stale/busy states;
- CLI/entry points that ship in the payload (`bin/cops-*`) and their
  documented contracts.

For **each** surface fill the canonical coverage-matrix row
(`surface | entry point | producer | persistence | API | cache/worker |
permission | UI consumer | tests | finding | status`) and record
evidence per the canonical browser/tracing/persistence stages. There is
no blanket "n/a": classify unauthorized/non-applicable with real
permission conditions and authorized fixture identities.

## Release-scope invariants (see canonical skill for full set)

- All current invariants hold: OOB-only FreeIPMI BMC plane (in-band
  purged), canonical `rack_placements`/registry authority with racks.csv
  as controlled export, API-first collection, server-side authorization
  on every mutation, fixture-only verification on `main` — no live-node
  or canary gates anywhere in the audit.
- Whole-app completion follows RULE.md §24: every reachable view
  verified in **both themes**, data + interaction parity, zero console/
  page errors, responsive widths, working busy→terminal states, then the
  staged evidence ladder (SOURCE VERIFIED → … → DEPLOYED) with
  `URL DELIVERY BLOCKED`/`NOT DEPLOYED` reported honestly when release
  authorization is absent.

## Resolved historical findings (dated — verify, don't re-fix)

Screenshot-catalog and "current bug" claims from the 2026-10-25 capture
set (60 PNGs then; re-enumerate now) are **historical evidence**, not
current state. Already fixed in `main`: `R/workload_ui.R` raw
`login_cpu (cpu)` / `severity HIGH · dry_run no`; `www/action-busy.js`
blind 30 s reset; `agent/cops_agent/bmc_detect.py` in-band `ipmitool`
probe; `sel_service.R` `agent_first`/`agent_only` paths;
`cops_oob_endpoint()` `agent_bmc_ip` route fallback. See the canonical
skill's dated ledger for commits/details.

## Report shape

Canonical completion report (RULE.md §23) + per-surface evidence grid
(`screen | dark | light | data parity | controls wired | responsive |
tests | status`) + the six-stage release evidence table from
`references/release-evidence.md`. Stopping after Config, one tab, or a
token/CSS pass is a `VERIFICATION INCOMPLETE` report, never DONE.
