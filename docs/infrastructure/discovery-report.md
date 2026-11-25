# Infrastructure Discovery Report — DNS / PKI / TLS / HA

> Date: 2026-11-21. Author: Devin (agent). Scope: `cops.case.edu` and the
> COPS platform repository at `/opt/COPS` on `main`.
>
> This report records **observed, read-only evidence**. Nothing was changed
> on any system to produce it. Items that could only be confirmed from
> inside the repository are labelled *repo evidence*; items observed on the
> wire are labelled *network observation*; items requiring institutional
> confirmation are labelled *unconfirmed*.

## 1. What currently answers for `cops.case.edu`

**Network observation (2026-11-21, from `lab4t` / 192.168.209.158):**

```text
cops.case.edu.            CNAME  cops.UTECH.CWRU.Edu.
cops.UTECH.CWRU.Edu.      A      129.22.101.136          (public IPv4)
TLS :443  subject  = O=CWRU, CN=cops.case.edu
          issuer   = O=CWRU, CN=COPS Root CA          (private CA)
          validity = 2026-09-09 → 2027-09-09           (1-year leaf)
          SAN      = DNS:cops.case.edu, IP:192.168.216.44
          chain presented: 1 certificate (leaf only — no intermediates)
```

Interpretation:

- `cops.case.edu` is a **publicly resolvable CNAME** onto institutional
  (Utech) infrastructure. It is not split-horizon at the name level — the
  same CNAME resolves from inside the lab network.
- The served certificate is issued by an **existing private CA named
  `COPS Root CA`** — not a public CA. Browsers trust it only because the
  root is distributed out-of-band (see §4).
- Only the leaf is presented. Adding an intermediate under this root is
  safe for already-enrolled clients **only if** the server then presents
  `leaf + intermediate` (a fullchain). This is a deployment detail with a
  hard rollback requirement.
- The SAN includes the **internal** address `192.168.216.44`
  (`hpc-idm2t`-side mgmt fabric range) — the same certificate is used for
  the private frontend address. The onboarding mail's "Open in COPS" URL
  is `https://192.168.216.44` (see `tests/results/email-previews/https_ca_onboarding.txt`).

**Repo evidence:** `deploy/nginx/cops-ssl.conf` is the public HTTPS
boundary: nginx terminates TLS on the frontend (`COPS_FND`), proxies to a
loopback SSH reverse-forward `127.0.0.1:8388` (Shiny on the management
node, `cops-hpc-ops-tunnel`), plus `/kvm/` → websockify `127.0.0.1:6080`.
Cert paths in the template: `/etc/cops/pki/server/<hostname>.{crt,key}`.
`deploy/nginx/cops-agent-edge.conf` is a TLS *passthrough* (`stream{}`)
on `:3836` for the agent edge — deliberately not terminated (agent mTLS
must survive). `deploy/nginx/cops-http-limits.conf` holds request/conn
limits.

## 2. Existing certificate authorities (three separate flat roots)

| CA | Location (repo defaults) | Purpose | Key/custody today |
| --- | --- | --- | --- |
| `COPS Root CA` | `/var/lib/cops-pki/{public,private}` (`deploy/systemd/cops.env`: `SERVER_CA_CERT`, `SERVER_CA_KEY`, `SERVER_CA_KEY_PASSWORD_FILE`) | Issues the `cops.case.edu` server cert | Key file on the issuing host, passphrase file referenced. Distributed to **users** via onboarding mail as `cops-root-ca.pem` with a SHA-256 fingerprint (`R/notification_templates.R`, `https_ca_onboarding.txt`). `.gitignore` already reserves `/cops-root-ca.crt`. |
| `COPS Agent CA` | `site.agent_ca_dir` → `/etc/cops-hpc-ops/agent-ca` (`R/agent_store.R` `cops_agent_ca_ensure`, RSA-3072 self-signed) | Signs node agent server certs at enrollment | Online on the management host by design (signs each agent CSR). Trust delivered via `ca_b64`/`ca_fingerprint` in bootstrap. |
| `COPS Management CA` | `site.mgmt_ca_dir` → `/etc/cops-hpc-ops/mgmt-ca` (`cops_mgmt_ca_ensure`, RSA-3072) | Signs `CN=cops-mgmt` client certs (management POSTs to agents/updaters) and the setup-UI TLS leaf (`bin/cops-first-install` `setup_tls_leaf`) | Online on management host. Agents distinguish management authority by issuer CN — the two issuers are deliberately never interchangeable. |

