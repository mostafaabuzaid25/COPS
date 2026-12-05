# COPS Engineering Rules

> **Policy precedence.** This file, `AGENTS.md`, and `HANDOVER.md` are
> the current repository policy.  Any older or inherited instruction —
> session memories, external rule files, historical changelog entries —
> that prescribes git worktrees, extra branches, parallel source
> copies, canary nodes/stages/sequences, or required live-node
> verification gates is **superseded**: all development and all
> verification happen on `main` in the primary checkout with isolated
> fixture runtime state only.

## Live infrastructure

- Never automatically SSH into live nodes for testing.
- Never automatically use pdsh/dsh/scp/rsync for live validation.
- When a live shell test is needed, provide the operator ONE exact
  one-liner and wait for returned output.
- Never perform destructive live actions for validation.
- Never silently repair a live node.

## Agent installation

- Target Agent initial installation/migration is manual operator work.
- `install.sh` via curl is the supported bootstrap.
- `cops-agent-deploy` is retired.
- No replacement fleet SSH deployment utility may be added.
- Once installed, normal upgrades must use the authenticated updater API.

## Agent updates

- Update must be exact-version and reproducible.
- Never disable TLS verification to make an update work.
- Never automatically fall back to SSH.
- Every dispatch gets a unique request_id.
- Failed retry creates a new attempt/request_id.
- DONE requires post-restart health + exact version + fresh heartbeat.
- Package availability must be verified before offering deployment.

## Identity

- asset_id is physical identity.
- No hostname naming transforms.
- No comp/compt conversion.
- No prefix/suffix guessing.
- Slurm name is a scheduler fact.
- OS hostname is an OS fact.
- Historical aliases remain history.
- Inactive aliases cannot auto-bind new hardware.

## Hardware

- Redfish is retired.
- Agent-local collection is OS-native ONLY (`/proc`, `/sys`, DMI, hwmon)
  for telemetry. There is no agent-side IPMI polling or BMC power-state
  fallback; legacy `ipmi` blocks from older agents are ignored. The
  one-shot local account-provisioning exception below is bootstrap-only;
  it does not feed telemetry or replace the management-side OOB control
  plane. Agents never use network IPMI.
- BMC telemetry (sensors/FRU/chassis/identity/power) comes from the
  management-side OOB FreeIPMI read-only sweep
  (`R/services/oob_collect_service.R`, `COPS_FREEIPMI_READ_OPS`,
  `oob_collection=enabled`) — automatic, and it is the only BMC
  collection lane.
- LANplus mutations are an explicit OOB control plane ONLY —
  operator-triggered Power/SEL-clear/SOL through `cops_oob_exec()`.
  They never feed telemetry and never run automatically.
- SEL is OOB-only end to end: the agent's `/api/v1/sel` answers an
  honest `unsupported`; reads and clears go through the OOB
  collector/control plane (`CopsSelService`), never an agent lane.
- BMC credentials are agent-provisioned per node — no shared
  operator-managed profiles.  The agent's ONE in-band IPMI exception is
  `bmc_provision` (`cops-agent bmc-provision`, run at install/update and
  once at service start when no account record exists): local FreeIPMI
  `ipmi-config` over `/dev/ipmi*` creates/refreshes the dedicated `cops`
  admin account with a random per-node password — no network IPMI, no
  credential reads.  The password rides the mTLS heartbeat
  (`bmc_account`) into the root-only store; the OOB lane then
  authenticates per node.  Legacy `profiles`/`node_credentials`
  profile-id bindings keep resolving until a node reports its
  provisioned account.
- The only OTHER in-band BMC exception is `vnc_provision` — LOCAL
  `racadm` (`iDRAC.VNCServer.*`/`cfgVncServer*`, a vendor OS tool, still
  never network IPMI) enables the BMC's own VNC server with a random
  per-node password committed via a 0600 `racadm -f` file.  Nodes
  without a racadm-capable BMC record an honest disabled reason — never
  fabricated success.  The outcome rides the same `bmc_account` record's
  `vnc` block into the credential store.
