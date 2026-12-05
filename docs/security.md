# Security

> [← Back to README](../README.md)

COPS is a privileged operations application. Its security model combines
network isolation, server-authenticated HTTPS, Linux identity, password verification,
server-side capabilities, protected credentials, guarded command construction,
and auditable state changes. COPS does not use client certificates or a device
enrollment gate.

![Security model](infographics/security-model.svg)

## Trust boundaries

![Security trust boundaries](infographics/security-trust-boundaries.svg)

Shiny and console/websockify services bind to loopback in production. The
management host initiates the reverse tunnel. Nginx is the only public HTTPS
boundary and must overwrite—not pass through—source, forwarded-host/proto, and
proxy-secret headers.

## HTTPS and proxy authentication

- Public HTTP redirects to HTTPS without serving the application.
- Nginx presents the server certificate and supports the approved TLS protocol
  and cipher policy.
- HSTS and defensive browser headers are sent at the frontend.
- Shiny accepts trusted forwarded context only when the reverse proxy supplies
  the configured shared secret and exact HTTPS hostname.
- WebSocket upgrades are forwarded explicitly with buffering disabled.
- Source, configuration, dotfiles, keys, databases, logs, and internal paths
  are denied at the frontend.
- TLS is handled by the upstream reverse proxy. COPS does not generate,
  distribute, or attach certificates and does not expose TLS private material.
- No client certificate, device registry, or certificate public-key gate
  participates in login.
- `/documentation/` is intentionally unauthenticated. It is generated only
  from the curated public-guide catalog and published infographics; it does not
  expose arbitrary source paths, configuration, reports, or runtime state.
- Documentation Markdown is rendered with raw HTML escaped, followed by a
  fail-closed element/attribute/URL allowlist on the server. The browser also
  sanitizes fetched fragments and rejects executable, opaque, encoded, and
  protocol-relative URL forms before inserting links or images.

## Identity and authentication

- Linux/SSSD establishes whether a username exists and is eligible.
- CWRU CAS 3.0 is the default identity provider. Service tickets are
  validated server-side over HTTPS with exact service-URL matching, a
  single-use replay cache, an XXE-free response parser (all `<!...`
  declarations rejected before extraction), and no ticket or token
  material in logs or storage.
- Local password login is restricted to configured local principals (root
  recovery) in every provider mode. Ordinary users never hold COPS
  passwords; a CAS outage never enables password authentication —
  `fallback_on_cas_failure` is rejected by configuration validation.
- The runtime provider is a root-owned control file written only by
  `bin/cops-authctl`; switching preserves all access states, group
  mappings, and capability grants while revoking sessions that no longer
  satisfy provider policy.
- Application access can be pending, allowed, disabled, or banned without
  changing the Linux account — independently of the login provider.
- First-time setup and reset deliver a cryptographically random, expiring
  temporary password to the institutional address with generic public responses
  and rate limits (local principals only).
- Passwords are stored only as salted, memory-hard libsodium verifiers. A
  temporary credential must be changed before an application session exists.
- Sessions record the authentication method, have idle/absolute expiry and
  server-side revocation semantics. Root recovery sessions use tighter
  `auth.root.*` limits.
- Access state and capabilities are rechecked; logout revokes server state.
- Maintenance and lockdown modes are controlled operational states, not browser
  bypasses, and are separate from provider selection.

## Authorization

Roles map to capabilities such as read, maintenance, power, configuration,
user management, and notification-rule administration. Every state-changing
server handler must check capability through the authorization guard. UI
visibility is convenience only.

- **viewer** observes dashboards and evidence;
- **operator** performs approved scheduler maintenance;
- **admin** manages power, configuration, users, rules, and destructive actions.

Additional grants are explicit and should be periodically reviewed.

For sensitive handlers, authorization is a fresh exact decision: the
application requires normal auth mode, validates the bearer-session without
extending it, verifies that its database row belongs to the current username,
and asks the backend permission map for the exact capability. A broad-looking
but different capability is not accepted as a substitute.