`bin/cops-deployment-paths` already treats `/var/lib/cops-pki`,
`/etc/cops-pki`, `/etc/cops-hpc-ops/{ca,mgmt-ca,enrollment-ca,agent-ca,certs}` as
trust-material backup roots (`COPS_DEPLOY_TRUST_SCAN_DIRS`).

**Consequence:** the prompt's `COPS Root CA` name already exists and is
the production trust anchor for every onboarded browser. The design
**must not mint a second, unrelated root with the same CN**. The plan in
`architecture.md` reuses the existing `COPS Root CA` as the offline root
of the new two-tier hierarchy and introduces a *new, distinctly named*
`COPS Infrastructure Issuing CA` intermediate. The Agent CA and
Management CA remain separate single-purpose roots — they are mTLS fleet
identity, not server TLS, and the new hierarchy does not subsume them.

## 3. DNS authorities observed

`lab4t:/etc/resolv.conf` (read-only):

```text
search hbw.cwru.edu mgmt.cwru.edu priv.cwru.edu case.edu cwru.edu
nameserver 192.168.223.207    # hpc-idm1t
nameserver 192.168.216.41     # hpc-idm2t
```

- **Two redundant institutional resolvers already exist** (`hpc-idm1t`,
  `hpc-idm2t` — the `idm` naming suggests the institution's IdM/DNS
  service) serving `case.edu`/`cwru.edu` plus internal zones
  (`priv.cwru.edu`, `mgmt.cwru.edu`, `hbw.cwru.edu`).
- `cops.case.edu` is a CNAME inside the institutional zone —
  **institutional DNS owns `case.edu` and therefore the `cops.case.edu`
  subtree**. Whether records *beneath* `cops.case.edu` (e.g.
  `ca.cops.case.edu`) or a delegated subzone are permitted is an
  institutional policy question — **unconfirmed**, requires DNS authority
  approval. Owning the `cops.case.edu` record does not imply authority
  over children.
- **Implication for the plan:** Option B (existing institutional DNS) is
  the least disruptive choice and probably sufficient — the names this
  project needs are ordinary A records. Deploying two new Technitium
  authorities (Option A) adds a *third* DNS system and a
  shadow-zone/shadow-delegation risk; it is justified only if the
  institution grants a delegated subzone or cannot host the required
  records. All three options are delivered; **B is recommended**.

## 4. High availability that already exists

- **Management-plane failover exists today.** `bin/cops-serve-hold`
  implements a single-writer lease: `flock()` on
  `/mnt/labdata/cops-prod/SERVE.lock` (shared NFS), restricted to
  `cops-mgm{1,3}/cops-mgmt{1,3}` hostnames; app units `Require=` the
  `cops-serve` gate so a standby stays `activating` until the holder
  dies. `HANDOVER.md` records mgm3 parking by design while mgm1 serves.
- **Frontend failover exists at the VIP/tunnel level.** The agent-edge
  nginx stream comments document "on an HA deployment only the VIP owner
  holds the tunnel … the edge moves automatically with failover". The
  VIP mechanism itself lives outside this repo (**unconfirmed**
  mechanism — institutional load balancer or keepalived on the frontend).