- OPEN BMC is vendor-neutral browser navigation to a verified BMC
  endpoint; it requires no LANplus credential.  VNC CONSOLE runs a native
  VNC client on the management host against the BMC's real VNC service;
  it needs an explicit `vnc{enabled,port,password}` block on the bound
  credential record or profile (never vendor-inferred) — missing pieces
  report the exact `vnc_*`/`credential_missing` reason, never `bmc_web`
  fallback.
  The VNC password stays server-side in a per-session 0600 file — it
  never reaches the browser/noVNC.
- SSH access to enrolled nodes is certificate-based: the COPS SSH CA
  pair under `site$ssh_ca_dir` signs node host keys (host CA) and
  management console identities (user CA); the agent applies material
  only over mTLS-verified replies, validates `sshd -t` before
  activating, and never restarts sshd.  Without a provisioned CA the
  interactive console keeps legacy key/known_hosts behavior — an honest
  degrade, not a new requirement.
- An offline host with no OOB provider is honestly UNAVAILABLE.

## Inventory

- Placement truth is `rack_placements` in the agent registry — one row
  per placed asset joined to `assets`.  `inventory_rows` is a rebuilt
  projection (read model), never the authority.  `config/racks.csv` is
  a controlled `hostname,KH,RU,H` export/import boundary: written
  atomically via the `csv_sync_events` outbox after committed placement
  changes and never read for placement truth.
- Placement (`rack`/`ru`/`height`) and credential fields
  (`bmc_user`/`bmc_check`) are operator-owned and are never
  auto-mutated from agent observations.
- The only runtime writers are explicit operator actions (commission,
  edit, retire, import) and `cops_inventory_live_sync()`
  (R/inventory_live_sync.R), which binds live agents to rows by exact
  normalized BMC binding IP — never hostname/alias — updates live-truth
  identity fields (hostname, profile), and appends unplaced rows for
  live agents with no BMC match.  Sync writes only through
  `cops_inventory_write()` (atomic, validated, `.prev` backup,
  `identity_history` + audit journal), coalesced via dirty-mark +
  `COPS_INV_SYNC_MIN_INTERVAL` — unchanged cycles never touch the file.
- Unknown/discovered devices that are not live agents stay UNPLACED —
  they never append inventory rows.  Live agents appended by sync carry
  blank placement and cannot self-commission.

## UI completeness

- Every user-facing backend capability must declare its UI surface in
  `COPS_CAPABILITY_REGISTRY` (R/capability_registry.R): permission,
  ui_surface, control id, browser coverage.
- A capability without a UI control is an orphan — the registry test
  fails.  Unavailable capabilities render disabled with a reason; they
  are never silently hidden from operators.

## Production hygiene

- Production services must never boot into mock/test state.  Test seams
  (fixture dirs, seeds, test databases, `COPS_TEST_*`) are rejected at
  startup by `cops_startup_guard()`; test mocks use explicit dependency
  injection, never environment switches in `R/services/`.

## Frontend legacy cleanup

- When a feature is retired, remove its frontend controls too.
- Never leave obsolete fields visible "for compatibility".
- Compatibility parsing may exist internally during migration, but retired
  behavior must not appear in the normal UI.
- Every legacy-removal task must search backend + frontend + docs + tests.

## Configuration

- 0.0.0.0 is a bind address and must never be shown as a client URL.
- UI-generated commands must use the canonical configured COPS endpoint.
- No hard-coded site hostname in reusable code.

## Verification

- Unit test PASS is not UI verification.
- UI changes require Playwright verification.
- Suggested manual commands are NOT PASS until operator returns evidence.
- Report NOT VERIFIED when required automated evidence was not
  obtained.  There is no canary stage and no live-node verification
  gate — automated fixture evidence on `main` is the bar.

## Safety

- Never reboot/shutdown/power-cycle/drain/SEL-clear/retire/recommission
  merely for testing.
- Production racks.csv must not be automatically repaired.
- Unknown agents cannot self-commission.

==================================================
MANDATORY SOFTWARE-WIDE CHANGE VERIFICATION RULE
==================================================

THIS RULE APPLIES TO EVERY COPS CHANGE.

A change is NOT complete merely because:

    the edited module parses
    its unit test passes
    its local API handler works
    the function returns the expected value

MODULE-ONLY VERIFICATION IS INSUFFICIENT.

