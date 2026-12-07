# Hardware Safety Review

Status: IN REVIEW. Physical BMCs, PDUs, switches, servers and VMs were not contacted or changed.

## Current safety boundary

The intended design separates Target Agent identity/telemetry from management-side OOB FreeIPMI control and infrastructure SNMP collection. Hardware actions must be server-authorized, explicit, audited, and isolated in tests. Current findings F-001 and F-002 violate or weaken that boundary: endpoint provenance is not preserved end-to-end, and the agent contains an in-band IPMI detection command.

## Review remaining

Trace each provisioning, credential-check, power, SEL, SOL, OPEN BMC, VNC, SNMP, UPS/PDU and discovery path. Verify failure classification distinguishes provisioning, credential validity, reachability, authentication, availability, freshness and unsupported capability. All tests must use mocks/simulators; no physical BMC testing is authorized by this audit.
