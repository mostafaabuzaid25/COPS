# Authentication, Access, and Authorization

> [← Back to README](../README.md)

## Authentication chain

```text
Linux/SSSD identity eligibility
              +
COPS access state (pending / allowed / disabled / banned)
              +
TOTP
              +
server-side capabilities
```

The browser connection is protected by ordinary server-authenticated HTTPS.
COPS does not require or inspect a client/device certificate.

## HTTPS root-CA onboarding

The private COPS HTTPS server is signed by a self-signed site root CA. This
public certificate is distributed separately from authentication:

1. Allowing a user sends an approval email with the root CA attached.
2. The message includes the exact SHA-256 fingerprint and platform-specific
   trust-store instructions.
3. An allowed user can request a rate-limited resend from **Get HTTPS root CA**
   on the sign-in page. The public response is identical for unknown,
   pending, banned, and allowed names to prevent account enumeration.
4. An administrator can resend to one selected allowed user or all allowed
   users from **Config → Users & Access**.

Only the public CA is attached. The CA private key and HTTPS server private key
are never read by the mail path. Installing the CA establishes server trust; it
does not authenticate the user and creates no browser certificate. Login never
checks CA availability, a certificate fingerprint, or browser trust state.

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
restoration rechecks expiry and user access. Logout/revocation invalidates
server state.

## Capabilities

`config/permissions.yml` maps Linux groups and application roles to
capabilities. Common roles are:

- viewer: read dashboards and reports;
- operator: viewer plus approved maintenance operations;
- admin: operator plus power, configuration, users, rules, and security policy.

Handlers call the server-side authorization guard before every state-changing
operation. The browser is never trusted to enforce role boundaries.

## Operational modes

Root manages authentication mode outside the browser:

```bash
sudo /opt/COPS/bin/cops-authctl status
sudo /opt/COPS/bin/cops-authctl maintenance --reason "Identity maintenance" --expires-in 60m
sudo /opt/COPS/bin/cops-authctl normal --reason "Maintenance complete"
```

Invalid or unreadable control state fails closed to lockdown. Recovery requires
server access and an audited transition back to normal mode.

## Persistent state

`COPS_AUTH_DB` stores access, protected TOTP records, tokens, sessions,
invitations, grants, and audit metadata. `COPS_MASTER_KEY` and any legacy
password material are separate root-protected files. Back up database and
master key together; losing one can make protected TOTP state unusable.

The authentication schema and key prerequisites are initialized once when the
Shiny process starts, not once per browser session. The database uses WAL,
foreign-key enforcement, and a bounded 15-second busy timeout so short writer
overlap does not turn into an intermittent login or enrollment failure. If
startup validation fails, COPS presents a fail-closed access-unavailable page
and does not create a partially authenticated session.

## Mail

COPS submits through the configured local `sendmail` interface. It does not
install, configure, restart, or modify the host MTA. Local acceptance is not
proof of final mailbox delivery; use delivery history and the MTA log.

## Tests

```bash
Rscript --vanilla -e 'library(testthat); test_dir("tests/testthat")'
Rscript --vanilla tests/test-invitations.R
Rscript --vanilla tests/test-user-permissions.R
Rscript --vanilla tests/test-https-security.R
Rscript --vanilla tests/test-https-ca-onboarding.R
```

## Related documentation

- [User Guide](user-guide.md)
- [Security](security.md)
- [Configuration](configuration.md)
