# Development verification — 2026-11-05

**PARTIALLY VERIFIED. Alpha blocked. NOT DEPLOYED. URL DELIVERY BLOCKED.**
This is a development report, not the requested 1.0.0 release test report.

## Source and software-wide impact

Primary checkout: `/opt/COPS`, branch `main`, HEAD
`7d899c701d75d3f3e6d58a9bf8bfc8fd3ac2371b`, plus untracked appliance and
architecture work. The appliance subtree already existed at session start.
Existing application/UI edits were preserved; none were authored by this pass.
No commit, push, service restart, physical discovery or deployment was performed.

This pass added `containers/plan.py`, `firstboot/orchestrator.py` and their tests;
added database TLS, stalled-handshake and redirect/size security tests; and
hardened `database/client.py` and `database/service.py`. Architecture and database
documentation describe the implemented boundary. Existing upstream pins, adapter,
lifecycle implementation and preflight are earlier work, reverified here.

## Wiring and consumer audit

`make -C cops-os test` discovers the new tests. Tests import the actual controller,
planner, client and restore modules. Process fixtures start the actual database
service. Its CLI now instantiates `DatabaseHTTPServer`, which bounds handshakes
on each accepted socket. The planner CLI invokes its validated `build_plan`.

Search used: `from client|Client\(|Controller\(|build_plan\(` across `cops-os`,
`R`, `bin`, and `tests`, with Python/R source filters. Active consumers of the
new libraries are the planner CLI and appliance tests. There is no new R/Shiny,
edge, worker or application-route consumer. No functions or routes were removed;
existing client method signatures are preserved. This establishes the missing
application wiring rather than implying it exists.

## Actual test results

| Command | Result | Scope |
|---|---|---|
| `PYTHONDONTWRITEBYTECODE=1 make -C cops-os test` | PASS, 34 tests, 11.075 s | Planner 5, database/security/TLS 12, firstboot 9, preflight 3, adapter 5 |
| `python3 cops-os/upstream/test_audit.py` | PASS, 6 tests | Source manifest rejection/validation |
| `python3 cops-os/upstream/audit.py --verify cops-os/upstream/source-manifest.json` | PASS, all ten pinned commits exist | Official upstream source references; not binary compatibility |
| `python3 cops-os/upstream/verify-patches.py` | PASS, 2 files, zero fuzz | Existing title patch against pinned source; not full branding |
| `Rscript --vanilla tests/test-http-api.R` | PASS, `http api tests: OK` | Existing isolated API regression outside appliance module |
| `Rscript --vanilla tests/test-site-config.R` | PASS, `site configuration tests: OK` | Existing configuration boundary |
| `Rscript --vanilla -e 'invisible(parse("app.R"))'` | PASS | Application syntax |
| `python3 cops-os/scripts/preflight.py --workspace /tmp` | Exit 2, BLOCKED | Actual missing capability report |

Database evidence includes real loopback HTTP/TLS, correct authentication and
unauthorized denial, verified backups, fresh-path restore, runtime replacement,
redirect denial before another origin receives credentials, oversized response
rejection, certificate trust/hostname checks, and bounded stalled handshakes.
All data and certificates were temporary synthetic fixtures.

Controller evidence includes save/reopen, process exit during provisioning,
reconciliation before resuming, locking, retry limits, corrupt journal refusal
and repeated setup waiting without exhausting retries. These callbacks are
fixtures, not container operations.

## Unverified and release-blocking

- No Core-to-database domain integration. SQLite remains opened directly by the
  current application and independent consumers.
- No LXC image build, LXC installation, managed-volume replacement, enforcement
  of network policy or replacement-container restore.
- No pinned base ISO input. QEMU, `mmdebstrap`, `dpkg-deb` and
  `proxmox-auto-install-assistant` are absent in this RHEL build environment.
  Installing host packages is an external-system change requiring authorization.
- No offline dependency closure, compatible Proxmox binary BOM, branded installer
  boot, virtual installation, recovery boot or verified production ISO.
- No browser workflows or screenshot comparisons run in this pass; no new UI
  controls were added. Existing title patch does not establish full rebranding.
- No full COPS regression or `cops-sanity-check` run. That runner includes
  deployment-state checks and a production endpoint probe; targeted fixture
  regressions above are not a replacement for the full release gate.
- No physical host report, cluster join, GPU validation, HA claim, production
  publication or authenticated URL/WebSocket verification.
- No coordinated multi-store backup barrier. The SQLite backup/restore fixtures
  establish individual-store consistency only.

Source library tests do not satisfy the user's first release milestone. No ISO,
release checksum, release SBOM or successful installation report was fabricated.
