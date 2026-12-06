---
name: cops-ops
trigger: fleet operations / agent migration / node updates / live operations
description: Operational runbook for the COPS agent platform — ports, edges, fleet migration, update flow, live debugging. Use when deploying, migrating, updating, or debugging agents on real nodes.
---

# COPS ops runbook

## Safety (hard rules)

- **Never reboot/shutdown/power-cycle** any server or VM — mocks/dry-run only.
- No live verification gate and no blessed/canary node — live actions
  happen only when the operator explicitly requests one, on exactly ONE
  named node; fleet/multi-node work needs separate explicit approval.
- Repo changes are free; external changes (services, /etc, packages,
  systemd, firewall) need approval. Read-only inspection is always fine.

## Ports and edges

| What | Where |
|---|---|
| Agent HTTPS API (mTLS) | node `:3835` |
| Updater HTTPS API (mTLS) | node `:3837` — `/api/update-agent`, `/api/job-status`, `/api/health` |
| Management edge | `:3836` — install.sh, enroll, heartbeat, key-gated `/pypi/simple` |

**The advertised management edge is direct, no proxy:** the `cops-core`
LXC (VMID 100, on `cops-mgm1`) owns a fabric-overlay interface `eth3` =
`192.168.212.100/20` (labfab SDN, same L2 as node fabric NICs) where
`cops-api` listens natively on `:3836`.  `site.yml` carries
`mgmt_ip: 192.168.212.100` and `mgmt_edge: https://192.168.212.100:3836`
— this is the IP the UI install command, bootstrap-begin `mgmt.ip`,
netselect, and the `/etc/hosts` pin advertise.  Per HANDOVER: **do not
add new forwarders/proxies for agent traffic** — a reachability failure
is a real network fault and must surface as one.
Frontend topology: `hpcmgmt1`/`hpcmgmt1t` are ONLY TCP edge proxies
(`systemd-socket-proxyd` → `196.100:3836`); the real COPS stack lives in
the cops-core container on cops-mgm1 — SSH to `cops-mgm1`, then
`pct exec 100 -- …`.  Root SSH into compute nodes is denied — node
installs are operator-run bootstrap lines, never push SSH.

The browser reverse tunnel is separate from the agent edge: the active
`cops-hpc-ops-tunnel` runs inside CT 100 and connects directly to
`COPS_FND=192.168.216.44` from `192.168.212.100` on `eth3`, without
`COPS_FND_JUMP`/ProxyJump. Frontend loopback forwards reach
`192.168.196.100:3838` (Shiny), `192.168.196.100:3836` (API),
`192.168.196.100:6080` (websockify), and `192.168.196.43:8006`
(Proxmox UI). The former host-side tunnel on `cops-mgm1` is stopped and
disabled; its SSH jump workaround is removed from the host environment.

**Legacy-transition forwarders still exist** (`hpcmgmt1` =
`192.168.207.215`, `hpcmgmt1t` = `192.168.223.215`, socket-proxied to
the same app) — they remain in `agent_edge_ips` as failover candidates
for pre-migration agents until the last one re-pins, then must be
removed; no new install depends on them.  A `curl (7)/(28)` to `.207`
means wrong edge, not a dead node.  Always read the node's
`/etc/cops-agent/agent.yml` `server:` before assuming reachability —
nodes pin to whichever proven edge measured best (plain `http://` for
the fresh-install line; `https://` only once a CA is already staged).

## Node naming

Inventory is canonical: `comptNNN`, `gputNNN`, `compNNN`, `gpuNNN`.
Stale aliases seen: `compNNNt` ↔ `comptNNN`, `gpuNNNt` ↔ `gputNNN`,
`compNNN` (agent-id digits) ↔ `comptNNN` (asset). TLS SANs cover the
canonical name — `curl https://compNNN` fails, `comptNNN` works.
Junk rows exist (`ssh_host=root`, NA inventory_name with os_hostname
set) — fall back `ssh_host → inventory_name → os_hostname`, normalize
`*t` suffixes, skip unresolvable names.

## Update flow

UI/API → `cops_svc_agent_update` → registry job (`upd-…`) → mint
short-TTL `repo_key` → mTLS POST to updater `:3837/api/update-agent`
→ staged transient systemd unit → `pip install --upgrade` via keyed
index → import check → agent restart → liveness loop → persist job in
`/var/lib/cops-updater/jobs` → mgmt reconcile via `/api/job-status` +
heartbeat evidence → SUCCESS.

