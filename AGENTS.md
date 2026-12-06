# COPS Agent Notes

Useful commands and runtime details discovered while working on this repo.

**Permanent engineering rules live in this file's Rules section and
[`global_rules.md`](global_rules.md) — read them first.**  They cover
live-infrastructure limits (no automatic SSH), agent install/update
invariants, identity rules, hardware transport retirement, frontend
legacy cleanup, and verification requirements.  (The former `RULE.md`
engineering/verification guidance was removed in `6e1165e0`; the
canonical verification workflow now lives in
`.agents/skills/cops-software-wide-deep-review/SKILL.md`.)

## Session start

At the start of every session, refresh memory before acting: read
`global_rules.md` (user rules) + this file + `HANDOVER.md`, and scan the
skill index (`.devin/skills/*/SKILL.md`, `.agents/skills/*/SKILL.md` —
especially `cops-ops`, `r-code`, `tdd-workflow`, `session-guard`,
`ai-debt-detector`, `visual-edit-precision`, `cops-inventory-live-truth`,
`cops-change-verification`, `cops-software-wide-deep-review`,
`cops-mission-control-pro`). Re-read after context
compaction; do not trust memory for rules or prior decisions.

**Policy precedence:** this file, `global_rules.md`, and `HANDOVER.md`
are the current repository policy.  Inherited or older instructions
(including session memories or historical notes) that require
worktrees, extra branches, parallel source copies, canary
nodes/stages/sequences, or live-node verification gates are superseded
— all development and verification run on `main` with isolated fixture
runtime state.

## Rules (mirrored from global_rules.md — keep in sync)

### Environment

This is a **production-test environment**. Be conservative with anything
that touches real infrastructure.

### Safety

- **Never reboot any server or VM.**
- **Never shut down or power-cycle any server or VM.**
- **Never reboot, reset, or power-cycle any `hpcmgmt*` node**
  (`hpcmgmt1`, `hpcmgmt2`/`hpcmgmt2x`, etc.) — even when a
  provisioning task would normally call for `rpower`.  Power actions
  on these hosts are strictly off-limits.
- No wildcard `compt*`, no pdsh/xdsh/dsh, no broad probes, no
  unapproved fleet-wide rollout or update-all against production.
- There is **no live-test verification gate** — never
  SSH/restart/reinstall/reprofile/update nodes to verify software,
  and never request a canary or a manual live test.  When the
  operator separately orders a real-node action, treat it as an
  external system change: obtain explicit approval first, act on
  exactly ONE named node, and never combine change+restart+verify
  into one live command.
- Load/scale testing is **synthetic fixtures only** (500/2,000/
  10,000 nodes, 100k jobs, 1M job events) — the fleet is never the
  load generator.
- Do not run infrastructure-changing tests on other nodes unless
  explicitly approved.
- **60% filesystem usage is a hard quota.** Never let any filesystem
  cross 60% full — run `df -h` before heavyweight work (backups, ISO
  staging, bulk copies, test artifacts) and again while it runs.  Large
  scratch artifacts go on `/mnt/fs1` (the `xcatvg-tmp` LV, ~688 GB),
  never `/tmp` when `/` is under pressure; clean up what you stage.

### Rollout policy

- **No dev-extension releases in rollouts.** Fleet/rollout dispatch
  targets only full release versions (e.g. `1.2.0`) — never
  `.devN`/prerelease builds.  Dev builds are for development and
  fixture verification only.
- **No canary at all.** There are no canary nodes, stages, sequences,
  or completion gates — never propose, stage, or request one.  When
  the operator orders a fleet change, verification compares outcomes
  AFTER dispatch.  Fleet-wide changes still require explicit operator
  authorization.
- **One code, one agent, one software.** One codebase, one agent
  package, one update path — no parallel/legacy deployment mechanisms.
- **Handle unusual production configs.** Code must degrade honestly
  across mixed deployments (old agents, missing optional fields,
  unusual network/DNS states) rather than assuming uniform config.
- **Done/failed jobs are terminal.** Do not rework, re-run, or
  silently retry finished jobs — clear them and report; new work goes
  through new requests.
- **Rollout reports list failures + reasons only.** Compare failed vs
  successful nodes (version/env/network deltas) for diagnosis — do
  not auto-fix failed nodes.

### COPS repository

Normal development inside the COPS repository does **not** require
permission: edit source, create/remove files, refactor, fix bugs, add
features, modify tests, update API code, config/templates, docs, SVG
diagrams. Do not ask permission for normal COPS development work.

### External system changes

Ask permission **before changing anything outside the COPS development
repository**: restart/reload services, modify `/etc`, install/remove/
upgrade system packages, change systemd/firewall/SELinux, change Slurm,
xCAT, LDAP, Kerberos, SSO, nginx, Apache, network, storage, BMC, PDU,
switch, VM, or hypervisor configuration, deploy/replace software on
another server, or execute state-changing API calls against real
infrastructure. Read-only inspection is allowed.

### Git

All development AND verification happen on `main` in the primary
checkout — no extra branches, `git worktree` directories, or parallel
source copies for either. After required verification, create a local
commit by default for each completed, session-owned change. Stage only
that change; preserve other agents' or in-flight work. Never amend or
rewrite history, and do not push without an explicit request.

Production deployment is the expected delivery for production-facing
changes after verification, but remains a separately approved external
action. Require explicit authorization for the exact tested revision,
target, and procedure. Once approved, execute that deployment and its
post-deploy checks automatically without step-by-step approval. A
standing preference is not authorization for a specific release. If
authorization or verification is missing, leave it undeployed and
report `NOT DEPLOYED`.

### Multi-agent coordination

Coordinate before acting: at session start, after compaction, before
touching files another agent may own, before shared-runtime
verification, and before any authorized commit — inspect `git status`/
`git diff` and available agent handoffs/status, declare your files,
contracts, and test/runtime ownership, and keep ownership disjoint.
Re-read a file right before patching; never revert, overwrite, stage,
or claim others' changes; never stop their servers or duplicate their
in-flight tests; rerun verification when the source has moved since
reported evidence.  On handoff, report completed files, contract
changes, verification/log paths, and outstanding work.  Absent status
is not proof of inactivity — if ownership is contested or unclear, take
only clearly disjoint work and report the conflict.  This section is
the canonical multi-agent coordination policy.

### R development

- use `pkgskill` and other relevant available coding skills
- follow existing COPS architecture and coding conventions
- keep functions modular and testable
- avoid blocking Shiny operations
- handle API errors, timeouts, and retries properly
- never hard-code credentials
- never hardcode strings — keep global variables for inputs
- echo a copy of terminal cmdline/stdin/stdout to `/var/log/cops/session.log`

### Architecture

COPS is **API-first**. Do not reintroduce SSH-based monitoring or
collection when an API exists. SSH terminal functionality stays separate
from normal data collection.

### Reverse proxy

All web changes must work behind a reverse proxy: HTTPS termination,
WebSockets/Shiny WebSockets, forwarded headers, sub-path deployment,
auth redirects, cookies, API URLs. Do not assume `/` or ports 3838/3839.

### Whole-application UI redesign and visible delivery

The entire COPS frontend, not just Config, must follow one cohesive
Mission Control Pro light/dark design. Scope includes the nine current
top-level tabs (Racks, VMs, Clusters, Users & Workloads, Hardware
Issues, Network Topology, Jobs, Documentation, Config), every nested
view and dynamic role-based tab, Reports within Config, login/setup,
node/PDU drawers, all tables, charts, modals, forms, alerts and reports.

Before reporting complete, require per-surface old/new data and
interaction parity, light/dark browser screenshots, responsive and
accessible workflows, working busy/terminal states, all click wiring,
and complete isolated browser + integration + regression evidence.
Config-only work or passing a CSS token test alone is INCOMPLETE.

The user requests all authorized improvements visible via
https://cops.case.edu/ or an approved configured application preview
URL. After fixture verification, a separately authorized release may
publish through existing deployment procedures. The agent must verify
the actual deployed revision, URL, Shiny WebSockets, authentication,
CSS/JS refresh and all available tabs from an authenticated read-only
browser. Do not substitute static HTML or a GitHub link. No deploy,
restart, reverse-proxy, node, or BMC changes without the relevant
explicit external-system approval and capability. If blocked, clearly
report `URL DELIVERY BLOCKED` and `NOT DEPLOYED`; do not claim DONE.

Follow the software-wide deep-review skill
(`.agents/skills/cops-software-wide-deep-review/SKILL.md`) and the
canonical full-app SWE prompt. Live browser observation is not a
live-node verification gate, nor a substitute for isolated test runs.

#### UI density budget + overflow rules

Enforced by convention (tests where asserted); the fixes these encode
are in `agent_ui.R`, `cops-admin-table.js`, `design-system.css`:

- ≤5 top-level visual chunks per surface; ≤9 cells per table row;
  merge subordinate cells (e.g. `inst → rel` Version) rather than add.
- **Overflow rule — pick by axis, never a third mechanism:**
  vertical nav overflow → `<details>` accordion (admin nav groups);
  horizontal tab overflow → scroll-strip + scroll the active item
  into view on bind (`.cops-node-tabs`, `scrollActive()` inline script).
- ≥2 row actions collapse into `.cops-row-menu`
  (`rowMenuMin` default = 2; `collapseRowMenus` in cops-admin-table.js).
- Conditional form fields render only when their condition holds —
  never `"(x only)"` labels (invite group fields, BMC VNC fields,
  AI provider egress/endpoint blocks are the pattern).
- Field-anchored `uiOutput` + `.cops-field-error` for machine-checkable
  input errors; server-side save stays authoritative.

### Documentation

Whenever behavior or architecture changes: update the relevant docs and
affected SVG architecture diagrams.

### Testing

