# HTTPS and mTLS device enrollment

## Security outcome

COPS access is a chain of independent controls:

```text
Trusted HTTPS
  + ACTIVE per-device mTLS certificate
  + Linux username and TOTP authentication
  + current allow/ban policy and role capabilities
  = COPS access
```

A device certificate never creates a user session. A valid TOTP never makes an
unenrolled device valid when `MTLS_MODE=enforced`. HTTPS encryption by itself
does not prove that a device is approved.

## Architecture and trust model

```mermaid
flowchart TD
    D[Browser / device] -->|Verify server certificate| N[Nginx :443]
    H[HTTP :80] -->|308 only| N
    N -->|Optional client-certificate handshake| V{Device CA validation}
    V -->|No certificate; enrollment path only| E[Enrollment service 127.0.0.1:8090]
    V -->|SUCCESS + serial| R{ACTIVE registry record?}
    R -->|No| X[Access denied when enforced]
    R -->|Yes| L[COPS TOTP login]
    L --> A{Linux access and role policy}
    A -->|Allowed| C[COPS Shiny 127.0.0.1:3838]
    A -->|Denied| X
```

On the current split deployment, Nginx runs on `COPS_FND`. Its Shiny and
enrollment upstreams are loopback ports created by the reverse SSH tunnel from
`COPS_MGMT`. Neither Shiny `3838`, enrollment `8090`, nor noVNC `6080` should be
publicly reachable. Nginx replaces all `X-COPS-*` and forwarding headers. Shiny
accepts those values only from loopback with the shared, root-readable proxy
secret.

The PKI has two distinct roots:

```mermaid
flowchart LR
    SCA[COPS Server Root CA] --> S[configured COPS HTTPS server certificate]
    DCA[COPS Device CA] --> D1[Device certificate A]
    DCA --> D2[Device certificate B]
    DCA --> CRL[Device CRL]
```

The browser trusts the Server CA to identify the configured COPS hostname. Nginx trusts the
Device CA only for client authentication. Device certificates contain
`clientAuth`, have finite lifetimes, and are unique. The Device CA private key
stays on the management host and is never returned by an API.

## Enrollment sequence

```mermaid
sequenceDiagram
    participant U as User
    participant N as Nginx
    participant E as Enrollment service
    participant I as COPS identity/email
    participant D as Device installer
    participant CA as Device CA
    U->>N: GET https://&lt;COPS_FND&gt;/enroll
    N->>E: Trusted HTTPS proxy request
    U->>E: Linux username
    E->>I: Check account, ALLOWED state, capability; send email code
    U->>E: One-time email code (POST)
    E->>E: Create 15-minute, hashed, single-use issuance authorization
    U->>D: Download OS-specific installer over HTTPS
    D->>D: Verify expected Server CA and Device CA SHA-256
    D->>D: Generate private key and CSR locally
    D->>E: CSR + Bearer authorization (POST)
    E->>CA: Validate CSR and sign public key
    CA-->>D: Client certificate and public Device CA
    D->>D: Install certificate/private key in OS/browser store
    D->>N: mTLS verification request
    N->>E: SUCCESS + certificate serial
    E->>E: Require ACTIVE registry record; update last_seen
    D->>N: Open COPS
    N->>D: COPS username + TOTP login
```

Knowing a username is insufficient. The enrollment email code uses the existing
COPS identity and access layer. The issuance authorization is cryptographically
random, bound to that user, stored only as SHA-256, expires in 5–60 minutes
(15 by default), is accepted in an authorization header, and is atomically
consumed before CSR processing. A malformed CSR consumes the authorization to
prevent replay and oracle behavior.

## Private-key handling and certificate policy

- Windows uses `certreq` with a 3072-bit CurrentUser key and
  `Exportable=FALSE`.
- macOS/Linux uses OpenSSL to create a 3072-bit key in a mode-`0700` temporary
  directory with key mode `0600`. PKCS#12 is created locally for browser/Keychain
  import.
- The server receives a CSR/public key only. It does not receive or store the
  device key or PKCS#12 password.
- RSA keys below 3072 bits and EC keys below 256 bits are rejected.
- Issued certificates have Basic Constraints `CA=FALSE`, client-auth EKU, a
  random serial, and a configurable lifetime (90 days by default, maximum 397).