Every code change must prove that the change is correctly WIRED into the
whole COPS application and does not break software outside the edited module.

==================================================
CORE RULE
==================================================

CHANGE
    ↓
TRACE ALL CONSUMERS
    ↓
VERIFY WIRING
    ↓
VERIFY INTEGRATION
    ↓
VERIFY UI IF USER-VISIBLE
    ↓
VERIFY SOFTWARE-WIDE REGRESSION
    ↓
PROVIDE EVIDENCE
    ↓
ONLY THEN CALL IT COMPLETE

No evidence:

    NOT VERIFIED

Module test only:

    NOT COMPLETE

==================================================
1. SOFTWARE-WIDE IMPACT ANALYSIS IS REQUIRED
==================================================

Before editing, search the whole repository for:

    function name
    API route
    event/input ID
    output ID
    database field
    config key
    state name
    job type
    capability
    CSS class
    JS event
    source/import registration
    documentation references
    tests

Identify:

    producers
    consumers
    UI consumers
    API consumers
    database consumers
    background jobs
    caches/read models
    reports
    exports
    documentation
    compatibility paths

Do not assume a function is isolated because it lives in one file.

==================================================
2. VERIFY SOURCE / LOAD WIRING
==================================================

For every new file or moved function prove that it is actually loaded.

Check:

    R/app_sources.R
    app.R
    source(...)
    package/module imports
    JS/CSS includes
    worker bootstrap
    CLI bootstrap
    API router registration

A new function existing on disk is NOT evidence that COPS uses it.

Required proof:

    file is sourced
    dependency order is correct
    runtime consumer resolves the function

==================================================
3. VERIFY BACKEND → API → UI WIRING
==================================================

For every user-facing change trace the entire path.

Example:

    UI control
        ↓
    browser event
        ↓
    Shiny input / JS request
        ↓
    server observer/API route
        ↓
    service/helper
        ↓
    database/file/runtime action
        ↓
    response
        ↓
    UI refresh
        ↓
    rendered final state

Every link must be verified.

Do not stop at:

    backend function works

or:

    button exists

==================================================
4. UI CONTROLS MUST BE PROVEN WIRED
==================================================

Whenever a UI control is added, renamed, removed, or behavior changes,
verify:

    element exists in rendered DOM
    expected ID is correct
    event listener is registered
    Shiny input reaches server
    server observer actually fires
    authorization gate passes/fails correctly
    backend operation executes
    success/error response returns
    UI updates after result
    state remains correct after refresh/reload

For JS-driven controls also verify:

    no stale selector
    no duplicate handler
    no recursive event loop
    no uncaught Promise
    no console error

==================================================
5. UI CHANGE REQUIRES REAL BROWSER EVIDENCE
==================================================

Static source inspection is NOT sufficient for user-visible behavior.

Use the isolated COPS browser fixture / Playwright verification.

Verify the actual click path.

Example:

    open page
    locate control
    click/change value
    observe request/input
    observe backend effect
    observe rendered result

Screens existing in source code do not count as wired.

==================================================
6. BACKEND CHANGE STILL REQUIRES UI-CONSUMER AUDIT
==================================================

Even if the task is "backend only":

search for every UI/API consumer of the changed contract.

Example:

changing:

    field name
    state value
    profile representation
    job state
    inventory representation

requires checking:

    table renderers
    filters
    badges
    drawers
    reports
    exports
    API responses
    JavaScript
    browser tests

If there genuinely is no UI impact, prove that by repository-wide search
and state it explicitly.

==================================================
7. SHARED CONTRACT CHANGE = TEST ALL CONSUMERS
==================================================

If a shared contract changes, testing only the owning module is prohibited.

Shared contracts include:

    asset/profile fields
    racks.csv
    jobs schema/state
    Agent heartbeat
    inventory_rows
    permissions
    API response envelopes
    cache generation
    notification state
    rack/node telemetry
    route/session contracts

Required:

    enumerate affected consumers
    update them
    test them

==================================================
8. DATABASE / FILE CHANGE VERIFICATION
==================================================

For schema or persistence changes verify:

    writer
    reader
    migration
    existing data compatibility
    cache/read-model refresh
    reload behavior
    export behavior
    API behavior
    UI rendering

A successful INSERT/UPDATE is not enough.