`unit test → mock API → fixture integration → browser fixture →
software-wide regression → sanity` — all against the `main` source with
isolated fixture paths and mock/injected agents; there is no live-node
stage.
Reboot/shutdown/reset/power-cycle: **mocks or dry-run only**.

`app.R` must run both startup guards before sourcing `R/app_sources.R`,
because the source loader can write the compiled-source cache. The
fixture guard checks raw path-valued `COPS_*` overrides and resolved
auth/runtime/cache/log/collection/config paths; keep its R path inventory
in sync with `bin/cops-fixture-guard`.

The designated pre-release test nodes are `lab1`–`lab8` (eight-node
test lab; `lab9`/compt262 is provisioned but is **not** a designated
tester).  Former tester designations — `gpu034`/`gput034` (now the
`cops-mgm1` chassis) and the comp tester nodes (`comp340`/`compt340`,
`compt344`, `compt349`) — are no longer test targets; live actions on
any of them require the same explicit operator approval as any other
fleet node.

### Core rule

```text
COPS code change            → proceed
Read-only inspection        → proceed
Real infrastructure change  → ask permission
Reboot/shutdown             → never
Git commit                  → automatically after verified work
Git push/merge/rebase       → ask permission
```

## Verification

```bash
Rscript --vanilla -e 'res <- parse("app.R"); cat("app.R parses OK\n")'
Rscript --vanilla tests/test-collection.R   # expected: collection architecture tests: OK
Rscript --vanilla tests/test-collection-lease.R # expected: collection lease tests: OK
Rscript --vanilla tests/test-snapshot-sync.R # expected: snapshot sync badge tests: OK
Rscript --vanilla tests/test-retired-assets.R # expected: retired asset tests: OK
Rscript --vanilla tests/test-clusters-ui.R  # expected: combined clusters and jobs UI tests: OK
Rscript --vanilla tests/test-racks-workspace-ui.R # expected: rack workspace UI tests: OK
Rscript --vanilla tests/test-rack-pdu.R       # expected: rack vertical PDU tests: OK
Rscript --vanilla tests/test-snapshot-history.R # expected: snapshot history and Time Machine tests: OK
Rscript --vanilla tests/test-node-drawer-ui.R # expected: node drawer workspace UI tests: OK
Rscript --vanilla tests/test-optimistic-merge.R # expected: optimistic merge tests: OK
Rscript --vanilla tests/test-sel-oob.R      # expected: SEL OOB retirement tests: OK
Rscript --vanilla tests/test-bmc-creds.R    # expected: BMC credential service tests: OK
Rscript --vanilla tests/test-oob-provider.R # expected: OOB provider tests: OK
Rscript --vanilla tests/test-generic-bmc-console.R # expected: generic BMC console tests: OK
Rscript --vanilla tests/test-vnc-console.R  # expected: VNC console tests: OK
Rscript --vanilla tests/test-console-security.R # expected: console session security tests: OK
Rscript --vanilla tests/test-migration-report.R # expected: migration report tests: OK
Rscript --vanilla tests/test-sel-live.R     # expected: verified SEL live pipeline tests: OK
Rscript --vanilla tests/test-rule-engine.R  # expected: rule engine tests: OK
Rscript --vanilla tests/test-service-rules.R # expected: service rule tests: OK
Rscript --vanilla tests/test-network-tree.R  # expected: network tree tests: OK
Rscript --vanilla tests/test-network-flow.R  # expected: network flow tests: OK
Rscript --vanilla tests/test-network-topo-graph.R # expected: network topology graph tests: OK
Rscript --vanilla tests/test-topo-explorer.R  # expected: topology explorer contract tests: OK
Rscript --vanilla tests/bench-topo-scale.R    # 500/1k/5k/10k endpoint benchmark
node --check www/topo-explorer.js
Rscript --vanilla -e 'res <- parse("R/network.R"); cat("network.R parses OK\n")'
Rscript --vanilla -e 'res <- parse("R/network_tree.R"); cat("network_tree.R parses OK\n")'
Rscript --vanilla -e 'res <- parse("R/network_ui.R"); cat("network_ui.R parses OK\n")'
Rscript --vanilla -e 'res <- parse("R/notification_config.R"); cat("notification_config.R parses OK\n")'
Rscript --vanilla -e 'res <- parse("R/notification_rules.R"); cat("notification_rules.R parses OK\n")'
Rscript --vanilla -e 'res <- parse("R/notification_delivery.R"); cat("notification_delivery.R parses OK\n")'
Rscript --vanilla -e 'res <- parse("R/notification_engine.R"); cat("notification_engine.R parses OK\n")'
Rscript --vanilla -e 'res <- parse("R/zzz_brand_email.R"); cat("zzz_brand_email.R parses OK\n")'
Rscript --vanilla -e 'res <- parse("R/topology.R"); cat("topology.R parses OK\n")'
Rscript --vanilla tests/test-rule-engine.R
Rscript --vanilla tests/test-service-rules.R
Rscript --vanilla tests/test-notifications.R
Rscript --vanilla tests/test-notification-delivery.R
Rscript --vanilla tests/test-notification-engine.R
Rscript --vanilla tests/test-notification-ui.R
Rscript --vanilla tests/test-docs.R
Rscript --vanilla tests/test-docs-ui.R
Rscript --vanilla tests/test-report.R            # data center report + nav-order contract
Rscript --vanilla tests/test-network-report.R    # network report artifact/download
Rscript --vanilla tests/test-public-reports.R    # public report boundary + allowlist
Rscript --vanilla tests/test-reports-retirement.R # Reports tab retirement/redirect contract
Rscript --vanilla tests/test-app-authorization.R # app wiring capability contract
Rscript --vanilla tests/test-public-docs.R
node --check www/network-topology.js
node --check www/docs.js
node --check www/public-docs.js
node --check www/sol_terminal.js
Rscript --vanilla tests/test-agent-identity.R    # Target Agent identity/registry/resolver
Rscript --vanilla tests/test-telemetry-drain.R   # opt-in telemetry push spool/drain/merge-publish
Rscript --vanilla tests/test-inventory-live-truth.R # live BMC-key inventory sync + placement preservation
Rscript --vanilla tests/test-jobs-engine.R       # job engine: claim/lease/reaper/cancel/retry/rollup
Rscript --vanilla tests/test-http-api.R          # in-process /api/v1 incl. job write routes + SSE
Rscript --vanilla tests/test-pagination.R        # keyset cursor contract
Rscript --vanilla tests/test-p3-scale.R          # 2k-asset/100k-job cursor + aggregate benchmark
Rscript --vanilla tests/test-inventory-sync.R    # inventory authority: no runtime racks.csv writes
Rscript --vanilla tests/test-inventory-fastpath.R # targeted single-asset mutation contract
Rscript --vanilla tests/test-inventory-mutation-perf.R # 500/2k/10k save-latency benchmark
bash tests/test-iso-stage.sh                     # ISO staging: dev-worktree reflected in payload
bash tests/test-iso-blockers.sh                  # appliance release-blocker contracts + TLS terminator smoke + dep manifest
bin/cops-iso-deps --check                        # media dep bundle vs packaging/iso/deps.txt (dvd:/rpm:/rlib:)
bash tests/test-first-install.sh                 # first-install sandbox: phase resumability, schema, activation
Rscript --vanilla tests/test-ai-provider.R       # AI provider contract: single model, egress gate, fallback, RBAC, GPU, rate limit, SSE/cancel
Rscript --vanilla tests/test-ai-kelvin.R         # Mr. Kelvin context engine: classify, memory, pronouns, budget, sources, injection
Rscript --vanilla tests/test-capability-registry.R # user-facing capability -> UI contract
Rscript --vanilla tests/test-workload-policy.R    # login-node workload engine: config, classify, findings, notify, masking, prune
Rscript --vanilla tests/test-workload-api.R       # in-process /api/v1/workloads permission matrix + masked/reveal readers
Rscript --vanilla tests/test-workload-api-actions.R # finding ack/suppress/unsuppress REST body contract + 400/404 paths
Rscript --vanilla tests/test-workload-live-refresh.R # workload console self-refresh contract (reactivePoll + paged fan-out)
Rscript --vanilla tests/test-userdir-card.R       # user card refresh edge + bound warn-preview/send contract
Rscript --vanilla tests/test-api-hardening.R      # /api/v1 body cap 413, content-type 415, mutation 429, metrics probe
Rscript --vanilla tests/test-api-auth-policy.R    # /api/v1 auth-mode 503, access-state 403, invalid_query 400, bounded metrics
Rscript --vanilla tests/test-startup-guard.R      # production startup contamination guard
Rscript --vanilla tests/test-agent-host-actions.R # host action service (mocks)
Rscript --vanilla tests/test-agent-ui.R           # Agent Management + drawer agent UI
Rscript --vanilla tests/test_snmp_collector.R     # SNMP collector: creds/profiles/normalize/drawer (mock)
Rscript --vanilla tests/test_infra_drawer.R       # infra resolver + PDU drawer routing/states
Rscript --vanilla tests/test_install_modes.R      # 3-mode install command generation
Rscript --vanilla tests/test_mgmt_routes.R        # management route policy + CIDR enforcement
python3 tests/test_agent_profile.py              # deterministic profile auto-detection
python3 tests/test_netselect.py                  # management network selection + CIDR policy
python3 tests/test-install-netselect.py          # installer embedded selector (real heredoc, fixture ip/sysfs)
python3 tests/test_edge_substitution.py          # cops-api /cops-agent.sh value normalization + shell safety
python3 tests/test_edge_concurrency.py           # edge listener burst/stalled-sender/TLS concurrency
python3 tests/test_edge_progress.py              # native bootstrap-progress journal path (no Rscript spawn)
python3 tests/test_agent.py                      # agent profiles/actions/updater allowlist + fresh-node setup tests
python3 tests/test_agent_bmc_detect.py           # BMC-IP detection — cache-only, no in-band IPMI
python3 tests/test_agent_bmc_provision.py        # in-band BMC account provisioning (0600 commit file, flock, ack)
python3 tests/test_agent_ssh_access.py           # agent SSH cert exchange (mTLS-gated apply, drop-in/managed block, rollback)
python3 tests/test_agent_vnc_provision.py        # in-band racadm VNC provisioning (0600 -f file, honest degrade)
python3 tests/test_cops_api.py                   # cops-api edge security + heartbeat fast path (ssh_access reply/drain)
Rscript --vanilla tests/test-ssh-ca.R            # SSH CA mint/sign/node-record/reply/console-args contract
bash tests/test-fresh-node-e2e.sh               # sandboxed clean-slate install E2E (unshare+bwrap; skips w/ 77)
bash tests/test-installer-freeipmi.sh           # installer freeipmi block: set -u safety, edge-index-only, repo.key reconstruct
bash tests/test-installer-enrollment-probe.sh   # installer mTLS probe: verified/stale/inconclusive status and credential preservation
Rscript --vanilla tests/test-site-config.R       # site.yml/env precedence + accessors
```