- Device CA and Server CA private keys are encrypted at rest. The Nginx leaf key
  is unencrypted only so Nginx can start unattended and must remain mode `0600`.

## OS and browser behavior

### Windows

Run the downloaded PowerShell script as the enrolling user. It verifies CA
fingerprints, creates the key in the Windows user key provider, submits the CSR,
installs the certificate into CurrentUser, and performs an mTLS verification.
Chrome and Edge normally use the Windows certificate store. Firefox may require
manual PKCS#12 import if enterprise-root integration is disabled.

### macOS

The POSIX installer generates the key locally and imports a locally created
PKCS#12 into the login Keychain. Safari and Chrome normally use Keychain.
Firefox may require import through **Settings → Privacy & Security →
Certificates**. The user should select the COPS certificate when the browser
prompts for a client identity.

### Linux

The installer generates the key locally and uses `pk12util` when an NSS profile
is available. Chrome/Chromium and Firefox certificate-store behavior varies by
distribution and policy; the script prints the PKCS#12 location when manual
import is required. Do not use `curl -k`, `--insecure`, or disable browser
certificate validation.

## Device registry and administration

`DEVICE_REGISTRY` is a SQLite database containing:

- `enrollment_authorizations`: hashed issuance authorization, user, platform,
  expiry, single-use state, and failure reason.
- `devices`: device UUID, certificate serial/fingerprint, associated enrolling
  user, subject, issue/expiry/last-seen times, status, and revocation metadata.
- `device_security_events`: structured events without private keys, full
  authorization secrets, TOTP secrets, passwords, or session tokens.
- `device_rate_limits`: bounded enrollment request/code/issuance attempts.

Device states are `ACTIVE`, `DISABLED`, `REVOKED`, and `EXPIRED`.

Administrators with `auth:audit:view` can inspect devices, authorizations, CA
fingerprints, expiry warnings, and events in **Config → Security**. Only users
with `auth:users:manage` can enable, disable, or revoke a selected device.
`DISABLED` can be restored before expiry. `REVOKED` is permanent; re-enrollment
is required.

## Revocation and expiry

The application checks the registry at connection/login time and every 30
seconds during an authenticated Shiny session. A revoked, disabled, expired, or
unknown serial is denied in enforced mode and an existing session is cleared
within that interval.

Every administrative state change regenerates the signed Device CA CRL. When
`COPS_CRL_SYNC_ENABLED=true`, `bin/cops-sync-device-crl` atomically installs it
on the frontend, tests Nginx, and reloads Nginx. This makes a revoked certificate
fail at both Nginx and the application. If CRL sync fails, the registry denial
still becomes effective within 30 seconds, and a `crl_sync_failed` event is
recorded; repair sync immediately.

Certificates expire automatically. The UI shows `days_left`. Current renewal is
deliberately explicit: enroll a new certificate, verify it, then revoke the old
device. Automated renewal is not enabled because silent renewal from a stolen
device would weaken the approval boundary.

## Configuration

Copy `deploy/systemd/cops.env` to `/etc/cops/cops.env` and set site values.
Important settings:

| Variable | Purpose |
|---|---|
| `COPS_TLS_HOSTNAME` / `COPS_ENROLLMENT_HOSTNAME` | Public HTTPS names |
| `MTLS_MODE` | `disabled`, `audit`, `optional`, or `enforced` |
| `DEVICE_REGISTRY` | Enrollment/device SQLite path |
| `DEVICE_CA_CERT`, `DEVICE_CA_KEY` | Device signing material |
| `DEVICE_CA_KEY_PASSWORD_FILE` | Root-only Device CA passphrase |
| `SERVER_CA_CERT` | Public Server CA used by installer fingerprint checks |
| `DEVICE_CERT_LIFETIME` | Client certificate lifetime in days |
| `ENROLLMENT_TOKEN_LIFETIME` | Issuance authorization lifetime in seconds |
| `COPS_PROXY_SECRET_FILE` | Nginx-to-upstream header-authentication secret |
| `COPS_CRL_SYNC_ENABLED` | Publish CRL to frontend after state changes |

Never commit keys, passphrases, production certificates, databases, tokens, or
PKCS#12 files. `.gitignore` blocks common private-key/package extensions.

## Initial deployment

The following is an operator procedure, not an unattended migration. Preserve a
root shell on both hosts until HTTPS, WebSockets, and enrollment are verified.

