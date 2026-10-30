---
name: cops-full-click-verification
description: >
  Exhaustive COPS browser click testing. Discover and exercise every visible
  operator control, verify confirmations, jobs, busy states, authorization,
  browser errors, and final state. Destructive controls may be executed only
  against explicitly allowlisted disposable/test nodes and test-only data.
  Use after cops-ui-verification when the request is "test every button",
  full click coverage, destructive workflow verification, or release-candidate
  UI certification.
---

# COPS Full Click Verification Skill

## Purpose

This skill proves that **every visible COPS operator control actually works in
a rendered browser**.

Static review, renderer tests, and unit tests are not enough. The test must
discover the controls that are present in the UI, classify them, click them,
verify the backend/job/audit effect, and restore reversible test state.

The skill extends `cops-ui-verification`. Run the ordinary deterministic UI
suite first, then use this skill for exhaustive click coverage.

The final result must be one of:

```text
FULL CLICK VERIFICATION PASS
FULL CLICK VERIFICATION FAIL
FULL CLICK VERIFICATION INCOMPLETE
```

Never claim PASS when visible enabled controls were neither tested nor
explicitly classified as intentionally non-executable.

---

# 1. Required Modes

Use two modes.

## A. Fixture / deterministic mode

Default and always required.

```bash
COPS_UI_TEST_MODE=1 ./bin/cops-ui-verify --full-click
```

This mode may exercise every control using isolated fixtures, temporary
SQLite databases, temporary inventory, mock Agents, mock BMC, and mock Slurm.

## B. Test-node live mode

Allowed only for specifically allowlisted test nodes.

Suggested invocation:

```bash
COPS_FULL_CLICK_TEST=1 \
COPS_DESTRUCTIVE_UI_TESTS=1 \
COPS_TEST_NODE_ALLOWLIST="lab1,lab2,lab3,lab4,lab5,lab6,lab7,lab8,lab9" \
./bin/cops-ui-verify --full-click --test-nodes
```

The allowlist MUST contain exact asset identities. Wildcards are forbidden.

---

# 2. Hard Safety Gates

Destructive browser actions are permitted only when ALL of these are true:

1. `COPS_FULL_CLICK_TEST=1`
2. `COPS_DESTRUCTIVE_UI_TESTS=1`
3. the application/runtime identifies itself as development/test
4. the target asset is in `COPS_TEST_NODE_ALLOWLIST`
5. the target resolves to exactly one canonical asset
6. the target has no identity conflict
7. the target is not retired unless the test explicitly covers recommission
8. no active Slurm jobs are running when a disruptive node action is tested
9. the test has captured the pre-test state and a restoration plan

Fail closed if any gate is uncertain.

Never execute destructive actions against:

- management nodes
- COPS application host
- Slurm controllers/head nodes
- login nodes
- DTNs
- storage controllers
- infrastructure devices not explicitly provisioned as test devices
- assets outside the exact test-node allowlist

Do not expand the allowlist automatically.

---

# 3. Every-Click Coverage Rule

For every major page, discover all visible interactive controls:

```text
button
a[href]
[role="button"]
input
select
textarea
[role="tab"]
[role="menuitem"]
[data-testid]
[data-action]
.cops-action
```

Classify every discovered control into exactly one category:

```text
navigation
read-only interaction
filter/search/sort
pagination
modal open/close
copy/export
safe mutation
destructive mutation
external/download
disabled-by-design
not-applicable-in-current-fixture
```

A visible enabled operator button that is not classified is a test failure.

Maintain a machine-readable coverage manifest:

```text
tests/ui/button-coverage.json
```

Recommended fields:

```json
{
  "surface": "node-maintenance",
  "label": "CLEAR SEL",
  "selector": "[data-testid='sel-clear']",
  "capability": "sel.clear",
  "class": "destructive mutation",
  "fixture_test": true,
  "test_node_test": true,
  "restore": "not reversible; test-node-only",
  "expected_job_type": "sel.clear"
}
```

---

# 4. Coverage Must Be Dynamic

Do not keep only a hand-written button list.

The browser suite must compare:

```text
controls discovered in DOM
            vs
controls represented in coverage manifest/tests
```

Fail when a new enabled control appears without coverage.

This turns UI changes into mandatory click-test additions.

---

# 5. Common Assertions for Every Click

For every control under test verify, as applicable:

1. click is accepted
2. expected modal/dropdown/drawer opens
3. keyboard focus is sensible
4. button enters busy/disabled state if asynchronous
5. duplicate click does not duplicate the action
6. expected API request is emitted
7. expected job/audit record appears
8. success/error feedback is visible
9. terminal backend state is verified
10. UI refreshes to the final state
11. browser console has no unexplained errors
12. page has no page errors
13. no unexpected horizontal overflow
14. permissions are rechecked server-side
15. state survives browser refresh where applicable

HTTP 200 alone is never enough for an asynchronous operation.

---

# 6. Confirmation Modal Coverage

All destructive controls must exercise the shared browser confirmation
framework.

Test both paths:

```text
OPEN CONFIRMATION
    -> CANCEL
    -> assert NO backend mutation

OPEN CONFIRMATION
    -> CONFIRM
    -> assert exactly ONE backend mutation
```

Verify:

- correct asset name
- correct action
- severity
- consequences text
- nonce/request binding where implemented
- double-submit protection
- cancel closes cleanly
- stale confirmation cannot execute after asset/context changes

---

# 7. SEL Clear Test

Live execution is allowed only on an allowlisted test node.

Flow:

```text
open test node
  -> SEL tab / Maintenance action
  -> read current SEL
  -> click CLEAR SEL
  -> verify confirmation
  -> CANCEL once
  -> reopen
  -> CONFIRM
  -> verify busy state
  -> verify SEL-clear job/audit
  -> verify clear result
  -> verify UI reflects post-clear state
```

SEL clear is not reversible. Record this explicitly in the test report.

Do not clear SEL on a node that is not in the exact test-node allowlist.

---

# 8. Slurm Drain Test

Only use an allowlisted test compute node.

Preconditions:

- node is a Slurm worker
- zero allocated/running jobs
- current state is known
- no maintenance operation is already active

Flow:

```text
record initial Slurm state
  -> click DRAIN
  -> verify confirmation if present
  -> reason = "COPS FULL CLICK TEST"
  -> verify job
  -> verify node becomes DRAIN/DRAINED
  -> verify UI
```

If drain fails, stop the Slurm destructive sequence and report the failure.

---

# 9. Slurm Resume Test

Normally follows the drain test.

Flow:

```text
known test drain
  -> click RESUME
  -> verify job
  -> verify node returns to expected schedulable state
```

Restore the original Slurm state. If the node was originally intentionally
drained, do not leave it resumed; restore the original condition.

---

# 10. Profile Change Test

Never guess an alternate profile on a live node.

For live test-node mode require:

```text
COPS_TEST_PROFILE_ALTERNATE=<explicit-safe-profile>
```

Capture:

- original desired profile
- original effective profile
- original profile mode

Flow:

```text
choose alternate profile
  -> confirmation
  -> apply
  -> verify PROFILE_* job
  -> wait for heartbeat/effective verification
  -> verify UI
  -> restore original profile/mode
  -> verify restored effective state
```

AUTO must remain AUTO when restored.

If no safe alternate profile is configured, execute the full fixture test and
test the live confirmation/cancel path only.

---

# 11. Retire Asset Test

Only against an explicitly allowlisted test asset.

Before retirement snapshot:

```text
asset_id
hostname
BMC IP
rack
RU
height
profile/profile_mode
cluster
inventory revision
agent state
lifecycle state
```

Flow:

```text
click RETIRE
  -> verify confirmation
  -> CANCEL path
  -> reopen
  -> CONFIRM
  -> verify retirement job/audit
  -> verify lifecycle = retired
  -> verify active/rack surfaces update
  -> verify history
```

The skill must then run the recommission/restore flow unless the operator
explicitly requested the test asset remain retired.

---

# 12. Commission / Recommission Test

Use the exact pre-retirement placement when restoring a retired test asset.

Flow:

```text
open Commission / Assign to Rack
  -> select the test asset
  -> verify hostname/BMC/profile prefill
  -> choose original rack/RU/height
  -> confirm
  -> verify inventory write
  -> verify reconciliation
  -> verify one canonical asset only
  -> verify no duplicate Unracked row
  -> verify rack rendering
```

Assert that rack/RU/height match the captured pre-test state at completion.

---

# 13. Unracked Commission Test

Fixture mode must always test this.

Live test-node mode may test it only when a dedicated test asset is explicitly
prepared for the workflow.

Verify:

- Unracked table
- Assign to Rack
- empty-RU Commission dropdown
- selected Agent prefill
- AUTO stays AUTO when unchanged
- submit
- asset leaves Unracked
- asset appears in the rack
- no duplicate registry asset