### Sanity check

Mission Control Pro appearance checks use the Playwright module and Chromium
provisioning discovered by `bin/cops-ui-verify` (`NODE_PATH` and
`COPS_UI_BROWSER`). On this host both live under the labdata harness —
export before running the `node`/`Rscript` checks directly:

```bash
export NODE_PATH=/mnt/labdata/cops-work/ui-harness/node_modules
export COPS_UI_BROWSER=/mnt/labdata/cops-work/ui-harness/browsers/chromium-1134/chrome-linux/chrome
```

```bash
node tests/test-theme-appearance.js             # preference/prepaint/keyboard/dynamic appbar
node tests/test-mission-control-css.js          # actual CSS cascade, palettes and AA contrast
node tests/test-admin-row-menu.js               # pointer/keyboard menus, native/fallback, modal/remount cleanup
node tests/test-mission-control-url-state.js    # real admin delegation, URL state and unsaved guards
Rscript --vanilla tests/test-mission-control-renderers.R # actual contrast/topology/auth/PDU markup + browser
Rscript --vanilla tests/test-mission-control-collection.R # async presentation lifecycle and permission cleanup
Rscript --vanilla tests/test-mission-control-collection-process.R # actual bootstrap cancellation and descendant cleanup
./bin/cops-ui-verify --driver mission-control-roles.js # isolated viewer/operator rendering + API gates
./bin/cops-ui-verify --driver mission-control-inventory-edit.js # isolated placement/save/reload/CSV
./bin/cops-ui-verify --driver mission-control-pdu-persistence.js # canonical edit preserves configured rails + SNMP drawer
./bin/cops-ui-verify --driver mission-control-admin-resources.js # driver prepares guarded all-bound metadata fixture, then exact fields/worker cleanup
python3.12 tests/ui/cache-preview-assets.py       # cache exact source-referenced public PNG with provenance/hash before sealed fixture
COPS_TEMPLATE_PROOF_PHASE=after ./bin/cops-ui-verify --driver mission-control-templates.js # selection/HTML/text/sandbox, four widths, zoom and native scrolling; no mail sent
COPS_UI_RESULTS=<scratch> ./bin/cops-ui-verify --driver api-auth-policy.js # /api/v1 auth-mode/access-state policy parity + Fleet 503 banner/Retry in both themes; COPS_UI_RESULTS relocates evidence off a full /
```

The Collection resources driver invokes `tests/ui/mission-control-collection-seed.R`
with the harness WORK path before browser reads; an ordinary mixed fixture
without that preparation encounters the unchanged failure-tally defect. Its
independent post-harness PID/start/marker audit is retained in
`tests/ui/results/mission-control-admin-resources/run.sh` and
`harness-cleanup.json` in the evidence bundle. The sealed Templates fixture
uses `--disable-site-isolation-trials` for genuine cached image interception
and disables trace snapshots; production browser isolation is unchanged and
default-isolation email-resource loading is not verified by this fixture.

The before/after workspace screenshot procedure and source parity inventory
are documented in `docs/mission-control-pro-parity.md`.

```bash
./bin/cops-sanity-check
```

Exit codes:

| Exit code | Meaning |
| --- | --- |
| `0` | Overall PASS |
| `1` | Overall WARN (no FAIL) |
| `2` | Overall FAIL |

### Live operations are not verification

Software verification never requires live-node checks — it is
complete on automated fixture evidence against `main` (parse, unit,
API/integration, browser fixture, software-wide regression, sanity).
A live operation happens **only** when the operator explicitly
requests one as a separate action — it is never a
software-verification gate — and then only on the one named node
with explicit authorization; never combine change+restart+verify
into one live command.  When such an operation is authorized,
observe: asset resolution, canonical identity, BMC-IP
reconciliation, inventory state, live agent status/version, resolved
profile + profile mode (detection evidence stays in
diagnostics/provenance), heartbeat freshness, agent detail endpoint,
paginated table row, lazy detail fetch, per-node jobs, no duplicate
asset, no stale identity/profile.  CPU nodes must not flip to GPU on
Matrox/ASPEED/BMC graphics alone.  Observations stay lightweight
(latency, response size, job transition timing) — no floods, no
concurrency benchmarks.  Success on one node does **not** authorize
fleet rollout — that requires separate approval.

## Configuration (single source of truth)

- `R/site.R` / `cops_site()` is the canonical deployment/runtime configuration
  boundary.  Precedence: built-in `COPS_SITE_DEFAULTS` < `config/site.yml`
  (`$COPS_SITE_CONFIG`, then `<cwd>/config/site.yml`) < `COPS_*` environment
  variables.  Do not add new `Sys.getenv()` reads outside `cops_site_env()` —
  register the env var there and read `cops_site()$key` or an accessor.
- Accessors: `cops_agent_port()` (agent/edge port; `COPS_AGENT_PORT` >
  `COPS_EXPORTER_PORT` alias > site.yml `agent_port`), `cops_config_file()`
  (paths under `config_dir`), `cops_mgmt_edge()` (agent edge URL advertised
  to clients — `COPS_MGMT_EDGE` > non-wildcard `COPS_AGENT_EDGE` >
  `COPS_MGMT`/site `mgmt` name + edge port > site.yml `mgmt_edge`; a
  wildcard bind spec like `0.0.0.0:3836` is never advertised),
  `cops_registry_path()` in `R/identity/identity_registry.R`
  (`COPS_AGENT_REGISTRY` > `site$lib_dir/agent-registry.sqlite`).
- Auth store pairing: `cops_auth_db_path()` (`COPS_AUTH_DB` > site
  `auth_db`) holds authorization state; `cops_auth_runtime_db_path()`
  (`COPS_AUTH_RUNTIME_DB` > **env-`COPS_AUTH_DB`-adjacent** > site
  `auth_runtime_db` > `dirname(auth_db)/runtime.sqlite`) holds sessions +
  rate-limit events.  Any harness that env-pins `COPS_AUTH_DB` must either
  set `COPS_AUTH_RUNTIME_DB` or accept the adjacent default — otherwise
  session writes escape to the production runtime DB.  `bin/cops-api`
  mirrors the same precedence.
- `bin/cops-api` reads the same `config/site.yml` with a minimal flat parser
  (`_site_conf`) for `mgmt`, `mgmt_priv_domain`; `COPS_MGMT`,
  `COPS_MGMT_PRIV_DOMAIN`, `COPS_SITE_YML` override.  `packaging/agent-repo/install.sh`
  placeholders `__COPS_MGMT__`, `__COPS_MGMT_IP__`, `__COPS_MGMT_DOMAIN__`
  are substituted by the edge when served.
- Busy UI: action buttons opt into immediate client feedback via
  `cops_action_button()` (emits `data-cops-busy="action"`); `www/action-busy.js`
  selects that attribute — no per-button id list.  Server-side
  `cops_set_busy()` remains authoritative for the operation lifecycle.
- Long-running actions (power, Slurm drain/resume, host reboot/shutdown) run
  as detached background jobs (`cops_start_background()` + poll helpers in
  `R/api_client.R`); never block the Shiny event loop on agent HTTP or
  FreeIPMI sessions.

## Profile, placement and theme invariants

- **Profile is the single classification concept.** `R/profile_registry.R`
  owns `COPS_PROFILES` (key/label/rack-kind/agent-capability/color) and
  `cops_profile_normalize()` — the only alias resolver.  Normalize at every
  boundary (enroll, heartbeat, set-profile, batch jobs, commission,
  inventory import).  `auto` is a policy/mode, never a profile; `compute`
  is never an operator-facing choice.  Hostname patterns never infer a
  profile — blank falls back to `auto` (unresolved).  `vm-guest`,
  `hypervisor` and `generic` are retired classifications (schema v17)
  that fold to `auto` at every boundary — they never appear in
  selectors; virtualization evidence (`virt_json` / heartbeat
  `virtualization` block) is pipeline B and drives the VM tab
  independently of profile.  The UI shows ONE Profile
  column; detected/effective/mode live in the Identity card's
  PROFILE DIAGNOSTICS group only (see `.agents/skills/cops-profile-contract`).
  ALL profile token tables live in the registry — the membership
  predicates (`cops_profile_is_known/is_managed/is_infra`), the
  inventory-file tolerance spellings (`COPS_PROFILE_IMPORT_SYNONYMS` —
  never honored at service boundaries), and every derived vector
  (`COPS_PROFILE_KIND`, `COPS_RUNTIME_PHYSICAL`, `COPS_INFRA_CLASS_MAP`,
  `COPS_TYPE_PROFILE`); no second `synonyms`/token map may exist in an
  importer or validator (`tests/test-profile-contract.R` greps this).