1. Install Python 3.11 dependencies on management:

   ```bash
   cd /opt/COPS
   python3.11 -m venv .venv-bootstrap
   .venv-bootstrap/bin/pip install -r bootstrap/requirements.txt
   ```

2. Create service identities/groups and grant only required shared access:

   ```bash
   groupadd --system cops-device || true
   groupadd --system cops-auth || true
   groupadd --system cops-pki || true
   useradd --system --home /nonexistent --shell /usr/sbin/nologin \
     --gid cops-device --groups cops-auth,cops-pki cops-enrollment || true
   install -d -o cops-enrollment -g cops-device -m 0770 /var/lib/cops-device-enrollment
   chgrp cops-auth /var/lib/cops-auth /var/lib/cops-auth/auth.sqlite
   chmod 0770 /var/lib/cops-auth
   chmod 0660 /var/lib/cops-auth/auth.sqlite
   ```

3. If PKI does not already exist, initialize it once. The command refuses to
   overwrite any target:

   ```bash
   /opt/COPS/bin/cops-pki-init --initialize
   chgrp cops-pki /var/lib/cops-pki/private/cops-device-ca.key \
     /etc/cops/device-ca-passphrase
   chmod 0640 /var/lib/cops-pki/private/cops-device-ca.key \
     /etc/cops/device-ca-passphrase
   ```

   If the existing HTTPS server certificate is already approved, preserve it
   and initialize the Device CA separately using the same policy. Distribute the
   Server CA through institutional configuration management or another approved
   out-of-band channel before making HTTP redirect-only.

4. Install `deploy/systemd/cops-hpc-ops-bootstrap.service`, create a random
   256-bit-or-stronger `/etc/cops/proxy.secret` mode `0640` readable by both
   Shiny and enrollment, then start the loopback service.

5. Copy the server certificate/key, public Device CA, and current CRL to the
   frontend paths in `deploy/nginx/cops-ssl.conf`. Never copy the Device CA
   private key to the frontend.

6. Create `/etc/cops/nginx/proxy-secret.inc` mode `0640` with:

   ```nginx
   set $cops_proxy_secret "REPLACE_WITH_THE_SHARED_RANDOM_SECRET";
   ```

   Install the audit gate as `/etc/cops/nginx/mtls-gate.inc`, install
   `deploy/nginx/cops-ssl.conf`, test with `nginx -t`, and only then replace the
   old Apache/public-3838 listener. Keep the backup until validation finishes.

7. Start with `MTLS_MODE=audit` on management. Restart Shiny/enrollment and
   reload Nginx. Do not move to `enforced` yet.

8. Validate HTTP redirect, HTTPS chain/hostname, `/enroll`, certificate issuance,
   mTLS verification, TOTP failure/success, Shiny reactivity, WebSocket upgrade,
   CRL publication, and that `3838/8090/6080` are unreachable externally.

9. Enroll at least two administrator devices and verify recovery access. Then an
   administrator may explicitly set `MTLS_MODE=enforced`, install
   `mtls-gate.enforced.inc`, run `nginx -t`, reload Nginx, restart Shiny, and
   repeat all access tests.

No firewall rule is changed by these scripts. Audit firewall/listener state and
apply organization-approved changes separately.

## Rollout modes

- `disabled`: enrollment endpoint unavailable; HTTPS and existing login remain.
- `audit`: request/record client certificates without blocking current users.
- `optional`: enrolled devices are fully validated while controlled fallback
  remains; operationally equivalent access policy to audit but intended for
  pilot users.
- `enforced`: Nginx requires a Device CA/CRL-valid certificate for application
  routes, and Shiny additionally requires an ACTIVE registry serial before
  login/session restoration.

Production is never promoted automatically.

## Emergency recovery and rollback

Recovery requires root/server access; there is no browser bypass.

1. On management, set `MTLS_MODE=optional` in `/etc/cops/cops.env` and restart
   Shiny and enrollment.
2. On frontend, replace `mtls-gate.inc` with the audit include, run `nginx -t`,
   then reload Nginx.
3. Record the change in the operator incident/audit log and investigate the
   Device CA, registry, CRL, and browser certificate store.

For full rollback, restore the previously backed-up frontend vhost only after
testing it. Keep ports `3838`, `8090`, and `6080` non-public. Do not restore the
old plaintext enrollment route or cookie-based device proof.

