# COPS OS development evidence — 2026-11-05

**PARTIALLY VERIFIED. COPS OS Alpha NOT BUILT. NOT DEPLOYED.
URL DELIVERY BLOCKED.** Upstream Proxmox installer boot and inventory-domain
proof images are separate evidence; neither establishes the release milestone.

## Source and ownership

Primary checkout `/opt/COPS`, branch `main`, HEAD
`2216a83c13dbd7b720aa5cab30ce5cc92dd69a17`, plus the current reviewed diff.
Another session committed the earlier inventory boundary while this work was in
progress; this execution performed no git commit, staging, push or deployment.
The image manifest records hashes of the actual packaged R source, and artifact
verification rejects drift against the primary checkout.

Changes cover raw configuration validation, read-only schema compatibility,
actual rootfs build/verification, Q35/UEFI console tooling, accurate build
preflight, a persistent base lock, and a desktop/mobile accordion defect found
by real browser verification. Existing unrelated application work was retained.

## Actual results

| Verification | Result | Evidence / scope |
|---|---|---|
| `make -C cops-os test` | PASS: 63 Python tests in 24.292 s; all 3 R suites pass | Processes, typed transactions, schema safety, transport, images, KVM helper, preflight and adapter |
| `tests/test-site-config.R` | PASS | Canonical site/env data-service settings and unchanged configuration behavior |
| `tests/test-inventory-fastpath.R` | PASS | Existing placement, identity, projection and export transactions |
| `tests/test-http-api.R` | PASS | Existing COPS authenticated API regression |
| Changed R parse checks, `node --check`, `bash -n`, `git diff --check` | PASS | Current R, JS and build shell |
| Official upstream source audit | PASS: all 10 recorded SHAs exist | Immutable source availability, not binary package compatibility |
| Existing pve-manager title patch | PASS: 2 files, zero fuzz | Pinned source patch only, not complete branding |
| Official Proxmox 9.2-1 ISO | PASS checksum and both detached signatures | `versions.lock`; downloaded base, not COPS OS |
| KVM Q35/UEFI boot | PASS: graphical installer observed | `/tmp/cops-os-base/kvm-uefi-test/console.png`; no installation submitted by this execution |
| Legacy i440fx/BIOS boot | FAIL: guest stopped before installer kernel | `/tmp/cops-os-base/kvm-boot-test/`; retained unchanged, no reset/restart issued |
| Two real image archives built | PASS | `/tmp/cops-os-images.UgdpbZ/images/` |
| `make verify-lxc-images` on final verifier source | PASS: private chroot runtime | `/tmp/cops-os-image-verify-final.uwg105/verification.json`; explicitly NOT LXC execution |
| URL-state Playwright | PASS: 35/35, both themes, 0 console/page errors | `tests/ui/results/mission-control-pro-theme/url-state-after/results.json` |
| Actual inventory UI workflow | PASS: 20/20, 0 console/page errors | `/tmp/cops-os-inventory-driver-fix-20261105/mission-control-inventory-edit-light/` |

## Built artifacts and runtime

Build log: `/tmp/cops-os-build.4qYvRY.log`.
Runtime log: `/tmp/cops-os-image-verify-final.5rT7nO.log`.

| Artifact | SHA-256 |
|---|---|
| `cops-database-domain-0.1.0-amd64.tar.zst` | `18ecbb27c03d102870e4e191639eef9b09083745e5aeca6db22635fcd0eb7ef2` |
| `cops-core-domain-client-0.1.0-amd64.tar.zst` | `7be4725e0df3723db664f5be86eade66454ed3a6569ba458e62b39bac1f0c924` |

The immutable images contain a Debian/R runtime and source payload, not production
configuration, credentials or databases. Rootfs package installation occurred
only in private mount/PID namespaces and chroot; no host packages were installed.
Package versions and source hashes are retained in `packages.tsv` and
`inventory-domain-poc-manifest.json`. Dependency resolution is recorded, not
fully reproducibly pinned.

Final artifact verification extracted both images, checked primary-source hashes,
started the owner service as its nonroot image user and ran the client image in
a separate chroot with synthetic state. Real canonical sessions authorized the
read/save. Viewer saves were denied; stale edits conflicted; fresh client reads,
`rack_placements`, projection/export and session revocation agreed. The client
fixture held no SQLite state. These are packaged runtime checks, not proof of
LXC kernel/network isolation or managed persistent volumes.

