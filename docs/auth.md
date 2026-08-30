# Authentication, Access, and Authorization

> [← Back to README](../README.md)

## Authentication chain

```text
Optional approved device certificate
              +
Linux/SSSD identity eligibility
              +
COPS access state (pending / allowed / disabled / banned)
              +
TOTP
              +
server-side capabilities
```

Device mTLS, when enforced, proves possession of an ACTIVE registered device
key before login. It does not replace the user controls below.

## Linux identity

COPS reads Linux/SSSD identity and group membership with standard account
lookups. It never creates, deletes, renames, unlocks, or changes passwords for
system/directory accounts.

An administrator can add/invite an existing eligible identity to COPS. Public
enrollment responses are deliberately generic to limit account enumeration.

## Application access state

The authentication database tracks whether an identity is pending, allowed,
disabled, or banned. Disabling/banning revokes active application sessions but
does not change the underlying Linux account.

Bootstrap administrators are configured explicitly and should be minimized.

## TOTP enrollment and reset

1. The user requests access or reset with a Linux username.
2. COPS verifies eligibility and policy without disclosing the result publicly.
3. A short-lived code is sent through the existing local sendmail interface to
   the derived institutional address.
4. After code verification, COPS displays a QR/secret.
5. The user proves the current RFC 6238 code to activate it.

TOTP secrets are protected at rest using `COPS_MASTER_KEY`, stored outside git
with restrictive permissions. Email codes are short-lived, rate-limited, and
not a replacement for TOTP during normal login.

## Sessions

Successful login creates server-side session state and a browser token. Session
restoration rechecks expiry and user access; device registry state is also
rechecked when mTLS is enforced. Logout/revocation invalidates server state.

## Capabilities

`config/permissions.yml` maps Linux groups and application roles to
capabilities. Common roles are:

- viewer: read dashboards and reports;
- operator: viewer plus approved maintenance operations;
- admin: operator plus power, configuration, users, rules, and device security.

Handlers call the server-side authorization guard before every state-changing
operation. The browser is never trusted to enforce role boundaries.

## Operational modes

Root manages authentication mode outside the browser:

```bash
sudo /opt/COPS/bin/cops-authctl status
sudo /opt/COPS/bin/cops-authctl maintenance --reason "Identity maintenance" --expires-in 60m
sudo /opt/COPS/bin/cops-authctl normal --reason "Maintenance complete"
```

Invalid/unreadable control state fails closed to lockdown. Emergency device
certificate rollback is separate and requires server access; see
[`DEVICE_CERTIFICATE_ENROLLMENT.md`](DEVICE_CERTIFICATE_ENROLLMENT.md).

## Persistent state

`COPS_AUTH_DB` stores access, protected TOTP records, tokens, sessions,
invitations, grants, and audit metadata. `COPS_MASTER_KEY` and any legacy
password material are separate root-protected files. Back up database and
master key together; losing one can make protected TOTP state unusable.

## Mail

COPS submits through the configured local `sendmail` interface. It does not
install, configure, restart, or modify the host MTA. Local acceptance is not
proof of final mailbox delivery; use delivery history and the MTA log.

## Tests

```bash
Rscript --vanilla -e 'library(testthat); test_dir("tests/testthat")'
Rscript --vanilla tests/test-invitations.R
Rscript --vanilla tests/test-user-permissions.R
Rscript --vanilla tests/test-tls-security.R
.venv-bootstrap/bin/python -m unittest tests.bootstrap.test_bootstrap -v
```

## Related documentation

- [User Guide](user-guide.md)
- [Security](security.md)
- [Device Certificate Enrollment](DEVICE_CERTIFICATE_ENROLLMENT.md)
- [Configuration](configuration.md)