- **Placement truth is `rack_placements`** (registry schema v15).  The
  database owns rack/RU/height: one `rack_placements` row per placed
  asset joined to `assets`.  `inventory_rows` is a transactionally
  rebuilt *projection* of that join — a read model, never the
  authority.  `racks.csv` is a controlled **export/import** artifact
  (`hostname,KH,RU,H,bmc_ip`, commissioned placements only), written
  atomically by `cops_racks_csv_export()` and never read for placement
  truth.  Every write funnels through `cops_inventory_mutate()`
  (`R/inventory_live_sync.R`); RU-span overlap is rejected inside the
  write transaction.  `cops_asset_is_racked()` / `cops_asset_placement()`
  are the authoritative predicate; `assets.inventory_state` and
  mirrored `assets.rack/ru/height` are caches, never truth.  Lifecycle
  is `discovered`/`commissioned`/`decommissioned` (legacy
  `retired`/`merged` are parked synonyms — never exported, never
  auto-placed, never resurrected by a frame write).
  **No-BMC exception:** an agent reporting no BMC address binds an
  unplaced record by canonical hostname *only when both row and asset
  carry no BMC key*; hostname never substitutes for a BMC match and
  never binds a BMC'd agent (see `.agents/skills/cops-placement-truth`,
  `.agents/skills/cops-inventory-live-truth`, `docs/inventory-canonical.md`).
- **Auto-detection is hardware-evidence only (detector v3).**
  `agent/cops_agent/profile_detect.py` resolves `gpu` from independent
  local providers — numeric sysfs PCI (primary), numeric `lspci -Dn`,
  `nvidia-smi -L`/query, `/proc/driver/nvidia/gpus`, NVIDIA DGX/HGX DMI
  platform — deduped by normalized PCI bus ID.  Vendor ID alone is not
  evidence (NVSwitch/bridge/NIC excluded); Matrox/ASPEED stay display
  inventory; a broken/absent driver never demotes PCI hardware; total
  probe failure drops confidence to low (hysteresis protects known GPUs).
  Verified accelerators outrank bay-occupancy storage.  Bump
  `DETECTOR_SCHEMA_VERSION` whenever detection rules materially change —
  stale schemas invalidate persisted detection at startup and re-run it
  (see `.agents/skills/cops-profile-contract` AUTO-DETECTION).
- **Theme persistence.** `color_scheme$profiles` is the canonical
  categorical section; reads migrate `profiles → node_types →
  colors$hardware`, writes emit `profiles` only.  Palette hues are
  name-anchored (registry additions never shift stored colors); preset
  comparison normalizes aliases/case/order.  `cops_profile_color()` is
  canonical; `cops_type_color()` is a deprecated alias.  Preset changes
  must repaint the editor preview immediately and refresh runtime globals
  via `cops_refresh_color_globals()` (see `.agents/skills/cops-theme-persistence`).

## Shared confirmation overlay

- ALL destructive/sensitive user actions confirm through
  `cops_browser_confirm()` (`R/browser_confirm.R` + `www/confirm-modal.js` +
  `www/styles.css`) — a custom overlay that stacks ABOVE the node drawer.
  Never `showModal()` for confirms: Shiny owns a single `#shiny-modal`
  container and a second showModal would replace the drawer.  Inline
  confirmation cards are prohibited.
- Server contract: stage a `pending_action()`/dedicated reactive with a
  `nonce = cops_confirm_new_nonce()` (64-lower-hex — it doubles as the power
  evidence nonce, `cops_power_confirmation_validate` requires that format);
  the overlay echoes it as `payload$nonce`; the dispatch observer calls
  `cops_confirm_ok()`, re-checks capability, then consumes staged state
  BEFORE executing (replay/forgery = no-op).  Server drives dismissal
  (`cops_confirm_dismiss`) or re-enable on validation failure
  (`cops_confirm_reenable`) — CONFIRM disables buttons + spins client-side.
- `capture = c("input_id", ...)` pulls values out of `body` inputs into
  `payload$values` (e.g. retire reason/ack).
- Results are notifications/Jobs, never another dialog.

## DT empty-state rule

- NEVER let a `renderDT`/`renderDataTable` emit `NULL` or a zero-column
  `data.frame()`: DT serializes those as `{x: null}`; `datatables.js`
  reads `data.lazyRender` before its null check, so replaying a cached
  `{x:null}` value inside a hidden tab throws and leaves every later
  output permanently unbound.  Return a named-column frame instead —
  `DT::datatable(data.frame(Note = character(0)))` is the convention.

## Agent installer publishing

- `packaging/agent-repo/install.sh` is the ONE authoritative source; the
  served artifact is `agent-repo/files/install.sh` published by
  `bin/cops-repo-publish` (embeds `COPS_INSTALLER_GIT_SHA` /
  `COPS_INSTALLER_SHA256`, atomic temp→rename).  cops-api checks sync at
  startup (self-heal republish) and at every `GET /cops-agent.sh` —
  stale/missing → `503 installer_out_of_sync`, never old bootstrap code.
- The installer is Bash (arrays for every `curl` arg list) — invoke it with
  `bash`, never `sh`.  Deployments publish through the `release-publish`
  API action; `tests/test-fresh-node-e2e.sh` exercises the served artifact.
- pip verifies the edge CA via `PIP_CERT=/etc/cops-agent/ca.crt` —
  `REQUESTS_CA_BUNDLE` is a `requests`-library var that pip ignores;
  every CA export site carries both (compt360 `CERTIFICATE_VERIFY_FAILED`,
  2026-12).  The pinned venv-pip wheels live vendored in
  `packaging/agent-repo/wheels/` (sha256-pinned in `VENDORED_WHEEL_SHA`);
  `cops-repo-publish` stages them into `pypi/packages/` on every publish
  path and install.sh sha256-verifies the fetched wheel before install.

## Multi-fabric edge path selection (measured, pinned)

- The edge name may resolve to several addresses across fabrics (multi-A
  DNS, stale records).  The installer's embedded selector and
  `agent/cops_agent/netselect.py` `probe_edge_path()` TCP-probe **every**
  resolved edge IP through **every** eligible local source address —
  subnet membership alone is never trusted to imply reachability.
  ANY up, non-loopback interface is eligible — Ethernet, `ib*`/fabric,
  and storage NICs alike; a routed (off-subnet) edge is valid when a
  source-bound connect succeeds.  There is no application-side
  interface/CIDR policy (`COPS_MGMT_INTERFACES`/`COPS_MGMT_CIDRS`/
  `mgmt_*` retired) — upstream network ACLs own source restrictions.
- Ranking: the proven/pinned address first (hysteresis — a working path
  never flaps on probe noise), then application-probe-verified paths,
  then lowest connect latency, then a deterministic interface/address
  tie-break — never DNS order, never MTU bias.  A failed path is demoted
  via `avoid_ips` and the heartbeat re-probes alternatives without an
  agent restart (`edge_unreachable` only when nothing answers).
- The proven `edge_ip` is pinned for the whole install via per-request
  `curl --resolve` (fetch→begin→claim→wheels→enroll) — begin and claim
  can never land on different fabrics (the `bootstrap claim FAILED —
  edge unreachable` regression).  The pip index uses the IP literal
  (edge cert IP SANs).  `edge_ip:` persists in `agent.yml`.
- Runtime: `agent/cops_agent/edgeconn.py` is the urllib `--resolve`
  equivalent (TCP to the literal, SNI/verify on the name) used by
  `heartbeat.py`, `mgmt_ca.py`, `enroll.py` (`COPS_AGENT_EDGE_IP`).
  Each heartbeat re-probes and re-pins — a stale `edge_ip` self-heals.
  The staged updater pins its pip index + mgmt-CA refresh the same way
  (`cops_updater/jobs.py`, `$JOBS/<req>.env` carries `EDGE_IP`).
- Operator action (NOT repo code): fleet `/etc/hosts`/DNS records that
  still pin the management name to a retired fabric address must be
  fixed — probing cannot manufacture a route to an address that does
  not answer.

## Collection leases, generations and snapshot freshness

- Writer coordination uses per-scope lock dirs under `COPS_COLLECTION_DIR`:
  `.collect.lock` (agent node sweep, FETCH DATA, single-node refresh, live
  SEL), `.collect.lock.slurm` (Slurm/jobs cycle), `.collect.lock.merge`
  (merge/publish).  Scopes are independent — a Slurm refresh can publish while
  the node scope is held.
- `bin/cops-refresh` runs two cadences: the fast Slurm cycle plus the slower
  agent node sweep (`cops-collect --nodes`, gated by `state/agent.json`
  freshness).  There is no "full IPMI/SSH cycle" — managed-node telemetry is
  the agent API fan-out only.
- Each lock dir carries `lease.json` written by
  `cops_collection_lease_write()`: `run_id`, `pid`, `pid_start_time`,
  `process` (identity), `source`, `phase`, `origin`, `hostname`,
  `started_at`, `heartbeat_at`.  Validity = dir + lease, live PID,
  `/proc` start-time match (PID-reuse proof), collector identity, heartbeat
  younger than `COPS_COLLECTION_LEASE_TTL` (default 600 s, min 30 s).
- `origin` is `"interactive"` (operator-waited work: FETCH DATA, drawer
  refresh, live SEL) or `"scheduled"` (the supervised `bin/cops-refresh`
  daemon cycle, which exports `COPS_COLLECTION_ORIGIN=scheduled`).
  `cops_collection_origin()` normalizes anything else to `"interactive"`;
  a legacy pid-only lock is also treated as interactive.  This follows the
  local `Sys.getenv` tuning-knob convention in `R/collect.R` — it is not a
  `cops_site()` key.