Snapshot access is also filtered before rendering. Global data-view
capabilities receive fleet data. Accounts granted only
`cluster:<name>:view` or `cluster:<name>:operate` receive only nodes and rack
slots in that cluster; global issues, other racks, facilities power, and
unknown future top-level fields are removed. Administrative capabilities with
no data-view grant receive an empty operational snapshot.

## Infrastructure credentials

### BMC credentials (OOB control plane)

- All in-band and alternate BMC transports remain removed (agent-side
  `ipmitool -I open`, Redfish, raw `ipmitool -H` argv). The only BMC
  access is management-side FreeIPMI over remote IPMI 2.0 LAN — the
  Target Agent carries no IPMI path.
- The one consumer of BMC credentials is the explicit OOB control plane:
  `CopsOobProvider` (`R/services/oob_service.R`) resolves a credential
  profile from the root-only store (`site$bmc_creds_file`, default
  `/etc/cops-hpc/bmc_creds.json`, env `COPS_BMC_CREDS_FILE`/`COPS_BMC_CREDS`)
  only while dispatching an operator-initiated OOB FreeIPMI action.
- The password travels to FreeIPMI exclusively through a per-execution
  0600 `freeipmi.conf` inside a 0700 temp dir (deleted after exec) —
  never on argv, never in the process list, never in an env var.
- The credential store's `node_credentials` map binds asset name/alias →
  profile id; profiles carry `username`/`password`. Missing store,
  unreadable file, unbound asset, or empty password all fail closed as
  `credential_missing` — no OOB call is attempted.
- `bmc_ip` comes from verified asset/inventory metadata or exact-key
  `bmc_map` bindings on canonical names — never from hostname transforms.
- Browser responses, Jobs records, audit messages, snapshots, reports,
  inventory, and logs never contain credentials — the invariant stands
  regardless of transport. Audit records carry actor/asset/op/BMC
  address/request id only.

### SSH

- Use dedicated keys, noninteractive BatchMode, bounded timeouts, validated
  targets, and reviewed host keys.
- Enrolled nodes prefer **OpenSSH certificates**: the COPS SSH host CA
  (`site$ssh_ca_dir`, 0600 private keys) signs each node's reported host
  public keys, and the interactive console verifies them through a managed
  `@cert-authority` known_hosts entry instead of per-host TOFU.  Management
  logins authenticate with short-lived user certs the agent trusts via its
  installed `TrustedUserCAKeys` anchor — the agent applies this material only
  over mTLS-verified heartbeat replies and validates `sshd -t` before
  enabling it.  Nodes without a provisioned CA or cert keep the dedicated-key
  behavior unchanged.
- The frontend does not initiate SSH to the management host.
- Tunnel keys should be constrained to their forwarding purpose.

### HTTPS and application keys

- The HTTPS frontend, proxy secret, and session/auth databases are runtime
  secrets outside git.
- Shiny never reads TLS private keys, CA signing keys, or certificate chains.
- Transport security is handled by the upstream reverse proxy; COPS validates
  only the shared proxy secret.

### Target Agent and management API trust

- Node agents and management operations use **separate CAs**: the
  enrollment CA signs node identities; a dedicated management CA
  (`/etc/cops-hpc-ops/mgmt-ca/`) signs `CN=cops-mgmt` client certs. An
  enrolled agent cert can serve telemetry and heartbeat but cannot perform
  privileged updater operations — those require a management-peer
  certificate, classified by issuer CN and fingerprint pin.
- `bin/cops-api` fails closed: without `COPS_API_TOKEN{,_FILE}` it refuses
  to start (the only bypass is the explicit `COPS_API_ALLOW_INSECURE_DEV=1`
  development flag). Agent-edge read commands require
  `X-COPS-Read-Token`; credentials are never accepted in URL query
  parameters. Request bodies beyond the cap are rejected 413 and the
  connection closes rather than parsing a truncated payload.
- The management token authenticates the service connection only — it can
  never pick a username. User identity arrives over a validated channel:
  `X-COPS-Session` (a live COPS session token resolved against
  `auth_sessions`) or `X-COPS-Actor-Assertion` (HMAC-SHA256 claims binding
  username, session hash, issued/expiry, method, path, and the raw-body
  sha256, keyed by `COPS_ACTOR_KEY_FILE`). A bare `X-COPS-Actor` naming a
  registered account is refused (403 `actor_assertion_required`);
  non-account values pass through as service/audit names only. A JSON
  body's `actor` field is never consulted.
