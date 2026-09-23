# COPS Engineering Rules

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
- Hardware collection is Agent-local: OS-native + local/in-band IPMI.
- LANplus is an explicit OOB control plane ONLY — operator-triggered
  Power/SEL/SOL through `cops_oob_exec()`.  It never feeds telemetry and
  never runs automatically.
- OPEN BMC is vendor-neutral browser navigation to a verified BMC
  endpoint; it requires no LANplus credential.  VNC CONSOLE runs a native
  VNC client on the management host against the BMC's real VNC service;
  it needs an explicit `vnc{enabled,port,password}` block on the bound
  credential profile (never vendor-inferred) — missing pieces report the
  exact `vnc_*`/`credential_missing` reason, never `bmc_web` fallback.
  The VNC password stays server-side in a per-session 0600 file — it
  never reaches the browser/noVNC.
- An offline host with no OOB provider is honestly UNAVAILABLE.

## Inventory

- `config/racks.csv` is version-controlled manual desired state — the
  authoritative physical inventory.  Placement (`rack`/`ru`/`height`)
  and credential fields (`bmc_user`/`bmc_check`) are operator-owned and
  are never auto-mutated.
- The only runtime writers are explicit operator actions (commission,
  edit, retire, import) and `cops_inventory_live_sync()`
  (R/inventory_live_sync.R), which binds live agents to rows by exact
  normalized in-band BMC IP — never hostname/alias — updates live-truth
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
- Report NOT VERIFIED when live evidence was not obtained.

## Safety

- Never reboot/shutdown/power-cycle/drain/SEL-clear/retire/recommission
  merely for testing.
- Production racks.csv must not be automatically repaired.
- Unknown agents cannot self-commission.
