# Public Release Checklist

> [← Back to README](../README.md)

Use this checklist before mirroring or publishing a COPS source snapshot.

## Required

- [ ] Run `Rscript --vanilla tests/test-docs.R` and resolve every failure.
- [ ] Run the application, collection, notification, network, report, auth,
      theme, and HTTPS-security tests documented in `AGENTS.md`.
- [ ] Verify notification configuration and rendering using isolated routing
      fixtures; keep real recipients and credentials out of the public checkout.
      Actual mail delivery is a separate explicitly authorized operation.
- [ ] Confirm tracked rack, cluster, BMC-map, site, auth, and permission files
      contain examples only.
- [ ] Remove generated certificates and authentication-token downloads from
      the public tree. Never publish private keys, passphrases, CSRs, session
      tokens, SQLite stores, logs, caches, or reports.
- [ ] Review `git log --all` for historical secrets and private inventory. File
      deletion in the latest commit does not remove data from history.
- [ ] Replace site-specific hostnames and certificate paths in deployment
      templates with values for the target release or clearly marked examples.
- [ ] Confirm `LICENSE`, `SECURITY.md`, `CONTRIBUTING.md`, and
      `CODE_OF_CONDUCT.md` are present and accepted by the project owner.
- [ ] Verify every image and local Markdown link.
- [ ] Render both report types from synthetic/sample data and inspect HTML/PDF.
- [ ] Build a clean installation from the public instructions on an isolated
      host; do not rely on files already present on a production server.

## Runtime validation

- [ ] Shiny listens on configured loopback or a protected private Core address,
      behind the HTTPS proxy/gateway; the listener is not publicly exposed.
- [ ] Public HTTP redirects to HTTPS without serving application content.
- [ ] HTTPS chain, hostname, headers, and WebSocket upgrade are valid.
- [ ] Approval mail does not attach certificates and does not expose TLS keys.
- [ ] Shiny and console upstreams are not publicly reachable.
- [ ] Temporary-password setup/reset, forced password change, roles, session expiry
      and recovery are fixture-tested. A separately authorized release verifies
      authentication/read-only access at the configured application URL.
- [ ] Collection failures retain last-known-good data and do not block other
      sources.
- [ ] Notification worker, retries, flood caps, and recovery batches are healthy.
- [ ] Data Center and Network report links can be opened and downloaded more
      than once after regeneration.

## Release record

Record the commit, version, test results, known limitations, migration notes,
rollback instructions, and operator approving the release. Treat a public
repository as permanently disclosed.
