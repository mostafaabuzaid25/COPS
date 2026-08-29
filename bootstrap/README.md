# COPS mTLS device enrollment service

The FastAPI service is an HTTPS-only enrollment upstream. It binds to
`127.0.0.1:8090`; Nginx is the only public TLS boundary. The service never
implements COPS login and never accepts a device private key.

The workflow reuses COPS's approved Linux identity and institutional email-code
mechanism. After successful authorization it creates a random, hashed-at-rest,
single-use issuance token. The downloaded installer generates a non-exportable
or mode-`0600` key locally, submits a PKCS#10 CSR, installs the returned
client-auth certificate, then proves it through Nginx mTLS.

Runtime components:

- `cops_bootstrap.py`: isolated enrollment/API routes and trusted-proxy checks.
- `storage.py`: SQLite authorization and device registry.
- `pki.py`: CSR policy, Device CA signing, and CRL generation.
- `views.py`: Windows, macOS, and Linux enrollment packages.
- `device_admin.py`: device state transitions and CRL publication.
- `settings.py`: validated environment configuration.

For development only:

```bash
python3.11 -m venv .venv-bootstrap
.venv-bootstrap/bin/pip install -r bootstrap/requirements.txt
.venv-bootstrap/bin/python -m unittest tests.bootstrap.test_bootstrap -v
```

Do not bind Uvicorn publicly. Do not expose `/internal`, the Device CA key,
authorization tokens, the registry database, or device private keys. See
[`docs/DEVICE_CERTIFICATE_ENROLLMENT.md`](../docs/DEVICE_CERTIFICATE_ENROLLMENT.md)
for deployment, rollout, recovery, and threat-model details.
