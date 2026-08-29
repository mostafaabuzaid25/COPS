# COPS certificate bootstrap service

This loopback-only FastAPI service supports the limited public certificate
onboarding flow. It does not implement COPS login and does not accept passwords,
TOTP codes, session cookies, or API credentials.

Production configuration is provided by `/etc/cops/bootstrap.env`; the reverse
SSH tunnel exposes management-loopback `8090` as frontend-loopback `8090`.
Apache permits only the documented onboarding routes.

Run locally for development:

```bash
python3 -m venv .venv-bootstrap
.venv-bootstrap/bin/pip install -r bootstrap/requirements.txt
COPS_ENROLLMENT_DB=/tmp/cops-enrollment.sqlite \
COPS_PUBLIC_CA_CERT=/path/to/cops-root-ca.crt \
COPS_BOOTSTRAP_PROXY_SECRET_FILE=/path/to/proxy.secret \
.venv-bootstrap/bin/uvicorn bootstrap.cops_bootstrap:app --host 127.0.0.1 --port 8090
```

Never bind the service to a public interface.
