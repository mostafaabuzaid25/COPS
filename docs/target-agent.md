# COPS Target Agent

> [← Back to README](../README.md)

The modular Python Target Agent supplies local OS/workload evidence and node
identity. The separate updater performs allowlisted privileged operations and
exact-version package updates. Both run as root; neither is a generic remote shell.
This reference replaces the historical exporter/RPM installation model.

## Components and execution boundary

| Component | Source | Responsibility |
| --- | --- | --- |
| Agent | `agent/cops_agent/` | HTTPS API, local collection/cache, enrollment, identity and heartbeat |
| Updater | `agent/cops_updater/` | Authenticated fixed operations and agent/updater package lifecycle |
| Management edge | `bin/cops-api` | Bootstrap/enrollment, repository delivery and management routes |
| Installer | `packaging/agent-repo/install.sh` | Authoritative Bash bootstrap, published atomically |
| Management client | `R/api_client.R`, services and collection CLIs | Registered route resolution, verified requests and normalized results |

Typical node ports are 3835 (agent) and 3837 (updater); the management edge
commonly uses 3836. These are defaults, not hard-coded client endpoints.
Use site/configuration accessors and generated enrollment commands.

The agent reads `/proc`, `/sys`, DMI, hwmon and bounded local tools.
It runs **no IPMI telemetry or monitoring**. Management-side FreeIPMI is the
only BMC telemetry and operator-control transport. The one-shot local account
bootstrap is provisioning-only; it does not provide telemetry or replace
management-side power/SEL/SOL operations. SNMP is also a separate
management-side provider. An unavailable agent produces explicit
failed/missing evidence; there is no SSH fallback.

## Local providers and APIs

| Provider | Evidence |
| --- | --- |
| System, CPU, memory, storage | Kernel counters, filesystems and bounded local inventory |
| Network | Interfaces, routes, neighbors, bonds/bridges/VLANs and available LLDP |
| GPU | Hardware evidence plus supported `nvidia-smi` metrics |
| Services | Read-only unit discovery/status |
| Users/processes/workloads | Bounded samples, sanitized process metadata and policy inputs |
| Identity | OS/network/scheduler facts and independent virtualization evidence |
| Slurm | Local scheduler CLI and identity on configured scheduler hosts |
| Hardware | OS-native capabilities only; BMC-only capabilities report unsupported |

Structured endpoints include `/api/v1/health`, `/system`, `/cpu`, `/memory`,
`/storage`, `/network`, `/gpu`, `/services`, `/processes`, `/users`,
`/utilization`, `/inventory`, `/hardware/<capability>` and scheduler routes,
with the `/api/v1` prefix on each. Compatibility endpoints (`/`, `/slurm`,
`/health`, `/telemetry`) preserve parser payloads, not an alternate daemon.

`GET /api/v1/sel` returns honest unsupported; agent SEL clear and chassis-power
mutations are retired. Use management OOB services. Process telemetry excludes
argv/environment secrets. Missing optional tools/capabilities retain reasons,
not invented readings.

## Identity and routing

`asset_id` identifies the physical asset. OS hostname, canonical hostname,
scheduler identity, aliases and BMC metadata are separate facts. Management uses
registered routes and verified aliases; it never transforms comp/compt names or
uses console `ssh_host` as an agent target.

BMC detection is cache-only; there is no in-band probe. Agent BMC metadata is
diagnostic, not authority for an executable endpoint. Operator assignment survives
heartbeat/enrollment. Placement is likewise operator-owned in `rack_placements`;
an agent cannot commission itself.

Virtualization evidence (`virt_json` / heartbeat virtualization block) drives
VMs independently of physical profile. Do not select a VM/hypervisor profile to
make virtual machines visible.

## Profiles and detection

`R/profile_registry.R` owns canonical profile keys, labels, aliases and colors.
Management normalizes profile values at every boundary. `auto` is a policy/mode,
not a profile; `compute` is not an operator-facing option. Retired `vm-guest`,
`hypervisor` and `generic` classifications normalize to auto.

Detector v3 uses hardware evidence: numeric sysfs PCI, numeric `lspci`,
NVIDIA tools/proc evidence and supported platform facts. Vendor ID alone is not
GPU evidence; NVSwitch, NIC/bridge and Matrox/ASPEED display hardware cannot
turn a CPU node into a GPU node. Probe failure lowers confidence rather than
erasing known hardware. Material rule changes require a detector schema bump.

The UI presents one Profile column. Detected/effective/mode diagnostics belong
in Identity diagnostics. Explicit profile policy and local detection evidence
must remain distinguishable.

## Bootstrap and trust

An operator runs the generated Enrollment command on the selected node. There is
no fleet SSH deployment utility. The installer:

1. measures reachable source/edge paths and pins a proven route;
2. opens a short-lived bootstrap session and establishes CA trust;
3. claims the session over verified HTTPS;
4. installs pinned agent/updater wheels;
5. generates the node keypair locally and enrolls a CSR;
6. configures and starts the services, reporting progress;
7. checks the running services' actual versions.

Use Bash, not `sh`. The initial plaintext bootstrap distribution lane is separate
from enrolled agent traffic; subsequent traffic is verified HTTPS/mTLS.
Do not disable TLS verification or add an SSH/plaintext fallback.

The published artifact is `agent-repo/files/install.sh`, generated by
`bin/cops-repo-publish`. The edge checks source/artifact hashes at startup and
each serve; missing/stale content returns `503 installer_out_of_sync`.
Normal release publication uses this existing path.

## Agent-provisioned access lanes

