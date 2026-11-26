# Documentation Center

> [← Back to README](../README.md)

The Documentation Center is the offline library for the COPS application and its
developing Proxmox/LXC appliance. The in-app reader and public documentation site
render the same curated Markdown catalog from `R/docs_ui.R`.

The guides distinguish current application behavior, dated deployment records,
and planned capabilities. Check the status stated in each guide.

## Start with a goal

![Reading paths for operators, administrators and maintainers](infographics/documentation-reading-paths.svg)

| Goal | Reading path |
| --- | --- |
| Understand the platform | [README](../README.md) → [Architecture](architecture.md) → [COPS OS & Deployment](deployment-architecture.md) |
| Learn daily operations | [User Guide](user-guide.md) → [Feature Reference](feature-reference.md) → [Troubleshooting](troubleshooting.md) |
| Trace telemetry and freshness | [Data Acquisition](data-acquisition.md) → [Collectors](collectors.md) → [Data Flow](data-flow.md) |
| Manage assets and enrollment | [Canonical Inventory](inventory-canonical.md) → [Target Agent](target-agent.md) → [Configuration](configuration.md) |
| Install or release | [Installation](installation.md) → [Development](development.md) → [Public Release Checklist](public-release-checklist.md) |
| Review appliance engineering | [Target Architecture](architecture/target-architecture.md) → [Database Isolation](architecture/database-isolation.md) → [AI Service Design](architecture/ai-service.md) |
| Review security | [Authentication](auth.md) → [Security](security.md) |
| Monitor users and decisions | [Workload Monitoring](workload-monitoring.md) → [Reputation](reputation.md) → [Reports](reports.md) |

## Architecture map

![Current application and appliance boundaries](infographics/cops-current-architecture.svg)

COPS uses verified HTTPS Target Agents for OS/Slurm evidence, management-side
FreeIPMI for BMC evidence and read-only SNMP for infrastructure. Canonical
placement is in the registry; `racks.csv` is a controlled artifact.

The November 22 deployment record places the application, workers and primary
SQLite stores in Core CT 100. CT 110 holds the inventory service boundary and
is the disaster recovery backup target. CT 160 serves optional private inference.
See [COPS OS & Deployment](deployment-architecture.md) for the recorded placement
and release gates. See [Target Agent](target-agent.md#management-edge-connectivity)
for the Agent 1.3.5 rollout and direct fabric policy.

## Operations and infrastructure library

| Topic | Guides |
| --- | --- |
| Physical layout and details | [Rack View](rack-view.md), [Node Viewer](node-viewer.md), [Canonical Inventory](inventory-canonical.md) |
| Scheduler and GPU | [Slurm Integration](slurm.md), [Running Jobs](slurm-job-guide.md), [GPU Monitoring](gpu.md) |
| Hardware and network | [Out-of-band BMC](ipmi.md), [Network Topology](network-topology.md) |
| Workloads and communications | [Workload Monitoring](workload-monitoring.md), [Reputation](reputation.md), [Notifications](notifications.md) |
| Administration | [Administration Center](admin-center.md), [Configuration](configuration.md), [Authentication](auth.md) |
| Results and recovery context | [Reports](reports.md), [Troubleshooting](troubleshooting.md) |

The nine application tabs are Racks, VMs, Clusters, Users & Workloads,
Hardware Issues, Network Topology, Jobs, Documentation and Config.
Reports are inside Config. Visibility and actions depend on server permissions.

## Read, search and share

Open **Documentation** for categorized navigation, metadata search, an inline
reader, an **On this page** outline, light/dark diagrams, Markdown download and
print. The three starting cards lead to this map, the User Guide and Architecture.
Search matches titles, descriptions, audience, keywords and paths; it does not
search arbitrary repository files or change the open article.

Links between cataloged Markdown files stay in the reader. Tables scroll inside
their own containers; diagrams fit the reading area. Download returns the selected
source Markdown; it does not execute examples.

**Public link** opens the curated unauthenticated site, conventionally mounted
at `/documentation/`. Guide URLs use `?doc=<guide-id>`; **Copy link** preserves
the selected guide and section. Publishing documentation is separate from
granting access to the application, configuration, operational reports or APIs.
Use the site's configured proxy mapping for subpath deployments.

## Current, target and historical material

| Material | Meaning |
| --- | --- |
| Architecture, deployment overview and operator guides | Current implementation boundaries; deployment observations are explicitly dated |
| Target Architecture, Database Isolation and AI Service Design | Implemented components plus remaining integration limits |
| Complete COPS OS product specification | Proposed release design and acceptance criteria, not deployed capability |
| Changelog, dated reviews and development evidence | Historical results at their recorded revision; do not treat old failures or passes as current |

The library does not expose arbitrary repository paths. Adding a guide to the
catalog also publishes it publicly, so exclude credentials, deployment state,
personal information, private keys and generated operational reports.
Internal handovers and audit artifacts remain in the repository outside the
public catalog.

## Maintain and verify

Keep one level-one heading, ordered heading levels, closed fenced code blocks,
relative links, useful image alternatives and accessible native SVG figures.
Maintain light/dark diagram pairs. Do not add Mermaid runtime dependencies.

When behavior changes, update the owning guide and its diagrams, then check its
catalog summary and linked consumers. Preserve stable guide IDs for shared URLs.
New articles must be safe for both authenticated and public readers.

```bash
Rscript --vanilla tests/test-docs.R
Rscript --vanilla tests/test-docs-ui.R
Rscript --vanilla tests/test-docs-api-first-diagrams.R
Rscript --vanilla tests/test-public-docs.R
./bin/cops-ui-verify --driver documentation-architecture.js
```

The documentation integrity test checks Markdown, local links and SVGs.
Browser fixtures verify selection, search, cross-links, outlines, downloads and
themes against isolated runtime state. A source update does not establish
publication; served revision and read-only URL evidence follow a separately
authorized release.
