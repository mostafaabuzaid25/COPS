# Security Policy

## Supported versions

COPS is currently a beta project. Security fixes are applied to the latest
development and release branches; older snapshots are not supported.

## Reporting a vulnerability

Do not open a public issue for a suspected vulnerability. Contact the
repository maintainers privately through the security-reporting channel shown
on the repository host. Include affected version/commit, reproduction steps,
impact, and any suggested mitigation. Do not include production credentials,
certificates with private keys, inventory, or user data.

Maintainers should acknowledge a report within five business days, coordinate
validation and remediation privately, and publish a concise advisory after a
fix is available when disclosure is appropriate.

## Deployment boundary

COPS can execute privileged infrastructure operations. A safe deployment must:

- bind Shiny, enrollment, and console services to loopback;
- put browser traffic behind an HTTPS reverse proxy with WebSocket support;
- store BMC credentials, authentication keys, databases, and CA private keys
  outside the repository with restrictive permissions;
- use dedicated SSH keys and least-privilege network paths;
- enable server-side role checks and audit logging;
- keep the device-certificate rollout in audit/optional mode until recovery
  devices and revocation have been tested;
- review generated reports and logs before sharing them externally.

See [`docs/security.md`](docs/security.md) and
[`docs/DEVICE_CERTIFICATE_ENROLLMENT.md`](docs/DEVICE_CERTIFICATE_ENROLLMENT.md)
for the security model and deployment procedures.