- Enrolled-agent heartbeats are bound by **reverse certificate lookup**:
  the TLS peer fingerprint resolves the owning asset first, and the
  payload's `agent_id` must equal that asset's registered `agent_id`.
  A cert enrolled to asset A can never authenticate a beat claiming
  agent_id B; an unknown peer cert may bind only to an asset whose stored
  fingerprint is empty AND only with a live enrollment credential;
  enrolled agents must heartbeat over mTLS — certificate-less beats are
  rejected (`certificate_required`).
- The agent edge serves a tightly-allowlisted **plaintext bootstrap lane**
  alongside TLS on the same listener (TLS ClientHello → full HTTPS
  routing; plaintext → bootstrap surface only).  Plaintext permits
  `GET /cops-agent.sh`, `GET /install.sh`, the unauthenticated CA fetches
  (`/api/v1/agents/ca`, `/ca.crt`, `/api/v1/agents/mgmt-ca`), and
  `POST /api/v1/bootstrap/begin` — the node-initiated enrollment opener,
  rate-limited per source.  Application-side CIDR policy is retired;
  source-prefix policy belongs to upstream network ACLs.  Every other
  plaintext route fails closed with a route-shaped
  404; `COPS_AGENT_EDGE_ALLOW_HTTP=0` disables the lane entirely.
  Heartbeats, enrollment claim, repo-key traffic, packages, telemetry,
  actions, and the read-token API are TLS/mTLS only — HTTP is never an
  agent transport and there is no HTTPS→HTTP fallback.  The initial
  installer fetch depends on the approved private management network —
  it is intentionally not cryptographically authenticated; trust is
  established by certificate enrollment, and the agent fails closed on
  certificate validation afterwards.
- Agent bootstrap commands carry **no credential**: the primary install
  line is `curl -fsSL http://<mgmt>:3836/cops-agent.sh | sudo bash` (or
  the management IP when DNS is absent) — no `bst-*`/`repo-*`/`enr-*`
  token, CA fingerprint, or pin appears in the URL, so nothing leaks into
  shell history, URL/proxy logs, or browser history.  The installer
  opens enrollment itself via `POST /api/v1/bootstrap/begin`; the
  server mints the short-lived job-scoped bootstrap token into the
  response body, the script establishes CA trust and switches to HTTPS,
  and the claim runs only over the verified channel — plaintext
  claim/enroll is refused.  The agent private key is generated on the
  node and never transmitted; management signs the CSR and returns the
  certificate + CA chain.  No `-k`/`--insecure` exists in any generated
  path; no-DNS mode rides per-request `curl --resolve` hints, plus one
  tagged `/etc/hosts` record (`# cops-agent`) written only when the
  management name cannot resolve at all — never shadowing a working
  resolver.  The deprecated
  `GET /cops-agent.sh/<bst-hex>` compatibility path remains for
  already-issued URLs only.
- The rendered command carries **no signature**.  Installer attribution
  is optional and purely server-side: an operator may pre-register a
  hostname (`agent.enroll`-gated `agent.install` job); the node's
  `bootstrap-begin` claims the waiting job by hostname and the
  verified `requested_by` becomes `installed_by`.  A node cannot
  self-declare an installer — no payload field is trusted for it.
- The in-process browser-facing `/api/v1` surface (served inside Shiny
  by `cops_http_api`) centralizes mutation guards for
  `POST`/`PUT`/`PATCH`/`DELETE` after session auth + per-route
  capability checks and before the handler: declared
  `Content-Length` over `COPS_API_MAX_BODY` (default 1 MiB) is rejected
  `413 payload_too_large`, and `cops_api_body` caps its rook-stream read
  at the same bound so an understated/absent length cannot bypass;
  non-`application/json` mutation bodies are rejected
  `415 unsupported_media_type`; mutations past
  `COPS_API_MUTATE_LIMIT` per `COPS_API_MUTATE_WINDOW` (default 120/60s)
  are rejected `429 rate_limited` + `Retry-After`, counted
  per-user **and** per-source-IP in the auth-runtime sliding window
  (the limiter fails open on store errors — authorization already ran).
  Every response carries `X-Request-Id`, which also keys the JSONL
  slow-log, plus `Cache-Control: no-store` and
  `X-Content-Type-Options: nosniff`.  Dependency health (registry DB,
  auth runtime, collector snapshot, notification outbox) and active
  limits are exposed to `config:admin` at `GET /api/v1/metrics` and the
  Config → API Health panel.