- Badge contract (`cops_snapshot_badge_state()`, pure helper in
  `R/collect.R`): **SYNC** = an interactive collection/publication is in
  flight; **STUCK** = a lease heartbeat aged out; **LIVE** = only scheduled
  background cycles (or nothing) — these surface as per-source RUNNING chips
  instead of globally freezing the badge.  `cops_collection_status()` adds
  `foreground`/`background`/`stuck` alongside the diagnostic `state`/`active`.
- `merged/generation.json` is the semantic snapshot version, written LAST by
  `cops_merge_collection()` (nodes -> RDS -> JSON -> marker).  Readers version
  on `generation_id`, not mtime/size; the `cache_info` poller checkFunc and
  `cops_cache_file_id()` include it.  The RDS companion is only served when
  its generation matches the marker; an RDS that lags `all.json` past the
  write window falls back to the JSON parse rather than freezing the view.
- Inspection tools: `bin/cops-lease-check <lock_dir> [ttl]` (PID-reuse-aware
  lease validation, no R startup), `bin/cops-collect collection-status`
  (aggregate lease view), `./bin/cops-ui-verify` (mock Playwright harness;
  `--live` is explicit-only, strictly read-only).

## In-process browser API + paged tables

- `app.R` exposes `ui <- function(req)`: `/api/v1/*` returns JSON
  `httpResponse` from `cops_http_api()` (`R/http_api.R` — session auth,
  capability gates, `{ok,data,page,meta}` envelope, ETag, `Server-Timing`,
  `/api/v1/metrics`); other paths render the app page.  Reads hit SQLite
  in-process — no collector subprocess on the hot path.
- **`shinyApp()` defaults `uiPattern = "^/$"`** — without
  `uiPattern = "(?:/api.*|/)"` in `app.R`, `/api/v1/*` never reaches
  `ui(req)` and httpuv answers 404.  In-process tests mask this; only
  real HTTP exercises it.
- Cursor pagination lives in `R/pagination.R` (HMAC-signed keyset
  cursors, `NULLS LAST`, numeric type preservation); read models in
  `R/read_models.R` (`inventory_rows` projection — since schema v15 a
  transactional rebuild of `assets ⋈ rack_placements`, with
  `hostname_nat` natural-sort key).  Full doc:
  `docs/backend-performance.md`.
- Agents/Inventory/Jobs tables fetch bounded pages via
  `www/cops-api-client.js` + `www/cops-paged-table.js` (cursor stack,
  selection across pages, same-cursor polling of active jobs).
  External filter inputs bind via **jQuery-delegated** document
  handlers — selectize `selectInput` changes are jQuery-only
  `trigger('change')` events a native listener never sees.

## Deployment transport + drift audit

The repo working tree lives on the **dev host** (lab4t `/opt/COPS`). CT 100
`cops-core` runs on the `cops-mgm1` hypervisor. **Two separate `/opt/COPS`
copies exist on mgm1**: the hypervisor's own staging mirror AND the
container's deployed tree — neither is this repo.