- **COPS OS target architecture** (`docs/deployment-architecture.md`,
  `docs/architecture/cops-os-1.0-design.md`): the app runs in Proxmox LXC
  **CT 100 `cops-core`**; planned CTs 110 (Database), 120 (Telemetry),
  130 (Workers), 140 (Mr. Kelvin AI), 150 (Gateway — intended TLS/proxy
  boundary). Two physical Proxmox hosts: `cops-mgm1` (AI target) and
  `cops-mgm2` (foundation/test target); a two-node cluster needs an
  external QDevice witness; `cops-ai` is documented as an independent
  quorum witness. CT 110 has **no automatic relocation** until
  single-writer storage guarantees are proven.
- **Failure-domain reality:** real HA requires the two new CA nodes, the
  three DB nodes and the two LB nodes to land on *different* physical
  failure domains — on today's two-host estate that means deliberate
  anti-affinity placement and honest limits (two hosts cannot give three
  independent DB failure domains; the third Patroni member or at least an
  etcd witness should go to `cops-ai` or another fault domain —
  documented in `high-availability.md`).

- **Agent-edge failover is endpoint-dynamic.** The agent edge certificate
  SAN inventory is rebuilt at service startup and revalidated by the
  long-lived edge process from local interfaces plus the configured
  `mgmt_edge`, `mgmt_ip`, `fnd`, and `agent_edge_ips` inventory; a missing
  migration/frontend VIP SAN makes the existing certificate stale and
  triggers atomic renewal plus TLS-context hot-reload. Authenticated heartbeat
  replies advertise the canonical logical management URL and ordered edge
  IP candidates. Agents persist those candidates, canonicalize legacy
  IP-literal `server:` values onto the logical name only after a verified
  heartbeat, and continue to use measured per-request IP pinning with TLS
  hostname verification intact. This is the repository-side mechanism for
  Proxmox migration/frontend failover; live Proxmox cluster state remains
  external and must be inspected/changed only with operator approval.
- **State replication still needs an operator-controlled deployment
  decision.** SQLite state is single-writer by design. The repository has
  local-authoritative state offload (`state_offload`) and lease-based
  promotion, but `config/site.yml` currently leaves offload disabled and
  no production Proxmox/CT migration was verified from this development
  host. Enabling/seeding replica state is an external deployment change,
  not something the agent-side failover code performs implicitly.

## 5. Datastore and identity findings

- **No PostgreSQL anywhere in the current application.** All state is
  SQLite (`auth.sqlite`, `agent-registry.sqlite`,
  `snapshot-history.sqlite`, collection/notification DBs). The
  `cops-os/database/` service is an authenticated SQLite
  backup/integrity/restore service with TLS process fixtures — not a
  networked RDBMS. The PKI PostgreSQL cluster is therefore a **new,
  dedicated datastore** with no existing instance to reuse — and no
  existing DBA/backup runbook for Postgres.
- **Secrets handling precedent** (reused in the design): root-only files
  under `/etc/cops*` and `/var/lib/cops*` (0700/0600), secrets never in
  argv/logs/audit; fingerprints, not secrets, travel over the wire.
- **Centralized logging** today = journald + `cops-hpc-ops-audit-tailer`
  (`journalctl -t cops-audit`). The new PKI/DNS/LB components emit to
  journald/syslog to stay inside that model.
- **Metrics**: COPS app exposes `/api/v1/metrics` in-process. No
  Prometheus/Alertmanager config exists in the repo — the monitoring
  stack in this project is new and must be deployed as its own service,
  not assumed present.

## 6. Proxmox findings

- `cops-os/` is a Proxmox-VE–based appliance project: installer patching
  (`upstream/patches/`), firstboot orchestrator that drives `pct`,
  `integration/proxmox/adapter.py` (typed, read-only, bounded verified
  HTTPS + audit), `scripts/kvm_lab.py`, `scripts/preflight.py`.
- Proxmox hosts `cops-mgm1`/`cops-mgm2` exist; a cluster with QDevice is a
  **future stage**, not present. `pveproxy` on :8006 is the cert target.