- The `/api/v1` surface applies the **same session policy as the browser
  restore path** (`cops_auth_session_context`), per request and in this
  order: the root-owned auth-mode control file must read `NORMAL` —
  `MAINTENANCE`, `LOCKDOWN`, a missing or corrupt file all answer
  `503 auth_unavailable` + `Retry-After` (the API pauses with the login
  page, and resumes without a restart when the file says `NORMAL`
  again); the `X-COPS-Session` token must resolve to a live session row
  (`401 unauthenticated`); the `user_access` row is then resolved with
  the canonical reader (`cops_user_access_state_read`) — an explicit
  non-`ALLOWED` state (an operator demoting the account to `PENDING`, or
  a ban) answers `403 access_denied` naming the state, and **no row at
  all resolves the configured default state** (`PENDING` unless
  `access_policy.default_state` says otherwise) — identical to the
  browser restore path, so a sessioned account whose access row was
  removed is denied here exactly as the 15 s timer would log it out.  A
  session row stays `ACTIVE` through a demotion, so this check is what
  stops a demoted account's tokens from still reading or mutating
  through REST; only then is the route capability evaluated
  (`403 forbidden`).  Service principals carry no access row and are
  never denied by it; an unreadable auth store fails closed.  One
  documented residual vs the browser timer: the timer additionally
  re-checks Linux-account existence and ACTIVE password state every 15 s;
  REST deliberately skips the per-request `getent`/credential reads —
  every managed revocation path (ban, removal, password change) revokes
  the shared session row itself, so REST dies with the browser session;
  only an OS-level account deletion while no browser is open can
  outlive the row until session expiry.  Malformed percent-encoding in a
  query string is `400 invalid_query`, never a 500.  Per-route metrics
  are keyed on the route **template** (`GET /api/v1/assets/{id}`) and
  unmatched paths share one bucket, so distinct ids or 404 probes cannot
  grow the in-process metrics table.  Regression: `tests/test-api-auth-policy.R`
  plus the live-fixture browser driver `tests/ui/api-auth-policy.js`
  (run via `bin/cops-ui-verify --driver api-auth-policy.js`).
- SNMP credentials are reference-resolved: `snmp_assets.csv` carries only
  a `snmp_credential_ref`; community/SNMPv3 material lives solely in
  `site$snmp_creds_file` (root-owned `0600`) and reaches Net-SNMP through
  a private `0700`/`0600` temp `snmp.conf` — never argv, logs, Jobs,
  browser state, or URLs. Net-SNMP stdout/stderr is scrubbed for known
  secret values before it enters results, and `cops_redact_secrets()`
  recursively rewrites `community`/`auth_*`/`priv_*`/`password`/`secret`
  fields to `[REDACTED]` at log/Job/API/diagnostic boundaries. The PDU
  drawer shows `Credential: configured` and `Credential ref: <ref>` only —
  reachability is a separate poll-derived state, never inferred from the
  credential. The collector exposes reads only; there is no SNMP SET path.
- Agent updates are exact-version and verified: the installer and the
  updater's staged unit pin `==version`, assert `pip show` equals the
  request (RPM-style `1.1.0-0.devN` normalizes to PEP440 `1.1.0.devN`),
  refresh the management CA before restart, and fail loudly when the
  services or the version are wrong — a successful exit with the old
  build running is FAILURE. Automatic SSH update fallback is fully
  removed — there is no SSH recovery path in the update flow; jobs
  settle FAILED/UNCONFIRMED with a classified `error_code`, and a node
  whose trust path is broken gets `TRUST_MIGRATION_REQUIRED` (operator
  repairs it once via `install.sh --migrate`, then every later update
  flows through the authenticated updater API).
