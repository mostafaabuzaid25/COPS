# Mission Control Pro — Complete COPS Light/Dark Frontend Implementation

> **Supersession note (2026-10-30, main @ 0a661ff):** Method and evidence
> bar now live in `.agents/skills/cops-software-wide-deep-review/SKILL.md`
> (canonical workflow + `references/release-evidence.md` vocabulary). The
> `login_cpu (cpu)` / `severity HIGH · dry_run no` copy example (line ~58)
> is **implemented** — keep it as the display contract, not a pending bug.
> Scope (nine tabs + drawers + login/setup + role views), OOB-only IPMI,
> fixture-first verification, and the separately authorized app-URL
> delivery gate below remain current policy.

## Direct instruction to SWE / Devin / Codex

Apply Mission Control Pro to the **entire current COPS application**, not just Configuration. **The user must be able to see the approved, fully reworked application at `https://cops.case.edu/` or a verified application URL**, after the required fixture tests and separately authorized release.

Work on `mostafaabuzaid25/COPS` **main** per the release-evidence rules in `.agents/skills/cops-software-wide-deep-review/SKILL.md` (the former `RULE.md` §24 ladder). No side branches/worktrees; do not modify live infrastructure, bypass deployment approval, or claim code saved to GitHub means the site is updated.

### Primary task / mandatory references

1. `AGENTS.md`, `global_rules.md`, `HANDOVER.md`
2. `.agents/skills/cops-software-wide-deep-review/SKILL.md`
3. `.agents/skills/cops-mission-control-pro/SKILL.md`
4. `docs/prompts/COPS_SWE_SOFTWARE_WIDE_DEEP_REVIEW.md` (**canonical full system plan**)
5. `docs/review/COPS_SCREENSHOT_OOB_UI_DEEP_REVIEW_2026-10-25.md`, all current `tests/ui/results/**/*.png` and current fixture-rendered UI.
6. `.agent/skills/cops-ui-verification/SKILL.md`, `.agents/skills/cops-change-verification/SKILL.md`, `.agents/skills/cops-ui-data-contract/SKILL.md`, `.agents/skills/cops-theme-persistence/SKILL.md`, `COPS_Brand_Kit_v1.1/COPS_AI_Agent_Brand_Brief_v1.1.txt`.

**Do not stop at visual design notes. Make the actual R Shiny/CSS/JS source changes, keep every field, visualization, permission, filter, report and action working, and verify across all pages.**

### Current navigation (verify actual `app.R` first)

1. Racks
2. VMs
3. Clusters
4. Users & Workloads
5. Hardware Issues
6. Network Topology
7. Jobs
8. Documentation
9. Config / Administration

Additional required sub-surfaces include Reports *within* Config, Fleet/Enrollment/Updates, BMC credentials, source collection, Auth/CAS/LDAP, Permissions/Audit, Notifications, user reputation/warning records, server/VM/PDU details, full Node drawer/SEL/Maintenance/Agent/History/Topology, setup wizard, login, global time machine and every modal.

No separate Reports tab should be added merely because the older screenshot captures show it.

### Visual tokens

| Token | Dark | Light |
| --- | --- | --- |
| Canvas | `#0B1017` | `#F3F7FB` |
| Surface | `#121923` | `#FFFFFF` |
| Raised | `#192330` | `#F9FBFE` |
| Border | `#2B394A` | `#D9E3EF` |
| Primary text | `#F4F7FB` | `#172638` |
| Secondary text | `#9AA9BC` | `#61768D` |
| Accent | `#3B82F6` | `#2463D8` |

Preserve COPS red/blue logo (`#D9252A` / `#155EEF`), and never override Slurm status colors, node profile palette, cluster colors or numerical heatmaps with brand accents. Fonts: Inter/system UI for readable interface and JetBrains Mono for technical values. 6–10 px radii, quiet borders, hierarchy by spacing and typography, accessible contrast, limited animation. Do not hide details for aesthetic simplicity.

### Visual implementation requirements