- **`pct push` reads the hypervisor's filesystem.** `ssh cops-mgm1
  "pct push 100 /opt/COPS/x /opt/COPS/x"` pushes *mgm1's mirror copy*, not
  the repo's. Only use it right after syncing the mirror
  (`rsync -a /opt/COPS/ cops-mgm1:/opt/COPS/` — run before EVERY push).
- **Direct deploy (preferred):** stream repo bytes into the container —
  `tar -czf - -T list | ssh cops-mgm1 "pct exec 100 -- tar -xzf - -C /opt/COPS"`.
- **Audit after every deploy:** `bin/cops-deploy-audit` — compares sha256
  of the whole deployable set inside CT 100 vs the working tree;
  `bin/cops-deploy-audit --sync` pushes every DRIFT/MISSING path via the
  tar stream. Prints `IN SYNC` when deployment is latest. Prod-owned
  paths (`config/`, `deploy/`, `data/`, `backups/`, binary payloads) are
  excluded by design.
- After file changes: `systemctl restart cops-app` inside CT 100
  (`ssh cops-mgm1 "pct exec 100 -- systemctl restart cops-app"`), then
  `bin/cops-deploy-audit` must print `IN SYNC`.

## Services

```bash
sudo systemctl restart cops-hpc-ops-shiny cops-hpc-ops-websockify cops-hpc-ops-tunnel
systemctl is-active cops-hpc-ops-shiny cops-hpc-ops-websockify cops-hpc-ops-refresh cops-hpc-ops-audit-tailer cops-hpc-ops-api cops-hpc-ops-tunnel
```

- Backend API: `bin/cops-api` → `cops-hpc-ops-api.service`, `127.0.0.1:8000`,
  `X-COPS-Token` from `COPS_API_TOKEN` or `/etc/cops-hpc-ops/api.token`.
- Node agent: `bin/cops-agent` (the COPS Target Agent), port 3835
  (`COPS_AGENT_PORT`/`COPS_EXPORTER_PORT`); `bin/cops-exporter` is a
  compatibility wrapper.  Serves legacy `GET /`, `/slurm`, `/health`,
  `/telemetry` plus structured `/api/v1/*` endpoints and the agent
  endpoints (`/api/v1/agent/*`, `/api/v1/slurm/identity*`).
  POST actions (Slurm drain/resume) need `X-COPS-Token` from
  `COPS_EXPORTER_TOKEN` or `/etc/cops-hpc-ops/exporter.token` — the agent
  SEL/power POSTs are retired (SEL is OOB-only) —
  see `docs/api-migration.md` and `docs/target-agent.md`.

## Audit log tailer

- Service: `cops-hpc-ops-audit-tailer.service`
- Unit path: `/etc/systemd/system/cops-hpc-ops-audit-tailer.service`
- Script: `bin/cops-audit-tailer`
- Reads: `<COPS_AUDIT_LOG>`
- Emits formatted lines to stdout/journal with `SyslogIdentifier=cops-audit`

```bash
journalctl -t cops-audit -f                        # follow audit log live
journalctl -t cops-audit SESSION=<session_id>      # filter by session
journalctl -t cops-audit _AUDIT_ACTION=login       # filter by action (if structured logging is enabled)
```

## Logs

```bash
journalctl -u cops-hpc-ops-shiny -f
journalctl -u cops-hpc-ops-refresh -f
journalctl -u cops-hpc-ops-websockify -f
```

## Notifications

- Active config is `config/notifications.yml`. It is loaded by
  `cops_load_notification_config()` before any mail is sent.
- Built-in event rules are rendered in **Config > Notifications > Settings &
  Routing > Built-in Event Feeds**. Toggling a rule updates
  `config/notifications.yml` via `cops_save_notification_config()`.
- `maintenance_actions`, `power_actions`, and `audit_alerts` are the newest
  action-driven rules. They gate email for drain/resume, IPMI power, and
  `cops_audit_log()` events.
- `workload_alerts` routes category `WORKLOAD` (login-node workload
  findings from `R/workload_policy.R`) to `workload_policy_alert`
  templates (text + `www/brand/email/workload-policy-alert.html`).
  Dry-run policies store `SUPPRESSED` events only; recoveries reuse the
  shared `RECOVERY` path.
- Branded HTML templates live under `www/brand/email/` and are registered in
  `R/zzz_brand_email.R`. Each body uses the shared severity-band + facts-table
  layout, a single-column ≤560px structure, and the "Accepted by local
  sendmail — not a delivery confirmation" footer.
- The rule editor is a ten-step wizard with a context-aware scope selectize
  (`cops_rule_scope_choices()`, stored values preserved, multi-select only
  for `nodes`/`clusters`), typed threshold inputs carrying the metric unit,
  a step-8 mail preview, and `cops_rule_explain()` diagnostics on the detail
  panel. Scope values remain comma-separated strings in the DB.
- Config → Notifications → Templates (`notifications:manage`) previews
  templates with `cops_notify_template_samples()`; test sends stay locked to
  `cops_notify_send_test()` and the authorized test recipient.
- Outbox `SENT` is presented as "Accepted by sendmail" — local handoff, never
  a delivery guarantee.
- The outbox is processed by `bin/cops-notify process`, normally driven by the
  `cops-hpc-ops-notify.timer`/`cops-hpc-ops-notify.service`. Running it from
  `bin/cops-refresh` after each collection cycle is a compatibility opt-in
  controlled by `COPS_NOTIFY_AFTER_REFRESH=1`.

## Console / noVNC URLs

- `R/zz_console.R` now returns a relative noVNC path (`kvm/vnc.html`) without a hostname.
- `www/sol_terminal.js` resolves the iframe URL against `window.location` and constructs the WebSocket `path` including any reverse-proxy base path (e.g., Open OnDemand `/pun/dev/cops/`).
- `app_server.R` passes `session_id` to the browser so the noVNC token can be appended in the browser.
- `cops_console_start()` also puts the node name in the popup toolbar title.
- Legacy `COPS_TLS_HOSTNAME` and `COPS_FND_PORT` are no longer used for noVNC URLs.

## Console / SHM

- `x11vnc` is invoked with `-onetile` in `R/zz_console.R` to limit MIT-SHM segment use.
- If many console sessions fail to start, check `ipcs -m` for SHM exhaustion; `kernel.shmmni` defaults to 4096.
- Console tokens live in `<COPS_CONSOLE_TOKEN_FILE>`.

## Console types / VNC

- Canonical console types: `ssh`, `sol`, `bmc_web`, `vnc`.  `idrac`/`bmc`
  normalize to `bmc_web`; `kvm` is a deprecated alias that resolves to
  `vnc` and fails `vnc_not_configured` when no VNC profile exists — never
  `bmc_web`.
- `vnc` = native `vncviewer` on the management host → the BMC's real VNC
  endpoint (`<verified-bmc>::<profile vnc port>`) on a dedicated Xvfb
  display → x11vnc → websockify → noVNC popup.  The VNC password resolves
  from the bound credential profile's `vnc{enabled,port,password}` block
  into a per-session `.<sid>.vncpw` file (mode 0600, unlinked at teardown)
  — it never reaches the browser, argv, Jobs, logs, or audit.  The file
  holds the standard VNC obfuscated form (DES-ECB of the NUL-padded
  8-byte password under fixed key `e84ad660c4721ae0`, identical to
  `vncpasswd`/`x11vnc -storepasswd` output) written by
  `cops_vnc_write_password_file()` via `openssl enc` on stdin — TigerVNC
  `-passwd` rejects plaintext.
- Session meta lives in `.<sid>.meta` next to the token file (display +
  rfb port + type) — the paste path and teardown read it.
- Session teardown kills are scoped to the session: x11vnc by rfb port,
  Xvfb/xterm/vncviewer by display, Chromium by the per-session
  `--user-data-dir=…/.chromium-<sid>` argv marker.  NEVER `pkill
  chromium-browser` broadly — the operator's own browser and other
  sessions' Chromium share the binary name.
- VNC paste (`Shift+Insert`/`PASTE TEXT`): `input$console_vnc_paste` →
  `cops_svc_console_paste` → `cops_console_vnc_paste` → `xdotool`
  keystroke injection into the session's own X display.  Payload is
  ephemeral (byte-count audit only); `console_paste_max_bytes` /
  `console_paste_key_delay_ms` in site.yml tune it.  `xdotool` missing →
  honest `paste_tool_missing`.

## Git

- Placement truth is `rack_placements` in the agent registry; `inventory_rows` is a rebuilt projection. `config/racks.csv` is a controlled `hostname,KH,RU,H` export/import boundary — written atomically via the `csv_sync_events` outbox after committed placement changes, never read for placement truth. Runtime/discovered facts live in the agent registry, snapshots and provenance.

## API-first architecture (target state)

- Normal COPS operation now goes through the internal COPS API (`R/api/*`) and
  service layer (`R/services/*`).  Adapters exist for monitoring, Slurm, BMC,
  and console.  Direct SSH/pdsh/SCP/rpms are no longer automatic fallbacks.
- `bin/cops-exporter-install`/`bin/cops-exporter-standalone` (SSH/SCP
  bootstrap) are deleted — node bootstrap is `install.sh` over the keyed
  pip index, run manually by the operator on each node (`--migrate`
  for the RPM-fleet transition); enrollment is repo-key based under
  Config > Infrastructure > Agents.  `bin/cops-agent-deploy` (fleet SSH
  rollout) is retired — install/migrate is manual operator work only.
- `cops_transport_ssh()`/`COPS_USE_TRANSPORT_SSH` are deleted — the
  legacy SSH collection transport is gone entirely (API-first; SSH stays
  for the interactive console and manual operator bootstrap only).
- New backend integration endpoints are configured in `config/integrations.yml`
  and loaded by `cops_load_integrations()` in `R/api_client.R`.
- New `R/monitoring_integration.R` module provides the "Monitoring Integration"
  admin page data and Shiny UI; it only verifies exporter connectivity.
- New canonical permission list lives in `R/auth/permissions.R`; audit helpers
  live in `R/audit/audit_logger.R`; snapshot/app cache helpers live in
  `R/cache.R`.
- SSH remains available only for the interactive Console/Terminal feature
  (`console.open` permission, `R/services/console_service.R`).

### Migration table (summary)

| Existing feature | Current transport | New transport | Required change | Status |
| --- | --- | --- | --- | --- |
| Node telemetry | `cops-collect-http` (agent HTTPS) | same | none; HTTPS is default | Migrated |
| Node SSH probe (`cops_collect_ssh`) | pdsh/SSH | Target Agent API | **deleted** — `bin/cops-collect-one-node`/`cops-collect-parallel`/`COPS_SSH_PROBE` removed; `--ssh`/`--ipmi` refuse with a retirement error; `cops-collect --nodes` is the agent sweep | Removed |
| Slurm data | exporter `GET /slurm` | same | none | Migrated |
| Slurm drain/resume | exporter `POST /api/v1/slurm/nodes/{n}/{action}` | same | none | Migrated |
| Hardware power/SEL | agent in-band (retired+purged) | management-side FreeIPMI OOB (`bin/cops-oob-collect`, `cops_oob_exec`, CopsSelService) | in-band removed entirely — no agent lane, no fallback; honest `unreachable` on LAN loss | Purged |
| Console/Terminal | direct SSH/tmux | `R/services/console_service.R` | requires `console.open` permission | Migrated |
| Agent installation | `bin/cops-exporter-install` pushed binary/service | `install.sh` pip bootstrap (manual, per-node) | deleted; keyed pip index + `cops-agent setup` enrollment | Migrated |
| Legacy SSH transport | `cops_transport_ssh()` | deleted | none — API-first only | Removed |
| Agent update fallback | `agent-update-manual` / `COPS_AGENT_UPDATE_SSH_FALLBACK` | none | classified `error_code` + operator `install.sh --migrate` | Removed |

### New source files (load order in `R/app_sources.R`)

`R/auth/permissions.R`, `R/audit/audit_logger.R`, `R/cache.R`,
`R/services/monitoring_service.R`, `R/services/slurm_service.R`,
`R/services/bmc_service.R`, `R/services/console_service.R`,
`R/api/api_server.R`, `R/api/routes_nodes.R`, `R/api/routes_metrics.R`,
`R/api/routes_slurm.R`, `R/api/routes_bmc.R`, `R/api/routes_console.R`,
`R/monitoring_integration.R`, `R/network_topo_graph.R`,
`R/services/ssh_ca_service.R`, `config/integrations.yml`.

### Target Agent platform (evolved from cops-exporter)

- Agent package: `agent/cops_agent/` (Python 3.6, EL8-compatible; no
  dataclasses/walrus).  Launchers: `bin/cops-agent`, `bin/cops-updater`;
  `bin/cops-exporter` is now a compatibility wrapper.
- `cops-updater` is a root HTTPS+mTLS daemon (`:3837`) with a FIXED
  operation table: `agent.update`/`updater.update` (staged transient
  systemd units over `cops_updater/stager.py`, a journaled state
  machine — STAGING → PACKAGE_VALIDATING → EXISTING_INSTALL_CHECK →
  ALREADY_CURRENT|INSTALLING|REPAIRING → IMPORT_VERIFYING →
  DISTINFO_RECONCILING → RESTARTING → SERVICE_VERIFYING →
  PROFILE_STATE_RESET → PROFILE_DETECTING → PROFILE_RECONCILING →
  HEARTBEAT_WAITING → COMPLETED; healthy same-version installs skip pip
  entirely, corrupt same-version installs repair via
  `--ignore-installed` — never a normal uninstall), `host.reboot`,
  `host.shutdown`, `agent.set_profile`.  Job records persist in
  `/var/lib/cops-updater/jobs`.  It never accepts shell strings; new ops
  require code changes.  The agent delegates `/api/self-update` and the
  legacy `/api/v1/agent/actions/*` endpoints to it over loopback mTLS.
- Identity subsystem: `R/identity/{identity_registry,identity_resolver,
  identity_correlation,identity_discovery}.R` + `R/asset_lifecycle.R` —
  SQLite registry (`COPS_AGENT_REGISTRY`, default
  `/var/lib/cops/agent-registry.sqlite`) with `asset_id`, kinded aliases,
  provenance, and append-only `asset_history` (temporal inventory).
  There is no identity-conflict runtime: the agent is authoritative and
  losing values are skipped.  `cops_asset_scope()` is the single
  active-scope contract (in_inventory OR live agent, minus
  retired/merged).  Retired assets never auto-recommission — only
  `cops_asset_recommission()` reactivates them; a retired asset is
  excluded from the racks.csv export entirely (it is never exported or
  auto-placed).
- `R/agent_store.R`: enrollment tokens (one-shot, sha256-stored), COPS CA
  signing, heartbeats, fleet, update jobs, releases.
- Services: `R/services/{agent_service,agent_update_service,
  identity_service,host_action_service,vm_service}.R`; routes in
  `R/api/routes_{agents,agent_updates,identity,host_actions,vm}.R`.
- `cops_resolve_node()`, `cops_node_cluster()`, Slurm maintenance, SSH
  console and `cops_ssh_term_start` resolve through the identity layer
  only: direct key → registry aliases/canonical names → NULL.  Naming
  transforms (`cops_slurm_name()`/`cops_legacy_name()`/prefix heuristics)
  are removed; `cops_bmc_map_migrate()` binds bmc_map.txt to assets.
- `bin/cops-collect` gained `agent-*`/`identity-*`/`release-*` subcommands
  plus `rollout-tick` (reconciles open update/profile jobs once per
  refresh cycle — updates are operator-dispatched only, never automatic); `bin/cops-api` gained `/api/v1/agents*` +
  `/api/v1/identity/*` routes and forwards `Authorization: Bearer` into
  the enroll payload.
- pip packaging: `packaging/pypi/<dist>/pyproject.toml` holds per-dist
  metadata; `bin/cops-repo-publish` builds `cops-agent` + `cops-updater`
  wheels straight from `agent/` (dependency-free zip+dist-info — the
  build host has no setuptools) and regenerates the PEP 503 index under
  `<repo>/pypi/`.  systemd units live in `agent/cops_agent/units.py`
  (single source — `cops-agent setup`/`cops-agent units` writes them).
- Enrolled agents serve **HTTPS only** on 3835 (plain http resets).
  `cops_agent_scheme()`/`cops_agent_url()` pick http vs https per asset;
  `cops_agent_tls()` returns `ca` + the `CN=cops-mgmt` client cert that
  authenticates management POSTs (enrolled agents have no action token).
  These helpers live in `R/api_client.R` (with `exists()` fallbacks) —
  agent-facing call sites must not depend on `agent_store.R` being loaded.
  `nzchar(NA)` is TRUE — always guard `cops_registry_str()` results with
  `!is.na()` before `nzchar()`.
- Agent capabilities: the agent reports a JSON **array** of dotted names
  (`["agent.update","vm.read"]`) — `fromJSON` gives an atomic vector, never
  `caps$field` on it.  `cops_agent_capabilities()` normalizes array→named
  logical list (plus group rollups); object form is also accepted.
- `agent_version()` order: env → pip dist metadata (`cops-agent`
  dist-info; py3.6-safe fallbacks) → `/usr/share/cops-agent/VERSION`
  (legacy installs) → repo VERSION → `/opt/COPS/VERSION`.  The repo
  VERSION is the COPS *app* version — it must stay behind the package
  stamp or co-located installs misreport.
- No `cops-agent` service account: both `cops-agent.service` and
  `cops-updater.service` run as root; node images that purge local
  accounts no longer kill the agent.
- Agent edge listener: `COPS_AGENT_EDGE` (`0.0.0.0:3836` in
  `/etc/cops/cops.env` — wildcard bind so both mgmt fabrics answer;
  `hpcmgmt1t`/`192.168.223.215` is the fabric nodes reach) — HTTPS via a
  CA-signed server cert (`agent-ca/edge.{crt,key}`, SAN covers bind IPs +
  hostnames + `copsmgmt`), dual-stack TLS sniffing so plain-http still
  answers.
  Open routes: `/install.sh` (`/cops-agent.sh`), `/api/v1/agents/ca`
  (`/ca.crt`), enroll/heartbeat POSTs, read-only `/api/v1/commands`
  whitelist.  **pip index is key-gated**: `/pypi/*` requires a valid `repo_keys`
  entry — presented as HTTP Basic password
  (`https://cops:<key>@host:3836/pypi/simple`, how pip sends userinfo),
  Bearer, or `?key=`; checked by `bin/cops-api` against sqlite directly.
  Nodes pin the enrollment CA via `PIP_CERT`.
- Credentials are separated: repo keys (`repo-<hex>`) unlock the pip
  package index ONLY (mint in Agent Management → Enrollment or
  `cops-collect repo-key-create`; unlimited use, optional `ttl_sec`,
  revocable).  Enrollment needs a separate `enr-*` token — a repo key is
  never accepted as enrollment authority.
- Install flow: Agent Management → Enrollment renders two static
  tokenless lines — `curl -fsSL http://<mgmt>:3836/cops-agent.sh |
  sudo bash` (hostname) and `curl -fsSL http://<mgmt-ip>:3836/
  cops-agent.sh | sudo bash` (no DNS).  No credential in the URL, no
  Generate step, no role picker.  The edge sniffs each connection: TLS
  → full HTTPS routing; plaintext → a method/path allowlist
  (`GET /cops-agent.sh`, `/install.sh`, public CA fetches,
  `POST /api/v1/bootstrap/begin`), begin rate-limited per source
  (no in-app CIDR gate — upstream owns source policy), everything
  else 404 —
  `COPS_AGENT_EDGE_ALLOW_HTTP=0` disables plaintext.  install.sh calls
  `begin` itself: the server binds/creates the `agent.install` job and
  mints a short-lived job-scoped `bst-*` into the response body with
  `ca_b64`/`ca_fingerprint`; the script switches to HTTPS and claims
  the token over the verified channel (plaintext claim/enroll refused),
  generates the node keypair locally (never transmitted), installs
  `cops-agent` + `cops-updater`, auto-detects the profile (evidence
  only — an auto install writes `profile_mode: auto`, never a
  `profile:` lock), reports Jobs stages, enrolls, heartbeats.  After
  enrollment: HTTPS/mTLS only — no
  HTTP telemetry/action/updater fallback, no SSH/pdsh, no `-k`, no
  `/etc/hosts` writes (`--resolve` hints instead).  `--migrate`
  performs the per-node RPM→pip transition (removes
  `cops-target-agent`/`cops-privd`, preserves enrollment).  Deprecated
  `GET /cops-agent.sh/<bst-*>` remains only for already-issued URLs;
  `repo-*`/`enr-*` minting lives under Advanced.
- Heartbeat cadence: agent default `heartbeat_sec: 300`; each heartbeat
  reply carries the server-advised interval (`site.yml
  agent_heartbeat_sec` / `COPS_AGENT_HEARTBEAT_SEC`) which the agent
  adopts at runtime — fleet cadence is tuned centrally.  Intervals are
  jittered ±25% and the post-start beat is spread over ≤60s to prevent
  synchronized bursts.  Fleet labels use `agent_stale_sec` (900) /
  `agent_offline_sec` (7200).  Heartbeats persist reported IPs into
  `routes_json.agent` — IP SANs make them last-resort TLS routes.
  `bin/cops-api` applies beats directly to the registry sqlite (no
  per-beat Rscript spawn — ~1.5s CPU each at fleet scale); beats whose
  identity fields changed are queued to `heartbeat_queue` and deep-merged
  by `cops_identity_refresh` each cycle.  Rscript dispatch remains the
  error fallback.
- Node collection is HTTPS-first: `cops-collect-http` and
  `bin/cops-refresh-node` verify against `agent_ca_dir/ca.crt` and present
  `cops-mgmt.{crt,key}` for `tls: require` agents; enrolled assets are
  never probed over plain HTTP (TSV scheme column `https` vs `any`).
  `COPS_EXPORTER_CONNECT_TIMEOUT` (15s) bounds dead-node attempts.
- Cert SANs: agent CSRs include hostname + FQDN + all local IPs
  (`hostname -I` → `IP:` SANs); the signer keeps `DNS:` and `IP Address:`
  entries.  Edge cert SANs likewise cover every local interface IP +
  `COPS_AGENT_EDGE_SAN` extras.  Dial agents by their enrolled route
  name or a SAN'd IP — never an alias resolving elsewhere.
  `cops-agent setup <role>` accepts roles compute/management/
  cluster-head/cluster-login/cpu/gpu/storage (+legacy profile names);
  `--key`, `COPS_REPO_KEY`, or `repo.key` supply the credential.
  `setup <role>` writes `profile_mode: locked` (explicit operator lock
  — add `--lock` to affirm intent); `setup auto` clears the lock and
  writes `profile_mode: auto`; `setup auto --lock` is contradictory
  and exits 2.  `cops-agent profile-reconcile` re-runs detection +
  reconciliation on demand.
- Dev versioning: `packaging/pypi/*/pyproject.toml` `version = "X.Y.Z"`;
  `cops-repo-publish --dev N` stamps `X.Y.Z.devN` (PEP 440 prerelease
  ordering — bump N each build).  Published versions are IMMUTABLE:
  identical bytes re-index idempotently, different bytes under the
  same version fail `release_version_collision` and never overwrite —
  bump the version instead.
- `enroll.py` pitfall: `--ca-cert` pointing AT `/etc/cops-agent/ca.crt`
  used to self-truncate (open wb before rb read) — now path-compared.
- Auto-profile: `agent/cops_agent/profile_detect.py` — deterministic
  facts→rules→precedence (`cpu < storage < gpu < management <
  cluster-login < cluster-head`, detector schema v4; `auto` is the
  unresolved floor, never a candidate), hostnames never
  consulted.  Compute GPU requires NVIDIA `0x10de` or AMD `0x1002`
  accelerator evidence — Matrox `0x102b`/ASPEED `0x1a03` BMC-console
  VGA and generic "3D controllers" are `display_devices`
  (`compute_gpu: false`), never a `gpu` profile (node401t class).
  `DETECTOR_SCHEMA_VERSION` (currently 2) is stored in profile state —
  a schema change invalidates detected/effective/candidate state
  (identity + operator fields survive) and forces re-detection;
  `SCHEMA_CHANGE_REASON` names the migration.  `profile_mode`
  (default `auto`) makes detection
  authoritative — `AgentConfig.refresh_profile()` re-detects each
  heartbeat and reconciles `effective = detected` with hysteresis
  (high-confidence hardware applies immediately); `profile_mode: locked`
  pins an operator profile.  A bare legacy `profile:` migrates to
  `previous_configured_profile` — never a silent lock.  Storage is
  classified ONLY by physical bay occupancy `occupied_bays/total_bays >
  COPS_STORAGE_BAY_OCCUPANCY_PCT` (default 70, strictly greater) from
  `disk_bay_facts()` (sysfs enclosure → storcli → ssacli → arcconf);
  raw TB capacity remains evidence, never a classifier.  Mutable state
  lives in `/var/lib/cops-agent/profile-state.json`; a live profile
  change reconfigures the collector set via `scheduler.reconfigure()`
  — no agent restart.  `cops-agent profile-detect` prints the
  evaluation; evidence rides enroll/heartbeat into registry
  `detected_profile`/`detection_json`/`network_json` plus
  `profile_mode`/`profile_source`/`operational_role`/
  `detector_schema`.
- Management-network policy: none in-app — `agent/cops_agent/netselect.py`
  probes every up non-loopback interface and any reachable path to the
  edge is eligible (fabric/storage NICs included, routed paths valid);
  nothing reachable → `edge_unreachable`.  `cops_agent_route_endpoints()`
  returns all enrolled routes unfiltered.  Upstream network ACLs own
  source-prefix policy.
- Agent install root: per-host venv at `/<hostname>_cops_agent`
  (`COPS_AGENT_VENV` override); console scripts + systemd ExecStart
  resolve `…/bin/`; shared `/usr/local` trees are quarantined on
  install/upgrade.
- SNMP collector: `R/services/snmp_service.R` + `R/snmp_profiles.R` +
  `R/snmp_normalize.R`, driven by `bin/cops-snmp-poll` /
  `bin/cops-snmp-discover`; profiles in `config/snmp_profiles/*.yml`;
  assets in `snmp_assets.csv` (beside racks.csv /
  `COPS_SNMP_ASSETS_FILE`); secrets only in `site$snmp_creds_file`
  (`COPS_SNMP_CREDS_FILE`, template `config/snmp_creds.example.json`;
  Vertiv ref `liebert_ro`) keyed by `snmp_credential_ref` → private
  `0700` dir + `0600` snmp.conf.  Infra classes only
  (pdu/switch/ups/…; servers refused), read-only, honest unavailable
  snapshots.  Tests inject `exec_fn`/`mock_dir` explicitly
  (`tests/fixtures/snmp_mock.R`) — there is NO production mock env
  switch.  Net-SNMP
  stdout/stderr is secret-scrubbed at the exec boundary;
  `cops_redact_secrets()` (R/utils.R) rewrites
  community/auth_*/priv_*/password/secret keys to `[REDACTED]` at
  log/Job/API boundaries.  Profile matching: `sysDescr` literal,
  `sysDescr_regex` PCRE, `sysObjectID` globs most-specific-first.
  Bound PDUs open the dedicated drawer (`R/pdu_ui.R`) —
  Overview/Phases & Banks/Outlets/Environment/Events/Source with SNMP
  provenance; Source separates credential `configured` from
  poll-derived reachability and shows the ref, never the secret.
  **Drawer/provider routing is decided by physical device class, never
  by `data$nodes` presence**: `cops_infra_resolve_asset()` resolves a
  name across snmp_assets.csv, racks.csv `profile`
  (`COPS_INFRA_CLASS_MAP` in `R/rack_config.R`), rack_pdus.csv bay
  bindings, and the identity registry — exact relationships only.
  `node_click` and `rack_pdu_slot_click` resolve infrastructure FIRST,
  so a stale merged-node row can never pull a PDU into the server
  drawer.  A physical PDU without an SNMP asset row still opens the PDU
  drawer (`SNMP_ASSET_NOT_CONFIGURED`); configured-but-unpolled shows
  `awaiting_first_poll` + `REFRESH PDU` → `cops_infra_poll_async_start()`
  → `cops-snmp-poll --asset <id> --cadence all --write` (background job,
  never blocks Shiny).  Scheduled polling: `bin/cops-refresh` spawns
  detached `cops-snmp-poll --schedule --write` under
  `/run/cops-snmp-poll.lock`; due classes come from
  `snmp_poll_fast|normal|slow_sec` vs persisted `.last-*` stamps.  The
  merge publishes infra assets under a separate `infrastructure`
  section (never `nodes`); `cops_notify_diff_infra()` emits
  SNMP_UNREACHABLE/recovery events with `source_type=snmp`.