Test:

    write
        ↓
    close/reopen/reload
        ↓
    read
        ↓
    render/use

==================================================
9. SAVE/PERSISTENCE CHANGES REQUIRE ROUND-TRIP TEST
==================================================

For configuration changes:

    change
    save
    reload process/session
    read again
    verify same value
    verify runtime behavior

Never declare a persistence bug fixed from an in-memory state test alone.

==================================================
10. DELETE / REFACTOR REQUIRES ZERO-REFERENCE EVIDENCE
==================================================

When removing:

    file
    function
    input ID
    state
    endpoint
    job type
    compatibility path

perform a repository-wide stale-reference scan.

Classify remaining hits:

    active
    compatibility
    test fixture
    historical documentation

No unexplained active references may remain.

==================================================
11. UI REMOVAL REQUIRES BROWSER PROOF
==================================================

If removing a feature such as:

    tab
    dropdown
    button
    warning
    filter

verify BOTH:

    old UI no longer exists

AND:

    replacement workflow actually works

Example:

    "Unracked tab removed"

is insufficient.

Also prove:

    Not placed asset appears in Active Inventory
    operator can edit its rack/RU
    save persists
    rack view updates

==================================================
12. VERIFY BOTH DIRECTIONS OF A DATA CONTRACT
==================================================

Do not test only:

    backend → UI

Also test:

    UI → backend

Example:

    backend returns profile correctly

PLUS:

    changing profile in UI reaches correct service
    service changes state
    UI reflects final profile

==================================================
13. FULL APPLICATION REGRESSION IS REQUIRED
==================================================

After targeted tests pass, run software-wide regression.

Minimum:

    syntax/parse
    directly affected unit tests
    related subsystem tests
    API/integration tests
    browser fixture/full-click verification
    cops-sanity-check

Use the existing COPS comprehensive browser suite.

A module's own tests being green is not sufficient.

==================================================
14. TEST SOMETHING OUTSIDE THE CHANGED MODULE
==================================================

Every nontrivial change must include at least one regression test from a
different subsystem that consumes or interacts with it.

Examples:

Inventory change:

    inventory unit tests
    +
    Rack View/browser test
    +
    export/API test

Job engine change:

    jobs-engine unit tests
    +
    Jobs UI browser test
    +
    API test

Profile change:

    Agent detector test
    +
    inventory/rack renderer
    +
    browser Profile display

This proves integration rather than isolated correctness.

==================================================
15. SOFTWARE-WIDE EVIDENCE MATRIX
==================================================

For every completed task produce:

SOURCE
    files changed
    source/load wiring

CONTRACT
    data/API/config contract affected

CONSUMERS
    repository-wide consumer list

BACKEND
    targeted tests

API
    request/response verification

PERSISTENCE
    save/reload verification if applicable

UI
    rendered/browser verification if applicable

CROSS-MODULE
    at least one external consumer regression

FULL REGRESSION
    broader suite results

STALE REFERENCES
    search result

DOCS
    relevant documentation updated

==================================================
16. EVIDENCE MUST BE ACTUAL EVIDENCE
==================================================

Do not write:

    "should work"
    "appears wired"
    "likely fixed"
    "module test passed so UI should work"

Instead report actual evidence:

    test name
    assertion count
    browser result
    API status/result
    repository search result
    rendered DOM observation
    save/reload result
    query/result count

Example:

BAD:

    Inventory UI should now work.

GOOD:

    tests/test-inventory-live-truth.R: PASS
    tests/test-http-api.R: PASS
    Playwright: 231/231
    clicked Active Inventory → Bulk Edit → changed rack → Save →
    reload → same rack persisted
    browser console errors: 0
    stale `unracked_assign` references: 0 active hits

==================================================
17. NO PASS CLAIM AFTER PARTIAL VERIFICATION
==================================================

If required integration/full-app verification cannot run:

report:

    PARTIALLY VERIFIED

or:

    VERIFICATION INCOMPLETE

Do NOT report:

    DONE
    COMPLETE
    FIXED
    PRODUCTION READY

==================================================
18. FIXTURE-FIRST
==================================================

