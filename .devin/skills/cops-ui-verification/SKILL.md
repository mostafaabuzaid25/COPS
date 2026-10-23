---
name: cops-ui-verification
description: >
  Verify COPS Shiny UI changes with browser-based end-to-end testing, visual
  regression, DOM assertions, console-error detection, and safe live smoke
  testing. Use this skill whenever a change affects COPS UI, CSS, JavaScript,
  navigation, drawers, tables, buttons, busy states, Jobs, node status,
  aliases/history presentation, or other interactive behavior.
---

# COPS UI Verification Skill

## Purpose

Use this skill to **prove that COPS UI changes actually work in a rendered browser**.

Passing R unit tests, renderer tests, or static code review is **not sufficient** for UI acceptance.

The preferred stack is:

- Playwright
- deterministic COPS UI test mode with fixtures
- stable `data-testid` selectors
- DOM assertions
- browser console/page-error checks
- horizontal overflow checks
- screenshots
- visual-regression comparison
- a small, safe live smoke test against the development instance

The goal is to prevent reports such as:

> "Renderers exercised by tests; UI not screenshot-verified."

If browser verification cannot run, final status must be:

`UI NOT VERIFIED`

Do not claim the UI is verified from unit tests alone.

---

# 1. When to Use This Skill

Use this skill whenever work changes any of the following:

- Shiny UI
- CSS
- JavaScript
- navigation
- tabs
- drawers
- cards
- tables
- forms
- filters
- buttons
- busy states
- progress indicators
- Jobs UI
- Job Details
- node drawer
- Agent tab
- Overview tab
- History
- Aliases & Routes
- status badges
- error presentation
- empty states
- responsive layout
- interactive workflows

Run UI verification after the normal automated test suite passes.

---

# 2. Safety Rules

COPS is a production-like HPC operations application.

UI verification must never cause infrastructure disruption.

## Never perform live destructive actions solely for UI testing

Do not:

- reboot
- shutdown
- power off
- power reset
- power cycle
- clear SEL
- drain Slurm nodes
- retire production assets
- recommission production assets
- restore snapshots
- modify BMC configuration
- change production networking
- modify external infrastructure

Use mocks/fixtures for destructive states.

## Live node validation

If live node-specific validation is needed:

- use exactly ONE explicitly approved node
- keep validation non-destructive
- prefer read-only inspection and refresh operations

Allowed live checks include:

- open node drawer
- inspect Overview
- inspect Agent
- inspect History
- inspect Aliases
- observe heartbeat state
- safe refresh
- observe Jobs
- verify busy -> complete transition for a safe refresh

---

# 3. Repository Inventory Rule

The `racks.csv` committed in the repository is a mock/example development file.

It is **not** the real production fleet authority.

The real COPS deployment uses an external runtime inventory file.

Therefore:

```text
repository racks.csv
    = mock/test/example only

runtime configured racks.csv
    = real current production inventory
    = current commissioned fleet
```

UI tests must use temporary/mock inventory fixtures unless intentionally running a safe live smoke test.

Never infer real fleet correctness from the repository mock inventory.

---

# 4. Required Test Architecture

Use two complementary modes.

## A. Deterministic Mock UI Mode

This is the primary development verification mode.

It must:

- run locally
- use fixture data
- avoid real infrastructure
- avoid real BMC/Slurm/agent actions
- produce deterministic UI states
- support visual regression
- support browser automation

Recommended environment flag:

```bash
COPS_UI_TEST_MODE=1
```

Recommended test structure:

```text
tests/
└── ui/
    ├── playwright.config.ts
    ├── fixtures/
    │   ├── fleet.json
    │   ├── jobs.json
    │   ├── node340.json
    │   ├── aliases.json
    │   └── lifecycle.json
    ├── specs/
    │   ├── dashboard.spec.ts
    │   ├── jobs.spec.ts
    │   ├── node-drawer.spec.ts
    │   ├── agent.spec.ts
    │   ├── inventory.spec.ts
    │   └── responsive.spec.ts
    └── snapshots/
```

## B. Safe Live Smoke Mode

After deterministic tests pass, optionally validate the development COPS instance.

Recommended command:

```bash
./bin/cops-ui-verify --live
```

The live smoke suite must remain non-destructive.

---

# 5. Preferred Entry Point

Provide one command for agents:

```bash
./bin/cops-ui-verify
```

Expected behavior:

1. validate dependencies
2. start or connect to the UI test instance
3. run Playwright
4. collect screenshots
5. collect browser errors
6. evaluate assertions
7. report PASS/FAIL
8. store useful artifacts

Optional live mode:

```bash
./bin/cops-ui-verify --live
```

Optional targeted mode:

```bash
./bin/cops-ui-verify --spec jobs
./bin/cops-ui-verify --spec node-drawer
```

---

# 6. Stable Test Selectors

Do not depend on brittle selectors such as:

```text
.card > div:nth-child(3)
```

Add stable UI selectors using `data-testid`.

Recommended examples:

```html
data-testid="jobs-page"
data-testid="jobs-table"
data-testid="jobs-kpi-active"
data-testid="jobs-kpi-failed"
data-testid="jobs-kpi-completed-today"
data-testid="jobs-kpi-queued"

data-testid="job-details"
data-testid="job-stage-timeline"
data-testid="job-log"
data-testid="job-children"

data-testid="node-drawer"
data-testid="node-canonical-hostname"
data-testid="node-asset-id"
data-testid="node-agent-state"
data-testid="node-bmc-state"
data-testid="node-rack"
data-testid="node-ru"

data-testid="node-aliases"
data-testid="node-historical-aliases"
data-testid="node-history"

data-testid="refresh-node"
data-testid="refresh-fleet"
```

Prefer selectors that represent operator-visible semantics.

---

# 7. Browser Error Detection

Every test suite must capture browser console errors and page errors.

Example:

```javascript
const browserErrors = [];

page.on("console", msg => {
  if (msg.type() === "error") {
    browserErrors.push(msg.text());
  }
});

page.on("pageerror", err => {
  browserErrors.push(err.message);
});
```

At the end of the relevant test:

```javascript
expect(browserErrors).toEqual([]);
```

If expected benign errors exist, explicitly whitelist them with a narrow pattern and document why.

Do not broadly ignore console errors.

---

# 8. Horizontal Overflow Check

COPS must not introduce unintended horizontal page scrolling.

Add a reusable assertion:

```javascript
const hasHorizontalOverflow = await page.evaluate(() => {
  return document.documentElement.scrollWidth >
         document.documentElement.clientWidth;
});

expect(hasHorizontalOverflow).toBeFalsy();
```

Use this on:

- Dashboard
- Jobs
- node drawer
- Agent page
- inventory page
- major configuration pages
- normal desktop viewport

Also inspect important cards/panels for clipped content.

---

# 9. Visual Regression

Use Playwright screenshots for major UI surfaces.

Example:

```javascript
await expect(page).toHaveScreenshot(
  "jobs-main.png",
  {
    animations: "disabled"
  }
);
```

Recommended snapshots:

```text
jobs-main.png
job-details-running.png
job-details-failed.png
node-overview-managed.png
node-overview-unplaced.png
node-agent.png
node-aliases-history.png
node-history.png
```

## Dynamic values

Mask or normalize values that make screenshots unstable:

- current timestamps
- elapsed seconds
- random IDs
- CPU utilization
- temperature
- live power values
- animated spinners
- transient notifications

Use Playwright masks or test fixtures.

Do not weaken screenshot thresholds so much that real layout changes pass unnoticed.

---

# 10. COPS Node Drawer Assertions

For the new asset model, verify all of the following where applicable.

## Identity

Assert:

- exactly one canonical hostname is presented as canonical
- Asset ID is shown
- profile is shown
- lifecycle state is shown
- Agent ID is shown when applicable

Do not present multiple names as competing canonical identities.

## Forbidden text

Assert that these do not appear:

```text
AGENT CONFLICT
IDENTITY CONFLICT
```

## Physical section

Verify:

- Rack
- RU
- Height
- Serial
- Product UUID
- BMC IP

where applicable.

## Scheduler section

Verify actual scheduler facts:

- Cluster
- Slurm NodeName
- Slurm NodeHostName
- Slurm NodeAddr

These must be real discovered scheduler values, not generated hostname transforms.

---

# 11. Alias Assertions

Verify active and historical aliases separately.

Example expected state:

```text
node340.example.test  fqdn          active
10.0.0.40           ip            active
node340t            old_hostname  historical
```

Assert:

- canonical hostname appears once
- active aliases are marked active
- old hostname appears as historical/inactive
- historical alias is not presented as an active route
- alias kind is visible
- source/interface is visible where useful

If the application exposes a separate Historical Aliases section, assert old names appear there.

---

# 12. Managed vs Unplaced UI

The UI must distinguish commissioned inventory from discovered agents.

## Managed

A commissioned asset should show appropriate managed/inventory status.

## Unplaced / Uncommissioned

A live agent that is not in runtime inventory should appear as:

```text
UNPLACED
```

or:

```text
UNCOMMISSIONED
```

It must not appear as an identity conflict.

It must not silently modify runtime inventory during UI verification.

---

# 13. Jobs Page Assertions

Verify the existing mixed Jobs page as the universal asynchronous job journal.

## KPI row

Assert presence of:

- Active
- Failed
- Completed Today
- Queued

## Filters

Verify:

- search
- Type
- Status
- Target/User filters if implemented

Exercise at least one filter and verify results change correctly.

## Table

Verify useful columns such as:

- Started
- Updated/Finished
- User
- Type
- Target
- Command
- Status
- Progress
- Message

---

# 14. Job Details Assertions

Clicking a job row must open details.

Verify:

- Job ID
- Request ID
- Parent Job when applicable
- User
- Type
- Target
- Command
- Created
- Started
- Finished
- Duration
- Status
- Progress

## Stage timeline

Verify expected stages where applicable:

```text
QUEUED
DISPATCHED
RUNNING
VERIFYING
DONE / FAILED
```

## Failure view

For a failed fixture, verify:

- error code
- exit code where applicable
- human-readable reason
- backend log

## Logs

Verify:

- log renders
- log container scrolls
- Copy Log control exists where implemented
- no obvious secrets are present

---

# 15. Parent / Child Jobs

Provide deterministic fixtures for parent/child jobs.

Verify:

- parent row renders
- children count renders
- clicking parent exposes children
- child can be identified with its parent
- parent progress matches children

Example fixture:

```text
10 children
7 DONE
2 FAILED
1 RUNNING
```

The UI must not falsely show the parent as successful.

---

# 16. Busy State Verification

For any asynchronous button under test:

1. click action
2. verify immediate busy feedback
3. verify button disables where appropriate
4. verify backend job exists
5. verify UI remains busy while job is active
6. verify state releases only at terminal job state

Example:

```text
Refresh Node
    ->
Refreshing...
    ->
RUNNING
    ->
VERIFYING
    ->
DONE
    ->
button available again
```

Do not consider HTTP 200 alone to be completion.

---

# 17. Browser Refresh Recovery

Busy state must survive browser refresh when the backend job remains active.

Test pattern:

1. start a mocked long-running job
2. verify button is busy
3. reload browser
4. verify the button remains busy based on backend job state
5. transition fixture/backend state to DONE
6. verify the button releases

This validates that the Jobs backend is the source of truth.

---

# 18. Authentication

Never hard-code live credentials in:

- source code
- Playwright tests
- screenshots
- logs
- fixture files

For live smoke tests use environment variables or a secure test identity.

Example:

```bash
COPS_TEST_USER=...
COPS_TEST_PASSWORD=...
```

Do not print these values.

Preferred live account:

- read-only UI access
- only the exact safe operation permission needed for smoke testing

For deterministic mock mode, prefer a localhost-only test authentication bypass/fixture rather than production authentication.

Any test-only auth bypass must:

- require explicit test mode
- bind only to localhost/test environment
- be impossible to enable accidentally in production

---

# 19. Mock States Required

The deterministic test harness should be able to render these states without touching real infrastructure:

```text
Agent Active
Agent Stale
Agent Offline
BMC Active
BMC Stale
BMC Unavailable
Power On
Power Off
Managed
Unplaced
Uncommissioned
Retired
Retired + Inventory Present
Job Queued
Job Running
Job Verifying
Job Done
Job Failed
Parent Job
Child Job
Old Hostname Alias
Active FQDN Alias
Active IP Alias
```

---

# 20. Responsive / Layout Checks

At minimum test a normal operations-console desktop viewport.

Suggested:

```text
1440x900
1920x1080
```

For important pages also test a narrower desktop width if practical.

Verify:

- no horizontal page scrolling
- no clipped buttons
- no overlapping labels
- status pills remain readable
- tables remain usable
- drawer content is accessible
- logs do not escape their container
- long hostnames do not break layout

---

# 21. Empty-State Verification

Test UI behavior with:

- no jobs
- no aliases
- no history
- no BMC data
- no Slurm data
- no current issues
- missing optional fields

The UI should render a clean empty state.

Do not expose:

```text
NULL
NA
undefined
[object Object]
```

unless intentionally operator-facing.

---

# 22. Test Failure Artifacts

On UI failure preserve:

- screenshot
- Playwright trace
- browser console errors
- page errors
- failing assertion
- current URL
- relevant test name

Recommended Playwright configuration:

```javascript
use: {
  screenshot: "only-on-failure",
  trace: "retain-on-failure",
  video: "retain-on-failure"
}
```

Artifacts must not contain secrets.

---

# 23. Suggested Verification Script Output

`./bin/cops-ui-verify` should produce a concise result similar to:

```text
COPS UI Verification

DOM assertions............. PASS
Browser console............ PASS
Page errors................ PASS
Horizontal overflow........ PASS
Jobs page.................. PASS
Job details................ PASS
Node drawer................ PASS
Aliases.................... PASS
History.................... PASS
Busy state................. PASS
Refresh recovery........... PASS
Visual regression.......... PASS

Screenshots:
  tests/ui/results/jobs-main.png
  tests/ui/results/node-overview.png

Result: PASS
```

If browser execution cannot occur:

```text
Result: UI NOT VERIFIED
Reason: Playwright/browser unavailable
```

Never silently downgrade browser verification to renderer tests.

---

# 24. Live Smoke Flow

For safe live validation:

```text
LOGIN
  ->
OPEN JOBS
  ->
OPEN node340
  ->
OPEN OVERVIEW
  ->
OPEN AGENT
  ->
OPEN HISTORY
  ->
OPEN ALIASES
  ->
RUN SAFE REFRESH
  ->
OBSERVE BUSY -> DONE
  ->
RELOAD
  ->
VERIFY STATE
  ->
LOG OUT
```

Do not perform destructive operations.

---

# 25. Required Agent Report

After a UI-affecting change, report:

```text
UI Verification
---------------

Mode:
  mock / live / both

Playwright:
  PASS / FAIL

DOM assertions:
  PASS / FAIL

Browser console:
  PASS / FAIL
  Errors: <count>

Page errors:
  PASS / FAIL

Horizontal overflow:
  PASS / FAIL

Visual regression:
  PASS / FAIL

Screenshots:
  <paths>

Live smoke:
  PASS / FAIL / NOT RUN

Node used:
  node340 / none

Destructive operations:
  NONE

Known UI defects:
  <list or none>
```

If any required browser verification is not run, explicitly state:

```text
UI NOT VERIFIED
```

---

# 26. Definition of Done

A UI change is complete only when:

- code tests pass
- browser test launches successfully
- expected UI text/state is asserted
- browser console has no unexplained errors
- page errors are zero
- major page has no unintended horizontal overflow
- visual snapshot is reviewed/passes
- interaction behavior is tested
- busy state behavior is tested where changed
- failure UI is tested where changed
- screenshots/traces are retained on failure

Renderer tests alone are not Definition of Done.

---

# 27. COPS-Specific Acceptance Rules

For the current asset/identity redesign, the browser suite should specifically verify:

```text
[ ] exactly one canonical hostname
[ ] AGENT CONFLICT absent
[ ] IDENTITY CONFLICT absent
[ ] managed/unplaced states render correctly
[ ] aliases and routes render
[ ] historical hostname is inactive/history
[ ] Slurm facts are separated from canonical identity
[ ] ssh_host is not displayed as an invented Slurm route
[ ] lifecycle history renders
[ ] Jobs KPI row renders
[ ] Jobs filters work
[ ] Job row opens details
[ ] failed job shows backend evidence
[ ] parent/children render
[ ] busy state follows active job
[ ] busy state reconstructs after reload
[ ] no raw NA/NULL values
[ ] no unintended horizontal scrolling
[ ] no browser console errors
```

---

# 28. Core Principle

The UI must be verified in the environment where the operator experiences it:

**a real browser rendering the real Shiny application behavior.**

Static code review and renderer tests are supporting evidence, not UI proof.