- The prompt's Proxmox integration will use `pvenode cert set` +
  `pveproxy` reload per node (supported interface), never manual edits of
  `/etc/pve/nodes/*/pveproxy-ssl.*` — and must not touch the cluster auth
  PMG/pvecm CAs under `/etc/pve/priv/`.

## 7. Risk register (input to design)

| # | Risk | Consequence | Mitigation in design |
| --- | --- | --- | --- |
| R1 | Second `COPS Root CA` minted beside the existing one | Client trust confusion, onboarding breakage | Reuse existing root; new intermediate has a distinct CN |
| R2 | Serving leaf+intermediate to clients that only pin the *leaf fingerprint* | TLS failures after migration | Keep onboarding docs fingerprinting the **root** (already true); verify client guidance before cutover |
| R3 | Leaf-only chain today → clients may lack intermediate handling | Failures if server sends wrong bundle | nginx `ssl_certificate` gets a `fullchain.pem`; rollback = revert to prior cert files |
| R4 | New DNS authorities shadow institutional records | Split-brain name truth | Option B default; Technitium only under explicit delegation, restricted to its zone |
| R5 | Both step-ca nodes + 3 DB nodes on 2 physical hosts | Correlated failure | Anti-affinity rules + third fault domain for etcd/DB witness; documented residual risk |
| R6 | step-ca ↔ Patroni failover reconnect semantics | CA outage after DB failover | Local HAProxy sidecar per CA node health-checking Patroni `/primary`; reconnect test in DR runbook |
| R7 | 7-day certs across services that can't auto-reload | Expiry outages | Renewal units + reload hooks + per-service verification + rollback; pilot list only |
| R8 | Secrets (root key, DB password, keys) in git | Compromise | `.gitignore` already covers; all artifacts are templates; ceremony docs keep secrets out of the repo |
| R9 | Agent edge TLS passthrough vs new LB | Broken agent mTLS if intercepted | New LBs handle only `ca.*`; agent edge untouched |
| R10 | ACME issuance open to arbitrary names | Unauthorized certs | step-ca policy: allowlist `*.cops.case.edu` + explicit names, deny-all default, no unrestricted wildcards |

## 8. Open questions for the operator / institution (approval gate)

1. May we create `ca.cops.case.edu`, `ca01`, `ca02`, `pki-db01..03`,
   `pki-lb01`, `pki-lb02` (and optionally `dns01`/`dns02`) records under
   `cops.case.edu` — or should they live under a different internal zone
   (e.g. `mgmt.cwru.edu`)? → Determines DNS Option A vs B.
2. What mechanism owns the frontend VIP today, and is a second VIP
   available for `ca.cops.case.edu` on the chosen segment?
3. Confirm the `COPS Root CA` private key custodian and whether it may be
   used once, under ceremony, to sign `COPS Infrastructure Issuing CA`
   (then returned to offline custody). If not, a new root
   `COPS Infrastructure Root CA` is needed → full re-enrollment plan.
4. Proxmox: which host(s) and CT/VM IDs are allocated for the 7
   infrastructure workloads (2 CA, 3 DB, 2 LB) — and is `cops-ai` (or
   another third fault domain) usable for the third DB/etcd member?
5. Institutional CA posture: does the institution already operate a PKI
   that could issue for `cops.case.edu` instead of a private root?
   (Unconfirmed — InCommon/Internet2 membership is common for .edu; if a
   public/institutional CA is allowed, the external-leaf design changes.)
6. Centralized logging: is there a syslog collector the new services
   should forward to, or is journald-on-host + audit tailer sufficient?
7. Is `192.168.216.44` (the SAN'd internal address) the same service
   endpoint as `129.22.101.136` (public), i.e. one frontend or two?

## 9. What this project does NOT touch

- The existing `COPS Agent CA` / `COPS Management CA` (fleet mTLS) —
  unchanged.
- `cops.case.edu`'s live certificate, DNS record, or nginx config — no
  cutover without authorized Stage-5/6 execution.
- `case.edu` authoritative DNS — institutional property.
- Any live node, Proxmox host, BMC, or network device.
