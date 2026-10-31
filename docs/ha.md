# COPS High Availability

Active/standby failover across an ordered list of management nodes, plus
scheduled state replication from the active member to the standbys.

## Architecture

```
                 agents / browsers
                        |
                   ha_vip  (moves)
                        |
        ┌───────────────┼───────────────┐
        ▼               ▼               ▼
   cops-mgm1       cops-mgm2       cops-mgm3
   (idx 0 =        (idx 1)         (idx 2)
    preferred)
        └──── cops-ha-sync push ────►│  sqlite .backup + config, every 60 s
```

- **Role = VIP ownership.** Whoever holds `ha_vip` is active. There is no
  second authority; a member that sees the VIP locally is active even if
  its last recorded role was standby.
- **Ordered failover.** `ha_members` is a priority list — member[0] is
  the preferred active. A member promotes only when *no higher-priority
  member is alive*; this makes the failover deterministic and gives an
  automatic fail-back path when a better member returns.
- **Self-managed election.** `bin/cops-ha-agent` runs on every member.
  Each `ha_interval_s` (3 s default) it probes the other members
  (TCP `ha_probe_port`, ICMP fallback) and an optional `ha_witness`,
  then computes a verdict.  A transition requires `ha_dead_after`
  consecutive identical verdicts **and** a `ha_hold_down_s` quiet period
  since the last transition — no flapping.
- **Quorum.** `ha_quorum: majority` (auto for ≥3 members) requires
  floor(N/2)+1 reachable parties including self, witness counts as one.
  Below quorum a member stays standby — it will *not* fight a partition
  for the VIP.
- **Fencing.** `ha_fence: true` makes a promoting member issue an IPMI
  `power off` (via `ipmipower`, FreeIPMI — the LANplus OOB plane) to
  dead higher-priority members first. Best-effort, never a promote
  blocker. Off by default; enable only when BMC creds are uniform.
- **Replication.** `cops-ha-sync.timer` (60 s) pushes a tar.gz bundle on
  the VIP owner only: sqlite captured via `.backup` (WAL-consistent),
  `/var/lib/cops-auth`, `/var/lib/cops-ops-state`, `/etc/cops-hpc`,
  `config/`. Every file is sha256'd; the tarball is sha256'd. A standby
  applies the newest verified bundle **at promotion** — the app is
  stopped, state swapped, then services start. RPO ≤ sync interval.
- **No auto give-back.** A standby that promotes stays active until it
  dies or an operator runs `cops-ha-agent --demote` on it — the higher
  member's return does not rip the VIP away mid-use.
- **Public edge follows the VIP.** The frontend (nginx on `fnd`, e.g.
  cops.case.edu) proxies to `127.0.0.1:$tunnel_port` — a reverse sshd
  forward dialed by `cops-hpc-ops-tunnel` *on the management node*.
  sshd refuses a second forward on the same remote port, so the tunnel
  is a VIP-bound resource: `cops-ha-agent` starts it on promotion,
  stops it on demotion, and reclaims it on any standby that somehow
  holds it. Failover flap ≈ tunnel re-dial time (`RestartSec` 10 s +
  connect). The frontend itself is unchanged — it always proxies to
  its own loopback; whichever member owns the VIP is who answers.

## Frontend edge mechanics

- **Standby marker.** The agent keeps `/var/lib/cops-ha/edge-standby`
  present on every standby and absent on the active. The file path is
  a fixed contract with `cops-hpc-ops-tunnel.service`'s
  `ConditionPathExists=!/var/lib/cops-ha/edge-standby` — it does **not**
  follow a custom `ha_sync_dir`. The unit is also ordered `After=
  cops-ha-agent.service`, so a standby boot skips the tunnel instead
  of stealing the remote forward from the active member. On non-HA
  deployments the marker never exists and the tunnel runs normally.
- **Self-healing.** Every cycle the standby branch also stops a running
  `cops-hpc-ops-tunnel` — an operator who force-starts it on a standby
  loses it again within one `ha_interval_s`.
- **State visibility.** The agent state JSON reports
  `edge:{serves,tunnel}`; `cops-ha-status` and the setup wizard show
  "Public edge — served here / by the active member / VIP held, tunnel
  down". `tunnel` is the live `systemctl is-active` fact, not a claim.
- **Decommissioning HA.** Removing a member from HA means removing
  `/var/lib/cops-ha` entirely — a stale `edge-standby` marker would
  otherwise keep that host's tunnel skipped forever.
- **Frontend install.** The nginx vhost is `deploy/nginx/cops-ssl.conf`
  (install on `fnd`); it needs `proxy-secret.inc` + the site TLS cert.
  sshd on `fnd` must accept the management node's `COPS_TUNNEL_KEY`
  for `root` — the forward binds loopback only, no `GatewayPorts`.
- **Agent edge (public :3836).** `deploy/nginx/cops-agent-edge.conf` is a
  *stream* (TCP) vhost on `fnd`: it binds the public IP only
  (`129.22.101.136:3836`) and passes through to the tunnel forward
  `127.0.0.1:8389` → active member `127.0.0.1:3836`. L4 passthrough keeps
  TLS+mTLS end-to-end; every member's edge cert SANs must include
  `cops.case.edu` (driven by `mgmt_edge` in site.yml). Requires nginx
  `ngx_stream_module` (`libnginx-mod-stream` on Ubuntu) and a top-level
  `stream { include /etc/nginx/stream.d/*.conf; }` block.
