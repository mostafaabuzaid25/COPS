# PostgreSQL for step-ca (Patroni-managed)

PostgreSQL 16, managed exclusively by Patroni — `postgresql.conf` is
generated from `patroni.yml` `bootstrap.dcs.postgresql.parameters`;
manual conf edits are overwritten. The only operator-managed DB files
are:

- `/etc/patroni/patroni.yml` (rendered from `patroni.yml.tmpl`)
- `/etc/patroni/tls/{server.crt,server.key,ca.crt}` — node cert issued
  by the root at bootstrap (later ACME-renewed via `acme_client` role)
- `/var/lib/postgresql/.pgpass` — Patroni-managed

## step-ca schema/identity

- Database `{{ step_db_name | default('step') }}`, owner
  `{{ step_db_user | default('step') }}` — created once on the leader
  (`pki_db` role task, `no_log` password use).
- `step` role rights: CONNECT + full DML on its own schema only;
  no DDL on `public`, no replication, no superuser.
- `pg_hba.conf` (in patroni.yml): `hostssl` only for remote, scram-sha-256,
  source-CIDR scoped to ca01/ca02 + replication peers; final
  `hostssl all all 0.0.0.0/0 reject` catch-all.

## etcd DCS

3-node etcd co-located on the DB members (`2379` client, `2380` peer,
mTLS both planes — bootstrap certs, then ACME). Patroni requires quorum;
loss of two members = DB read-only/degraded — see DR-5/DR-9.

## Backups

`pgBackRest` scheduled (full Sun 02:00, diff nightly, WAL archive
continuous) to encrypted object storage off the DB nodes; monthly
restore-to-scratch verification per `operations-runbook.md` drills.
