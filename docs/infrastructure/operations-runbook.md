# PKI / DNS Operations Runbook

Day-to-day and scheduled operations. For failures see
`disaster-recovery.md`; for design see `architecture.md`. `〈…〉` =
inventory values. Run verification scripts from
`infrastructure/scripts/` on a host with network reach to the endpoints.

## Daily (automated)

- Prometheus evaluates all rules (`monitoring/prometheus/rules/`).
  Expected steady-state: zero active alerts.
- Renewal timers tick fleet-wide at randomized times.

## Weekly (operator, ~10 min)

- `verify-ca.sh` — chain + issuance health on `ca.cops.case.edu`.
- `verify-dns.sh --all` — record agreement across authorities.
- Check `journalctl -u step-ca --since -7d | grep -i 'error\|denied'`
  on ca01/ca02 for denied issuances (policy hits).
- Patroni: `patronictl -c /etc/patroni/patroni.yml list` — one Leader,
  two streaming replicas, lag < 1 MB.
- Backup freshness: pgBackRest `info` last success < 24 h; root/intermediate
  escrow inventory unchanged.

## Enroll a new service certificate

1. Confirm the FQDN is inside the allowed namespace (policy +
   intermediate nameConstraints). If not — a **policy change request**
   (see below), not a work-around.
2. Choose challenge type (matrix in `certificate-renewal.md`); open the
   required firewall flow to the requester.
3. Run the `acme_client` role on the service host with
   `cert_cn`, `cert_sans`, `cert_deploy_hook` set.
4. Verify: `verify-tls.sh <fqdn>:<port>`.
5. Add the endpoint to the Prometheus blackbox cert checks.

## Policy change request (allow/deny a name)

1. Proposed name must be inside the intermediate `nameConstraints`
   (widening *that* requires re-issuing the intermediate — ceremony).
2. Edit `infrastructure/ansible/group_vars/pki_ca.yml` policy list;
   PR-style review by a second admin.
3. `ansible-playbook pki-ca.yml --tags policy` — restarts CAs rolling
   (one at a time; `verify-ca.sh` between).
4. Record in the audit log; COPS UI surface (if present) shows the new
   policy on next status read.

## Adding a CA replica (ca03)

1. New host, `pki-ca.yml --limit ca03`, identical `ca.json` + secrets
   (intermediate pair from `B-int` escrow — never generated per node).
2. Add to HAProxy backend on both LBs (`pki_lb` role), reload.
3. `verify-ca.sh --issue` (authorized) to prove issuance through the new
   node (backend cookie/persistence is not used — any CA may serve).

## Rotating secrets

- DB password: update on the leader (`ALTER ROLE step PASSWORD`),
  update `/etc/step-ca/secrets/db.password` on both CAs, rolling restart.
- Technitium API token: rotate in admin UI → update Ansible secret var.
- HAProxy stats auth: `pki_lb` role var → reload.

## Drills (quarterly)

| Drill | Script/procedure | Pass criterion |
| --- | --- | --- |
| CA node kill | stop step-ca on one node; `verify-ca.sh` | issuance via surviving node |
| DB failover | `patronictl switchover`; `test-failover.sh db` | new leader; CA issues within 60 s |
| VIP failover | stop haproxy on master | VIP moves; `verify-ca.sh` green |
| DNS (opt A) | stop dns01 | resolution via dns02 unchanged |
| Restore | pgBackRest restore to scratch PG | `step` tables present, cert count matches leader's export |
| Root escrow | custodian inventory | both encrypted copies readable + fingerprint match |
| Renewal soak | force a noncritical service renew | hook reloads, `verify-tls.sh` green, rollback path intact on induced failure |

## Certificate inventory report

`scripts/report-certs.sh` (or SQL below against the CA DB read replica)
lists issued certs by CN/SAN/expiry for audit:

```sql
SELECT common_name, serial, not_after FROM certificates ORDER BY not_after;
```

## Onboarding/offboarding

Onboard an infra admin: institutional account → `pkiadm` group → sudo
profile (`/etc/sudoers.d/cops-pki`) → custody briefing on
`root-ca/README.md`. Offboard: remove group + rotate shared secrets the
account could reach (DB password, API tokens).
