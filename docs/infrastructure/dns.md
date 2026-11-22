# DNS Design — options evaluation and selection

> Precondition: answers to `discovery-report.md` §8 Q1/Q2. Until the
> institution answers, **no DNS change is made**.

## Observed facts

- `case.edu` and the `*.cwru.edu` internal zones are served by an existing
  redundant pair: `hpc-idm1t` (192.168.223.207), `hpc-idm2t`
  (192.168.216.41). These already provide two independent DNS
  authorities for the institution.
- `cops.case.edu` is a CNAME inside the institutional zone. Control of
  the record does **not** imply authority over its subtree.

## Option A — delegated internal subdomain

Request delegation of a child zone (e.g. `infra.cops.case.edu` or
`cops.case.edu` children) to two new Technitium authorities
(`dns01`/`dns02`).

| For | Against |
| --- | --- |
| Full API automation (Technitium REST) for records + DNS-01 | A **third** DNS system to operate, patch, monitor |
| Clean namespace isolation for infrastructure names | Requires institutional NS/glue change |
| DNSSEC under our control | Any mis-scoped zone can shadow institutional records |

Artifacts in `infrastructure/dns/` implement this path completely but it
is **conditional on explicit delegation approval**.

### Option A security requirements (implemented in artifacts)

- Authoritative-only instances (recursion disabled or limited to
  loopback for health checks).
- Zone transfers: disabled for our forward zone except to the second
  Technitium node over the management network (ACL'd by IP + TSIG where
  supported); catalog/secondary sync through Technitium's own primary/
  secondary mechanism.
- Admin UI/API bound to the management network only; API token in
  `/etc/technitium` 0600; firewall default-deny except :53 tcp/udp from
  approved ranges.
- Dynamic updates only from the ACME/DNS-01 role account, logged.
- DNSSEC: sign the delegated zone only when the institution confirms it
  can accept a DS record — signing an undelegated-but-referenced zone
  creates validation failures. **Do not confuse DNSSEC (name-data
  authenticity) with TLS chain validation (certificate authenticity);
  they are independent and neither substitutes for the other.**
- Consistency: `infrastructure/scripts/verify-dns.sh` resolves the same
  query set against both authorities and diffs answers — run in cron and
  in monitoring.

## Option B — existing institutional DNS (RECOMMENDED)

Keep `hpc-idm1t/2t` authoritative. Request the A records in
`architecture.md` §3 as ordinary zone additions.

| For | Against |
| --- | --- |
| Zero new DNS infrastructure; institution already runs 2 authorities | Record changes go through the institution's process/latency |
| No shadow-zone risk | DNS-01 ACME automation needs an update API the institution may not offer |
| Consistent with existing ops | We do not control DNSSEC for the zone (fine — see note) |

DNS-01 consequence under Option B: if the institution cannot offer an
automation API for `_acme-challenge` records, wildcard issuance is
restricted to the separately gated manual/semi-manual flow, or wildcards
are avoided entirely in favor of explicit SAN lists (preferred — see
`pki.md` §policy).

## Option C — split-horizon (DEPLOYED 2026-11-22, scoped)

Deployed for the single service name: dns01 hosts a Primary zone
`cops.case.edu` containing ONLY:

- `cops.case.edu  A  192.168.216.44`  (TTL 60) — internal clients of the
  internal resolver land on the internal frontend, which serves the new
  internal-CA cert via SNI vhost `ServerName cops.case.edu` (apache
  `cops-internal-case.conf` on the `cops` host, cert
  `/etc/cops/ssl/cops.case.edu.internal.{crt,key}`).
- `ca.cops.case.edu  CNAME  ca.infra.cops.case.edu` — the Option-B
  public-name path for the CA endpoint.

External/public resolution is untouched: `cops.case.edu` continues to
CNAME to the institutional `129.22.101.136` service for anyone not
using the internal resolver.

Guard rails (as originally written, still binding):

- Internal views may contain **only** the names above — never a copied
  `case.edu` zone (that would shadow all institutional records for
  clients of the internal view). Any other `*.cops.case.edu` name used
  publicly will NXDOMAIN for internal-resolver clients — add explicit
  records here if more public names appear.
- `verify-dns.sh --split-check` asserts no institutional name resolves
  differently inside vs outside unless explicitly excepted.

## Selection

**Recommended: Option B.** The project needs ~9 A records and one CNAME;
a delegated zone + two new DNS servers is disproportionate and adds a
real shadowing risk. Option A artifacts remain for the case where the
institution delegates a subzone or cannot host the records.

## Record request (Option B)

| Name | Type | Value | TTL |
| --- | --- | --- | --- |
| `ca.cops.case.edu` | A | `〈VIP_CA〉` | 120 |
| `ca01/02.cops.case.edu` | A | `〈CA01/02_IP〉` | 300 |
| `pki-db01..03.cops.case.edu` | A | `〈DB IPs〉` | 300 |
| `pki-lb01/02.cops.case.edu` | A | `〈LB IPs〉` | 300 |

Change-request text lives in
`infrastructure/dns/institutional-request.md` ready to submit.

## Frontend DNS relay (129.22.101.136 / 192.168.216.44) — internal trusted zone member

Unbound runs on the COPS frontend VM bound to both frontend addresses
(`129.22.101.136:53`, `192.168.216.44:53`). Purpose: clients that can
reach the frontend (campus/VPN/lab fabrics) but **cannot** reach dns01
(`192.168.196.200`, mgmt fabric only) still get internal-zone answers.

- Internal zones (`cops.case.edu`, `infra.cops.case.edu`) are a **local
  mirror** — the VM has no route to `.196`, so live forwarding is
  impossible. Source of truth is dns01 / `group_vars/dns.yml`
  `dns_records`; update the mirror file when zone records change.
- All other queries forward to institutional DNS
  (129.22.104.132/.4.31/.104.25/.4.32).
- Source ACL allows only 127/8, 129.22/16, 10/8, 172.16/12, 192.168/16 —
  everything else gets REFUSED (not an open resolver).
- Config: `/etc/unbound/unbound.conf.d/cops-internal-relay.conf`
  (hand-managed on the cops VM — it is outside the cops-mgm inventory).
- Validator disabled (`module-config: iterator`) — institutional DNS is
  unsigned and the forwarder does no recursive resolution.

Client pattern: set DNS to `129.22.101.136` → `cops.case.edu` resolves
to `192.168.216.44` (internal answer) + public names still resolve.
TLS trust still requires the pinned COPS Root CA — DNS never confers it.
