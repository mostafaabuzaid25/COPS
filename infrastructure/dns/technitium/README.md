# Technitium DNS authorities (Option A — conditional)

Deploy ONLY if the institution delegates a child zone (e.g.
`infra.cops.case.edu`) to us, or confirms it cannot host the required
records (then reconsider scope — Option B is preferred otherwise).

Two nodes: `dns01`, `dns02` — different physical hosts.

## Install baseline (per node)

Ubuntu 24.04:

```bash
curl -sSL https://download.technitium.com/dns/install.sh | sudo bash
```

RHEL 9/10: use the container build (technitium/dns-server image) or the
project's .NET install — pinned version via `technitium_version` var.
Admin UI/API: `https://<node>:5380/` (management network ONLY —
firewall-scoped in the role).

## Configuration contract (enforced by `dns` role)

| Setting | Value |
| --- | --- |
| Recursion | allowed from loopback only (authoritative role) |
| Zone | primary on dns01, secondary on dns02 (catalog/zone sync via Technitium sync, restricted to each other's IPs) |
| Zone transfers (AXFR) | denied to all except the peer node |
| Dynamic updates | only the `acme-dns01` scoped account, `_acme-challenge.*` within the zone |
| Admin API token | `/etc/technitium/api-token` 0600; used by `technitium-api.py` |
| Forwarders | institutional resolvers for anything outside our zone (queries for `case.edu` itself are forwarded, never answered locally — anti-shadowing) |
| DNSSEC | sign the delegated zone only after the institution confirms DS acceptance |
| Logging | query+update logs to journald/syslog → central logging |

## Anti-shadowing guard

`tests/test-no-shadow.sh` asserts the zone files contain ONLY the
delegated origin — no `case.edu`, `cwru.edu`, or `cops.case.edu`-parent
zones — and that `verify-dns.sh` answers for a fixed reference set are
identical between our authorities and the institutional pair.