All automated software-wide verification runs against the primary
`main` checkout's source and uses:

    the primary main checkout (no worktrees/copies)
    temporary writable fixture config
    temporary DB
    temporary racks.csv
    temporary cache/audit/registry paths
    mock/injected Agents
    synthetic fleet
    Playwright fixture

Never use production as the integration test.

==================================================
19. AUTOMATED EVIDENCE IS THE SOURCE-VERIFICATION BAR
==================================================

**Source/software verification** is complete on automated evidence against
`main` alone. There is no canary stage, no blessed node, and no required
live-node check — do not request one. A separately authorized **viewable
UI delivery** request additionally requires read-only browser confirmation
of the published application URL under Section 24. That observation
verifies delivery only; it does not replace the automated software bar.

Required order:

    unit
        ↓
    integration/API
        ↓
    browser fixture
        ↓
    software-wide regression
        ↓
    sanity

A live observation never substitutes for automated regression, and an
operator-requested live operation is a separate authorized action —
never a verification gate.

==================================================
20. VERIFY IN PLACE — NO PARALLEL SOURCE TREES
==================================================

All development and all verification happen in the primary `main`
checkout — never create extra branches, git worktrees, or parallel
source copies to develop or verify.

Isolate writable runtime state instead: fixtures point config, DB,
racks.csv, cache, audit, and registry paths at temporary locations.
Tests must not mutate production runtime state or restart services.

Do not let a refresh process accidentally execute unfinished source.

==================================================
21. UI WIRING REGRESSION TESTS MUST REMAIN
==================================================

When a real wiring bug is discovered, add a permanent test for it.

Examples:

    button existed but observer missing
    observer used wrong input ID
    JS selector stale after rename
    output created but never included in UI
    endpoint existed but frontend never called it
    state saved but UI reloaded old value
    hidden module never initialized

Do not fix these without adding regression coverage.

==================================================
22. CHANGE COMPLETION GATE
==================================================

Before declaring ANY nontrivial change complete, answer YES with evidence:

    [ ] Is the new/changed source actually loaded?
    [ ] Are all direct consumers updated?
    [ ] Are indirect/shared-contract consumers checked?
    [ ] Is the API contract verified?
    [ ] Is persistence verified after reload if applicable?
    [ ] Is the UI actually wired?
    [ ] Was the real browser workflow exercised?
    [ ] Was at least one cross-module consumer tested?
    [ ] Was a broader software-wide regression run?
    [ ] Were stale references searched?
    [ ] Were docs/rules updated?
    [ ] Were there zero unexplained console/page errors?

If any required item is NO:

    TASK IS NOT COMPLETE.

==================================================
23. REQUIRED COMPLETION REPORT FORMAT
==================================================

Every implementation report must include:

SOFTWARE-WIDE IMPACT

    affected contracts
    affected consumers

WIRING EVIDENCE

    source registration
    UI → backend
    backend → UI

TARGETED TESTS

    results

CROSS-MODULE TESTS

    results

BROWSER EVIDENCE

    exact workflow
    assertions
    console/page errors

STALE-REFERENCE AUDIT

    search terms
    remaining active references

FULL REGRESSION

    result

UNVERIFIED

    anything not tested

Do not hide skipped verification.

==================================================
24. PERMANENT CORE STATEMENT
==================================================

MODULE GREEN ≠ COPS GREEN.

A COPS change is complete only when there is evidence that:

    the source is loaded,
    the feature is wired,
    its consumers agree,
    the browser uses it,
    persistence survives reload where relevant,
    and the wider application remains green.

==================================================
25. APPLY THIS RULE TO THE CURRENT INVENTORY REFACTOR
==================================================

Before calling the current BMC-key/racks.csv refactor complete, explicitly
prove software-wide wiring.

At minimum verify:

    Agent heartbeat
        ↓
    inventory dirty marker
        ↓
    coalesced live sync
        ↓
    racks.csv write
        ↓
    inventory_rows refresh
        ↓
    Active Inventory API
        ↓
    Active Inventory browser table
        ↓
    Bulk Edit
        ↓
    save
        ↓
    racks.csv
        ↓
    Rack View

And verify:

    export CSV reads synchronized racks.csv

    profile changes reach racks.csv

    offline rows remain unchanged

    new Agent becomes Not placed

    placing that Agent in Bulk Edit causes it to appear in Rack View

    removed Unracked/identity-conflict UI has zero active wiring

