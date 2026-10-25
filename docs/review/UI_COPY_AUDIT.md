# UI copy audit — remediation batch (working tree, 2026-10-25)

Fresh baseline evidence: `tests/ui/results/mission-control-fresh-baseline`.

## New copy added this batch

| Surface | String | Notes |
| --- | --- | --- |
| VMs hero | "VIRTUALIZATION INVENTORY" / "VMs" / "Virtual machines discovered by enrolled agents, grouped by hypervisor. Select a guest card to open its node drawer." | matches guest+host discovery; Refresh preserved |
| Workloads hero | "LOGIN-NODE WORKLOAD MONITORING" / "Users & Workloads" / "Detection-only view of login-node activity: sessions, processes, policy violations, user warnings, and thresholds." | descriptive only, no new values |
| Jobs hero | "BACKGROUND OPERATIONS" / "Jobs" / "Inspect queued, running, and finished background jobs, their progress, children, and event streams." | banner preserved beneath |
| Policy cards | heading = `cops_display_label(pid)` ("Login node CPU usage" etc.); "Policy ID: <raw> · Type: <raw>"; "Severity: High"; "Dry-run mode: On/Off"; read-only summary "Enabled: Yes · Threshold: … · Trigger after: …" | raw IDs/enums preserved verbatim |
| Registry | 6 `login_*` entries in `COPS_DISPLAY_LABELS` | hyphen-free per registry invariant |

## Preserved

Every ID, input, permission string, enum value, column header, table
row, delegated `node_click`/`jobs_row` payload, and banner is verbatim
unchanged; labels are additive presentation.

## Parity-diff disposition

Driver `preserves *` diffs record the intentional hero/label copy and
nav-type changes. Lead review additionally identified REAL capture gaps
(async-readiness/retained-section/Datatables-id variance) — those
surfaces are recorded NOT VERIFIED pending the lead's capture-contract
reconciliation; they are not classified as intentional copy.
