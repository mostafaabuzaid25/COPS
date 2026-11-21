# Disaster Recovery Runbook

> Privilege shorthand: `ops` = infra operator shell; `pkiadm` = PKI admin
> (ceremony rights); `root` = node root. All commands are runbooks —
> execute only under an authorized change/recovery window. `〈…〉` are
> inventory variables.

Backups (locations are placeholders pending allocation):

- `B-root` — root CA key+cert, encrypted, offline ×2 (custodian + safe).
- `B-int` — intermediate cert+key + `ca.json` + secrets dir, encrypted,
  off-node.
- `B-db` — pgBackRest full+diff+WAL archive off the DB nodes.
- `B-cfg` — this repo (git) + deployed `/etc` snapshots per role.

## DR-1 Loss of dns01 (Option A only)

Impact: none to resolution (clients use both). Verify:
`verify-dns.sh --server 〈DNS02_IP〉 --all`. Restore: redeploy `dns` role
to a replacement host; zones re-sync from dns02 as secondary. RTO ~30 min.

## DR-2 Loss of dns02 — identical, roles swapped.

## DR-3 Loss of ca01

Impact: none — VIP health check removes it.
Verify: `verify-ca.sh` (issues test cert if `--issue` authorized).
Restore: `ansible-playbook pki-ca.yml --limit ca01` on a clean host;
step-ca re-reads shared DB. RTO ~30 min. **Do not** re-issue the
intermediate — it is identical on both nodes.

## DR-4 Loss of ca02 — identical, roles swapped.

## DR-5 Loss of the Patroni leader

Automatic: etcd detects, Patroni promotes a replica (~10–30 s).
CA impact: in-flight ACME calls 5xx → client retry succeeds.
Verify: `curl -s http://〈dbN〉:8008/cluster | jq`; then
`scripts/test-renewal.sh --check-only`.
Manual promotion (only if automatic stalls):
`patronictl -c /etc/patroni/patroni.yml switchover --candidate 〈dbN〉 --force`.
**Never `pg_ctl promote`** — bypasses the DCS fence (split-brain risk).
Rejoin old leader: `patronictl reinit` or rebuild from `B-db` if corrupt.

## DR-6 Loss of the keepalived master (pki-lb01)

Automatic: VIP moves to lb02 (~1–3 s). Verify `verify-ca.sh`.
Restore: rebuild via `pki_lb` role; rejoin VRRP; `nopreempt` policy
decides failback.

## DR-7 Expired intermediate (`COPS Infrastructure Issuing CA`)

Symptom: ALL validation fails; monitoring alert `intermediate_expiring`
must fire ≥90 days early.
Recovery (pkiadm ceremony):
1. Bring root online (custody procedure, `pki/root-ca/README.md`).
2. Issue renewed intermediate — **same subject/public key** if clients
   pin by name+key (re-certification), else new key (re-issue).
3. Deploy via `pki-ca.yml` (updates `crt` on both CAs); rolling restart.
4. Force fleet re-issuance at next renewal tick — leaves re-chain to the
   new intermediate automatically.
Prevention is the control: the 90-day alert + a calendar ceremony task.

## DR-8 Compromised intermediate key

Execute `security-model.md` → "Emergency: intermediate compromise".
Time-box: leaves ≤7 d expire out; forcing renewal shortens exposure.

## DR-9 Lost DB volume on a member

`patronictl reinit` (rebuild from leader). If etcd member data is also
lost: `etcdctl member remove/add` per etcd docs, then reinit.
If ALL DB storage is lost: rebuild cluster from `B-db` (pgBackRest
`restore` to new leader → Patroni bootstrap → replicas reinit) → point
CAs (sidecar config unchanged — names stay). RPO = WAL archive lag;
RTO ~1–2 h.

## DR-10 Complete PKI outage (all CA + DB + LB down)

1. Priority: **issuance is down but trust still works** — served certs
   remain valid until expiry. No panic cutovers.
2. Restore order: etcd quorum → Patroni leader (or `B-db` restore) →
   CA nodes (`B-int` secrets) → LB/VIP → `verify-ca.sh`.
3. If rebuild exceeds max leaf validity minus margin (~5 days): invoke
   the standing variance — issue a longer-lived emergency leaf set from
   the offline root for the critical endpoints (COPS frontend, Proxmox,
   monitoring), installed manually per `certificate-renewal.md` rollback
   path. Record every issuance.

## DR-11 Proxmox host failure during renewal

Renewal aborts; node keeps previous cert. Post-recovery:
`verify-tls.sh <node>:8006`; re-run role if window still valid.
Cluster unaffected (internal PKI untouched).

## DR-12 Incorrect trust-anchor deployment (wrong/extra root installed)

`ca_trust` is idempotent — re-run with the correct
`ca_trust_expected_fingerprint` + `ca_trust_remove_stale: true` removes
foreign anchors it manages. For manually-installed anchors: document
in `/etc/cops/ca-trust-exception` and remove via the platform store
tools (`rm` anchor + re-extract). Verify: `verify-tls.sh` per endpoint +
`openssl verify -CAfile` checks.

## Recovery dependency map

```text
etcd quorum ──► Patroni leader ──► step-ca ──► HAProxy/VIP ──► ACME clients
                                      │
offline root (ceremony only) ─────────┘ (intermediate reissue/CRL)
institutional DNS ──► clients resolve ca.cops.case.edu
```

DR access independence: root custody, `B-*` backups, and Proxmox console
access do **not** depend on the CA being up — verified in DR drill
checklist (`operations-runbook.md` §drills).
