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
- Network IPMI/LANplus is retired.
- Hardware collection is Agent-local: OS-native + local/in-band IPMI.
- An offline host with no OOB provider is honestly UNAVAILABLE.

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