- The agent hardware API (`/api/v1/hardware/*`) uses OS-native sources
  only — the agent carries no IPMI path. BMC-facing capabilities
  report honest unsupported; the management-side FreeIPMI OOB
  collector serves them. An unreachable agent means honestly
  unavailable OS telemetry, never a retry through another transport.
- Permission backends fail closed: an unreachable/errored permission store
  denies the request rather than falling back to a default role.
- Vertical PDU bays are never inferred: a `pdu` inventory row with a blank
  `ru` is `PDU_BAY_REQUIRED` — it renders in its rack pending an explicit
  operator choice of `1.1`/`1.2`/`1.3`/`1.4`.

## Safe command construction

Node names, SSH targets, BMC addresses, action values, and session identifiers
are validated against strict formats. Commands use argv vectors or controlled
wrappers; arbitrary browser text is not interpolated into privileged shell
commands.

Custom notification rules are an explicit privileged feature: an administrator
writes a Bash/Python program intended to execute remotely. COPS validates the
target set, base64-transports the script, uses bounded `pdsh`, enforces timeout
and size limits, and records per-node status. Treat authoring as remote code
execution.

Ordinary notification administration does not grant that authority. The
default mapping reserves `custom-rules:manage` and `custom-rules:execute` for
the dedicated `cops-custom-rule-admin` Linux group. Create/edit/delete/toggle
requires `manage`; test, test-email, and fan-out require `execute`. Before a
scheduled run, the worker revalidates the rule's recorded owner and disables
the rule if that owner no longer has execution permission.

## Power, maintenance, and console controls

Power actions require the per-command OOB permission (`oob.power.<cmd>`;
`bmc:power` remains as a capability bridge on some surfaces) and fail closed on Time
Machine state, missing/malformed/stale Slurm evidence, configured control-plane
targets, nonzero or contradictory jobs, or any state short of explicit
completed DRAINED. Confirmation is actor/target/command/nonce/lifetime-bound
and records a hash of the live maintenance evidence. The executor rereads the
live snapshot and requires that same evidence hash immediately before
dispatching `cops_oob_exec` → `ipmipower` over remote IPMI 2.0 LAN to the
bound BMC; the Shiny handler consumes
the staged action before execution to reject a replay. OOB power is the
only chassis-power lane — the agent's `/api/v1/hardware/power` endpoint is
retired, and the interlock substitutes only the agent-liveness check for
a powered-off host — drain state, zero-job,
fresh scheduler evidence, and the evidence-hash re-read all still apply —
because OOB exists precisely for hosts the agent cannot reach. OOB power
mutations are journaled in the Jobs store before dispatch (a failed
journal aborts the action) and audited. Drain/resume requires an operator
or admin and validated node/reason values. SEL clear archives evidence
before the destructive clear.
Fleet SEL operations (`bin/cops-sel-live`) dispatch the FreeIPMI OOB
sweep (`bin/cops-oob-collect --sel` for refresh, `cops_svc_sel_clear()`
per node for clears) through `CopsSelService` — FreeIPMI
`ipmi-sel`/`ipmi-sel --clear` over remote IPMI 2.0 LAN to the verified
bound BMC under `oob.sel.read`/`oob.sel.clear`. The agent's
`GET /api/v1/sel` answers `unsupported` and the clear POST is gone —
there is no agent lane and no fallback. A clear that executes without verification resolves to
`sel_clear_unverified` (never a fake empty SEL, never retried); audit
distinguishes `sel.clear.executed`/`verified`/`unverified`/`failed`.
A clear is successful only after a live post-clear read contains no actionable
records; failures preserve the previous evidence and are reported as stale.

SSH, SOL, VNC, and BMC Web console grants are bound to a validated
authenticated session and carry a finite TTL. Grant IDs contain only a
one-way session marker, not the bearer token. Logout, revocation, policy
failure, or browser-session end removes that session's grants and
terminates helper processes. A new SOL grant starts fresh rather than
auto-attaching to a previous operator's pane; capture loops recheck their
exact interactive capability. `tmux` isolates interactive processes, input
is sent literally, and x11vnc uses one-tile mode to limit shared-memory
pressure. Console endpoints and websockify must not be public.