Do NOT accept only:

    test-inventory-live-truth.R

as completion evidence.

==================================================
FILES TO UPDATE
==================================================

Add this permanent rule to:

    RULE.md

Mirror the short version into:

    global_rules.md
    AGENTS.md

Create:

    .agents/skills/cops-change-verification/SKILL.md

The skill must contain:

    software-wide impact analysis
    wiring checklist
    cross-module verification
    browser verification
    persistence round-trip requirements
    stale-reference audit
    completion evidence format

Add to the session-start required skill list in AGENTS.md.

==================================================
END RULE WITH
==================================================

NO MODULE-ONLY COMPLETION CLAIMS
UI WIRING REQUIRES BROWSER EVIDENCE
SHARED CONTRACTS REQUIRE ALL-CONSUMER REVIEW
PERSISTENCE REQUIRES SAVE-RELOAD EVIDENCE
REMOVALS REQUIRE SOFTWARE-WIDE STALE-REFERENCE AUDIT
EVERY NONTRIVIAL CHANGE REQUIRES CROSS-MODULE REGRESSION
COPS GREEN REQUIRES SOFTWARE-WIDE EVIDENCE

## Multi-agent coordination

Multiple agents may work in this checkout concurrently.  Coordination
is mandatory, not optional.

**When to coordinate** — at session start, after context compaction,
before assigning or editing files that may overlap another agent's
scope, before expensive or shared-runtime verification, and before any
explicitly authorized commit:

- Inspect `git status` / `git diff` and any available active-agent
  handoffs or shared status before acting.
- Communicate your scope — files, interfaces/contracts, plus the tests
  and runtime resources you own — over the available agent channel or
  via a shared handoff note.
- Agree on disjoint ownership.  Never run two writers on the same
  file without an explicit handoff of that file.
- Re-read a file's latest content immediately before patching it —
  another agent may have changed it since you last looked.
- Never revert, overwrite, stage, or claim another agent's changes.
- Never stop or restart another agent's server, and do not duplicate
  tests another agent reports as in flight.
- Reuse reported verification evidence only for the exact revision it
  covered; if the source changed since, rerun the affected evidence.
- When finished, record and report completed files, changed
  contracts, verification/log paths, and outstanding work — then
  release your ownership claims.

**Contested or unknown scope.** If an active owner cannot be contacted
or ownership is unclear, do not infer inactivity from absent status —
there is no agent enumeration API and silence is not proof a file is
free.  Proceed only on work that is clearly disjoint, leave contested
files untouched, and report the conflict.  Ask the user only when a
real unresolved overlap blocks the task.

Do not build a coordination daemon or lock service to enforce this —
it is a working agreement, not new runtime machinery.  All other rules
still apply: `main` only, no worktrees or parallel copies, no canary,
and all live-infrastructure safety limits.

## Git

- All development AND verification happen on `main` in the primary
  checkout — never create extra branches, `git worktree` directories,
  or detached parallel trees/copies for either implementation or
  verification work.  Parallel work goes through normal working-tree
  edits on main, coordinated by the session that owns them.
- After required verification, create a local commit by default for
  each completed, session-owned change on main. Stage only that change;
  preserve other agents' or in-flight work. Never amend or rewrite
  history, and do not push without an explicit request.
- Production deployment is the expected delivery for production-facing
  changes after verification, but remains a separately approved external
  action. Require explicit authorization for the exact tested revision,
  target, and procedure. Once approved, execute that deployment and its
  post-deploy checks automatically without step-by-step approval. A
  standing preference is not authorization for a specific release. If
  authorization or verification is missing, leave it undeployed and
  report `NOT DEPLOYED`.

==================================================
24. WHOLE-APPLICATION UI REDESIGN & VIEWABLE DELIVERY GATE
==================================================

Scope: COPS frontend redesigns, including Mission Control Pro.
This gate supplements (does not weaken) the fixture-first engineering
and separate external-deployment authorization rules above.

A redesign is NOT complete when only Config / Administration or a
shared CSS token file changes. ALL currently reachable top-level
workspaces MUST be reviewed, implemented, and verified in BOTH
light and dark modes:

    Racks
    VMs
    Clusters
    Users & Workloads
    Hardware Issues
    Network Topology
    Jobs
    Documentation
    Config / Administration

