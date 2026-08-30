# Security

> [← Back to README](../README.md)

COPS is a privileged operations application. Its security model combines
network isolation, HTTPS, optional device mTLS, Linux identity, TOTP,
server-side capabilities, protected credentials, guarded command construction,
and auditable state changes.

![Security model](infographics/security-model.svg)

## Trust boundaries

```text
Browser
  │ HTTPS; optional client certificate
  ▼
Frontend Nginx
  │ overwrites trusted headers + adds proxy secret
  ▼ loopback reverse-tunnel upstream
COPS management host
  ├── Shiny authorization and audit
  ├── root-protected runtime secrets/state
  ├── ipmitool to BMCs
  └── constrained SSH/pdsh to managed hosts
```

Shiny, enrollment, and console/websockify services bind to loopback in
production. The management host initiates the reverse tunnel. Nginx is the only
public TLS boundary and must overwrite—not pass through—client-verification,
source, forwarded-host/proto, and proxy-secret headers.

## HTTPS and proxy authentication

- Public HTTP returns a redirect only; login and enrollment are HTTPS-only.
- TLS is restricted to approved protocol/cipher policy and includes HSTS and
  defensive browser headers.
- Shiny accepts secure forwarded context only from loopback with a
  constant-time-validated shared proxy secret and the exact configured host.
- WebSocket upgrades are forwarded explicitly with buffering disabled.
- Source, config, dotfiles, keys, databases, logs, and internal endpoints are
  denied at the frontend.

## Device certificate enrollment

COPS can require a client certificate before user login:

1. An eligible Linux user completes email-code authorization over HTTPS.
2. The installer verifies the approved Server CA fingerprint.
3. A private key is generated locally and never submitted.
4. Only a CSR is sent; the Device CA signs a short-lived client-auth
   certificate after validating identity, authorization, key strength, and SAN
   policy.
5. Nginx validates certificate possession/chain/CRL; Shiny validates trusted
   proxy context and ACTIVE registry state.
6. The user still signs in with Linux username, TOTP, and application role.

![Device enrollment](infographics/device-enrollment.svg)

Server trust and device trust use separate CAs. Supported rollout modes are
`disabled`, `audit`, `optional`, and `enforced`. Promotion to enforced is an
explicit two-tier administrative action only after enrollment, recovery,
revocation, CRL publication, session recheck, and representative-browser tests.

See [`DEVICE_CERTIFICATE_ENROLLMENT.md`](DEVICE_CERTIFICATE_ENROLLMENT.md).

## Identity and authentication

- Linux/SSSD establishes whether a username exists and is eligible.
- Application access state can remain pending, allowed, disabled, or banned
  without changing the system account.
- Initial enrollment and reset use institutional email codes with generic
  public responses and rate limits.
- TOTP secrets are protected with a root-owned master key outside git.
- Sessions have expiry/revocation semantics and are rechecked against access
  and, when enforced, device state.
- Maintenance/auth modes provide controlled operational recovery; they are not
  browser bypasses.

## Authorization

Roles map to capabilities such as read, maintenance, power, configuration,
user management, notification rules, and device administration. Every
state-changing server handler checks capability through the authorization
guard. UI visibility is convenience only.

Use least privilege:

- **viewer** for observation;
- **operator** for approved scheduler maintenance;
- **admin** only for power, configuration, users/rules/devices, or destructive
  workflows.

Additional grants are explicit and should be periodically reviewed.

## Infrastructure credentials

### BMC

- Credentials live in a root-protected file outside the checkout.
- Passwords are passed through protected environment handling and
  `ipmitool -E`, never the visible `-P` argument.
- Browser responses, snapshots, reports, inventory, and logs must not contain
  the password.

### SSH

- Use dedicated keys, noninteractive BatchMode, bounded connect/command
  timeouts, validated targets, and reviewed host keys.
- The frontend has no need to initiate SSH to the management host.
- Tunnel keys should be constrained to their forwarding purpose.

### PKI and application keys