## Failure states and troubleshooting

| Symptom | Likely state | Action |
|---|---|---|
| HTTP shows content | Wrong/old frontend vhost | Require a 308 redirect only |
| Enrollment is unavailable | Proxy secret, CA files, helper, or service failed | Check enrollment journal and `/healthz` locally |
| Email code never arrives | Identity not eligible, rate limit, or mail delivery | Check protected auth/mail logs; public response is intentionally generic |
| Issuance returns generic failure | Token expired/reused, weak CSR, or CA unavailable | Start a new enrollment; inspect structured events |
| Browser never presents certificate | Wrong user store/browser profile | Import the locally created PKCS#12 in that browser profile |
| `UNKNOWN` device | Nginx serial absent or registry mismatch | Compare serial and trusted proxy headers at the server |
| `DISABLED`/`REVOKED`/`EXPIRED` | Registry policy | Enable only disabled/unexpired devices; otherwise re-enroll |
| Shiny loads but is not reactive | WebSocket proxy failure | Test Upgrade/Connection handling and tunnel health |
| CRL sync failed | SSH, permissions, or Nginx validation | Repair sync; application registry denial remains active |

Unauthenticated responses intentionally avoid account, CA-internal, and token
details. Administrators use `device_security_events`, service journals, and the
COPS audit log for diagnosis.

## Security events

The enrollment/registry layer emits `enrollment_requested`,
`enrollment_authorized`, `enrollment_authorization_failed`, `certificate_issued`,
`certificate_issue_failed`, `certificate_used`, `certificate_revoked`,
`device_disabled`, `device_enabled`, `mtls_failed`, and `crl_sync_failed`.
COPS continues to emit TOTP login success/failure and authorization audit events.

## Threat model

| Threat | Control and residual risk |
|---|---|
| HTTP credential exposure | Port 80 returns only 308; no enrollment/login handling. |
| Browser warning bypass | mTLS and ACTIVE registry status are independent of server-TLS warning behavior. The Server CA must still be distributed safely. |
| Forged proxy headers | Backend is loopback-only and requires a shared proxy secret; Nginx overwrites headers. Host/firewall compromise remains out of scope. |
| Direct Shiny access | Loopback bind, reverse-tunnel design, and listener/firewall audit. A local root attacker can bypass application boundaries. |
| Stolen enrollment token | Short lifetime, hashed storage, rate limits, bearer header, atomic single use. Theft before use can issue one certificate. |
| Stolen certificate without key | Not usable. |
| Stolen client private key / compromised device | mTLS cannot distinguish the thief; disable/revoke immediately and investigate user sessions. OS non-exportability lowers but does not eliminate risk. |
| Certificate replay | TLS proves possession of the private key, not physical device identity. Registry/CRL and short lifetimes limit exposure. |
| Expired/revoked certificate | Nginx validity/CRL plus application registry and 30-second session recheck. |
| Unauthorized Linux user | Existing account existence, ALLOWED state, capabilities, TOTP, and role policy remain mandatory. |
| CSRF | Enrollment uses SameSite Strict HttpOnly authorization cookie, POSTs, no cross-origin policy, CSP, and single-use issuance. Shiny retains its session protections. |
| Session theft | mTLS is checked at connection and registry status is rechecked; protect endpoints, browsers, and session storage. |
| Brute force / enumeration | Generic username response, fixed delay, per-user/IP rate limits, existing email-code attempt limits. |

mTLS authenticates possession of an approved device key. It does not prove the
current human's identity, make compromised endpoints safe, replace TOTP, or
replace authorization and operational monitoring.

## Verification commands

```bash
Rscript --vanilla -e 'parse("app.R"); cat("app.R parses OK\n")'
Rscript --vanilla -e 'parse("R/tls_security.R"); cat("tls_security.R parses OK\n")'
Rscript --vanilla tests/test-tls-security.R
.venv-bootstrap/bin/python -m unittest tests.bootstrap.test_bootstrap -v
nginx -t
curl -I http://<COPS_FND>/
openssl s_client -connect <COPS_FND>:443 -servername <COPS_FND> -tls1_2
openssl s_client -connect <COPS_FND>:443 -servername <COPS_FND> -tls1_3
ss -lntp
```

Windows/macOS/browser-store behavior and external firewall reachability must be
verified on representative client devices and the real network; unit tests
cannot establish those facts.
