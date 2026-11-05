# COPS OS upstream source audit

Status: source inspection only; no Proxmox installation or compatible binary release verified.
Audit data lives in `cops-os/upstream/source-manifest.json`; inspected file URLs and
SHA-256 digests live in `inspection-evidence.json`. All ten mandatory official GitHub
repositories were reachable. Each advertised `master` as its default branch and returned
an empty tags list at capture. An empty tags list is not evidence that no official
release exists elsewhere. The manifest pins actual immutable commits, not moving branches.

Run from the primary checkout:

```bash
python3 cops-os/upstream/audit.py --check cops-os/upstream/source-manifest.json
python3 cops-os/upstream/audit.py --verify cops-os/upstream/source-manifest.json
python3 cops-os/upstream/verify-patches.py
python3 cops-os/upstream/test_audit.py
```

`--refresh` is an explicit maintenance operation, never part of ordinary verification.
It queries official metadata, records branch-head SHAs and tag metadata, and atomically
replaces the audit manifest only after all repositories succeed. A refresh invalidates
previous compatibility and patch evidence. The checker does not install packages.

## Installer inspection

At [pinned installer source](https://github.com/proxmox/pve-installer/tree/6fe9e8080879ada35e551719ec4b00a5ebb68da2),
all eight requested components exist. `proxmox-low-level-installer` is a top-level
Perl executable; the auto installer, assistant, fetch-answer, post-hook, TUI and
common modules are Cargo workspace components. `proxmox-first-boot` includes ordered
systemd units. The source Makefile builds installer, assistant and first-boot Debian
packages; it is not itself a complete ISO distribution build system.

The assistant's `prepare-iso` command accepts an input ISO, `--fetch-from iso`,
`--answer-file`, `--on-first-boot`, `--output` and `--tmp`. It validates the answer,
copies the input ISO to temporary storage, injects answer/mode/first-boot files via
xorriso, and emits the prepared ISO. HTTP and partition answer retrieval are also
supported. The first-boot file has a maximum size enforced by upstream; mandatory
container payloads need a separate measured offline payload integration, not an
unbounded embedded executable.

The inspected answer fixture enables `[first-boot] source = "from-iso"` and
`ordering = "before-network"`. The `network-online` service waits for the network,
runs the injected executable with the corresponding ordering argument and removes
the pending marker after success. COPS must maintain its own persistent state and
retry semantics rather than treating a first-boot marker as its entire orchestrator.
The upstream sample includes a trivial password and disk name: it is a test fixture,
not a safe production answer file. Never copy its credentials or disk selection.

Disk/network configuration, bootloader/recovery behavior, signed ISO verification,
and offline package integration still require full installer execution and QEMU evidence.
The post-hook reports installer outcome; it is not a substitute for a persistent
COPS service controller. Graphical assets are under `banner/` and `html/`; TUI
branding requires Rust source review and rebuild, not installed-file replacement.

## Management frontend inspection

At [pinned manager source](https://github.com/proxmox/pve-manager/tree/41a0e2e09b9e6f9da5a19b580a38db2b45ece97b),
`www/index.html.tpl` loads Ext JS 7 resources, `proxmoxlib.js`, the manager bundle,
locales and widget-toolkit theme assets. It initializes `PVE.StdWorkspace` and
preserves the upstream authentication cookie and CSRF integration.
`www/manager6/window/LoginWindow.js` handles form validation, ordinary login,
OpenID redirects and authentication errors. `Workspace.js` includes the workspace
header and subscription status integration. Node/datacenter configuration components,
VM/LXC/storage/HA/task/notification modules remain upstream-owned engine interfaces.

A limited title/header patch now applies cleanly against the pinned source with
zero fuzz and verifies two resulting strings. It preserves API routes, technical
identifiers, notices and authentication logic. This does not establish complete
rebranding, frontend package build success, screenshots, accessibility, recovery
access or unified COPS navigation. Shared toolkit branding and theme dependencies
require additional source pins before a reproducible full frontend build.
