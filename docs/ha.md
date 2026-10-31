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
   cops-ha-sync.timer` on every member.
6. Verify: `cops-ha-status` / setup wizard step 7 shows role, quorum,
   member health, last push. The VIP should sit on member[0].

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