The VNC console's authentication secret stays server-side end to end:
the profile's `vnc.password` lives only in the root-owned 0600 BMC
credential store, resolves into a per-session 0600 password file inside
the protected console-token directory, feeds `vncviewer -passwd`, and is
deleted at session teardown. The password file uses the standard VNC
obfuscated form (8-byte DES under the fixed `e84ad660c4721ae0` key — the
same bytes `vncpasswd`/`x11vnc -storepasswd` produce and TigerVNC
`-passwd` reads), generated via `openssl` over stdin; obfuscation is
hygiene for at-rest bytes, not a substitute for the file mode. It never appears on argv, in URLs, in the
DOM/JS/Shiny inputs, in WebSocket paths, in Jobs/audit/log output, or in
browser storage — browser-side noVNC only ever sees the proxied local
framebuffer. Operator paste (`Shift+Insert`/`PASTE TEXT`) is a separate
ephemeral path: clipboard text transits the authenticated `console.paste`
route in memory only, is typed into the session's own Xvfb display via
`xdotool`, is size-capped (`console_paste_max_bytes`), rate-limited
(`paste_busy`), owner-validated (`console_session_forbidden`), and
aborted if the session closes mid-paste (`console_session_closed`).
Audit records actor/target/byte-count metadata — never the pasted text.

![Console flow](infographics/console-flow.svg)

## Audit, notifications, and data

Authentication, access changes, authorization failures, maintenance, power,
SEL, configuration, rule, and security events are recorded. Email alerts use a
durable outbox, retries, idempotency, and flood caps. Do not include secrets in
custom-command output, audit reasons, report labels, or rule descriptions.

Snapshots, logs, reports, delivery history, and authentication stores can
contain operational or personal information. Apply filesystem permissions,
retention, backups, and sharing controls.

## Threat and control summary

| Threat | Primary controls | Residual risk |
|---|---|---|
| Direct backend access | Loopback bind, reverse tunnel, listener/firewall review | Local root or host compromise |
| Forged proxy headers | Shared proxy secret and frontend header overwrite | Frontend or management compromise |
| Credential disclosure | External protected files and deny rules | Privileged local process/root |
| Unauthorized action | Server-side capabilities, validation, interlocks, audit | Misassigned role or compromised account |
| Cross-cluster data disclosure | Snapshot slicing before Shiny outputs; fail-closed unknown fields | Incorrect cluster metadata or an overbroad global grant |
| Custom-rule command abuse | Dedicated manage/execute grants, owner revalidation, bounded fan-out | A trusted rule author can intentionally execute arbitrary scoped code |
| Temporary-password interception | Short lifetime, mandatory change, single-use change token, rate limits | One account setup/reset if mail is compromised before use |
| CA-request account enumeration | Allowed-state check, institutional-only delivery, generic response, rate limit | Mail traffic visible to privileged operators |
| Notification flood | Batching, cooldown, idempotency, recipient caps | Misconfigured broad custom output |
| Stale operational decision | Freshness/provenance labels and conservative reports | Incorrect source evidence |

## Verification

```bash
Rscript --vanilla tests/test-https-security.R
Rscript --vanilla tests/test-https-ca-onboarding.R
Rscript --vanilla -e 'testthat::test_file("tests/testthat/test-auth.R")'
Rscript --vanilla tests/test-invitations.R
Rscript --vanilla tests/test-user-permissions.R
Rscript --vanilla tests/test-notifications.R
Rscript --vanilla tests/test-custom-rules.R
Rscript --vanilla tests/test-capability-scope.R
Rscript --vanilla tests/test-console-security.R
Rscript --vanilla tests/test-power-safety.R
Rscript --vanilla tests/test-docs-security.R
./bin/cops-sanity-check
```

Also verify the real listener/firewall state, server certificate chain and
hostname, WebSockets, recovery access, role denials, SSH/BMC boundaries, mail
logs, backups, and report sharing. Unit tests cannot prove network policy.

## Related documentation

- [Security reporting policy](../SECURITY.md)
- [Authentication](auth.md)
- [Installation](installation.md)
- [IPMI](ipmi.md)
- [Public Release Checklist](public-release-checklist.md)