- pip index: `bin/cops-repo-publish` builds both wheels into
  `/var/lib/cops/agent-repo/pypi/packages/` + regenerates the PEP 503
  index.  Nodes are installed individually by the operator via
  `install.sh` (`--migrate` for the RPM-fleet transition) — there is no
  fleet SSH deploy tool.
  `cops-agent setup` writes `/etc/cops-agent/pip-repo.conf` (0600 —
  holds the keyed index URL); enrollment TLS always verifies
  (`--ca-cert` pins the agent CA / system trust otherwise — there is
  no `--insecure` opt-out).  The recorded key is NOT trusted to stay
  valid: bootstrap keys expire ~30 min after install, so the staged
  updater always re-keys the recorded endpoint's userinfo with the
  fresh per-dispatch `repo_key` (`stager._rekey_index`), and `setup`
  never downgrades a keyed URL to keyless/stale.  Nodes on pre-dev21
  updaters lack this (dev20's stager also had the lib64/lib alias
  self-quarantine bug) — their remote update path fails `pip failed`
  (dead-key 401) and they need ONE node-side `install.sh`/bootstrap
  re-run to receive the new stager.  Fleet
  `/usr/local` is a shared NFS mount with `lib64` → `lib` symlinked —
  `pkg_integrity` dedupes site roots by realpath+inode so aliases can
  never mark the active dist-info extra.
