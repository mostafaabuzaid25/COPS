# Database Review

Status: IN REVIEW. No production database was accessed or modified.

## Initial observations

COPS has SQLite-backed registry, auth, jobs, audit and application stores, plus configuration files and read models. Inventory placement authority is `rack_placements` joined to `assets`; `inventory_rows` is a projection and `racks.csv` a controlled export. Migrations and recovery tooling exist and must be inventoried by schema owner and version.

## Open checks

Enumerate every schema and query; verify foreign keys, uniqueness, indexes, migration transactionality, lock/busy behavior, retention, concurrent writer limits, backups and restore drills. Reproduce interrupted writes only against disposable fixture databases. Compare SQLite and PostgreSQL under measured concurrency and HA requirements before recommending adoption. No migration is authorized or proposed without a reversible plan.