- **Shared shell:** compact responsive header, polished horizontal top nav, clear active states, honest snapshot/freshness, readable badges, persistent theme without initial flash; app URL/deep-link and auth consistency.
- **Consistent components on every tab:** header/hero, KPI, cards, tables with internal scrolling and genuine paging, filters, buttons, selectize/dropdowns, forms, notifications, chart legends, loading/error/empty states, confirmation overlays, accessible focus and live regions. Visual tokens must be applied to real, dynamically rendered Shiny components.
- **Racks:** all 8 view modes, precise rack/RU/unit geometry and side PDU rails, states/legends, telemetry, reports, paging, opening drawers.
- **Nodes and agents:** rich hardware facts, CPU/GPU/thermal/network diagrams, Agent/BMC status with accurate source distinction, power/SEL/Maintenance role-dependent tabs, long details visible.
- **Clusters, Workloads, Issues, Topology, Jobs:** **no** loss of source data, audit events, status flags, charts, filters, controls or tables. Tall job list should be bounded and internally paginated/virtualized without cutting data.
- **Documentation and Config:** unify with same design language. Do not keep Admin as the only polished area.
- **Plain English:** show `Login-node CPU usage`, `Severity: High · Dry-run mode: Off` instead of `login_cpu (cpu)`, `severity HIGH · dry_run no`; store/raw IDs unchanged.
- **Fast busy feedback:** every async action shows instant local progress + server-backed terminal clearing, prevents duplicate dispatch, never freezes the whole Shiny page. Instant local navigation requires no spinner; lazy network output gets scoped loading state.

### Non-negotiable preservation

Any authorized user must still access **exactly the same** operational truth: CPU, GPU, RAM, disk, temperature, power, BMC, SEL, Slurm, state, source timestamps, rack placement, source status, history, audit log, columns, exports and downloaded reports. Missing telemetry remains missing—not 0, healthy, or current. Do not change source API/schema/permission contracts to simplify UI. The Agent remains OS/compute telemetry, BMC/IPMI operations are OOB remote verified-BMC/FreeIPMI only, and infrastructure devices use SNMP where appropriate.

### Execution order (all modules required)

- Audit screenshots and source; capture fixture baseline for every tab in both modes; build field-and-click coverage manifest.
- Refactor shared visual tokens/components and busy handler with no duplicate CSS design-system implementations.
- Rework Racks + full node/PDU drawers.
- Rework Clusters/VMs/Jobs.
- Rework Workloads/User/Warn/Policies and Hardware Issues.
- Rework Network Topology and all graphs/tables.
- Rework Documentation, nested Administration, Notifications, Reports, Login and Setup.
- Verify every touched screen, every field/interaction, light/dark and desktop/tablet/mobile (320,375,390,430,768,1024,1440,1920,2560).
- Run entire fixture browser UI suite, affected R/Python/JS tests, OOB mock route tests, `node tests/test-mission-control-css.js`, `./bin/cops-ui-verify`, `./bin/cops-sanity-check`. Report actual pass/fail/skip, screenshots, and exact SHA/diff.

### Application URL validation, separate from tests

After full fixture success, identify the existing approved release workflow and exact configured public app URL. If the responsible operator has **explicitly authorized** release and approved deployment access is available, use only that existing workflow. Verify served revision and HTML/CSS/JS cache-busting, login and Shiny WebSocket, then inspect each real app view at `https://cops.case.edu/` (or approved verified URL) in both themes via a non-destructive authenticated browser. Capture site screenshots and deployment evidence. Browser smoke is not license to change cluster/BMC/node state, and cannot replace fixture tests.

If deployment approval/access or browser access does not exist, do as much source/test work as possible, then report `IMPLEMENTED IN REPOSITORY — URL DELIVERY BLOCKED`, exact blocker, tested SHA and remaining authorization/release actions. **No claim of live visibility or complete deployment without evidence.**

### Deliverables (create in docs/review)

- `UI_PARITY_MATRIX.md`: nine tabs + nested screens, field counts, every control, responsive, screenshots dark/light, evidence.
- `APP_URL_DELIVERY.md`: public app URL, build SHA, authenticated read-only browser observations, date, screenshot filenames, and rollback details; or blocked status with explanation.
- `GLOBAL_BUSY_STATE_TEST_MATRIX.md` and `UI_COPY_AUDIT.md`.
- `DEEP_REVIEW_EXECUTION_RESULTS.md` and complete change/test log.

**Your next response must indicate implemented code, current screen coverage, actual test evidence, whether the live app URL is verified, and the remaining work. No "complete" announcement after Config-only or token-only work. Continue until every surface is addressed, unless technically blocked; if blocked, disclose it rather than fabricating completion.**