Also include Reports inside Administration (not a retired top-level
Reports tab), Login/CAS, Setup, every role-dependent subtab, data
table, alert, notification, chart, topology, rack/slot renderer,
dropdown, toolbar, nested modal, Node/PDU drawer, report/export,
busy/loading/error state, and mobile/navigation layout.

For every screen, prove information parity and interaction parity:
no dropped telemetry, fields, units, precise values, audit history,
permissions, exports, diagrams, underlying event handlers, APIs,
Slurm state, OOB/IPMI controls, or source-provenance fields. Visible
labels must be grammatical English while machine identifiers remain
byte-for-byte unchanged.

Use ONE reusable design system; do not leave separate legacy visual
languages on individual tabs. Test responsive desktop/tablet/mobile,
theme persistence, keyboard focus, modal stacking, responsive tables,
legends, contrast, blank/stale/loading states and fast click feedback.

Current baseline: read docs/review/COPS_SCREENSHOT_OOB_UI_DEEP_REVIEW_2026-10-25.md
(60 screenshot files examined). Refresh baseline screenshots with the
actual current rendered main-branch fixture, not obsolete screenshots.

REQUIRED ACCEPTANCE EVIDENCE FOR EVERY REACHABLE VIEW:

    [ ] Light screenshot and visual/DOM check
    [ ] Dark screenshot and visual/DOM check
    [ ] Data field/value/units parity (per authorized role)
    [ ] Table columns and exported details preserved
    [ ] All buttons/selects/tabs/modals actually wired and functional
    [ ] Busy states start on relevant async click, complete on terminal
        job/response, prevent duplicates without blocking other controls
    [ ] Console/page errors 0 (or narrowly documented external fault)
    [ ] Desktop/tablet/mobile no unintended clipping/overflow
    [ ] Regression tests and full COPS fixture browser suite pass

No green check without actual evidence. Any unknown is NOT VERIFIED.
A visually polished Config section is never evidence for other tabs.

VIEWABLE DELIVERY REQUIREMENT (BROWSER-ACCESSIBLE RESULT):

The operator wants to see all approved UI improvements using a real
application URL, preferably https://cops.case.edu/ or an explicitly
configured, operator-approved application preview URL. GitHub code,
a static standalone HTML mockup, or fixture screenshots alone do not
satisfy the delivery request.

First prove correctness using isolated local/mock fixtures on main.
Only THEN, if a separately authorized deployment method, target, and
access are available, publish the tested build through the EXISTING
deployment procedure and perform non-destructive authenticated browser
smoke checks of ALL reachable tabs and both themes at that URL.

Do not assume that a GitHub commit automatically publishes to the
site. Verify the deployed revision/build fingerprint against the
tested revision and check the actual site URL, TLS, reverse proxy,
WebSockets, login/session flows, CSS/JS cache-busting, real
server-rendered data, navigation and screenshots. Browser observation
is not a live-node or infrastructure-probe verification gate and never
substitutes for fixture regression. Never use production for load
testing or unsafe actions.

The request to see changes at a URL does not authorize unrelated
external changes, production credential access, service restarts,
reverse-proxy edits, network changes, or node/BMC mutations. If
release/publish/restart permission or deployment access is missing:
DO NOT claim that the site was updated. Say exactly:

    IMPLEMENTED IN REPOSITORY — URL DELIVERY BLOCKED
    Blocker: <specific missing approval/access/procedure>
    Tested revision: <exact SHA>
    Verified fixture coverage: <counts>
    URL deployment status: NOT DEPLOYED / NOT VERIFIED

Do not use DONE, COMPLETE, or PRODUCTION READY for the full UI
redesign until both automated full-app verification AND authorized
browser-accessible delivery evidence exist. Keep unresolved items
visible in the report; do not silently stop after Config.

Authoritative work plan:
docs/prompts/COPS_SWE_SOFTWARE_WIDE_DEEP_REVIEW.md
docs/prompts/COPS_MISSION_CONTROL_PRO_SWE.md
.agents/skills/cops-software-wide-deep-review/SKILL.md
==================================================