There is NO SSH/pdsh update fallback — an unreachable updater fails the
job with `UPDATER_UNREACHABLE`.  RPM-era nodes are migrated once by the
operator (`install.sh --migrate` run on the node) — preserves
`/etc/cops-agent` + `agent_id` + certs, removes `cops-target-agent` RPM +
`cops-privd`, installs pip `cops-agent` + `cops-updater`, writes units,
starts both.

Fresh install is the tokenless HTTP line
`curl -fsSL http://<edge>:3836/cops-agent.sh | sudo bash` — the script
opens the session itself (`POST /api/v1/bootstrap/begin`, CIDR-gated +
rate-limited), switches to HTTPS, claims the job-scoped token over TLS,
and enrolls the node-generated key.  After enrollment everything is
mTLS; HTTP is never an agent transport.

Lifecycle: QUEUED DISPATCHED ACCEPTED DOWNLOADING INSTALLING RESTARTING
VERIFYING HEARTBEAT_WAITING → COMPLETED | FAILED | UNCONFIRMED |
ROLLED_BACK (legacy `SUCCESS` rows read as COMPLETED).

**Rollout policy.** Fleet/rollout dispatch targets full release
versions only — never `.devN`/prerelease builds (dev builds are for
development and fixture verification only).  There is no canary at
all — no nodes, stages, sequences, or gates: when the operator orders
a rollout, dispatch and verify by comparing outcomes after — report
failures + reasons, contrast failed vs successful nodes, never
auto-fix failed nodes. Done/failed jobs are terminal; new work goes
through new requests.

## Fleet migration

Fleet deployment tooling is RETIRED — install/migrate is manual operator
work, one node at a time:

```bash
# on the node, as root — .223-fabric nodes must use the hpcmgmt1t edge
curl --cacert /etc/cops-agent/ca.crt -fsSL https://hpcmgmt1t:3836/install.sh | bash -s -- --migrate
```

RPM-era agents report versions containing `-0.dev`; `install.sh
--migrate` preserves enrollment, removes `cops-target-agent`/`cops-privd`,
installs pip `cops-agent` + `cops-updater`, writes units, starts both.

## Debugging patterns (hard-won)

1. **Verify end-state, not liveness** — `systemctl is-active cops-agent`
   credits the OLD agent. Migration success = `cops-agent` AND
   `cops-updater` active + `rpm -q cops-target-agent` absent + version
   match. Same in R: a "healthy" heartbeat at the wrong version is NOT
   success — compare `installed_version` (normalize `1.1.0-0.devN` ≡
   `1.1.0.devN`) to the desired/resolved version.
2. **"latest" is a moving target** — resolve via
   `cops_agent_latest_published()` (memoized) against published wheels,
   never compare the literal string.
3. **Bounded queries starve** — `LIMIT`/`head()` without ORDER BY
   processes the same subset forever; order FIFO by oldest item.
4. **Check the envelope** — updater replies `{ok,data:{job}}`; reading
   `res$output$job` silently yields NULL forever.
5. **Edge serves `files/install.sh`** — not the repo-root copy;
   `cops-repo-publish` installs it atomically.
6. **Half-applied runs happen** — assert migrated end-state remotely
   and retry once (the worker does; `install.sh --migrate` is
   idempotent and safe to re-run).
7. **Transient edge overload** — 30-way `curl` bursts to `:3836` cause
   connect timeouts; retry failures at `-P 10`.
8. **Journal/identity** — update jobs mirror to `jobs.jsonl` via
   `cops_agent_update_journal` inside `cops_agent_update_job_state`
   (single choke point); headless paths need `R/job_store.R` sourced.
9. **Host-key changed** = possible re-image — report it; never auto-fix
   `known_hosts`.

## Live operation snippets

```bash
# updater health + job record (mTLS client cert)
curl -sk --cert /etc/cops/agent-ca/mgmt.crt --key /etc/cops/agent-ca/mgmt.key \
  https://NODE:3837/api/health
# node state
ssh NODE 'systemctl is-active cops-agent cops-updater; \
  rpm -q cops-target-agent 2>/dev/null; cops-agent --version'
# registry state (headless R)
Rscript --vanilla -e 'source("R/utils.R"); source("R/site.R");
  source("R/identity/identity_registry.R"); source("R/api_client.R");
  source("R/agent_store.R"); a <- cops_agent_fleet(); ...'
```
