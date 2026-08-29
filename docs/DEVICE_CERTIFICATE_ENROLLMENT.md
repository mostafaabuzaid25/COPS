# COPS Device Certificate Enrollment

## Overview

COPS (`cops.case.edu`) protects its login form from a specific and dangerous
attack: a user clicking **"Advanced → Continue to site"** on an untrusted
browser certificate warning and then reaching the COPS TOTP login form.

Because the browser still performs an HTTPS handshake after that click, the
server cannot reliably detect the warning from the connection alone. The
enrollment gate therefore requires a *device-side proof* that the COPS Root CA
has been installed into the operating system trust store and that normal
HTTPS validation succeeds.

This document describes the architecture, threat model, deployment, and
operational procedures.

## Architecture

```text
COPS Enrollment Portal (bootstrap)
        │
        ▼
Linux username validation (getent passwd, argv, no shell)
        │
        ▼
Short-lived enrollment created (token stored as SHA-256)
        │
        ▼
Approved CA + installer download
        │
        ▼
Local installer (Windows PowerShell / Linux+macOS shell)
        │
        ├── verifies CA SHA-256 fingerprint
        ├── installs CA into OS trust store
        ├── refreshes system trust
        └── makes a fresh HTTPS request to https://cops.case.edu/api/enrollment/verify
                  │
                  ▼
        Server verifies enrollment, issues one-time transition token
                  │
                  ▼
        Browser opens /enrollment/complete?t=<transition-token>
        HttpOnly Secure cookie cops_device_trust is set
                  │
                  ▼
           COPS Login Gate
                  │
                  ▼
             Username + TOTP
                  │
                  ▼
                 COPS
```

The four security concepts are kept separate:

1. **Certificate trust** — the device must trust the COPS Root CA.
2. **Device/enrollment verification** — the installer proves trust was installed.
3. **User authentication** — Linux username + TOTP.
4. **COPS authorization** — group-based capabilities.

A verified device is **not** an authenticated user. A valid Linux username is
**not** an authenticated user. Only the normal COPS TOTP flow authenticates and
authorizes.

## Threat model

| Threat | Mitigation |
| --- | --- |
| User bypasses cert warning and reaches `/login` | Login gate requires a valid `cops_device_trust` cookie issued only by the bootstrap `/enrollment/complete` endpoint. |
| Attacker replays an enrollment token | Enrollment token can only be used once for `/api/enrollment/verify`; status advances past the allowed verify states. |
| Attacker steals transition token from URL | One-time, short-lived (5 minutes), consumed immediately; cannot be replayed. |
| Attacker steals device-trust cookie | HttpOnly Secure SameSite cookie; tied to a server-side record with expiry and optional revocation. |
| Installer is tampered with | Installer embeds the pinned SHA-256 of the public CA; refuses to install on mismatch. |
| Private keys leaked via download | Nginx denies `.key`, `.env`, `.git`, SQLite, logs, backups; only `cops-root-ca.crt` and helpers are served. |
| Command injection via username | Username validated by regex; `getent passwd USER` is executed as argv array, never a shell string. |
| Spoofed proxy headers | Nginx overwrites `X-Forwarded-*` and `X-COPS-Proxy-Secret`; upstream validates the shared secret. |
| Direct access to port 3838 or 8090 | Shiny and bootstrap bind 127.0.0.1 only; firewall blocks external access. |

## CA hierarchy

* `cops-root-ca.crt` — public COPS Internal Root CA.  Distributed by the
  enrollment service and installed into the device trust store.
* `cops.case.edu` server certificate — the TLS certificate served by Nginx.
  It is signed by the COPS Internal Root CA (or a sub-CA if you use one).
* **Never distributed:** `cops-root-ca.key`, `cops.case.edu.key`.

The authoritative SHA-256 fingerprint of `cops-root-ca.crt` is calculated
server-side and embedded into each generated installer.

## Enrollment states

Server-side states stored in the `enrollment.sqlite` database:

