# Installation

> [← Back to README](../README.md)

Choose the deployment path before applying installation instructions. The current
application, the conventional EL9 appliance builder and the developing
Proxmox-based COPS OS are separate packaging paths.
See [COPS OS & Deployment](deployment-architecture.md).

## Deployment paths and status

| Path | Repository entry points | Scope |
| --- | --- | --- |
| Current application in LXC | Core CT 100 in the latest handover | Actual service/listener/source tree must be established from the site; recorded service is `cops-app.service` |
| Conventional Linux application | `deploy/systemd/`, `deploy/nginx/`, `bin/cops-first-install` | Existing service templates and setup/activation tooling |
| EL9 appliance media | `bin/cops-iso-build`, `packaging/iso/` | Enterprise Linux installer; not a Proxmox image |
| COPS OS | `cops-os/` | Proxmox/LXC integration and lab proofs; full offline release gates remain open |

Host and container `/opt/COPS` paths are separate deployment locations.
A source edit is not publication. Installations, package changes, service
restarts, network/storage changes and physical host operations require explicit
operator authorization. This guide does not authorize them.

## Application prerequisites

Use the R version and dependency set in `renv.lock`, Python for agent/edge tools,
curl and the configured TLS trust. Provider-specific dependencies include GNU
FreeIPMI for management-side OOB, Net-SNMP for infrastructure polling, report
dependencies, and a sendmail-compatible transport where enabled. SSH/tmux and
console dependencies are needed only for explicitly enabled console workflows.
No legacy SSH/pdsh telemetry collector is required.

Use a reviewed source revision. Restore dependencies according to site policy,
and configure runtime paths outside the source tree before starting services.
Development and browser verification use isolated fixtures instead of production
configuration.

## Configuration and durable state

`R/site.R` resolves defaults → site YAML → registered environment overrides.
Use `config/site.template.yml` as a configuration reference. Establish
configuration, lib/state, collection, cache, audit, reports, CA, credential and
database paths explicitly.

Authorization and runtime sessions are separate stores. An env-pinned
`COPS_AUTH_DB` makes runtime state default adjacent to it unless
`COPS_AUTH_RUNTIME_DB` is explicit. Isolate both in every fixture.

The registry owns identity and rack placement. Import/export uses exactly
`hostname,KH,RU,H`; it does not carry profiles, BMC bindings or credentials.
Use [Canonical Inventory](inventory-canonical.md) and the supported mutation/import
services; do not replace live placement truth by editing a CSV.

## Setup and activation

The conventional clean-install tools are:

| Tool | Purpose |
| --- | --- |
| `bin/cops-first-install` | Resumable directory/trust/auth/setup initialization; one-time setup token |
| `bin/cops-setup-tls` | HTTPS terminator for the setup window |
| Setup wizard | Token-gated site, management, administrator, inventory, SNMP, BMC, cluster and mail setup |
| `bin/cops-setup-activate` | Role-specific activation after setup; reports unsupported wiring honestly |
| `bin/cops-setup` | Root-only setup maintenance, including token reopening |
| `bin/cops-deployment-backup` | Manifest-based backup, SQLite online backup and restore rehearsal |
| `bin/cops-uninstall` | Explicitly gated lifecycle removal using the shared path manifest |

`standalone` activation is wired; other roles must not be represented as fully
implemented merely because units were installed. Setup `READY` is independent
of the COPS OS container converger's `READY`.

BMC credentials are **agent-provisioned per node**: each agent creates a
dedicated `cops` BMC account in-band (local FreeIPMI `ipmi-config` over
`/dev/ipmi*`) during install/update with a random password, and reports
it over its mTLS heartbeat into the root-only store.  **Config →
Infrastructure → BMC Credentials** shows the provisioned accounts and
can run a read-only reachability probe — there are no operator-managed
profiles.  Passwords are write-only, server-side and protected.
Configure SNMP assets/profile references and private credentials independently.
[Configuration](configuration.md) describes both boundaries.

## Target Agent installation

The supported bootstrap source is `packaging/agent-repo/install.sh`, published
atomically to `agent-repo/files/install.sh` by `bin/cops-repo-publish`.
Do not copy the old exporter wrapper into a new systemd service or create an
alternate deployment utility.

An operator runs the generated **Agent Management → Enrollment** command on the
chosen node. The displayed command uses configured endpoints; a representative
shape is:

```bash
{ curl -fsSL http://<management-name>:<edge-port>/cops-agent.sh || curl -fsSL http://<management-ip>:<edge-port>/cops-agent.sh; } | sudo bash
```

Use Bash. The bootstrap opens a short-lived session, establishes trust, switches
to verified HTTPS, installs pinned wheels, generates a local keypair, enrolls the
CSR, starts the agent/updater and reports progress. The plaintext bootstrap
retrieval is distinct from enrolled transport: subsequent agent traffic is
HTTPS/mTLS. Site security controls govern bootstrap distribution and access.

The edge compares the published installer hash with source at startup and serve
time; stale/missing artifacts return `503 installer_out_of_sync`.
`release-publish` uses the existing publisher path. Do not serve bootstrap code
directly from an unrelated source copy.

The installer and running agent measure eligible source/edge address paths,
pin a proven route and retain a working path. Upstream network policy controls
source access; retired management CIDR/interface application switches must not
be added back. Current selector behavior is in `netselect.py` and the installer.

On an idempotent re-run, a locally active service is not by itself proof of
management enrollment. The installer first compares the installed
`/etc/cops-agent/ca.crt` fingerprint against the edge's public agent CA
(served unauthenticated over the plaintext bootstrap lane): a mismatch means
every local credential chains to a retired CA key, so the identity is reset
for re-enrollment. With a matching CA it then probes the edge's mTLS
certificate-to-agent ID binding. A confirmed stale-identity response permits
local identity replacement; an inconclusive response preserves credentials
and exits unsuccessfully rather than claiming the node is enrolled. This
check confirms the certificate/agent ID binding, not the asset's
inventory-name mapping.

Normal collection never installs, upgrades or restarts agents. Initial install
and migration are manual operator work; exact-version upgrades use the
authenticated updater API and a new request ID. Fleet dispatch accepts full
release versions only. Finished jobs remain terminal, and failures are reported
with reasons rather than auto-repaired. See [Target Agent](target-agent.md).

## Slurm and infrastructure integration

Use the same enrolled Target Agent on configured head/login hosts, with local
Slurm tools and appropriate execution authority. Cluster display names, internal
names and aliases belong in cluster configuration; collection resolves that
configuration at runtime. Authenticated API actions use local `scontrol`;
resume uses `State=UNDRAIN`.

Management services need routes to the assigned BMCs and SNMP devices.
FreeIPMI telemetry is a read-only OOB sweep; power/SEL/SOL controls are separate
operator actions. The agent runs no IPMI. SNMP polling uses private credential
references and never SETs device state.

## Proxy, listener and secrets

Publish through the configured HTTPS gateway/proxy. Support forwarded scheme and
host, authentication redirects/cookies, application subpaths and WebSocket
upgrades. Conventional installations can use loopback upstreams/reverse tunnels;
Core LXC can use a private application address. Never expose an unprotected
Shiny upstream directly to untrusted networks.

Keep keys and credentials out of git, CSV exports, command arguments, browser
payloads and logs. Apply least-privilege filesystem/network policy. Use the shipped
logrotate policy where applicable and verify filesystem quota before staging
images or backups.

## Media and release boundaries

`bin/cops-iso-build --stage-only` verifies an EL9 payload without claiming an
ISO. A full EL9 build requires verified base media and dependency closure.
COPS OS uses different Proxmox installer/first-boot tooling. Do not label an
EL9 image, upstream Proxmox boot or inventory-domain proof image as a completed
COPS OS release.

The COPS OS planner emits intent only. The host converger performs real container
operations; it is not an offline test command. Full database isolation requires
conversion of all direct consumers, consistent persistence and recovery evidence.
Two hosts, shared storage or a commit named HA do not certify failover.

## Verify before publication

Run source checks, affected unit tests, mocked API/integration tests, isolated
browser fixtures, broader regression and sanity on `main`. Use
[Development](development.md) for the commands and safety boundary. Power,
reboot/shutdown and destructive operations are mocks or dry-run only.

A separately authorized deployment must identify the actual target tree and
service and retain rollback evidence. Afterwards, observe the served revision,
login, WebSockets, assets and reachable workflows with an authenticated read-only
browser. Software verification never needs a canary or live-node action.

## Related documentation

- [Architecture](architecture.md)
- [COPS OS & Deployment](deployment-architecture.md)
- [Configuration](configuration.md)
- [Target Agent](target-agent.md)
- [Canonical Inventory](inventory-canonical.md)
- [Security](security.md)
- [Troubleshooting](troubleshooting.md)
