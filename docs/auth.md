# Authentication, Access, and Authorization

> [← Back to README](../README.md)

## Authentication providers

COPS supports two authentication providers, selected by `auth.mode` in
`config/auth.yml` and overridable at runtime by root through
`bin/cops-authctl`:

- **CAS (default).** Ordinary users authenticate through CWRU CAS 3.0
  (`login.case.edu`). The browser is redirected to CAS `/login`, returns
  with a service ticket, and the server validates it against
  `/p3/serviceValidate` before creating a local COPS session. University
  passwords never reach the COPS process; service tickets are never
  logged or persisted (only a short-lived SHA-256 replay cache).
- **Local.** Root-recovery only. The configured local principals
  (`auth.local.allowed_users`, default `root`) authenticate with a COPS
  password. Ordinary users cannot create or restore sessions while this
  provider is active — their accounts and authorization records are fully
  preserved.

Local password login is restricted to the local principals **in every
mode**. A CAS outage never enables passwords for ordinary users; switching
providers is an explicit, audited root decision
(`auth.mode_switch.fallback_on_cas_failure` must remain `false`).

## Authentication chain

![Authentication chain](infographics/auth-chain.svg)

The browser connection uses server-authenticated HTTPS. COPS does not require
or inspect a client/device certificate. Both providers converge on the same
post-identity checks: Linux/SSSD identity (when required), COPS access state,
and server-side capabilities. The authentication method never determines a
user's role.

## CAS flow

1. The sign-in page offers **Sign In with CWRU CAS**. The button navigates
   to `base_url + login_path` with `service=` set to the deployment's
   public URL (explicit `auth.cas.service_url`, or derived from the
   browser-visible scheme/host/port/base path — reverse-proxy safe).
2. CAS returns the browser to the service URL with `?ticket=ST-...`.
3. The server validates the ticket over HTTPS using the exact same service
   URL. The response parser rejects any document containing `<!...`
   declarations before extracting `cas:user`, so XML external entities
   cannot resolve.
4. The asserted username is normalized (`auth.cas.username_case`), then
   must satisfy `require_linux_identity`, `require_cops_approval`
   (ALLOWED), and the capability check. The ticket hash is claimed in a
   single-use replay cache before a session is issued.
5. A COPS session is created with `auth_method = "cas"` and the ticket is
   stripped from the browser URL via `history.replaceState`.

## Root recovery sign-in

A collapsed **Emergency root recovery** section on the CAS sign-in page
(and the only form under local provider) accepts the root credential.
Root login has a dedicated sliding lockout
(`auth.root.max_failed_attempts` inside `lockout_minutes`, failures only),
tighter session limits (`auth.root.session_*`), and full audit coverage.
An optional root-owned verifier file
(`auth.local.root_password_hash_file`) can hold a libsodium verifier as an
extra credential source; the operating-system root password is never used.

## Provider switching

Root manages the provider outside the browser, atomically, with a reason:

```bash
sudo /opt/COPS/bin/cops-authctl status
sudo /opt/COPS/bin/cops-authctl provider local --reason "CAS IdP outage - root recovery only"
sudo /opt/COPS/bin/cops-authctl provider cas   --reason "CAS service restored"
```

The provider file (`auth-provider.json`, next to the mode control file) is
root-owned; Shiny reads only. Missing file → configured `auth.mode`;
corrupt file → fails closed to `cas`. On a switch to `local`, sessions
whose `auth_method` no longer satisfies the provider policy are revoked at
next validation with `revoked_reason = provider_switch`. Access states,
capability grants, group mappings, and audit history are never touched by
a switch.

## First-time password setup

Self-service temporary-password enrollment and reset are disabled by
default (`auth.local.password_enrollment_enabled` /
`password_reset_enabled: false`). While disabled, requests from **any**
user — including local principals — are accepted silently with nothing
issued (no account disclosure, and a crafted request can never displace
the root credential). Unapproved first-time requests still record a
PENDING access request for administrator review. Root credential
recovery is the out-of-band `bin/cops-authctl create-breakglass` path.
Invitations are an access-approval action only — they never carry a
credential.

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

Transport-layer trust is provided by the upstream HTTPS terminator. COPS does
not distribute or install certificates and does not use browser client
 certificates or device registration.

## Linux identity and access state

COPS reads Linux/SSSD identity and group membership using standard account
lookups. It never creates, deletes, renames, unlocks, or changes a system or
directory-account password. The COPS password is an application credential
usable only by local recovery principals.

The authentication database tracks pending, allowed, disabled, and banned
identities. Disabling, banning, or removing a user revokes active COPS sessions;
a password reset revokes them when the replacement password is committed.
Bootstrap administrators are a first-install mechanism and should be minimized.
CAS users need no COPS credential at all — `auto_provision_access: false`
means an administrator must approve every account regardless of provider.

## Sessions and capabilities

Successful login (CAS or root recovery) creates server-side session state and
a browser token recording `auth_method`. Session restoration rechecks expiry,
access state, provider policy, Linux eligibility, and capabilities. Logout or
revocation invalidates server state. Session transport remains the existing
localStorage token channel; the `auth.session.*_cookies` flags in
`config/auth.yml` are accepted configuration that take effect only if a
cookie transport is ever implemented.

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

Operational mode (NORMAL / MAINTENANCE / LOCKDOWN) is separate from provider
selection and managed the same way as before:

```bash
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
Rscript --vanilla tests/test-auth-cas.R
Rscript --vanilla tests/test-password-auth.R
Rscript --vanilla tests/test-auth-hardening.R
Rscript --vanilla tests/test-invitations.R
Rscript --vanilla tests/test-https-ca-onboarding.R
```

## Related documentation

- [User Guide](user-guide.md)
- [Security](security.md)
- [Configuration](configuration.md)