```text
NEW
  │
  ▼
USER_VERIFIED          (username validated, token created)
  │
  ▼
CA_DOWNLOADED          (public CA downloaded)
  │
  ▼
INSTALLER_DOWNLOADED   (Install-COPS-CA.ps1 or install-cops-ca.sh downloaded)
  │
  ▼
CA_INSTALLED           (client-side, not server-verifiable)
  │
  ▼
TLS_VERIFIED           (device made trusted HTTPS call to /api/enrollment/verify)
  │
  ▼
DEVICE_VERIFIED        (semantic alias for TLS_VERIFIED)
  │
  ▼
AUTH_REQUIRED          (transition token consumed, device-trust cookie issued)
  │
  ▼
AUTHENTICATED          (user completed TOTP login in COPS)
```

The server never treats `INSTALLER_DOWNLOADED` as `DEVICE_VERIFIED`. The
approval proof is the fresh, normally validated HTTPS call.

## Token security

| Token | Purpose | Lifetime | Storage | Notes |
| --- | --- | --- | --- | --- |
| Enrollment token | Installer downloads and verifies | 15 minutes | SHA-256 hash only | Single-use for `/api/enrollment/verify`. |
| Transition token | Browser handoff from installer to COPS | 5 minutes | SHA-256 hash, one-time flag | Conumed by `/enrollment/complete`. |
| Device-trust token | Long-lived device trust cookie | 90 days | SHA-256 hash, status | HttpOnly, Secure, SameSite=Lax. |

Plaintext tokens are returned exactly once and never logged. The audit log
records events (`enrollment_created`, `transition_token_consumed`,
`device_trust_created`) but not the tokens themselves.

## API

### `POST /setup/validate`

Validate a Linux username and create an enrollment.

* Request body: `username=<linux_user>`
* Rate limited by source IP and by username.
* On success: returns an HTML enrollment page with the token embedded.

### `GET /ca/cops-root-ca.crt`

Download the public COPS Root CA.

### `GET /ca/Install-COPS-CA.ps1`

Download the Windows installer helper.

### `GET /ca/install-cops-ca.sh`

Download the Linux / macOS installer helper.

### `POST /api/enrollment/verify`

The installer calls this endpoint after installing the CA.

* Request body: `enrollment_token=<token>`
* Must arrive through the trusted HTTPS reverse proxy (validated by
  `X-COPS-Proxy-Secret`, `X-Forwarded-Proto: https`, `X-Forwarded-Host: cops.case.edu`).
* The server verifies the enrollment token, advances the state to
  `TLS_VERIFIED`, and creates a one-time transition token.
* Response (JSON):

```json
{
  "verified": true,
  "complete_url": "https://cops.case.edu/enrollment/complete?t=...",
  "transition_token": "...",
  "transition_expires": 1234567890
}
```

The installer must not use `curl -k`, `--insecure`, or `SkipCertificateCheck`.

### `GET /enrollment/complete?t=<transition-token>`

Browser handoff endpoint.

* Validates and consumes the one-time transition token.
* Issues the `cops_device_trust` HttpOnly Secure cookie.
* Redirects to `https://cops.case.edu/`.

### `GET /security-check`

Manual browser verification page. Also consumes the enrollment token and
produces a transition token/link for the user to click.

### `GET /internal/*`

Loopback-only internal endpoints protected by `X-COPS-Internal-Secret`. Used
for status and not exposed through Nginx.

## Windows installation

1. Download `cops-root-ca.crt` and `Install-COPS-CA.ps1`.
2. Review the PowerShell helper.
3. Right-click **Install-COPS-CA.ps1** and run with **Run as Administrator**.
4. The helper verifies the SHA-256 fingerprint, asks for confirmation, and
   installs the CA into `Cert:\LocalMachine\Root`.
5. It makes a normal HTTPS `POST` to `/api/enrollment/verify`.
6. On success it opens the browser to the `complete_url`.

The helper does **not** use `SkipCertificateCheck` or disable TLS validation.

## Linux installation

Supported distributions:

* RHEL / Rocky / AlmaLinux: `/etc/pki/ca-trust/source/anchors/`, `update-ca-trust`
* Ubuntu / Debian: `/usr/local/share/ca-certificates/`, `update-ca-certificates`

