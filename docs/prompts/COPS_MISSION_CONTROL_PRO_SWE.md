# Mission Control Pro (Light + Dark) — SWE Max / Codex / Devin Implementation Prompt

**Repository:** `mostafaabuzaid25/COPS` on `Development` after reviewing the documentation branch `docs/mission-control-pro-ui-skill-20261025`.

**Mission:** Reproduce the **Mission Control Pro** light/dark preview's visual appearance **inside the current R Shiny COPS application**. Do this without removing, changing, hiding, simplifying, replacing, inventing or breaking **any** operational data or information, chart, telemetry, field, status, source identity, workflow, control, permission, table, graph, detail drawer, link, alert, report or export. Preserve the existing architecture and all backend/API contracts.

### Mandatory skill activation

Read the following before making changes, in this order:

- `AGENTS.md`, `global_rules.md`, `RULE.md`
- `.agents/skills/cops-mission-control-pro/SKILL.md` (**primary implementation contract**)
- `.agents/skills/cops-ui-data-contract/SKILL.md`
- `.agents/skills/cops-profile-contract/SKILL.md`
- `.agents/skills/cops-theme-persistence/SKILL.md`
- `.agents/skills/cops-change-verification/SKILL.md`
- `.agent/skills/cops-ui-verification/SKILL.md`
- `COPS_Brand_Kit_v1.1/COPS_AI_Agent_Brand_Brief_v1.1.txt`

The **actual** live Shiny UI source is canonical for functionality and data. The previously shared Mission Control Pro light/dark HTML mockup is only the visual target; if supplied in the SWE workspace, study its layout, not its mocked content. Never embed fake values in COPS.

### Visual objective

Implement a cohesive enterprise HPC operations console with a consistent top appbar, sticky horizontal tabs, compact hero headers, polished KPI rows, restrained cards, toolbars, dense accessible tables, physically accurate rack geometry, node full-screen drawer, network tree, notification controls, reports and administration navigation.

Dark: canvas `#0B1017`; surface `#121923`; raised `#192330`; border `#2B394A`; text `#F4F7FB`; muted `#9AA9BC`; active `#3B82F6`.

Light: canvas `#F3F7FB`; surface `#FFFFFF`; raised `#F9FBFE`; border `#D9E3EF`; text `#172638`; muted `#61768D`; active `#2463D8`.

Preserve official COPS rack logo and identity red `#D9252A` / blue `#155EEF`; preserve independent user-adjustable operational Slurm, health, profile, cluster, CPU, GPU, temperature and power colors. Inter/system UI text and JetBrains Mono for technical fields; sober consistent spacing/radii, AA contrast, keyboard focus and reduced motion.

### Hard requirements

1. **100% information and visualization parity:** All old facts shown in the old UI must remain rendered and retrievable in the redesigned UI with the same values, precision, units, meaning and source. No missing table columns, loss of details, clipped content without full-value access, fake totals, new zeros, lost tooltips/legends, broken pagination, detached metadata, broken links, or hidden actions.
2. **100% interaction parity:** Keep every Shiny ID, server observer, role/capability boundary, selection, sort, filter, search, modal/drawer, edit/save validation, live refresh, error handling, history, active jobs, notifications and authorized action. No dummy frontend controls in actual application.
3. **100% source authority:** Continue using Target Agent/API server data, SNMP infrastructure data, canonical inventory/profile/placement, current Slurm/job data, and real authorized collections. Keep null/unknown/offline/stale/not-collected/not-applicable/zero distinct.
4. **No backend rewrite:** COPS stays R Shiny with its existing API-first and reverse-proxy-compatible architecture; don't touch canceled COPS-Python, schemas, auth, collection, Slurm/BMC semantics or production runtime.
5. **No operational changes:** Do not reboot, power cycle, drain, retire, enroll, reprovision, change BMC configuration, alter networking, deploy or restart. Use isolated fixture data for tests. No automatic commit/push/merge from the implementation agent.

### Required audit before editing

Enumerate all current outputs from `app.R`, `R/app_server.R`, `R/*_ui.R`, `www/*.css`, `www/*.js`, `www/cops-paged-table.js`, `R/read_models.R` and actual browser renders. Create a `before → after` parity matrix with:

`surface | permission | source file/API | visible fields (including units) | conditional states | controls/exports | baseline screenshot | dark screenshot | light screenshot | test result`

At minimum cover:

- **App shell:** authenticated/unauthenticated login, CAS, COPS logo, time machine, freshness, global alerts, URL state, horizontal navigation.
- **Racks:** all KPI fields, rack physical geometry, RU rows and zero-U PDU rails, status badges, Overview/Scheduler/Health/Power state/Thermal/Power draw/CPU/GPU modes, search, page navigation, 2/4/6/8 paging, PDFs, node opening and rack controls.
- **VMs:** current conditional virtualization identity, inventory and full details.
- **Clusters:** cluster/state filters, cards, capacity, node state table, active jobs, all table columns and badges.
- **Users & Workloads:** Overview, Active Users, Processes & Workloads, Violations, Warning Center, Policies, individual user profile/warning/history and reputation.
- **Hardware Issues:** every SEL event, severity, affected-node count, timestamps, search/filter/collection and node link.
- **Network Topology:** discovery KPIs, subnets, interfaces, routes, BMC networks, health findings, search/filters, interactive network diagram, CSV/JSON exports and all detail fields.
- **Reports:** data center/network HTML/PDF, generation status and freshness.
- **Jobs:** all job lists, details/logs, controls, status, and active badge.
- **Documentation:** all current contents and links.
- **Config / Administration:** all groups (Infrastructure, Access & Security, Operations & Recovery, Communications, Appearance), including Fleet, Enrollment, Updates, inventory, BMC, notifications/rules/templates/delivery audit, color palettes, settings, pending changes.
- **Full node drawer:** every current field, dynamically included tab (Overview, Agent, Cluster, Activity, Virtual Machines, History, Topology, Cluster/Groups or Group, Jobs, Services, SEL, Maintenance), all GPU/CPU/topology displays, diagnostics, audit and permissions.

Do not treat this list as exhaustive. Discover the actual source and include any additional fields.

### Execute in phases

**1. Foundation:** Audit selector conflicts and token ownership in `www/styles.css`, `www/design-system.css`, `www/theme.css` and per-feature CSS. Establish a clean dark/light token model mapped to existing `--cops-*` / `--cops-ds-*` usages. Preserve semantic palette configuration in `R/color_scheme.R`. Fix persistence: `www/theme.js` currently writes to localStorage but doesn't read that preference on load; `app.R` initializes light. Remove flash-of-wrong-theme, honor stored preference and Shiny dynamic rendering.

**2. Shared shell:** Migrate appbar, top tabs, hero/KPIs, cards, forms, table shells, badges, banners, load/empty/error indicators and control hierarchy. Maintain currently bound IDs and functionality. Make accessibility and responsive behavior consistent.

**3. All existing feature surfaces:** Progress incrementally through Racks + drawer → Clusters → VMs and Workloads → Hardware Issues → Network Topology → Reports/Jobs/Docs → Administration/Notifications/Appearance. For each: preserve full data/metadata, run targeted tests, compare browser DOM and screenshots dark/light before continuing.

**4. Behavioral parity:** Validate each clickable workflow from DOM → Shiny/server handler → existing API/permission check → response → final UI. Test role-restricted, no-data, stale, offline, long hostnames, huge tables, slow refresh, dynamic rendering, modal focus/escape, paging and exports. Never test a destructive action on live infrastructure.

**5. Final verification:** Run relevant R parse/syntax, JS syntax, `tests/test-racks-workspace-ui.R`, `tests/test-clusters-ui.R`, `tests/test-node-drawer-ui.R`, `tests/test-notification-ui.R`, `tests/test-theme-state.R`, `tests/test-http-api.R`, `./bin/cops-ui-verify`, `./bin/cops-sanity-check` and any other impacted tests actually found. Browser screenshots and DOM checks for *every* primary tab in **both** themes at 1920×1080 / 1440×900 / 768 / 390 px. Require zero unexplained browser console/page errors, no page-wide overflow except deliberately scrollable racks/tables, and no lost UI data fields.

### Delivery / no-silent-loss gate

Provide:
1. The source-to-UI parity matrix (fields, controls, role scope, downloads).
2. Actual, maintainable COPS frontend diff (not a static prototype).
3. Before/after screenshots of both appearances and responsive views.
4. Actual logs and pass/fail counts for executed tests.
5. A `PRESERVED / CHANGED / NOT VERIFIED` report for each screen.
6. Any deviations, information losses, or unverified cases for explicit approval.
7. Updated documentation / diagrams if behavior or architecture truly changed.

**Do not declare completion if a single existing data field, visualization, source detail, operational state, export, permission gate, or interactive workflow disappears.** If full browser testing isn't possible, say `UI NOT VERIFIED`. Do not deploy or commit implementation changes without explicit subsequent instruction.

Begin with the phase-0 parity matrix, not CSS edits.