- Updater self-update: `cops_svc_updater_update()` /
  `bin/cops-collect agent-updater-update <json>` +
  `agent-updater-update-status` dispatch `POST /api/update-updater`.
  Rollout order is `updater.update` FIRST (lands the new stager), then
  `agent.update`.  Updater jobs poll the node-side record +
  `/api/version` — they never join `update_jobs` (agent-version-bound
  completion contract).
- Heartbeat desired-state is bounded: deterministic `desired-<version>`
  updater request id, skip while queued/running, 300s failure backoff;
  terminal job failure clears `desired_version` so the push stops.
  Enrollment/heartbeat seed `installed_version`, `update_channel`
  (production) and `update_policy` (manual) only when unset.
- Config tabs: Inventory, Agent Management, and the old Infrastructure tab
  are merged into one **Config > Infrastructure** tab with sub-tabs
  `cfg_infra_tabs` = Inventory / Agents / Collection.  The duplicated
  "Target Agent / Enroll Node" modal (`cfg_install_exporter`) was removed —
  enrollment lives only in Agents > Enrollment.
- Agent Management UI: `R/agent_ui.R` (Config > Infrastructure > Agents).
  Fleet table carries Node/Role/State/Agent/Installed/Release/
  Policy + a per-row Update button (`data-agent-update` →
  `www/agent-fleet.js` → `input$row_update` → `cops_svc_agent_update`).
  The Role cell is a profile dropdown for enrolled agents and the
  inventory PROFILE cell carries the same dropdown for live agents
  (`data-agent-profile` → `agent-fleet.js` change delegation →
  `input$profile_set`/`input$inv_profile_set` →
  `cops_svc_agent_set_profile` → agent `actions/set-profile` →
  cops-updater `agent.set_profile` → `cops-agent setup <profile>` +
  restart).  Changing the value later re-installs with the new profile.
  REST: `POST /api/v1/agents/<id>/profile` (`agent-set-profile` command);
  R API: `agents.set_profile`.
- Inventory table contract (Config > Infrastructure > Inventory): exactly the eight
  file columns HOSTNAME, RACK, RU, HEIGHT, PROFILE, BMC IP,
  BMC USER, BMC Check (+Actions).  Agent linkage rides as an AGENT state
  pill under the hostname; `COPS_INVENTORY_DISPLAY` pins the order.
  `type` is gone entirely — `profile` is the single classification field
  (`cpu`, `gpu`, `smp`, `storage`, `network`, `pdu`, `rack_pdu`,
  `infrastructure`, `management`, `cluster-head`, `cluster-login`, …);
  `cops_kind_from_profile()` derives the internal rack kind for layout.
  A legacy `type` column is folded into blank `profile` cells once and
  dropped on the next write; `compute` normalizes to `cpu`.
  `high_bw`/`low_bw` are gone entirely — they only existed to pick SSH
  hostnames for legacy SSH collection; name resolution runs through the
  agent registry aliases and verified routes only.
  No identity-conflict concept anywhere: agent-sourced merges are
  authoritative; losing discovered values are skipped, never queued for
  operator adjudication.
- Agent→inventory synchronization: `cops_inventory_live_sync()`
  (R/inventory_live_sync.R) binds live agents to committed inventory
  rows by exact normalized BMC IP — never hostname/alias.
  `cops_inventory_runtime_facts()` (R/collect.R, called from
  `cops_merge_collection()`) records agent-reported BMC facts as
  registry asset fields/provenance, and `cops_inventory_frame()`
  (R/rack_config.R) derives the
  `agent_id`/`agent_asset_id`/`agent_state` linkage columns
  (`COPS_INVENTORY_AGENT_COLS`, in-memory only).  Sync writes
  `racks.csv` only through `cops_inventory_write()` when content
  changed: operator placement (rack/RU/height, bmc_user/bmc_check) is
  preserved, offline rows untouched, and live agents with no matching
  row are appended unplaced.  Heartbeat/enroll/profile updates mark
  the sync dirty and a coalesced maintenance tick
  (`COPS_INV_SYNC_MIN_INTERVAL`) batches the write.
  A live agent whose BMC IP matches no row stays UNPLACED;
  commissioning is an explicit operator action (`commission_run` /
  `cops_inventory_apply_row`).  The committed repo `racks.csv` IS the
  production physical inventory — validate it with
  `bin/cops-validate-inventory` before commit (unplaced rows warn;
  malformed rows and rack overlaps error).
- Scalar-safe filesystem checks: `cops_fs_exists`/`cops_fs_dir_exists`/
  `cops_fs_join` (R/utils.R) return FALSE/"" for NULL/empty/NA paths —
  use them inside reactive polls; bare `file.exists()` on a length-0
  path crashes `if` with "argument is of length zero".
- Job history: `R/job_store.R` journals every session job add/update/finish
  to `<cache_dir>/jobs.jsonl` (last line per id wins, auto-compacts past
  ~4000 lines keeping newest 500).  The Jobs view renders the journal —
  dated, cross-session, survives restarts; records are never deleted on
  completion.
- Tests: `tests/test-agent-identity.R`, `tests/test-agent-host-actions.R`,
  `python3 tests/test_agent.py`.
- Designated test nodes: `lab1`–`lab8` (eight-node test lab;
  `lab9`/compt262 is provisioned but is **not** a designated tester).
  Former designations — `gpu034`/`gput034` (now the `cops-mgm1`
  chassis) and `comp340`/`compt340`, `compt344`, `compt349` — are no
  longer designated test targets; treat them as ordinary fleet
  members requiring normal approval.