1. Download `cops-root-ca.crt` and `install-cops-ca.sh`.
2. `chmod +x install-cops-ca.sh` and run it.
3. Confirm the SHA-256 fingerprint and type `INSTALL`.
4. The script runs `sudo` to copy the CA and refresh the trust store.
5. It makes a normal HTTPS `POST` to `/api/enrollment/verify`.
6. On success it opens the browser to the `complete_url`.

The script does **not** use `curl -k`, `--insecure`, or `wget --no-check-certificate`.

## macOS installation

The shell helper detects Darwin and runs:

```bash
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain cops-root-ca.crt
```

It then calls `/api/enrollment/verify` and opens the `complete_url`.

## Firefox considerations

Firefox may use its own certificate store. If, after installing the CA at the
OS level, Firefox still warns about `cops.case.edu`, import the public CA in
**Settings → Privacy & Security → Certificates → View Certificates →
Authorities → Import** and trust it for websites.

## Nginx configuration

See `deploy/nginx/cops-ssl.conf`.

Key points:

* Bind `cops.case.edu:443` with a server certificate signed by the COPS Root CA.
* Overwrite `X-Forwarded-*` and `X-COPS-Proxy-Secret` so upstream only sees
  values from Nginx.
* Route onboarding paths (`/setup`, `/ca/`, `/security-check`,
  `/api/enrollment/verify`, `/enrollment/complete`) to the bootstrap service.
* Route `/` and WebSocket upgrades to the Shiny tunnel port.
* Deny access to `.key`, `.env`, `.git`, `config/`, `R/`, etc.
* Do not expose Shiny port 3838 or bootstrap port 8090 externally.

## Firewall requirements

* Allow inbound: `80/tcp`, `443/tcp` on the frontend (`COPS_FND`).
* Deny inbound from external networks: `3838/tcp`, `8090/tcp`, `6080/tcp`.
* The reverse SSH tunnel from `COPS_MGMT` to `COPS_FND` terminates on
  `127.0.0.1` only.

## Database schema

`enrollment.sqlite` (path: `/var/lib/cops-bootstrap/enrollment.sqlite`):

* `enrollments` — one row per enrollment attempt.
* `enrollment_events` — audit events (no secrets).
* `transitions` — one-time transition tokens.
* `device_trust` — long-lived device trust cookie records.
* `rate_limit_attempts` — rate-limit buckets.

No Linux passwords, TOTP secrets, CA private keys, or server private keys are
stored.

## Logs and audit

Bootstrap security events are written to the `enrollment_events` table and
also to the bootstrap process log (without tokens):

* `enrollment_created`
* `ca_downloaded`
* `installer_downloaded`
* `tls_verified`
* `device_trust_created`
* `transition_token_consumed`
* `transition_token_invalid`
* `tls_verification_failed`
* `authenticated`

COPS itself continues to write to `audit_log` (`auth.sqlite`) for login and
logout.

## Enrollment gate configuration

Set in `config/auth.yml`:

```yaml
device_enrollment:
  required: false
```

Or set the environment variable:

```bash
COPS_DEVICE_ENROLLMENT_REQUIRED=true
```

* `false` (default during rollout): managed/pretrusted devices with a
  `cops_device_trust` cookie can sign in directly.
* `true`: every browser must present a valid `cops_device_trust` cookie.

The Config → Security → Device Enrollment admin panel shows the current
status, the root CA fingerprint, enrollment activity, and allows revocation of
pending enrollments and trusted devices.

## Troubleshooting

| Symptom | Cause | Action |
| --- | --- | --- |
| "Secure device enrollment required" | No valid `cops_device_trust` cookie or gate enabled. | Run the installer from `/setup` on the device. |
| "SHA-256 fingerprint mismatch" | Downloaded CA does not match expected. | Do not install; contact the COPS administrator. |
| "Certificate trust not verified" | HTTPS still fails after CA install. | Restart all browser processes; check Firefox CA store. |
| "Enrollment link unavailable" | Transition token expired or consumed. | Start a new enrollment from `/setup`. |
| COPS login never appears | Device-trust cookie expired/revoked. | Re-enroll the device or, if managed, redeploy the cookie. |

## Certificate renewal

To renew the `cops.case.edu` server certificate:

1. Generate a new CSR using the existing private key.
2. Sign it with the COPS Root CA.
3. Install the new certificate on the frontend and reload Nginx.
4. Existing device trust cookies remain valid; the CA is unchanged.

## CA rotation

Root CA rotation is a **planned, administrator-driven** process:

1. Generate a new root CA offline.
2. Distribute the new public CA through the approved enrollment flow.
3. Update `COPS_PUBLIC_CA_CERT` and restart the bootstrap service.
4. Update the server certificate chain to be signed by the new CA.
5. Revoke old device trust records to force re-enrollment if desired.

There is **no one-click root CA rotation** in the UI.

## Rollback

To disable the enrollment gate and return to the existing TLS-only behavior:

```bash
sudo systemctl stop cops-hpc-ops-bootstrap
sudo systemctl disable cops-hpc-ops-bootstrap
# Update nginx to remove /setup, /ca, /security-check, /api/enrollment/verify, /enrollment/complete locations
sudo systemctl reload nginx
# Set COPS_DEVICE_ENROLLMENT_REQUIRED=false
sudo systemctl restart cops-hpc-ops-shiny
```

Existing `cops_device_trust` cookies are not validated when the gate is off.

## Deployment commands

```bash
# 1. Create the proxy secret (>= 32 chars)
sudo mkdir -p /etc/cops
sudo openssl rand -hex 32 | sudo tee /etc/cops/bootstrap-proxy.secret
sudo chmod 0600 /etc/cops/bootstrap-proxy.secret
sudo chown root:root /etc/cops/bootstrap-proxy.secret

# 2. Create the public CA directory and install the CA certificate
sudo mkdir -p /var/lib/cops-pki/public
sudo cp /path/to/cops-root-ca.crt /var/lib/cops-pki/public/cops-root-ca.crt
sudo chmod 0644 /var/lib/cops-pki/public/cops-root-ca.crt

# 3. Create the enrollment database directory
sudo mkdir -p /var/lib/cops-bootstrap
sudo chmod 0750 /var/lib/cops-bootstrap

# 4. Bootstrap venv
sudo python3 -m venv /opt/COPS/.venv-bootstrap
sudo /opt/COPS/.venv-bootstrap/bin/pip install -r /opt/COPS/bootstrap/requirements.txt

# 5. Enable and start services
sudo systemctl enable --now cops-hpc-ops-bootstrap
sudo systemctl enable --now cops-hpc-ops-tunnel
sudo systemctl reload nginx
```

## Verification commands

```bash
# Bootstrap service
sudo systemctl is-active cops-hpc-ops-bootstrap

# Test the enrollment API (from a device with the CA installed)
curl --fail --cacert /path/to/cops-root-ca.crt \
  -X POST -d "enrollment_token=TOKEN" \
  https://cops.case.edu/api/enrollment/verify

# Verify the public CA fingerprint
openssl x509 -in /var/lib/cops-pki/public/cops-root-ca.crt -noout -fingerprint -sha256

# Sanity check
sudo /opt/COPS/bin/cops-sanity-check
```

## Remaining risks

* A user who manually exports and leaks a `cops_device_trust` cookie could
  share it with another device. The cookie is HttpOnly and Secure, limiting
  this, but it is not bound to a device hardware ID by design.
* A compromised managed endpoint with a pre-deployed cookie could sign in.
  This is the same trust model as any enterprise-managed device.
* The bootstrap HTTP service (`/setup`) is intentionally reachable without
  TLS so that unenrolled devices can start enrollment. It accepts only a
  Linux username and never accepts passwords or TOTP.

## Recommendations for institutional CA / GPO / MDM

* For domain-managed Windows devices, deploy the COPS Root CA to
  `Computer\Trusted Root Certification Authorities` via Group Policy.
* For macOS, use a configuration profile with the CA as a trusted anchor.
* For mobile devices (iOS / iPadOS / Android), use MDM to install the CA.
* For centrally managed Linux, use `update-ca-trust` or
  `update-ca-certificates` via configuration management.
* Where the CA is already deployed, the device enrollment flow is not
  required, but you may still want users to run it once to create the
  `cops_device_trust` cookie if `COPS_DEVICE_ENROLLMENT_REQUIRED=true`.