- **Member → frontend reachability.** The tunnel ssh must route from each
  member to `fnd`.  Production keeps this **self-contained in-cluster** —
  no runtime dependency on any external router or provisioning host:
  - *Ops-fabric leg.* Each member bonds its high-bandwidth NICs into
    `bond0` (NetworkManager, `mode=active-backup`, `miimon=100`) with a
    static address on the frontend's L2 (`192.168.208.0/20` fabric —
    fnd `192.168.216.44`): mgm1 `192.168.216.240` (one 25G member),
    mgm3 `192.168.216.242` (four 25G members).  The tunnel then dials
    `fnd` directly on-fabric — hpcmgmt1 is out of the data path entirely.
  - *In-cluster jump.* A member with no ops-fabric cabling (mgm2 — its
    25G ports sit on the compute fabric, a different L2) sets
    `COPS_FND_JUMP=root@<member-on-fabric>` in `cops.env`; ssh
    `ProxyJump` hops through a surviving member — exactly the quorum
    case in which mgm2 can legally be active (mgm1 dead ⇒ mgm3 alive).
  - *Routed alternative.* A real gateway (`ip_forward` + a static
    return route on `fnd`) also works, but makes that router part of
    the edge path — the in-cluster model is preferred for isolation.

## Configuration (config/site.yml)

```yaml
ha_enabled: false          # arm only AFTER cops-ha-bootstrap on every member
ha_members:                # ordered: index 0 = preferred active
  - cops-mgm1
  - cops-mgm2
  - cops-mgm3
ha_vip: 192.168.196.142    # free address on the members' shared subnet
ha_vip_cidr: 24
ha_vip_iface: ""           # empty = derived from route lookup
ha_quorum: majority        # or "none" (2-node setups may prefer none+witness)
ha_witness: ""             # optional tiebreak IP (pingable, e.g. core GW)
ha_fence: false            # IPMI power-off of dead members at promote
ha_probe_port: 3838        # peer liveness probe (Shiny port), ICMP fallback
ha_interval_s: 3           # probe cadence
ha_dead_after: 3           # consecutive identical verdicts required
ha_hold_down_s: 30         # min seconds between role transitions
ha_sync_dir: /var/lib/cops-ha
ha_state_file: /var/lib/cops-ops-state/ha.json
ha_sync_key: /root/.ssh/cops-ha-sync
```

`ha_peer` / `mgmt2` remains a valid 2-node shorthand (member = self+peer).

## Bring-up

1. Provision/install COPS on every member (same release).
2. On the future-primary run `bin/cops-ha-bootstrap` — it generates the
   `ha_sync_key` ed25519 pair, installs it locally, and installs the
   pubkey into `/root/.ssh/authorized_keys` on every other member
   (initial ssh is interactive — you will be asked for each member's
   root password once).
3. `bin/cops-ha-sync --push-force` once on the future-primary to seed
   the standbys' `incoming/` (only the VIP owner pushes normally;
   `--push-force` is the bootstrap escape).
4. Set `ha_enabled: true` in `config/site.yml` on **every** member.
5. `systemctl daemon-reload && systemctl enable --now cops-ha-agent
   cops-ha-sync.timer` on every member. Also enable
   `cops-hpc-ops-tunnel` on every member — its condition gate makes it
   a no-op on standbys, so enabling it cluster-wide is correct and
   keeps the edge ready for failover.
6. Verify: `cops-ha-status` / setup wizard step 7 shows role, quorum,
   member health, last push, and the public edge holder. The VIP
   (and `edge.tunnel`) should sit on member[0].

## Operator actions

| Intent | Command |
|---|---|
| One-shot evaluate (no daemon) | `cops-ha-agent --once` |
| Manual failback (release VIP) | `cops-ha-agent --demote` |
| Force a seed push | `cops-ha-sync --push-force` |
| Inspect replication queue | `cops-ha-sync --status` |
| Leave the election temporarily | `systemctl stop cops-ha-agent` |
| Check recorded state | `/var/lib/cops-ops-state/ha.json` |

## Failure semantics

- **Active dies:** standbys detect after `dead_after`×`interval_s`
  (~9 s), hold-down 30 s, then the best surviving member fences it
  (if enabled), applies newest snapshot, takes VIP, restarts COPS.
  Detection-to-service ≈ 40–60 s plus apply time.
- **Standby dies:** nothing happens — sync pushes to it fail and are
  logged (`last_push_ok=false`, `members_health.<m>.alive=false`).
- **Partition:** the side retaining quorum (incl. witness vote) can
  promote; the minority side stays standby. With `ha_fence` the
  majority side powers the minority off first.
- **Split authority impossible:** only VIP ownership counts. Two
  members holding the VIP simultaneously means an address conflict —
  arping announcements surface it immediately; never assign the VIP
  statically anywhere.
- **State divergence:** apply happens only at promotion, and only from
  bundles that pass tarball + per-manifest sha256. A corrupt push is
  rejected and logged, never applied.

## Honest limits

- RPO is the sync interval (default 60 s): writes on the old active in
  its last minute are lost on failover.
- Apply-on-promote stops the COPS services for seconds — failover is
  not seamless, it is fast.
- The VIP lives on the members' shared L2 subnet (gratuitous ARP).
  Routed failover needs a different design (BGP/anycast — not built).
- sqlite `.backup` snapshots are consistent but the apply is atomic-
  per-host: members may briefly differ between push and apply.
- `ha_members` names must resolve on every member (`/etc/hosts` or
  DNS) — the agent does not maintain name→IP for you.
- TLS: members talk to each other via ssh only; there is no intra-
  cluster API plane to secure beyond the sync key.
