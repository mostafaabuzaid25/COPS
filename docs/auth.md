# Authentication, Access, and Authorization

> [← Back to README](../README.md)

## Authentication chain

![Authentication chain](infographics/auth-chain.svg)

The browser connection uses server-authenticated HTTPS. COPS does not require
or inspect a client/device certificate.

## First-time password setup

1. Select **First-time password setup** on the sign-in page and enter the
   Linux username.
2. COPS verifies the identity and access policy without disclosing the result
   in the public response. A new request may remain pending for administrator
   approval.
3. For an allowed user, COPS generates a cryptographically random, short-lived
   temporary password and sends it only to the derived institutional address.
4. Signing in with the temporary password opens the mandatory password-change
   page. It does not create an application session.
5. After the user chooses a valid permanent password, COPS activates the
   credential and creates the first session.

The same out-of-band flow is used by **Forgot password?**. Requesting a reset
does not disable the current password or sessions. They are revoked only after
the temporary password is proven and the replacement password is committed.
Public responses are generic and requests are rate-limited to reduce account
enumeration and abuse.

## Password protection

COPS stores only salted, memory-hard password verifiers produced by libsodium.
Temporary passwords are never returned to the browser, written to logs, or
stored in plaintext. They expire after 30 minutes by default. The forced-change
token is single-use, bound to the requesting client address, and expires after
5 minutes by default.

User-chosen passwords must be at least 15 characters by default, may contain
spaces and Unicode, and are checked against a blocklist of common values.
COPS does not impose arbitrary upper/lowercase or symbol composition rules.
The temporary password cannot be reused as the permanent password.

## HTTPS root-CA onboarding

The private COPS HTTPS server is signed by a self-signed site root CA. This
public certificate is distributed separately from authentication:

1. Allowing a user sends an approval email with the root CA attached.
2. The message includes the exact SHA-256 fingerprint and platform-specific
   trust-store instructions.
3. An allowed user can request a rate-limited resend from **Get HTTPS root CA**
   on the sign-in page. The public response is identical for every account
   state.
4. An administrator can resend it from **Config → Users & Access**.

Only the public CA is attached. Installing it establishes server trust; it does
not authenticate a user, create a client certificate, or unlock COPS.

## Linux identity and access state

COPS reads Linux/SSSD identity and group membership using standard account
lookups. It never creates, deletes, renames, unlocks, or changes a system or
directory-account password. The COPS password is an application credential.

The authentication database tracks pending, allowed, disabled, and banned
identities. Disabling, banning, or removing a user revokes active COPS sessions;
a password reset revokes them when the replacement password is committed.
Bootstrap administrators are a first-install mechanism and should be minimized.

## Sessions and capabilities

Successful permanent-password login creates server-side session state and a
browser token. Session restoration rechecks expiry, access state, credential
state, Linux eligibility, and capabilities. Logout or revocation invalidates
server state.

`config/permissions.yml` maps Linux groups to capabilities. The default groups
are:

| Group | Capabilities |
|---|---|
| `cops-viewer` | Dashboard, racks, nodes, sensors, inventory read |
| `cops-operator` | Viewer + `jobs:view`, `jobs:details`, `node:drain`, `node:resume`, `collection:run` |
| `cops-power` | `bmc:view`, `bmc:power`, `sol:view`, `sol:interactive`, `bmc:console` |
| `cops-notify-admin` | `notifications:view`, `notifications:manage`, `notifications:test` |
| `cops-custom-rule-admin` | `notifications:view`, `custom-rules:manage`, `custom-rules:execute` |
| `cops-auth-admin` | User management, enrollment, reset, audit, security |
| `cops-admin` / `root` | Wildcard (`*`) |

Shorthand roles used in prose:

- viewer: `cops-viewer`;
- operator: `cops-operator` + `cops-power`;
- admin: `cops-admin` or `root`.

Every state-changing handler performs a server-side authorization check. The
browser is never the authorization boundary.

## Operational modes

Root manages authentication mode outside the browser:

```bash
sudo /opt/COPS/bin/cops-authctl status
sudo /opt/COPS/bin/cops-authctl maintenance --reason "Identity maintenance" --expires-in 60m
sudo /opt/COPS/bin/cops-authctl normal --reason "Maintenance complete"
```

Invalid or unreadable control state fails closed to lockdown. Recovery requires
server access and an audited transition back to normal mode.

## Persistent state and migration

`COPS_AUTH_DB` stores access state, password verifiers, forced-change tokens,
sessions, invitations, capability grants, and audit metadata. The database uses
WAL, foreign-key enforcement, secure deletion, and a bounded busy timeout.

Authentication schema version 2 removes the obsolete TOTP tables and revokes
existing sessions during migration. Back up the database before an upgrade, but
do not restore a pre-migration database over an active version-2 deployment.

## Mail

COPS submits through the configured local `sendmail` interface. It does not
install, configure, restart, or modify the host MTA. Local acceptance is not
proof of final delivery; use delivery history and the MTA log.

## Tests

```bash
Rscript --vanilla tests/test-password-auth.R
Rscript --vanilla tests/test-auth-hardening.R
Rscript --vanilla tests/test-invitations.R
Rscript --vanilla tests/test-https-ca-onboarding.R
```

## Related documentation

- [User Guide](user-guide.md)
- [Security](security.md)
- [Configuration](configuration.md)
