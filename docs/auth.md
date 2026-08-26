# COPS Authentication, Access Control, and Authorization

## Architecture

```text
Linux/SSSD
    → identity (getent passwd, id -nG)   READ ONLY

COPS user_access database
    → allowed / pending / banned

institutional email (username@<COPS_INSTITUTIONAL_DOMAIN>)
    → TOTP enrollment and reset verification

TOTP (RFC 6238)
    → authentication

Linux groups
    → COPS capabilities (config/permissions.yml)

existing server mail
    → token delivery   READ ONLY

root cops-authctl
    → maintenance mode
```

## Concepts

* **Linux identity** — `getent passwd USER`, `id -nG USER`. COPS never modifies Linux.
* **COPS user access** — local `user_access` table: `PENDING`, `ALLOWED`, `BANNED`.
* **TOTP** — RFC 6238 one-time passwords; secrets encrypted at rest with libsodium.
* **Linux group capabilities** — each recognized Linux group maps to a list of capabilities.

## Database

`<COPS_AUTH_DB>` (configurable via `COPS_AUTH_DB`)

Tables: `user_access`, `totp_users`, `enrollment_tokens`, `auth_sessions`, `audit_log`.

Master key: `<COPS_MASTER_KEY>` (root `0600`).

## Initial setup

```bash
sudo mkdir -p $(dirname <COPS_MASTER_KEY>) $(dirname <COPS_AUTH_MODE_FILE>)
sudo chmod 0700 $(dirname <COPS_MASTER_KEY>)
sudo chmod 0750 $(dirname <COPS_AUTH_DB>)
sudo openssl rand -hex 32 | sudo tee <COPS_MASTER_KEY>
sudo chmod 0600 <COPS_MASTER_KEY>
sudo chown root:root <COPS_MASTER_KEY>
```

Set `COPS_BOOTSTRAP_ADMINS=root` (or a comma-separated list of Linux users that should be `ALLOWED` automatically).

## Enrollment

1. Admin allows a Linux user on the **Users & Access** tab.
2. User clicks "Set up authenticator", enters Linux username.
3. COPS verifies the account is `ALLOWED` and sends an enrollment token to `username@<COPS_INSTITUTIONAL_DOMAIN>`.
4. User enters the token, scans the QR code, and verifies the first 6-digit code.

## Login

1. User enters Linux username and current TOTP code.
2. COPS verifies Linux account, `ALLOWED` state, TOTP, and group capabilities.
3. A server-side session is created and stored in `localStorage`.

## Banning a user

Banning a user on **Users & Access** immediately updates `user_access` and revokes all active sessions.

## Maintenance mode

Root only, outside Shiny:

```bash
sudo <COPS_APP_DIR>/bin/cops-authctl status
sudo <COPS_APP_DIR>/bin/cops-authctl maintenance --reason "SSSD work" --expires-in 60m
sudo <COPS_APP_DIR>/bin/cops-authctl normal --reason "SSSD work complete"
```

Invalid or unreadable control file causes `LOCKDOWN`.

## Mail

COPS discovers the existing mail transport (`sendmail`, `mailx`, `Postfix`) and uses it read-only. It never installs, configures, restarts, or modifies any mail service.

## Capabilities

Configured in `config/permissions.yml`. Admin groups can be added by the system administrator outside COPS.

## Tests

```bash
Rscript -e 'library(testthat); test_dir("tests/testthat")'
```