- Server and Device CA private keys, passphrases, proxy secret, TOTP master key,
  and session/auth databases are runtime secrets outside git.
- The Device CA private key never goes to the frontend or enrolled device.
- Generated private device keys never go to the server.

## Safe command construction

Node names, SSH targets, BMC addresses, action values, and session identifiers
are validated against strict formats. Commands use argv vectors or controlled
wrappers; arbitrary browser text is not interpolated into privileged shell
commands.

Custom notification rules are the explicit exception: an administrator writes
a Bash/Python program intended to execute remotely. COPS validates the target
set, base64-transports the script, uses one bounded `pdsh` call, enforces timeout
and size limits, and records per-node status. Authoring remains privileged
remote code execution and must be treated accordingly.

## Power and maintenance interlocks

Power actions require admin permission, target validation, confirmation, BMC
resolution, and a Slurm drain-state safety check. Drain/resume requires operator
or admin permission and validated node/reason values. Actions are audited and
can generate dedicated notifications.

SEL clear archives current evidence before destructive clear according to the
configured workflow.

## Consoles

SSH, SOL, and vendor console sessions use node/session-scoped tokens with a
finite TTL. `tmux` isolates interactive processes, input is sent literally,
and x11vnc uses one-tile mode to limit shared-memory pressure. Console endpoints
and websockify must not be public.

![Console flow](infographics/console-flow.svg)

## Audit and notifications

Authentication, access changes, authorization failures, maintenance, power,
SEL, configuration, rule, device, and security events are recorded. The audit
tailer can emit structured journal entries. Email alerts use a durable outbox,
retry policy, idempotency keys, and flood caps; message content is escaped and
subjects reject CR/LF injection.

Do not include secrets in custom-command stdout, audit reasons, report labels,
or notification descriptions.

## Data and reports

Snapshots, logs, reports, delivery history, device registry, and auth stores can
contain operational or personal information. Apply filesystem permissions,
retention, backups, and sharing controls. Review generated reports before
external distribution.

## Threat and control summary

| Threat | Primary controls | Residual risk |
|---|---|---|
| Direct backend access | Loopback bind, tunnel, firewall/listener review | Local root/host compromise |
| Forged proxy headers | Loopback source + shared proxy secret + header overwrite | Frontend or management compromise |
| Credential disclosure | External protected files, environment handling, deny rules | Privileged local process/root |
| Unauthorized action | Server-side capabilities, validation, interlocks, audit | Misassigned role or compromised account/device |
| Device certificate theft | Local key, mTLS proof, registry, CRL, short lifetime | Compromised endpoint with usable key |
| Enrollment token theft | Short lifetime, hashing, single use, rate limits | One issuance if stolen before use |
| Notification flood | Transition batching, cooldown, idempotency, recipient caps | Misconfigured broad custom output |
| Stale/false operational decision | Freshness and provenance labels, conservative report caveats | Incomplete or incorrect source evidence |

## Security verification

```bash
Rscript --vanilla tests/test-tls-security.R
Rscript --vanilla -e 'library(testthat); test_file("tests/testthat/test-auth.R")'
Rscript --vanilla tests/test-invitations.R
Rscript --vanilla tests/test-user-permissions.R
Rscript --vanilla tests/test-notifications.R
Rscript --vanilla tests/test-custom-rules.R
.venv-bootstrap/bin/python -m unittest tests.bootstrap.test_bootstrap -v
./bin/cops-sanity-check
```

Also verify real listener/firewall state, HTTPS chain/hostname, WebSockets,
device enrollment/revocation, recovery access, role denials, SSH/BMC boundaries,
mail logs, backups, and report sharing. Unit tests cannot prove network policy.

## Related documentation

- [Security reporting policy](../SECURITY.md)
- [Device Certificate Enrollment](DEVICE_CERTIFICATE_ENROLLMENT.md)
- [Authentication](auth.md)
- [IPMI](ipmi.md)
- [Installation](installation.md)
- [Public Release Checklist](public-release-checklist.md)
