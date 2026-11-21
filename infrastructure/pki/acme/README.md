# ACME client-side renewal artifacts

| File | Installed to | Purpose |
| --- | --- | --- |
| `renew-cert.sh` | `/usr/local/libexec/cops-pki/renew-cert.sh` | single-filer renewal wrapper (lock → renew → verify → atomic install → hook → rollback) |
| `cops-cert-renew@.service` | `/etc/systemd/system/` | oneshot unit per cert name |
| `cops-cert-renew@.timer` | `/etc/systemd/system/` | daily jittered trigger |
| `cops-pki-alert@.service` | `/etc/systemd/system/` | `OnFailure` alert path |
| `deploy-hooks/reload-*.sh` | `/usr/local/libexec/cops-pki/` | verify-then-reload per consumer |

Per-cert config lives at `/etc/cops-pki/certs.d/<name>.env` (see header
of `renew-cert.sh` for the variable contract). Enable with
`systemctl enable --now cops-cert-renew@<name>.timer` — or use the
`acme_client` Ansible role, which manages the env file and the timer.
