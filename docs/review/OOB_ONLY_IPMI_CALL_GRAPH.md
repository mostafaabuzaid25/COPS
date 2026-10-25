# OOB-only IPMI call graph (implementation facts, working tree 2026-10-25)

## Single execution boundary

All IPMI process execution flows through one boundary:

  UI/API caller -> cops_oob_* (R/services/oob_service.R)
    -> cops_oob_exec() -> CopsFreeIpmiAdapter
       (R/services/freeipmi_service.R) -> IPMI LAN -> BMC

- Allowlist `COPS_OOB_LANPLUS_OPS` names every constructible operation;
  argv is built only inside the adapter; credentials travel via a
  per-execution 0600 `freeipmi.conf` in a 0700 dir — never on argv.
- Protocol: `ipmi20` default (driver LAN_2_0); `ipmi15` explicit
  compatibility fallback (LAN). Non-default RMCP port fails closed.

## Endpoint authority — cops_oob_endpoint()

Explicit relationships only; executable discovery removed this batch:

  1. `bmc_ip_assigned` (operator assignment)
  2. exact inventory `bmc_ip`
  3. exact operator `bmc_map` over recorded names/aliases

- `agent_bmc_ip` / bare registry `bmc_ip`: diagnostic metadata only.
- Fail-closed codes: `invalid_node`, `bmc_binding_invalid` (nonempty
  unusable assignment — no fall-through), `bmc_binding_ambiguous`
  (distinct alias addresses OR a cross-asset claim via
  `cops_asset_bmc_conflicts`), `binding_unavailable` (conflict-check
  error), `bmc_address_missing`. Success carries `binding_source`.
- Selected address additionally passes `cops_freeipmi_validate_endpoint`
  — the same contract SEL/power/SOL/VNC/collector share.

## Endpoint contract — cops_freeipmi_validate_endpoint()

Literal unicast IPv4 only: rejects blank/hostnames/IPv6, malformed or
overflow octets, 0/8, 127/8, 169.254/16, >=224 multicast/reserved,
x.x.x.255 broadcast, and the configured `cops_site()$mgmt_ip` management
address. `.cops_freeipmi_is_local` remains a second guard.

## Read-only telemetry lane (separate)

`R/services/oob_collect_service.R` — scheduled OOB collector, same
fail-closed endpoint validation; `agent_bmc_ip` used for status
provenance only. SEL reads `cops_svc_sel_read` are OOB-only
(`docs/troubleshooting.md`); `cops_api_sel_read` now forwards `actor`.

## SNMP (non-IPMI, separate plane)

`cops_snmp_exec` writes credentials to a 0600 `snmp.conf` in a private
0700 tempdir; dir/write/chmod failure returns
`credential_file_unavailable` and never reaches the exec runner.