---

# 14. Inventory Mutation Tests

Inventory mutation tests may modify only rows belonging to allowlisted test
assets.

Before mutation:

1. copy the exact original row(s)
2. record inventory revision/hash
3. validate inventory
4. ensure no unrelated pending inventory write exists

After every mutation:

1. validate inventory
2. diff against the pre-test copy
3. assert only expected test-asset fields changed
4. verify runtime read model/revision
5. restore the original row
6. validate again

If a diff touches an unrelated asset, FAIL immediately and stop further
inventory mutation testing.

Never use a broad rewrite to "clean up" the inventory during a click test.

---

# 15. BMC Action Tests

BMC destructive actions are permitted only on allowlisted test compute nodes.

Before any disruptive BMC action:

- verify zero Slurm jobs
- drain the node if required
- record original Slurm state
- record original power state
- record Agent heartbeat time
- record BMC reachability
- wait for previous action to be terminal

Exercise every enabled BMC control one at a time.

Typical controls:

```text
Power Status
Power On
Power Off
Power Cycle
Power Reset
BMC Web
VNC Console
SOL
```

For disruptive controls:

```text
click
 -> confirmation
 -> job/audit
 -> observed power transition
 -> recovery
 -> Agent heartbeat returns
 -> health verifies
```

Never start the next BMC action until the test node has fully recovered.

At the end restore:

- original power state
- original Slurm state

Do not leave the test node powered off or drained unintentionally.

---

# 16. BMC Web / VNC / SOL

For non-power BMC controls verify:

## BMC Web

- opens expected console/view
- correct BMC target
- no credential in URL
- session closes cleanly

## VNC

Expected architecture:

```text
browser noVNC
  -> COPS authenticated console grant
  -> websockify
  -> verified BMC IP:5901
```

Verify:

- fixed BMC VNC target port 5901
- password is not embedded in URL/HTML/JS
- no Chromium/Xvfb/x11vnc relay is used for direct VNC
- closing one console does not kill another session

## SOL

Verify:

- session opens for the selected test node
- existing-session handling is correct
- close/disconnect is scoped to the session

---

# 17. Backup Restore Confirmation

A backup restore can affect the entire COPS instance, so a test node alone is
NOT enough to make a real restore safe.

Always test:

```text
click Restore
 -> confirmation opens
 -> details are correct
 -> CANCEL
 -> prove no restore occurred
```

Actually confirm and execute restore only when ALL are true:

```text
COPS_TEST_DISPOSABLE_INSTANCE=1
COPS_TEST_BACKUP_RESTORE=1
```

and the application is running against isolated test state.

Never execute a real restore against the shared/production-like runtime merely
because a test node exists.

---

# 18. Other Destructive Buttons

The coverage crawler may discover destructive controls not listed above.

Examples:

- host reboot/shutdown
- credential delete
- repo-key revoke
- user disable
- snapshot deletion
- network/infrastructure mutation

Do not automatically execute newly discovered destructive actions.

Mark them:

```text
UNCLASSIFIED DESTRUCTIVE CONTROL
```

and fail the full-click suite until a specific safe test recipe and restoration
plan is added to this skill/coverage manifest.

This prevents "click everything" from becoming uncontrolled infrastructure
mutation.

---

# 19. Test Ordering

Recommended live test-node sequence:

```text
1. login + read-only navigation
2. filters/sorts/pagination/search
3. modal open/cancel paths
4. safe refresh/actions
5. SEL clear
6. profile change + restore
7. Slurm drain
8. Slurm resume
9. retire asset
10. commission/recommission asset
11. test-asset inventory mutation + restore
12. BMC console actions
13. disruptive BMC power actions
14. final state reconciliation
15. logout
```

Run backup restore confirmation separately.

Do not mix multiple disruptive actions concurrently on the same test node.

---

# 20. Pre-State and Rollback Ledger

Before destructive live testing create an in-memory/test-artifact ledger:

```json
{
  "asset_id": "...",
  "hostname": "...",
  "inventory": {},
  "profile": {},
  "slurm": {},
  "power": {},
  "lifecycle": {},
  "started_at": "..."
}
```

After each workflow update the ledger with:

- action
- request/job ID
- observed result
- restoration result

The suite must end with a final state comparison.

Allowed intentional difference:

- SEL may be empty because SEL clear is not reversible

Everything else should return to the captured state unless the test explicitly
states otherwise.

---

# 21. Stop Conditions

Immediately stop further destructive clicks on a test node when:

- an action targets the wrong asset
- identity conflict appears
- unexpected Slurm job appears
- inventory diff touches another asset
- BMC does not recover
- Agent heartbeat does not recover
- profile cannot be restored
- node remains drained unexpectedly
- authorization bypass is suspected
- duplicate backend action occurs
- browser sends a destructive request without confirmation where one is required

Do not "continue to see what happens."

---

# 22. Authorization Tests

For every important action test both:

1. authorized user/control succeeds
2. user without the capability cannot execute it

At minimum cover:

```text
sel.clear
slurm.drain
slurm.resume
inventory.commission
inventory identity mutation
agent.profile.manage
retire/recommission
BMC power/control
backup restore
```

A hidden/disabled button alone is not sufficient.

Direct request without permission must fail server-side.

---

# 23. Exactly-Once Assertions

For every mutation capture requests/jobs.

One click/one confirmation must create exactly one mutation.

Verify against:

- double click
- Enter key repeat
- browser retry
- refresh
- reconnect

The shared confirmation nonce/idempotency mechanism must prevent duplicate
actions.

---

# 24. Full Navigation Sweep

Visit every major navigation destination and click:

- primary nav
- secondary tabs
- dropdown menus
- node drawer tabs
- Config tabs
- table pagination
- sorting
- filtering
- search
- row actions
- Copy buttons
- Export buttons
- Close/Cancel buttons
- Refresh buttons
- Help/Details expanders

For external links/downloads, verify target/download contract rather than
navigating away irreversibly.

---

# 25. Visual and Browser Health

For every major click workflow assert:

- zero unexpected console errors
- zero page errors
- no stuck loading state
- no accidental horizontal page scroll
- modal is visible and not clipped
- dropdown is visible and not hidden behind containers
- dark and light theme behavior for critical workflows
- focus returns sensibly after modal closes

Capture screenshot and Playwright trace on failure.

---

# 26. Full-Click Runner

Provide/extend:

```bash
./bin/cops-ui-verify --full-click
./bin/cops-ui-verify --full-click --test-nodes
```

Optional targeting:

```bash
./bin/cops-ui-verify --full-click --surface maintenance
./bin/cops-ui-verify --full-click --surface inventory
./bin/cops-ui-verify --full-click --surface bmc
```

The runner must not infer destructive permission from the command alone. It
must enforce the environment gates and allowlist in this skill.

---

# 27. Coverage Report

Required final report:

```text
COPS FULL CLICK VERIFICATION

Mode:
  fixture / test-node / both

Controls discovered: <N>
Controls classified: <N>
Controls clicked: <N>
Controls skipped: <N>
Unclassified controls: <N>

Navigation................ PASS/FAIL
Tables/pagination......... PASS/FAIL
Forms..................... PASS/FAIL
Confirmation modals....... PASS/FAIL
Jobs/busy states.......... PASS/FAIL
SEL clear................. PASS/FAIL/NOT RUN
Slurm drain............... PASS/FAIL/NOT RUN
Slurm resume.............. PASS/FAIL/NOT RUN
Profile change+restore.... PASS/FAIL/NOT RUN
Retire+commission......... PASS/FAIL/NOT RUN
Inventory mutation........ PASS/FAIL/NOT RUN
BMC controls.............. PASS/FAIL/NOT RUN
Backup restore confirm.... PASS/FAIL
Authorization............. PASS/FAIL
Exactly-once.............. PASS/FAIL
Console errors............ PASS/FAIL
Page errors............... PASS/FAIL
Final state restored...... PASS/FAIL

Test assets:
  <asset ids only>

Non-reversible changes:
  SEL cleared on <test asset> / NONE

Artifacts:
  <paths>

Result:
  FULL CLICK VERIFICATION PASS/FAIL/INCOMPLETE
```

---

# 28. Definition of Done

Full click verification is PASS only when:

- every visible enabled control is classified
- all required fixture click tests pass
- every destructive action requested for live test-node mode was executed only
  on an allowlisted test asset
- cancel and confirm paths were verified
- authorization was verified server-side
- exactly-once behavior was verified
- reversible state was restored
- no unrelated inventory rows changed
- no test node was left drained/offline/powered off unintentionally
- browser console/page errors are clean
- failure artifacts exist when anything fails

If the browser cannot run, report:

```text
FULL CLICK VERIFICATION INCOMPLETE
Reason: browser/Playwright unavailable
```

Never replace the browser run with static analysis and call it verified.