The official Debian template was checked against a SHA512 value in a
cryptographically authenticated Proxmox catalog. The catalog signature verified
with the Trixie release key. The HTTPS template endpoint had a hostname
mismatch; certificate verification was not disabled. The official HTTP catalog
and template were used with signature/hash verification instead.

## Wiring, contracts and persistence

`R/app_sources.R` loads the typed R client. `core-cli.R` consumes that client;
`run.R` loads the real domain implementation and schema gate. The service fixes
paths, actor and operation server-side, recomputes live claims and invokes
canonical inventory row helpers. It independently checks service identity plus
canonical session/access/capability state on every domain request. SQL, actor,
path and arbitrary argument injection are rejected. The service listens only on
loopback; a private TLS entry point is still required for separate containers.

Raw required YAML paths must be explicit nonempty absolute strings before site
resolution. The schema gate opens stores read-only, rejects incompatible or
incomplete schemas and pending retired-profile repairs, and leaves stores
unchanged. The verified runtime schema is marked ready to prevent implicit
first-open session migration.

The generic library preserves its existing signatures and canonical persistence
helpers. Request IDs correlate responses, but the API has no durable deduplication
ledger. No network write is automatically retried. First-boot state is independently
journaled and tested for abrupt interruption/reconciliation; it still has no
production provisioning callbacks.

## Browser workflow and defect resolution

The inventory fixture found a real defect in `markAdminCurrent`: opening the
mobile active group globally closed the desktop active group. One-open behavior
now scopes to each navigation tree. The focused browser suite proves both copies
stay correct during restore, section changes, mobile interaction and browser Back.

The full fixture performs genuine navigation and row-menu clicks, edits placement,
reviews the shared confirmation, saves, reads the API, reloads, switches theme,
finds the asset in its rack and downloads a byte-identical canonical CSV. Its
driver now waits for actual bindings/remount and export readiness, with handled
download/click errors. No assertions were removed and no hidden/forced clicks
substitute for operator interaction.

This workflow still uses the existing application's LOCAL database path. It does
not prove remote Shiny wiring. Source search for
`from client|Client\(|Controller\(|build_plan\(`, data-service function names,
`markAdminCurrent` and navigation selectors identified current consumers; no
functions/routes were removed and no stale removed identifiers are claimed.

## VNC delivery

The working UEFI guest is on the build host `lab4t.priv.cwru.edu`, VNC loopback
port 5913; it is an isolated fixture, not a new physical deployment target.
The original 5912 console belongs to the failed legacy guest. A local RFB
handshake on 5913 and an actual screenshot verify the active endpoint. Passwords
remain in private runtime files and the user conversation, not source.

Direct private-interface forwarding was rejected by automatic approval review
because the user had not specifically authorized expanding access beyond the SSH
tunnel. That rejected command did not execute; no direct listener or firewall
change was made. A specific approval question remains pending. Tunnel access
continues to work locally; reachability from the user's workstation is not proven.

## Still unverified / release-blocking

- Full Core, edge, workers, CLI and authentication database conversion. Registering
  the client or configuring an endpoint does not automatically migrate consumers.
- Actual Proxmox-managed LXC deployment, persistent-volume replacement, private
  TLS, enforced traffic policy and container restore.
- Full mandatory service topology, offline closure, setup wizard integration,
  maintained complete branding and compatible binary package BOM.
- Complete branded COPS OS ISO, unattended virtual installation and recovery boot.
- Cross-store application-consistent backup/restore and worker/email restart
  idempotency. Existing lifecycle tests prove individual-store backup only.
- Full COPS surface regression and fixture-scoped `cops-sanity-check`. Targeted
  API/browser evidence above is not the full release verification gate.
- Physical host discovery/installation, cluster enrollment, HA failure testing,
  local GPU runtime compatibility and authorized production URL delivery.

No required `COPS-OS-1.0.0-amd64.iso`, release SBOM or successful installation
report was fabricated. Neither cops-mgm1, cops-mgm2 nor production cops.case.edu
was changed by this execution. Filesystem usage remained below the quota on all
filesystems used for staging (root 42%, scratch 17% at final check).