Three access capabilities are provisioned by the agent itself, in-band, and ride
the mTLS-verified heartbeat to management — each is send-until-acked, so a lost
record re-arms the next beat:

- **BMC account** (`bmc_provision.py`): the agent creates the dedicated `cops`
  IPMI user via local `ipmi-config` over `/dev/ipmi*` with a generated random
  password committed through a 0600 config file (never argv). The
  `bmc_account` heartbeat block delivers it once; management stores it as the
  node's direct credential record (`bmc_creds.json`) for the OOB FreeIPMI lane.
  Provisioning is honestly negative: every outcome is recorded, and a failure
  carries a machine-readable reason (`no_inband_device`,
  `ipmi_config_missing`, `no_user_slot`, `commit_failed`, `provision_error`)
  in the secret-free `bmc_provision` heartbeat field — management stores it
  in the `node_provision` section and Config → BMC Credentials renders it as
  a per-node failure table, so a broken lane is never indistinguishable from
  a node that has not run it yet. Failure records carry no credential, so a
  service restart retries transient causes; a landing credential clears the
  stored failure.
- **SSH certificate exchange** (`ssh_access.py`): the agent reports its ssh
  host public keys; management signs them under the COPS SSH *host* CA and
  returns HostCertificate material plus the COPS SSH *user* CA, which the agent
  installs as a `TrustedUserCAKeys` anchor (Include-aware sshd drop-in or a
  marked managed block; `sshd -t` validated and rolled back on rejection,
  reload never restart). Applying material is mTLS-gated — a plaintext
  enrollment-pending beat can never write sshd configuration. The interactive
  SSH console then verifies node identity through the CA's managed
  `@cert-authority` known_hosts instead of TOFU pinning. Management-side CA
  material lives under `site$ssh_ca_dir` (`COPS_SSH_CA_DIR`, default
  `/etc/cops-hpc-ops/ssh-ca`); the login principals a console cert may claim
  are `site$ssh_ca_principals` (`COPS_SSH_CA_PRINCIPALS`, default `root`).
- **BMC VNC** (`vnc_provision.py`): after the IPMI account commits, the agent
  enables the BMC's own VNC server with a per-node random password via local
  `racadm` (`iDRAC.VNCServer.*` on iDRAC9, `cfgVncServer*` on legacy), the
  password again inside a 0600 `racadm -f` file — never argv. In-band IPMI
  cannot configure VNC, so a node without a racadm-capable BMC records an
  honest disabled reason (`vnc_no_provisioning_tool`) instead of fabricating
  success. The outcome rides the same `bmc_account` record's `vnc` block;
  `cops_oob_vnc_lookup` resolves it for the VNC console.

## Management edge connectivity

![Direct fabric path and verified edge failover](infographics/agent-edge-connectivity.svg)

The recorded November 25 production policy places agent traffic on a direct
high-speed fabric path to the management edge. Enrollment measures eligible
source and edge paths and pins a verified endpoint. Any remaining legacy
forwarder is transitional. Browser access uses its own gateway and tunnel.

Agent 1.3.5 was published on November 25 and the fleet rollout was dispatched.
Rollout status is verified per node through a fresh heartbeat and reported
version. The agent can reprobe eligible advertised endpoints when its selected
path fails. HTTPS certificate verification still applies. If no eligible path
can be verified, the request reports a connectivity failure.

See [Installation](installation.md) for deployment and
[COPS OS & Deployment](deployment-architecture.md) for placement.

## Heartbeat and telemetry

Heartbeats publish bounded identity, profile, version, route and capability facts.
They do not overwrite operator rack/RU or BMC assignments. Management marks the
inventory projection dirty and coalesces synchronization rather than rewriting
unchanged exports every cycle.

Pull collection remains the normal fleet path. Opt-in telemetry push supplements
it through spool/drain/merge publication; a push acknowledgement alone does not
prove all consumers have refreshed. Published evidence keeps source time and
quality. Missing/old agents and optional fields degrade honestly.

## Updates and fixed actions

Updates resolve a published exact version and verify package availability before
dispatch. Each request has a unique ID; finished attempts are terminal.
Completion requires the post-restart service health, exact version and fresh
heartbeat, not merely an active systemd unit. A new attempt is a new request.

The Updates release picker and `latest` resolver use the same catalog:
only production releases registered `AVAILABLE` with a matching published
`cops-agent` wheel are selectable. Unregistered or retired wheels may remain
in the package index for diagnostics, but are not offered as production targets.

Fleet dispatch accepts full release versions, never development/prerelease builds.
Failed outcomes are reported with reasons; they are not silently repaired or
retried. No canary or live-node software-verification stage exists.

The updater exposes authenticated allowlisted operations, not arbitrary command
execution. Host reboot/shutdown backends are distinct from the drawer's OOB power
surface. Documentation and software verification never execute real power,
reboot/shutdown or other destructive operations.

## Management UI and verification

Agent Management covers enrollment, fleet identity/version, published releases,
updates and Jobs. Node drawers expose agent state/details, Profile and Identity
diagnostics alongside source freshness and availability reasons. Permissions and
current session/auth state are checked server-side.

Verification uses synthetic registries, mock agents, HTTP/API tests and browser
fixtures on `main`. Installation, restart, profile change or update on a real node
is a separately authorized operation, never a test prerequisite. See
[Development](development.md) for evidence requirements.

## Related documentation

- [Architecture](architecture.md)
- [Data Acquisition](data-acquisition.md)
- [Collectors](collectors.md)
- [Canonical Inventory](inventory-canonical.md)
- [Installation](installation.md)
- [Configuration](configuration.md)
