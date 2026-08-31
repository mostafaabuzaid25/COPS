# Security

> [← Back to README](../README.md)

COPS is a privileged operations application. Its security model combines
network isolation, server-authenticated HTTPS, Linux identity, TOTP,
server-side capabilities, protected credentials, guarded command construction,
and auditable state changes. COPS does not use client certificates or a device
enrollment gate.

![Security model](infographics/security-model.svg)

## Trust boundaries

```text
Browser
  │ server-authenticated HTTPS
  ▼
Frontend Nginx
  │ overwrites forwarded headers + adds proxy secret
  ▼ loopback reverse-tunnel upstream
COPS management host
  ├── Shiny authentication, authorization, and audit
  ├── root-protected runtime secrets/state
  ├── ipmitool to BMCs
  └── constrained SSH/pdsh to managed hosts
```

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
- The public self-signed root CA can be mailed only to an allowed user's
  derived institutional address. Requests are rate-limited, return a generic
  response, and are audited.
- No client certificate, device registry, or certificate public-key gate
  participates in login.
- `/documentation/` is intentionally unauthenticated. It is generated only
  from the curated public-guide catalog and published infographics; it does not
  expose arbitrary source paths, configuration, reports, or runtime state.

## Identity and authentication

- Linux/SSSD establishes whether a username exists and is eligible.
- Application access can be pending, allowed, disabled, or banned without
  changing the Linux account.
- Initial TOTP enrollment and reset use institutional email codes with generic
  public responses, single-use token hashes, and rate limits.
- TOTP secrets are protected with a root-owned master key outside git.
- Sessions have idle/absolute expiry and server-side revocation semantics.
- Access state and capabilities are rechecked; logout revokes server state.
- Maintenance and lockdown modes are controlled operational states, not browser
  bypasses.

## Authorization

Roles map to capabilities such as read, maintenance, power, configuration,
user management, and notification-rule administration. Every state-changing
server handler must check capability through the authorization guard. UI
visibility is convenience only.

- **viewer** observes dashboards and evidence;
- **operator** performs approved scheduler maintenance;
- **admin** manages power, configuration, users, rules, and destructive actions.

Additional grants are explicit and should be periodically reviewed.

## Infrastructure credentials

### BMC

- Credentials live in a root-protected file outside the checkout.
- Passwords are supplied through protected environment handling and
  `ipmitool -E`, never a visible `-P` argument.
- Browser responses, snapshots, reports, inventory, and logs must not expose
  credentials.

### SSH

- Use dedicated keys, noninteractive BatchMode, bounded timeouts, validated
  targets, and reviewed host keys.
- The frontend does not initiate SSH to the management host.
- Tunnel keys should be constrained to their forwarding purpose.

### HTTPS and application keys

- The HTTPS server private key, proxy secret, TOTP master key, and session/auth
  databases are runtime secrets outside git.
- Only the HTTPS frontend reads the server private key.
- Shiny may read only the public root certificate identified by
  `SERVER_CA_CERT` to attach it to approved-user mail. It validates that the
  file is a self-signed certificate and never reads either CA or server private
  keys.
- Public server certificate metadata and fingerprints may be displayed or
  mailed for trust verification; private key material is never exposed.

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

## Power, maintenance, and console controls

Power actions require admin permission, target validation, confirmation, BMC
resolution, and a Slurm drain-state safety check. Drain/resume requires an
operator or admin and validated node/reason values. SEL clear archives evidence
before the destructive clear workflow. Fleet SEL operations use direct IPMI
LANplus for configured BMCs and pass credentials through `IPMI_PASSWORD`, never
through process arguments or logs. A clear is successful only after a live
post-clear read contains no actionable records; failures preserve the previous
evidence and are reported as stale.

SSH, SOL, and vendor console sessions use node/session-scoped tokens with a
finite TTL. `tmux` isolates interactive processes, input is sent literally, and
x11vnc uses one-tile mode to limit shared-memory pressure. Console endpoints and
websockify must not be public.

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
| TOTP enrollment token theft | Short lifetime, hashing, single use, rate limits | One enrollment/reset if stolen before use |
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
