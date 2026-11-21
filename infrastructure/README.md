# COPS Infrastructure — DNS / PKI / HA deployment artifacts

Design documents live in `docs/infrastructure/` — read
`discovery-report.md` and `architecture.md` first. **Nothing here runs
against production without the approvals listed in discovery §8.**

## Layout

```text
infrastructure/
  dns/          institutional DNS request + optional Technitium (Option A)
  pki/          root/intermediate ceremony, step-ca config, policy, ACME, trust, tests
  ha/           haproxy, keepalived, postgresql, patroni
  ansible/      inventory + roles + playbooks (idempotent deployment)
  monitoring/   prometheus scrape config, alert rules, alertmanager, blackbox
  scripts/      verify-dns.sh verify-tls.sh verify-ca.sh test-renewal.sh test-failover.sh report-certs.sh
  tests/        local (non-production) test harness — see below
```

## Apply order (after Stage-2 approvals)

Run from `infrastructure/ansible/` — `site.yml` encodes this order via
`import_playbook`; the thin playbooks match it one-to-one:

1. `pki/root-ca` ceremony → `B-int` escrow artifacts.
2. `playbooks/preflight.yml` — reachability + OS + secret-presence gate.
3. `playbooks/pki-db.yml` — etcd + Patroni + PostgreSQL (bootstrap certs
   from the root ceremony).
4. `playbooks/pki-ca.yml` — step-ca on ca01/ca02 + pg-leader sidecars.
5. `playbooks/pki-lb.yml` — HAProxy + keepalived → `ca.cops.case.edu` VIP.
6. `playbooks/dns.yml` (Option A only — `dns_enabled` gate) or submit
   `dns/institutional-request.md` (Option B).
7. `playbooks/monitoring.yml` → confirm all health checks green.
8. `playbooks/trust.yml` — root anchor on stack + managed hosts.
9. `playbooks/acme-clients.yml` per enrolled service;
   `playbooks/proxmox-tls.yml` last among services, `cops.case.edu` final.

Roles: `pki_db`, `step_ca`, `pki_lb`, `dns`, `pki_monitoring`,
`ca_trust`, `acme_client`, `proxmox_tls`. Secrets are `{{ vault_* }}`
references only — preflight refuses a run with any unset.

Each step gates on the previous being green — see
`operations-runbook.md`. **Ansible is not installed on this host — the
playbooks are validated statically here, never executed.**

## Local test harness (safe — no production targets)

```bash
bash infrastructure/tests/run-infra-tests.sh
```

Runs: shell `bash -n` on every script, python YAML/JSON structural
lints, the openssl **fixture PKI test** (builds a real root→intermediate
→leaf hierarchy in a temp dir and verifies chains, nameConstraints,
hostname/expiry/mismatch rejection — real crypto, zero production), a
no-secrets scan of shipped artifacts, and config-template placeholder
checks.
