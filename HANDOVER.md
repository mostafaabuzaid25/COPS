# COPS — AI / Maintainer Handover

> **Read this first.** This handover summarizes the current `main`-branch architecture. Also read `AGENTS.md`, the current source, tests, and [`docs/data-acquisition.md`](docs/data-acquisition.md) before modifying collection or action paths.

**Last reconciled:** 2026-09-14

## Project state

COPS — Cluster Operations Platform & Services — is beta/development software for HPC/GPU operations. Passing offline tests is not a production-readiness claim.

**Current verification policy (supersedes all older instructions):**
all development AND verification run on `main` in the primary checkout
— no extra branches, git worktrees, or parallel source copies.  There
is no canary at all — no canary nodes, stages, sequences, or completion
gates — and no required live-node check: software verification is
complete on automated evidence against `main` (parse, unit,
API/integration, browser fixture, software-wide regression, sanity)
using temporary isolated fixture paths (config, DB, racks.csv, cache,
audit, registry) and mock/injected agents.  Production data is never a
test target and no fixture guard may be bypassed.  Live operations
happen only when the operator separately requests them — they are
external-system changes needing explicit approval, not verification
gates.  Historical entries below that mention worktrees, canaries, or
required live checks record past policy only.

**Multi-agent coordination is mandatory.** Concurrent agents share
this checkout: inspect `git status`/`git diff` and available agent
handoffs/status at session start, after compaction, and before
touching shared files or running shared-runtime verification; declare
file/contract/test ownership and keep it disjoint; re-read files
immediately before patching; never revert, overwrite, stage, or claim
another agent's changes or restart their servers; rerun evidence when
the source has moved; and report completed files, contract changes,
verification/log paths, and outstanding work on handoff.  Absent
status is not proof of inactivity — contested files stay untouched
and the conflict is reported.  Full policy: `RULE.md` → Multi-agent
coordination.

**Confirmed environment (2026-10-30):**

- `cops-mgm1` — preferred management server (R730, two Tesla P100 16 GB
  GPUs).  `/etc/hosts`: `192.168.196.43` / `drac-cops-mgm1` .180.43 /
  `cops-mgm1t` .212.43.  **This is the gpu034 chassis repurposed** —
  the gpu034/gput034 hostnames were replaced in `/etc/hosts`.  The
  designated pre-release test nodes are now **`lab1`–`lab8`** (an
  eight-node test lab; `lab9` is provisioned but not a tester);
  gpu034's tester designation is superseded, but
  the physical box is real infrastructure — never assume it is
  disposable or safe to reimage, and never modify its OS, drivers,
  Slurm state, storage, or services without separate explicit approval.
- `cops-mgm2` — secondary management server (R730, two P100 GPUs).
  `192.168.196.47` / `drac-cops-mgm2` .180.47 / `cops-mgm2t` .212.47 —
  the gpu038 chassis repurposed.
- `cops-mgm3` — third management host.  `192.168.196.140` /
  `drac-cops-mgm3` .180.140 / `cops-mgm3t` .212.140.
- `labstore` — storage host (repurposed comp240).  `192.168.207.141` /
  `drac-labstore` .177.141.  (`comp240t`/`compt240` still occupies
  .209.141; `rdsbes1901` keeps .223.141.)
- `cops-ai` — PowerEdge R730, 384 GB RAM, two Tesla P100 16 GB GPUs;
  dedicated AI inference and independent quorum witness.
- `lab1`–`lab8` — designated pre-release test nodes (eight-node lab,
  designated 2026-10-30; `lab9` is provisioned but **not** a tester).
  Operator-confirmed mapping: `labN` = compt(253+N) chassis, mgmt
  192.168.193.(154+N), HBW/test-net 192.168.209.(154+N) (`labNt`);
  e.g. `lab1`/`lab1t` → compt254 (193.155/209.155).  `/etc/hosts`
  carries `labN`/`labNt` aliases for all nine (lab1–9 →
  compt254–262); OS hostname still reports compt254+, confirmed by
  operator ssh (`ssh lab1` → compt254, 2026-10-30).
- Former tester designations — `gpu034`/`gput034` (now `cops-mgm1`)
  and the comp nodes (`comp340`/`compt340`, `compt344`, `compt349`) —
  are retired as test targets.
- Public app: `https://cops.case.edu/`.

**v1.0 workstream status (2026-10-30):**

- **Inventory data-owner service — DEPLOYED (lab CT 110) / PARTIAL
  (Core wiring).**  The first real service of the six-CT cops-os plan
  is running: CT 110 (`10.77.20.110`) hosts `cops-database-domain.service`
  (R `httpuv` on `127.0.0.1:8091`) behind `cops-database-tls.service`
  (`cops-os/database/tls_proxy.py` terminating TLS on the fabric
  address, bounded handshake, owner-only cert/key, loopback-only
  upstream).  Typed ops `inventory.row.read/save/remove` +
  `inventory.live.dirty/sync/maintenance` — service-token auth
  (`X-COPS-Service`) plus two caller tiers: `X-COPS-Session` re-authorizes
  the operator's session server-side; `X-COPS-Daemon: <name>:<token>`
  authenticates non-session callers against `data_service_daemon_file`
  (name→{token, capabilities} map — the owner fixes actor + capability
  set per daemon).  Strict arg allowlists; canonical
  `cops_inventory_mutate_asset()` transactions preserved; conflict
  reasons pass through so the UI `CONFLICT:` UX works remotely.  Core
  seam in `R/data_service_client.R`: `cops_inventory_*_routed` +
  `cops_data_daemon_request` dispatch on `data_service_url`; wired
  callsites — all five session-scoped inventory callsites in
  `R/app_server.R`, live-reconcile triggers (both export handlers +
  bulk-edit open), `agent_store.R` dirty marks, and the collector's
  `cops_inventory_maintenance()` pass in `R/collect.R`
  (`bin/cops-collect` now sources the client).  Remote failure = honest
  `ok=FALSE`, never a local write.  **Boundary:** Python `bin/cops-api`
  heartbeat hot path (direct sqlite3 registry writes), retirement
  workflow (`cops_asset_lifecycle_set` + alias resolution), CLIs and
  all remaining registry readers still open the store directly —
  `data_service_url` must stay empty in production until every writer
  is migrated.  Live-lab evidence: session + daemon tiers over TLS —
  row read/save/remove round-trips, live dirty stamp creation +
  consumption, maintenance pass, capability-scoped denial (collector
  refused `inventory.row.remove`), wrong-CA/no-token/plaintext/
  forged-daemon denial.  Fixture evidence:
  `cops-os/tests/test_tls_proxy.py`, `test_domain_process.py`
  (loopback + TLS classes, routed dispatch, daemon tier),
  `test-data-domain.R`.  Image parity: `build-rootfs.sh` adds python3,
  `build_inventory_poc.py` ships the proxy + TLS unit.  Remaining
  services (120 telemetry, 130 workers, 150 gateway, 160 AI) are still
  empty provisioning — not built.
- **Consolidation decision (2026-11-22).**  Production stays all-in-one
  on CT 100: CT-level availability is already provided by the shared
  NFS rootfs (labstore) plus HA migration — splitting into per-service
  CTs buys isolation but adds partial-failure modes and cross-CT
  PKI/identity sync that this deployment does not need.  `data_service_url`
  stays empty; CT 110's deployed domain service remains available but is
  off the write path.  CT 110 is re-aimed as the **off-CT DR replica**
  target: `bin/cops-backup-mirror` ships only `rollback_ready=true`
  verified backups (tar-over-ssh into copsdata-owned
  `/var/lib/cops-data/backups`, `.mirror-complete` sentinel, `latest`
  symlink, keep=7) behind
  `deploy/systemd/cops-hpc-ops-backup.{service,timer}` (daily ~02:30,
  Nice/idle-IO).  Live enable (dr ssh key + units on CT 100) pending.
  Empty provisioning cleaned: CTs 120/130/150 destroyed (--purge,
  unreferenced disks), stale HA `ct:140` entry removed, orphan
  `labstore:140` disk freed, host `/etc/hosts` names cleaned (CT 100's
  ro bind shows the clean file at next start).  `cops-os/containers/
  plan.py` trimmed to core/database/ai(160).  **CT 160 stays** — it is
  not empty: `cops-ollama.service` (Mr. Kelvin) runs on
  `192.168.212.160:11434` via labfab.
- **SDN lab-fabric overlay — DEPLOYED (interim, mgm1-stitched).**
  cops-mgm2's `.208/20` uplink (`enp129s0f0np0`) is patched to the
  wrong physical segment (`192.5.110.0/24` — live HSRP/PVST proof);
  while the stack sits on mgm2 every CT's fabric path dies (this is
  what made the slurm freshness chip red — honest `failed`, not a UI
  bug).  Built cluster SDN `zlab` (vxlan zone, tag 100, mtu 1450,
  underlay `.196` peers `.43/.47/.141`) + vnet `labfab` carrying the
  real `192.168.208.0/20` broadcast domain.  Physical attach lives at
  cops-mgm1: `enp131s0f0` is enslaved to `labfab` (NOT `vmbr212`);
  `.212.43`/`.212.47` stay on `vmbr212` while the `.208/20` route +
  SNAT (`--to-source` the `.212.x` identity — the exporter allowlist
  expects it) are pinned onto `labfab` via `interfaces.d/cops-highband`
  post-ups on both hosts.  mgm1's default route rides the overlay
  (`via 192.168.223.217 dev labfab metric 10`).  CT 160's `net1`
  (`.212.160/20`) is now `bridge=labfab` — real fabric L2 on any host.
  Side effect: mgm2 corosync link0 healed through the overlay.
  **Invariants:** exactly ONE fabric-patched port may be enslaved to
  `labfab` at a time (a second attach is an L2 loop); mgm3 keeps its
  own native `.212` uplink and does NOT stitch.  Repatch playbook for
  mgm2's uplink is written into both `cops-highband` files.
  **Remaining:** `markov`'s slurm exporter still fails — a separate
  PKI-generation defect: `markov01:3835` presents a chain under an old
  3072-bit `COPS Agent CA` while the collector verifies against the
  current 4096-bit CA and offers a `COPS Management CA` client cert —
  both directions reject (`curl (56)` RST / wrong-signature-length).
  markov has no last-known-good `slurm.json`; it appears to have never
  collected under the current CA.  Fix = re-run
  `packaging/agent-repo/install.sh` on `markov01` (establishes current
  CA trust) — needs operator approval (live headnode change).
- **Inventory mutation fast path — IMPLEMENTED + TESTED.**
  `cops_inventory_mutate_asset()` in `R/inventory_live_sync.R` is the
  targeted single-asset entry of the canonical write service: same
  lock, transaction helpers, placement/lifecycle/history semantics and
  durable CSV outbox as `cops_inventory_mutate()`, without the
  whole-frame hydrate/rebind/validate/rebuild.  Resolution:
  `asset_id` direct, hostname via SQL-prefiltered candidates, or
  normalized-BMC claimant scan (identical verdicts to the full bind).
  Expected-value (`expected`/`expected_fields`), live-bound
  (`live_bound`/`live_keys`/`live_hosts`), `must_create`,
  `missing_conflict`, `inherit_blank`, `strict_bmc` and `remove`
  contracts preserve the row-save/edit-RU/commission/delete caller
  semantics; targeted `inventory_rows` upsert falls back to a full
  refresh on normalized-BMC collision.  Rack-capacity check enforces
  registered `racks.height` when known.  Callers rewired:
  `inventory_edit_ru`, `inv_save_confirm`, commission, row delete in
  `R/app_server.R`.  Stage timings on both paths (`timings_ms`).
  Measured (synthetic fixtures, `tests/test-inventory-mutation-perf.R`):
  500 assets — 60.5 s → 94 ms median (643x); 2,000 — ~300 s → 279 ms
  median / 286 ms p95 (1075x, inside the 300 ms/1 s budget); 10,000 —
  1.27 s median.  Contracts: `tests/test-inventory-fastpath.R`
  (25 cases).  Existing suites green: test-inventory-edit,
  test-inventory-live-truth, test-inventory-sync, test-retired-assets,
  test-asset-lifecycle, test-agent-identity.
- **AI provider — IMPLEMENTED / TESTED (fixtures + live node).**
  `R/ai_provider.R` owns the provider contract: disabled / local
  llama.cpp / remote OpenAI-compatible / external modes; config from
  `site.yml` `ai:` block + `COPS_AI_*` env (atomic 0600 save via
  `cops_ai_save_config`); `ai:use` / `ai:admin` capabilities;
  hard egress gate (external requires `egress_allowed` + host
  allowlist); no silent fallback (explicit per-provider `fallback`
  entries only); Bearer key read from `api_key_env` env var and
  passed via curl header file; bounded concurrency + queue refusals;
  rolling latency/error stats; `nvidia-smi` GPU inventory.
  `R/ai_ui.R` adds Config → AI Provider (status/settings/smoke test,
  admin section `ai-provider`).  `R/ai_chat_ui.R` adds the app-wide
  floating assistant (FAB + chat panel, per-session bounded history,
  refusals as honest bubbles; hidden when provider disabled or the
  session lacks `ai:use`).  `config/site.yml` `ai:` block points the
  local install at `http://192.168.196.43:11434` (remote, egress
  off, `request_overrides: {think: false}` for qwen3).
  **Fleet grounding (2026-10-30):** `cops_ai_context(prompt, data)`
  builds a bounded (~4 KB) LIVE FLEET CONTEXT block from the
  collected snapshot — fleet counts (power/ssh/slurm/jobs) plus a
  per-node digest for each hostname the prompt names (exact-match
  only).  `cops_ai_assistant_server` injects it as a second system
  message via `context_data = view_data` — capability-filtered, so
  the model only ever sees what the session may see.  Verified live:
  "status of rdsxxl101501" → "UNKNOWN" (the node's real slurm
  state); "power draw" → fleet aggregate + top consumers.
  Context parses DCMI raw blobs into watts/PSU/temp digests —
  only 15/387 nodes report instantaneous watts in the current
  snapshot (collection coverage, not a code gap).
  **Async UI (2026-10-30):** chat sends go through
  `cops_ai_chat_begin()`/`cops_ai_chat_poll()` — inference is a
  background curl, so the session no longer freezes; the panel
  renders once, only the message area updates, Enter sends.
  `tests/test-ai-provider.R`: 30 checks green; live async smoke
  PONG in 2.5 s.
  **Full-session knowledge base:** `cops_ai_context` adds a compact
  one-line ROSTER for every collected row (compute + PDU/switch/
  infra — all 387, ~24 KB) so fleet-wide questions resolve against
  the whole snapshot; `request_overrides.options.num_ctx: 16384`
  widens the ollama window to fit it.  Live verified: full-context
  query answered "282 nodes on" (matching the fresh collection
  count) + top DCMI consumer, cross-citing roster and aggregates —
  28.1 s on the P100.  Trade-off: bigger prompt = slower replies;
  async send keeps the session responsive.
  **Live evidence 2026-10-30:** ollama 0.40.13
  user-space on cops-mgm1 (CUDA v12, both P100-12GB, qwen3:4b);
  `cops_ai_chat(provider=remote, base_url=http://192.168.196.43:11434)`
  returned real inference — status `ready`, models `qwen3:4b`,
  fast `PONG` 12.0s, deep answer 6.3s, GPU0 7.5 GiB.  Caught+fixed
  a real bug: `-w '\n%{http_code}'` newline broke the sh command —
  body now goes through `-o` file, stdout carries only the code.
  Test install left at `/tmp/cops-ai` (6.1 GB) and **serve is running**
  (0.0.0.0:11434, user-space, no systemd) so the assistant is usable —
  stop: `pkill -f 'bin/ollama serve'`, relaunch:
  `OLLAMA_HOST=0.0.0.0:11434 OLLAMA_MODELS=/tmp/cops-ai/models
  LD_LIBRARY_PATH=/tmp/cops-ai/lib/ollama /tmp/cops-ai/bin/ollama serve`.
  Serving endpoint (outbound OpenAI-compat API for third parties)
  NOT IMPLEMENTED.  cops-ai dedicated box not yet provisioned.
- **ISO appliance build — IMPLEMENTED (staging) / NOT VERIFIED
  (full build).**  `bin/cops-iso-build` rsyncs the live worktree into
  `cops-payload.tar.gz` — every dev change is reflected in the next
  build; `--clean` pins committed HEAD.  Excludes `.git`, environment/
  secret files (`config/site.yml`, `node_hosts.json`, `secrets.yml`,
  `.env`).  Emits `COPS-Appliance-<VERSION>-x86_64.iso`, `SHA256SUMS`
  and a manifest (commit, dirty flag, payload sha/file count, base-ISO
  sha).  `packaging/iso/` carries `ks.cfg` (interactive disk
  selection, locked root, no baked creds), `post-install.sh` (untars
  payload to `/opt/COPS`, registers first-boot unit, writes
  `SETUP_REQUIRED`, per-install random `cops-setup` password printed
  to console) and `cops-first-boot.{service,sh}` (first-install
  materialization + setup-mode app only — no collectors/notification
  workers/public app before wizard completion).  Verified:
  `tests/test-iso-stage.sh` (25 checks — dev-file reflection, payload
  contents, no-secrets, manifest integrity, ks wiring).  A full build
  needs an EL9 DVD base ISO + `xorrisofs` on the build host — not yet
  run.

## Current architecture

The runtime is **HTTP exporter first**.

```text
Browser
  |
  v
<COPS_FND>                 browser access only
  |
  v
<COPS_MGMT>                Shiny + orchestration + merge/cache + agent API client
  |
  +-- HTTPS --> node agent ---------> local Linux commands / /proc / /sys
  +-- HTTPS --> Slurm agent --------> local Slurm CLI
  +-- HTTPS --> node agent hw API --> OS-native telemetry only
  +-- FreeIPMI OOB --> BMC sensors/FRU/chassis/identity/power (read sweep)
  |                +--> operator-triggered control plane (power/SEL/SOL)
  +-- SNMP  --> infra assets (pdu/switch/ups/env) -> normalized snapshots
```

(BMC telemetry comes ONLY from the management-side OOB FreeIPMI
read-only sweep (`R/services/oob_collect_service.R`) — no Redfish or
agent-side IPMI telemetry. One-shot local account bootstrap is separate
and is limited to account provisioning. Telemetry and operator-triggered
power/SEL/SOL controls remain management-side OOB operations. The OOB plane
carries the explicit control path inside
`CopsOobProvider`/`CopsSelService` (power/SEL-read/SEL-clear/SOL).
OPEN BMC (`bmc_web`) and VNC CONSOLE (`vnc`) are distinct
console session types sharing the COPS noVNC popup: bmc_web embeds the
BMC's own web UI via Xvfb+Chromium+x11vnc+websockify; vnc runs a native
VNC client (`vncviewer`) on the management host against the BMC's real
VNC endpoint — `cops_oob_vnc_lookup()` resolves the bound credential
profile's explicit `vnc{enabled,port,password}` block (never
vendor-inferred), the password travels through a per-session 0600 file
to `vncviewer -passwd`, and the framebuffer rides the same
Xvfb+x11vnc+websockify pipeline to noVNC (presentation only — the secret
never reaches the browser).  Missing prerequisites report explicit
reasons (`vnc_not_configured`/`vnc_disabled`/`vnc_port_missing`/
`vnc_password_missing`/`vnc_client_missing`), never aliased to bmc_web.
The retired `BmcKvmProvider` model is replaced by deprecated shims that
resolve to VNC only when configured.  Operator paste
(`Shift+Insert`/`PASTE TEXT`) injects keystrokes via `xdotool` into the
session's own Xvfb display — not the VNC clipboard protocol — and the
payload is ephemeral (never logged/stored/echoed).
SNMP is a separate infrastructure collector — never in the node agent.)

### The central rule

API-first does **not** mean COPS stopped using Linux/Slurm commands. It means those commands execute locally on the node/head that owns the data and COPS requests results over HTTP.

Do not reintroduce normal monitoring as `ssh <node> <command>` or `ssh <head> scontrol ...`.

## Normal collection paths

### CPU/GPU/login/utility nodes

`cops_collect_nodes()` → `bin/cops-collect-http` → native `cops-exporter`.

Exporter target aliases are tried over HTTP in priority order from available inventory fields (agent-registry names, `ssh_host`, legacy name, hostname). The historical `ssh_target` field/query name is compatibility naming only.

Exporter misses become explicit missing/failed current evidence. There is no silent SSH fallback.

### Retired legacy controls

Management-side SSH/IPMI collection is fully removed — the workers
(`bin/cops-collect-one-node`, `bin/cops-collect-parallel`, `COPS_SSH_PROBE`)
are deleted, `COPS_USE_HTTP_COLLECTOR` is gone, and `cops-collect
--ipmi/--ssh` exit with a retirement error.  `bin/cops-refresh` schedules
the Slurm fast cycle plus the agent API node sweep (`--nodes`); there is no
"full IPMI/SSH cycle".  Node freshness derives from the agent-stamped
`collected_at` on each record plus `state/agent.json` sweep bookkeeping —
unreachable agents publish explicit failed/offline records with preserved
last-known facts, never a hidden transport.

The agent transport itself is fail-closed verified HTTPS: `bin/cops-collect-http`
and `bin/cops-refresh-node` require the Agent CA and the `cops-mgmt` client
identity up front (`agent_ca_unavailable` / `management_identity_unavailable`),
gate per-node route state (`enrolled` only may be contacted; `pending` →
`enrollment_pending`, unknown → `identity_unresolved`), classify wire
failures (`tls_verification_failed`, `certificate_name_mismatch`,
`connection_timeout`, `agent_unreachable`), and never emit `http://` or an
`ssh_target` parameter.  Canonical env names are `COPS_AGENT_PORT/TIMEOUT/
CONNECT_TIMEOUT` (`COPS_EXPORTER_*` deprecated fallback).

Do not enable these by default.

### Slurm

`<COPS_MGMT>` fetches `GET /slurm` or structured `/api/v1/slurm/...` endpoints from the configured head/exporter host.

The exporter locally executes:

```bash
sinfo -N -l -r
scontrol show nodes
squeue ...
scontrol show hostnames ...
sacct ...
scontrol show partition
```

Drain/resume is token-gated HTTP POST. Current resume implementation is:

```bash
scontrol update NodeName=<node> State=UNDRAIN
```

### Hardware (out-of-band)

Hardware evidence is split: OS-native facts are produced on each node by
its Target Agent, while all BMC telemetry/control data is produced by the
management-side FreeIPMI OOB collector. The agent has no BMC telemetry path.

- `GET /api/v1/hardware/<capability>` serves health/inventory/sensors/
  thermal/power/firmware/fru/management from `OsNativeProvider`
  (`/proc`, `/sys`, DMI, hwmon) only — the agent carries no IPMI telemetry
  path;
  BMC data comes from the management-side FreeIPMI OOB collector.
- `POST /api/v1/hardware/power` is retired — the agent reports
  unsupported; power is an OOB control-plane op (`cops_oob_exec` →
  `ipmipower` over remote IPMI 2.0 LAN to the bound BMC).
- RETIRED and removed: Redfish, network IPMI telemetry (`ipmitool -H`
  collection), `bin/cops-bmc-redfish`, `bin/cops-sel-oob`, management-side
  BMC sweeps, the Redfish sweep UI.
- An explicit OOB **control plane** exists — see below.
- A powered-off host has no reachable agent → telemetry is
  `agent_offline`/`oob_not_configured`.  OOB power/SEL/SOL controls may
  still be offered when BMC endpoint + credential + permission exist.
- Unservable capabilities return explicit availability states
  (`tool_missing`, `device_missing`, `permission_denied`,
  `not_supported`, `hardware_unavailable`, ...) — never fabricated
  network errors, never retried through another transport.

## OOB control plane (FreeIPMI — explicit operator actions only)

`R/services/oob_service.R` (`CopsOobProvider`) is the single FreeIPMI
boundary: `cops_oob_exec()` runs only the fixed `COPS_OOB_LANPLUS_OPS`
allowlist (power status/on/off/reset/cycle, sel list/elist/info/clear,
sol info/activate/deactivate).  It is never a telemetry source, never an
agent-offline fallback, never scheduled — no user action → no OOB
call.

- **BMC identity**: verified asset `bmc_ip` → inventory `bmc_ip` →
  exact-key `bmc_map` binding on canonical names/aliases.  No hostname
  transforms.  IPv4-validated.
- **BMC-IP live inventory synchronization** (schema v16): the agent
  reports its agent-detected BMC address
  (`agent_bmc_ip`/`bmc_ip_source`/`bmc_ip_detected_at`);
  `cops_inventory_live_sync()` (R/inventory_live_sync.R) binds live
  agents to registry assets on the normalized BMC IP — the sole
  live-binding key (never hostname/alias).  Placement truth is
  `rack_placements`; `inventory_rows` is a transactionally rebuilt
  projection; `racks.csv` is a derived **4-column** export
  (`hostname,KH,RU,H`, commissioned placements only) drained through
  the durable `csv_sync_events` outbox — every committed placement
  mutation queues an event in the same transaction, so a failed export
  can never leave the file permanently stale (retry:
  `bin/cops-inventory-reconcile --sync` / maintenance /
  `GET /api/v1/inventory/csv-sync`).  The operator's canonical BMC is
  `assets.bmc_ip_assigned` (`POST /api/v1/assets/<id>/bmc`,
  `asset:bmc:manage`, audited + collision-checked + preserved across
  heartbeats); the effective read model is
  `COALESCE(assigned, agent, legacy bmc_ip)`.  Sync preserves
  operator-owned rack/RU/height, BMC assignment and credentials,
  leaves offline rows untouched, and never appends CSV rows — an
  unplaced agent is simply an asset without a `rack_placements` row,
  surfaced under **Not placed** and commissioned through the modal's
  bounded row search.  Batch profile assignment uses desired-state
  `profile_jobs` (`PROFILE_*`) completed by heartbeat-reported
  effective state, gated by `agent:profile:manage`.
- **Credentials**: root-only `site$bmc_creds_file`
  (`COPS_BMC_CREDS_FILE`/`COPS_BMC_CREDS`, default
  `/etc/cops-hpc/bmc_creds.json`) with `node_credentials` name→profile
  + `profiles[{id,username,password,vnc{enabled,port,password}}]`.  The
  BMC password reaches FreeIPMI via a per-execution 0600 `freeipmi.conf`
  (0700 dir, deleted after exec) only; the
  independent VNC password reaches `vncviewer` via a per-session 0600
  file only — neither ever hits argv/Jobs/audit/API/browser.  List
  responses expose `password_configured`/`vnc.password_configured`
  booleans, never the secrets.  Missing pieces fail closed
  (`credential_missing`, `bmc_address_missing`, `vnc_*`).
- **Permissions**: `oob.view`, `oob.power.*`, `oob.sel.read/clear`,
  `oob.sol.open`, `bmc.web.open`, `bmc.vnc.open` (see
  `R/auth/permissions.R`; `bmc.kvm.open` is a deprecated grant alias,
  and legacy `oob.idrac.open`/`oob.kvm.open` remain accepted as
  aliases).
- **Power**: interlock `oob = TRUE` substitutes only agent-liveness;
  drain/zero-jobs/fresh evidence still required.  Mutations are
  journaled BEFORE dispatch (journal failure aborts) and audited.
- **SEL**: FreeIPMI `ipmi-sel`/`ipmi-sel --clear` run only inside
  `CopsSelService` as the audited fallback lane (agent read/clear
  primary); the provider still self-checks `oob.sel.*`, archives first,
  journals, audits.
- **SOL**: `sol activate` in the existing tmux/noVNC machinery;
  `sol_already_active` is detected from early pane output with an
  authorized deactivate control.
- **BMC consoles**: `OPEN BMC` (`bmc_web`) and `VNC CONSOLE` (`vnc`) are
  distinct console types sharing the COPS noVNC popup.  `bmc_web` runs
  Xvfb + Chromium → `https://<bmc>/` + x11vnc + websockify — the BMC's
  own web UI embedded in COPS.  `vnc` runs a native `vncviewer` on the
  management host → `<verified-bmc>:<vnc-port>` on a dedicated Xvfb
  display → x11vnc + websockify — the BMC's real VNC service, with the
  password delivered through a per-session 0600 file removed at session
  end.  VNC requires an explicit `vnc{enabled,port,password}` block on
  the bound credential profile (never vendor-inferred); unconfigured
  assets report the exact reason and never degrade to `bmc_web`.
  Deprecated `kvm`/`cops_console_start_bmc_kvm()`/`cops_bmc_kvm_*` shims
  resolve to VNC only.  `Shift+Insert`/`PASTE TEXT` paste is `xdotool`
  keystroke injection into the session display (`console.paste` route,
  owner-validated, byte-counted audit, ephemeral payload).
  Sessions key on `node + console_type` and
  popup titles carry the type label.  No BMC credentials in
  URLs, no unmanaged browser tabs.
- **Dispatch**: `bin/cops-api` COMMANDS `oob-power-*`/`oob-sel*` →
  `bin/cops-collect` → provider (actor re-checked).  `sel`/`sel-clear`
  route through `CopsSelService` (OOB-only — no agent lane exists);
  `oob-sel`/`oob-sel-clear` remain explicit API-gated diagnostics, not UI
  surfaces.  Shiny runs OOB work as detached background jobs
  (`cops_oob_*_async_start`) — the event loop never blocks on a BMC.
- Site gate: `oob_lanplus` / `COPS_OOB_LANPLUS` (default enabled).

## Node exporter command model

The exporter locally handles system/CPU/memory/storage/network/GPU/services/process/inventory telemetry.

Examples:

- `/proc/stat`, `/proc/loadavg`, `/proc/meminfo`, `/proc/uptime`
- `/sys/class/net`, `/sys/class/dmi/id/*`
- `hostname`, `nproc`, `df`
- `systemctl`
- sanitized `ps` without argv/env
- optional `ip`, `bridge`, `nmcli`, `lldpcli`, `ethtool`
- `lscpu`, `dmidecode`, `lspci`, `lsblk`, `sensors`
- `nvidia-smi` on GPU nodes

Shiny should consume normalized data, not duplicate those parsers.

## Compatibility schema warning

The normalized model still contains SSH-era names:

```text
ssh
ssh_status
collection/ssh/
state/ssh.json
```

Under the default HTTP collector, those names can represent OS telemetry obtained over HTTP. Do not infer transport from the source name.

A future rename to `node`/`exporter` requires a versioned schema migration and regression coverage.

## SEL

- one source-agnostic service: `CopsSelService`
  (`R/services/sel_service.R`) — `read`/`clear`/`source_status`; the UI
  never picks a transport.  Exactly ONE transport exists: the FreeIPMI
  OOB control plane (`ipmi-sel` over remote RMCP+ to the verified BMC
  endpoint + bound credential + `oob.sel.*` permission).  The agent's
  `/api/v1/sel` answers an honest `unsupported` — in-band IPMI is
  purged; there is no agent lane and no fallback.
- read: consult the published snapshot first when caching is on, then
  ONE explicit OOB read.  A successful read with ZERO events is a valid
  result ("SEL EMPTY"); records carry `source_type`/`transport`/
  `source_label` provenance and a SOURCE badge.  Successful reads
  publish the normalized record into the collection store.
- clear: confirmation-gated `CopsSelService.clear()` — exactly one OOB
  `ipmi-sel --clear` (provider archives evidence, journals, audits),
  then ONE verification re-read.  Three outcomes: `cleared`
  (executed+verified), `sel_clear_unverified` (executed, verification
  failed — the previous record is kept marked `unknown_after_clear`,
  no fabricated empty SEL, never retried), `sel_clear_failed`
  (nothing executed).  Audit records
  `sel.clear.executed`/`verified`/`unverified`/`failed` with
  user/node/asset/provider/request_id — never credentials.
- every SEL read is operator-triggered (UI refresh, API call, explicit
  `bin/cops-sel-live` fan-out which dispatches `bin/cops-oob-collect
  --sel`) — there is no scheduled SEL sweep, so the lane stays a
  control plane, never telemetry.  The normalized store feeds both the
  Node → SEL tab and Hardware Issues with stable physical-event
  fingerprints (source is provenance, not identity).
- user surfaces: Node → SEL tab and Hardware Issues only — Maintenance
  no longer carries VIEW SEL / CLEAR SEL.
- RETIRED: the OOB Redfish bulk lane (`bin/cops-sel-oob`) is removed.

## Interactive SSH

Interactive SSH remains intentional for operator terminals. It is separate from monitoring collection.

Other intentional SSH uses can include administrator bootstrap/exporter deployment, custom remote-command rules, and the reverse tunnel to the frontend.

## SNMP infrastructure collector

Non-server infrastructure is polled by a dedicated management-side
collector — kept strictly out of the node agent:

```text
snmp_assets.csv (asset, class, profile, snmp_credential_ref)
  + snmp_creds_file (secrets keyed by ref — server-side only)
  -> bin/cops-snmp-poll [--all] --cadence fast|normal|slow
  -> cops_snmp_poll_asset() (R/services/snmp_service.R)
  -> config/snmp_profiles/*.yml (vendor OIDs, scales, indexed tables)
  -> R/snmp_normalize.R -> provenance metrics/events -> snapshots
  -> PDU drawer (R/pdu_ui.R): Overview / Phases & Banks / Outlets /
     Environment / Events / Source
```

- Eligible classes: `pdu`, `switch`, `router`, `fabric`, `ups`,
  `environmental`, `cooling`, `rack_sensor`, `other_snmp` — server
  profiles are refused by `cops_snmp_asset_ok()`.
- Reads only; no SNMP SET. Secrets reach Net-SNMP via a private `0600`
  `snmp.conf` + `SNMPCONFPATH` — never argv/logs/Jobs/UI.
- Failures write honest `unavailable`/`stale` snapshots; Net-SNMP error
  tokens are never normalized to zero.
- `bin/cops-snmp-discover` is a read-only walk for profile authoring;
  `COPS_SNMP_MOCK_DIR` gives deterministic tests
  (`tests/test_snmp_collector.R`, 16 assertions).
- **Physical device class decides the drawer** — not `data$nodes`
  presence. `cops_infra_resolve_asset()` (exact relationships across
  snmp_assets.csv / racks.csv profile / rack_pdus.csv / identity
  registry) runs before node resolution in `node_click` and
  `rack_pdu_slot_click`; a stale merged node row can never pull a PDU
  into the server drawer (production regression: `hpcc-pdu-KH06`).
  Unconfigured physical PDUs still open the PDU drawer with
  `SNMP_ASSET_NOT_CONFIGURED`; configured-but-unpolled shows
  `awaiting_first_poll` + `REFRESH PDU` (async `snmp-poll` job).
- Unbound placements still get the bay editor / `PDU BAY REQUIRED`.
- Scheduled SNMP runs detached inside `bin/cops-refresh`
  (`cops-snmp-poll --schedule --write` under its own flock); due classes
  come from `snmp_poll_{fast,normal,slow}_sec` vs `.last-*` stamps.
- The merge publishes infra assets under `infrastructure` (never
  `nodes`); `cops_notify_diff_infra()` raises SNMP_UNREACHABLE /
  recovery events with `source_type=snmp` preserved.

## Frontend/cache invariant

Shiny renders the merged normalized snapshot. Opening normal pages/tabs must not fan out infrastructure commands.

`cops_merge_collection()` publishes:

```text
collection/nodes/<hostname>.json
collection/merged/all.json
```

Incomplete generations are `partial`; missing workers get current failure evidence. A prior success must never remain looking fresh after a current miss.

## Security/action invariants

- Browser UI state is not authorization.
- Sensitive handlers recheck server-side capability/session state.
- Exporter POST actions require a token and fail closed without one.
- BMC secrets never enter argv/browser/cache/logs.
- Historical Time Machine evidence cannot authorize live actions.
- Power mutation requires the current safety/interlock checks in code; do not weaken them for transport convenience.
- Head/login node protected-host rules are detection/guardrail features, not permission to terminate workloads automatically.

### Hardening pass (2026-09-14)

- `bin/cops-api` fails closed without a management token; edge read
  commands need `X-COPS-Read-Token`; `?key=` credentials are gone;
  oversized bodies get 413 with the connection closed.
- Agent trust is split: enrollment CA signs node certs; a dedicated
  management CA (`/etc/cops-hpc-ops/mgmt-ca/`) signs `CN=cops-mgmt`.
  Updater privileged ops require a management-peer cert — an agent cert
  alone is not enough.  Heartbeats are bound to the enrolled cert
  fingerprint.
- The agent exposes `/api/v1/hardware/*` (OS-native only — no IPMI telemetry
  path or `/dev/ipmi*` probing) with per-capability provenance — see
  `agent/cops_agent/collectors/hardware.py`.
- Identity: `assets.profile` (agent runtime role) and
  `assets.physical_profile` (inventory class) are separate columns;
  `cops_inventory_frame()` is a pure read — reconciliation/agent-sync
  moved to `cops_inventory_maintenance()` on the refresh path.  Only
  active aliases correlate; BMC IP alone never merges;
  `cops_asset_merge()` is transactional.
- Placement: `cops_parse_placement()` (R/rack_pdu.R) is the single parser.
  `pdu` rows take an explicit bay `1.1`–`1.4`; `rack_pdu` rows take RU
  (character suffixes allowed).  Invalid rows are quarantined to
  `bad_rows` with a visible issue — they no longer kill the rack layout.
  There is no automatic bay assignment; duplicate bay claims render
  CONFLICT.
- Jobs: `cops_job_*` now persists to `jobs.sqlite` (WAL) instead of
  `jobs.jsonl`; the legacy file is imported once and renamed
  `.imported`.
- Alert scope: rules/incidents exclude nodes whose registry asset is
  parked (retired/merged) via `cops_alert_excluded_names()` — one
  contract, fail-open.  Metric health reports stale-source skips
  explicitly.

### Live verification (2026-09-14)

- `cops-hpc-ops-api` runs with provisioned `/etc/cops-hpc-ops/api.token`
  + `api-read.token` (0600 root).  Verified: no token → 401, bad token →
  401, `?key=` ignored → 401, CA endpoints public, edge commands need
  the read token, heartbeat without client cert → 401.
- `bin/cops-ui-verify --live` → **8/8 PASS** (badge LIVE, Jobs, Racks,
  compt340 drawer, zero console errors).  Live sessions must be minted
  for a user with an ACTIVE `password_credentials` row — `root` has none
  (policy_check revokes); use `mxa1026` + `COPS_UI_LIVE_NODE=<labN>`
  where labN is one of `lab1`–`lab8` (designated test nodes since
  2026-10-30 — `compt340`/`gput034` are no longer designated test
  nodes; `lab9` is not a tester).
- `tests/ui/live-fetch.js --confirm-fetch` → **11/11 PASS**: FETCH DATA
  click → badge SYNC → DONE "Updated 533 nodes in 2.2 minutes" → badge
  LIVE without reload.  Stage timeline QUEUED → DISPATCHED → RUNNING →
  VERIFYING → DONE.
- compt340 runs `1.1.0.dev15` (published via `bin/cops-repo-publish
  --dev 15` + `POST /api/v1/agents/<asset>/update`).  The dev14 updater
  rejected the new mgmt-CA client cert (`tlsv1 unknown ca`) → manual
  install.sh path; its run did not pull dev15 (stale index resolution)
  and the job honestly FAILED.  Direct keyed-index `pip install
  --upgrade` + service restart completed the deploy; heartbeat confirms
  dev15 and `mgmt-ca.crt` self-healed on first boot.
- `/api/v1/hardware/*` live on compt340: `freeipmi_oob` serves
  health/sensors/thermal/power/fru/sel/management with provenance;
  `inventory`/`firmware` report ok=false where no provider applies
  (os_native now serves inventory).  No network transport.
- `/etc/cops-hpc-ops/racks.csv` reclassified (backup
  `racks.csv.bak-20260914`): 59 `network`, 12 `infrastructure`,
  6 `rack_pdu`, 26 `pdu` at bay `1.1` — zero `oob` rows remain.
  `cops_load_local_racks`: 27 racks, 0 quarantined, 0 bay conflicts.
  Session tokens rotate on use — always mint a fresh token per live run.

### Productionization pass (2026-09-17)

- **`config/racks.csv` is now authoritative** version-controlled desired
  state. Runtime write-back removed (`cops_inventory_agent_sync` updates
  registry facts only; `cops_update_inventory_facts` deleted); explicit
  operator writes remain. Validation: `bin/cops-validate-inventory` —
  unplaced rows (blank rack+RU) warn, malformed/overlapping rows error.
- **No production mock seams**: `COPS_SNMP_MOCK_DIR` env removed from
  `R/services/snmp_service.R`; tests inject `exec_fn`/`mock_dir`
  (`tests/fixtures/snmp_mock.R`). `COPS_TEST_MODE`/`COPS_TEST_EMAIL`
  production branches removed; the ui-verify harness seeds an explicit
  auth-mode file instead.
- **Startup contamination guard**: `R/startup_guard.R` +
  `bin/cops-api`/`bin/cops-collect`/`bin/cops-refresh`/`app.R` reject
  test/mock contamination (fixture dirs, test DBs, `COPS_TEST_MODE`,
  mock dirs) unless `COPS_DEV_INSTANCE=1`.
- **OOB capability split**: `cops_oob_capabilities()` now returns
  `caps_detail` — BMC web needs endpoint+permission; VNC needs
  endpoint+permission+an explicit VNC-enabled credential profile;
  power/SEL/SOL additionally need the bound BMC credential profile.
  Root cause of hidden iDRAC/KVM (now VNC) was twofold: every cap was
  gated behind
  `has_cred`, AND `cops_oob_endpoint()` rejected the merged node *record*
  (`cops_validate_node` wants a name) so `ep$ok` was always FALSE in the
  drawer. Both fixed; the Maintenance "Out-of-Band Management" section is
  always rendered for server-class assets with per-capability
  availability + reason.
- **UI completeness contract**: `R/capability_registry.R` declares every
  user-facing capability (permission, ui_surface, control, browser_test);
  `tests/test-capability-registry.R` fails on orphans.
- Playwright (`bin/cops-ui-verify`) covers Dell OOB (credentialed and
  credential-missing), PDU drawer, first-poll state, SYNC→LIVE.

### Correction pass (2026-09-14, HEAD e00f539d)

Code landed, **not yet running** — `cops-hpc-ops-api`/Shiny still serve
e00f539d; live verification of the new behavior needs approved restarts.

- **PDU truth**: `pdu` rows with blank `ru` now load as
  `PDU_BAY_REQUIRED` — rendered with a bay-required notice, claim no
  rail slot, never auto-assigned.  `bin/cops-pdu-report` is a read-only
  placed/missing/conflict report.  The 26 live `ru=1.1` values are
  **inferred, not verified** — blanking them in production needs
  approval; operators then pick `1.1`–`1.4` explicitly.
- **No SSH updates at all**: the SSH update/migration lane is fully
  retired — no `agent-update-manual` worker, no
  `COPS_AGENT_UPDATE_SSH_FALLBACK` gate, no `bin/cops-agent-deploy`
  fleet installer.  API dispatch failure settles jobs
  FAILED/UNCONFIRMED with a classified `error_code`; broken trust paths
  get `TRUST_MIGRATION_REQUIRED` and the operator runs
  `install.sh --migrate` once manually.  Update-All runs through the
  jobs engine (`agent.update_all` parent) — the detached-worker path
  and its `COPS_AGENT_UPDATE_ALL` gate are retired.
- **No SSH collection fallback**: all management-side SSH/pdsh/IPMI
  collection paths are deleted — nodes the agent API misses are published
  as failed evidence, never retried over another transport.
- **Exact-version updater**: `cops-updater` itself rejects
  `desired_version=latest`/empty — management resolves `latest` to a
  concrete wheel before dispatch, so no floating version ever enters a
  job record or updater payload.
- **HTTP bootstrap lane → HTTPS/mTLS only**: the fresh install is
  `curl -fsSL http://<mgmt>:3836/cops-agent.sh | sudo bash` — tokenless,
  no credential in the URL.  Plaintext edge traffic is method/path
  allowlisted (`GET /cops-agent.sh`, `/install.sh`, public CA fetches,
  `POST /api/v1/bootstrap/begin`), rate-limited on begin, and
  everything else fails closed 404 (in-app CIDR gating retired —
  upstream network ACLs own source policy);
  `COPS_AGENT_EDGE_ALLOW_HTTP=0` disables it.  The installer calls begin
  itself — the server mints the job-scoped bootstrap token into the
  response body, the script establishes CA trust (begin returns
  `ca_b64` + `ca_fingerprint`), switches to HTTPS, and claims over the
  verified channel; plaintext claim/enroll is refused.  The agent
  private key is generated on the node and never transmitted.  After
  enrollment every byte is mTLS — no HTTP telemetry/action/updater
  fallback, no `-k`/`--insecure`, no `/etc/hosts` writes (`--resolve`
  hints instead).  Credential classes stay separated (`repo-*` = index,
  `enr-*` = enrollment) under Advanced; deprecated
  `/cops-agent.sh/<bst-*>` remains only for already-issued URLs.
- **Exact-version installs**: `install.sh --version X` pins
  `cops-agent==X`/`cops-updater==X`, refreshes `mgmt-ca.crt` pre-restart
  (fixes the dev14→dev15 trust gap), asserts the installed version
  post-restart (RPM `1.1.0-0.devN` ≡ pip `1.1.0.devN`).  The updater's
  staged script does the same; `latest` resolves to a concrete wheel.
  Installer exit 0 with the old version running is now FAILURE.
- **Actor binding**: `X-COPS-Token` authenticates the service only.
  User identity needs `X-COPS-Session` (active `auth_sessions` row) or
  `X-COPS-Actor-Assertion` (HMAC of `u/sid/iat/exp/m/p/b`, key
  `COPS_ACTOR_KEY_FILE`, fail-closed).  A bare `X-COPS-Actor` naming a
  local account is rejected; body `actor` is ignored; non-account actor
  names stay service/audit labels.
- **Heartbeat reverse binding**: TLS peer cert fingerprint → registry
  asset → compare payload `agent_id`.  Cross-asset cert/agent claims
  and unbound-mTLS heartbeats from enrolled assets are rejected; the
  issued fingerprint is recorded at enrollment.
- **Edge transport split**: TLS ClientHello → full HTTPS routing;
  plaintext → the bootstrap allowlist only (installer fetch, CA fetch,
  `begin`).  Tokens/keys/heartbeats/packages/telemetry/actions always
  need HTTPS/mTLS.
- **Tokenless one-command install**: Agent Management → Enrollment
  renders a single **Install COPS Agent** card with two static lines —
  `curl -fsSL http://<mgmt>:3836/cops-agent.sh | sudo bash` and the
  management-IP variant — plus Copy.  No Generate step, no role picker,
  no credential in the URL.  The node opens the session itself:
  `POST /api/v1/bootstrap/begin` (rate-limited; source policy is
  upstream-owned) creates or
  binds the `agent.install` job and mints a short-lived job-scoped
  `bst-<hex>` (hashed at rest in registry `bootstrap_tokens`,
  single-use, ~30 min TTL) into the **response body**.  The token
  authorizes only `POST /api/v1/bootstrap/claim` + `/progress` — never
  the index, never enroll — and the claim runs only after the script
  has established CA trust and switched to HTTPS.  Claim mints scoped
  repo+enrollment material server-side (never shown to the operator).
  install.sh reports stages to the Jobs journal (`WAITING_FOR_NODE →
  BOOTSTRAP_STARTED → TRUST_VERIFIED → NETWORK_VALIDATING →
  NETWORK_SELECTED → PROFILE_DETECTING → PROFILE_DETECTED →
  PREFLIGHT_COMPLETE → PACKAGES_INSTALLING → PACKAGES_INSTALLED →
  ENROLLING → CERTIFICATE_ISSUED → SERVICES_CONFIGURED →
  SERVICES_STARTED → HEARTBEAT_WAITING → VERIFYING → COMPLETED`).  Jobs
  **Retry** re-arms the same lineage for a fresh begin; replay of a
  consumed token is a no-op; a repeated begin binds to the open job.
  Repo-key/enr-token admin + migration live under **Advanced** only.
- **Live-verified on a scratch instance** (`/tmp/cops-api-live`, real
  TLS+mTLS edge on :18001, mgmt API :18000): actor matrix (forged
  actor→403, bad/expired/tampered/mis-bound assertion→401, session→200),
  heartbeat matrix (enrolled match→200, cross-asset cert→403
  certificate_mismatch, bound asset sans mTLS→403 certificate_required,
  unknown cert→403 certificate_unknown, legacy+credential→200), edge
  plaintext (default→all 403; `ALLOW_HTTP=1`→public bootstrap only).
  Two real bugs surfaced and fixed:
  1. `_edge_heartbeat` alias upsert used `ON CONFLICT(alias)` — never
     matches the production partial index (`WHERE active=1`), so the
     hot path threw on every beat and fell back to Rscript.  Alias
     writes now stay in the queued drain (`cops_registry_add_alias`
     owns the ownership state machine); `heartbeat_queue` confirmed
     filling inline (~1ms, no Rscript spawn).
  2. R-side `cops_agent_heartbeat` wrote `payload$certificate_fingerprint`
     (absent→NA→NULL), unbinding an enrolled asset on any fallback beat
     whose payload omitted the field.  Now prefers the stamped peer fp
     and skips the column when neither exists.
- **SQLite contention**: `cops_sqlite_open()` (R/utils.R) — read-back
  `journal_mode` (steady-state WAL writes happen once ever), per-conn
  `busy_timeout`/`foreign_keys`/`synchronous=NULL`, schema init gated.
  `cops_job_journal_write` retries SQLITE_BUSY instead of swallowing.
  `tests/test-job-store-contention.R`: 8 writers/4 readers × jobs —
  zero locked warnings, zero lost events, zero duplicate terminal
  transitions.
- **Privilege separation**: `docs/privilege-separation.md` —
  publication **BLOCKED** on `cops-ui` user + broker split; the doc
  lists the exact remaining root dependencies.

Fixture: R suite 62/62, Python 95/95 (`test_agent` 36, `test_hardware`
16, `test_cops_api` 43), UI verify 35/35 (incl. PDU BAY REQUIRED in
browser), sanity 58 PASS/0 FAIL.

### Collection/installation/auto-profile/PDU pass (2026-09-14, later)

- **SNMP infrastructure collector** (new): `R/services/snmp_service.R`,
  `R/snmp_profiles.R`, `R/snmp_normalize.R`, `config/snmp_profiles/*.yml`
  (generic, vertiv_liebert, cisco, nvidia_mellanox, ups_generic,
  environmental), `snmp_assets.csv` inventory, `bin/cops-snmp-poll` +
  `bin/cops-snmp-discover`.  Credential model: `snmp_credential_ref` →
  `site$snmp_creds_file` → private `0600` `snmp.conf` via `SNMPCONFPATH`
  — secrets never in argv/logs/Jobs/UI.  Read-only; failures publish
  honest `unavailable`/`stale` snapshots.  `COPS_SNMP_MOCK_DIR` =
  deterministic test seam.
- **Dedicated PDU drawer** (`R/pdu_ui.R`): bound SNMP assets open an
  operational drawer (Overview / Phases & Banks / Outlets / Environment /
  Events / Source) with SNMP provenance, normalized values (scaled
  tables), and bay identity; bay editing stays reachable via Edit Bay.
  `pdu-kh03-b`-style unverified placements still show PDU BAY REQUIRED.
- **Deterministic auto-profile** (`agent/cops_agent/profile_detect.py`):
  facts → all rules → candidates+evidence → fixed precedence
  (`cpu < storage < gpu < management < cluster-login < cluster-head`,
  detector schema v4); hostnames never consulted, `auto` is the
  unresolved floor — never a classification candidate.
  `profile_mode` (default `auto`) makes detection authoritative —
  `refresh_profile()` reconciles `effective = detected` every heartbeat
  with hysteresis and live-reconfigures collectors
  (`scheduler.reconfigure()`); `profile_mode: locked` pins an operator
  profile; a bare legacy `profile:` migrates to
  `previous_configured_profile`.  Storage = `occupied_bays/total_bays >
  70%` (`disk_bay_facts()`, strictly greater, unknown totals never
  classify; raw TB is evidence only).  `cops-agent profile-detect` CLI;
  detection + network facts + profile dimensions ride enroll +
  heartbeat into registry columns (`detected_profile`, `detection_json`,
  `network_json`, `profile_mode`, `profile_source`, `operational_role`).
- **Management-network policy** (`agent/cops_agent/netselect.py` +
  `cops_agent_route_endpoints()`): real `ip -o addr` prefix math; the
  default Agent route strategy is **any reachable non-loopback
  interface** — fabric/storage NICs are eligible, routed (off-subnet)
  edges are valid when a source-bound TCP probe succeeds.
  `COPS_MGMT_DENY_INTERFACES` is the opt-in denylist; the legacy
  `COPS_MGMT_INTERFACES`/`COPS_MGMT_CIDRS`/`mgmt_*` site keys still
  gate when explicitly configured; nothing reachable →
  `edge_unreachable`/`no_allowed_management_network`.  Ranking: pinned
  path → app-probe-verified → lowest latency → deterministic
  tie-break; a failed path is demoted and alternates retried without
  an agent restart.  Enrolled routes are filtered by the same CIDR
  policy.
- **Simplified installer**: `GET /cops-agent.sh/<bst>` embeds token +
  mgmt name/IP + network policy + agent-CA fingerprint + agent CA
  (base64, fingerprint-verified before trust) + edge SPKI pin into the
  served script.  UI generates ONE command per mode — hostname
  / `curl --resolve` no-DNS (hostname kept for SNI, wheels fetched +
  `pip --no-index`) / direct-IP (requires IP SAN, refused otherwise).
  The generated curl carries `--cacert <(echo '<ca-b64>' | base64 -d)`
  alongside `--pinnedpubkey`: the edge's TLS context serves the CA in
  its chain (OpenSSL completes it from the verify store — stdlib cannot
  suppress that while keeping `CERT_OPTIONAL`), and libcurl builds where
  a pin overrides only depth-0 errors otherwise fail with error 60
  "self-signed certificate in certificate chain".  Zero
  `-k`/`--insecure`, zero `/etc/hosts` writes.  New stages:
  `NETWORK_SELECT`, `PROFILE_DETECT`.  Agent Management shows detected
  profile + install-mode metadata; Jobs renders stage progression.
- **Node drawer provenance**: server records carry a `Source: Agent`
  pill; PDU drawer carries `SNMP / <profile>` provenance.
- Tests: `test_snmp_collector.R` 16, `test_agent_profile.py` 14,
  `test_netselect.py` 11, `test_install_modes.R` 21,
  `test_mgmt_routes.R` 16; UI verify **81/81** (install modes, PDU
  drawer, SYNC→LIVE, Jobs theming).

### Simplification pass (2026-09-15, tokenless HTTP bootstrap)

- **Fresh install** = `curl -fsSL http://<mgmt>:3836/cops-agent.sh |
  sudo bash` (+ management-IP variant for no-DNS).  No token/pin/fp in
  the URL, no Generate step, no role picker — auto profile detection is
  unconditional.  The operator never sees `repo-*`/`enr-*`/`bst-*`.
- **Plaintext edge lane**: `GET /cops-agent.sh`, `/install.sh`, public
  CA fetches, `POST /api/v1/bootstrap/begin` — method+path allowlist,
  `COPS_MGMT_CIDRS` source gating, per-source begin throttle, everything
  else 404s; `COPS_AGENT_EDGE_ALLOW_HTTP=0` closes it.  Initial fetch
  trusts the private management network only (documented tradeoff).
- **Begin flow** (`cops_agent_bootstrap_begin`, `bin/cops-api`
  `agent-bootstrap-begin`): validates source, binds/creates the
  `agent.install` job (repeated begin re-binds the open job — one
  lineage), retires prior tokens, mints a 30-min job-scoped `bst-*`
  into the response body with `ca_b64`/`ca_fingerprint`/`edge`/mgmt
  endpoints.  install.sh then switches to HTTPS, claims over TLS
  (plaintext claim/enroll refused), enrolls the node-generated key via
  CSR, starts agent+updater, auto-detects profile, heartbeats.
- **Update jobs**: `HEARTBEAT_WAITING`/`COMPLETED` emitted (`SUCCESS`
  stays a legacy terminal equivalent); codes `PIP_FAILED`,
  `PACKAGE_NOT_FOUND`, `VERSION_MISMATCH`, `HEARTBEAT_TIMEOUT`,
  `UPDATER_UNREACHABLE`.  Updater-API only — no SSH/pdsh, no `-y`, exact
  `==version`, running+heartbeat verification, no re-enrollment.
- **Infra pipeline completed**: merged `infrastructure` records now
  carry `metrics`/`tables`/`diagnostics`; `infra_history` +
  `infra_latest` snapshot tables (`cops_snapshot_infra_*` readers);
  reports flatten to `infra_dt` (never `nodes_dt`); notification diff
  emits `SNMP_UNREACHABLE`/`SNMP_DEVICE_EVENT` (threshold/alarm events
  propagate, unconfigured assets never page).  KH06 is configured in
  `config/snmp_assets.csv` (`snmp_credential_ref=liebert_ro` — secret
  stays in the creds store only).  Shiny refresh dispatches through the
  API/job only — the detached local `cops-snmp-poll` fallback is gone.
- Fixed latent `cops_report_lifecycle` crash on single-node snapshots
  (`sapply`→`cbind` for the evidence matrix).
- Tests: `test-snmp-pipeline.R` 16, `test_infra_drawer.R` 19,
  `test_install_modes.R` 28, fresh-node E2E **36/36** (incl. HTTP
  begin→claim→enroll + plaintext refusal), UI verify **85/85**.

### Installer correction pass (one-command bootstrap fail-closed)

- **Root cause of the live hpcmaster1 failure**: the embedded Python
  selector in `packaging/agent-repo/install.sh` reused `allow_c` as both
  the raw csv string and the parsed list — `allow_c.split()` on the list
  raised `AttributeError`; the failure was silently tolerated and the
  stale deployed copy at `/var/lib/cops/agent-repo/files/install.sh`
  (pre-bootstrap-begin vintage, refreshed by `bin/cops-repo-publish`)
  fell through to the legacy "no repo key" operator prompt.
- **Explicit install modes**: `MODE` is resolved once at startup —
  `one_command` (no credential → `POST bootstrap/begin` mandatory),
  `bootstrap_compat` (`bst-*` → claim only), `manual` (`repo-*`/`enr-*`),
  `upgrade`/`migrate`.  No deep-script inference from empty variables.
- **Fail-closed bootstrap**: begin failures stop the install with typed
  statuses — `bootstrap_begin_failed` (transport/HTTP error),
  `bootstrap_network_denied` (HTTP 403 / source outside the CIDR
  policy), `bootstrap_invalid_response` (malformed reply or missing
  session fields).  A bootstrap-mode run that mints no repo key ends as
  `bootstrap_credentials_unavailable`; the "no repo key — mint one in
  Agent Management" hint exists only for `manual`/`upgrade` modes.
- **Selector policy is AND-only**: `in_local` (mgmt IP inside the
  interface's own subnet) AND `in_policy` (inside a configured allowed
  CIDR when `COPS_MGMT_CIDRS` is set) AND interface-allowed AND up AND
  not-disallowed-fabric.  A destination in an allowed CIDR never
  promotes a NIC.  Malformed CIDRs fail closed as
  `invalid_management_cidr` (installer + `agent/cops_agent/netselect.py`
  both).  Selector crash/empty-result aborts the install — `set -u` no
  longer tolerates it.  Probe errors report `interface_probe_failed`;
  the embedded selector is py3.6-safe (`stdout=PIPE`, not
  `capture_output`).
- **Stage journal order**: `NETWORK_VALIDATING → NETWORK_SELECTED →
  BOOTSTRAP_STARTED → TRUST_VERIFIED → PREFLIGHT_COMPLETE →
  PACKAGES_INSTALLING → PACKAGES_INSTALLED → PROFILE_DETECTING →
  PROFILE_DETECTED → ENROLLING → CERTIFICATE_ISSUED →
  SERVICES_CONFIGURED → SERVICES_STARTED → HEARTBEAT_WAITING →
  VERIFYING → COMPLETED`.  `_probe_ver` includes `NET_SRCIP` — the
  enrolled agent binds the selected source address.
- **Edge substitution hardening** (`bin/cops-api`): `_site_conf_list`
  reads scalar/YAML-inline/YAML-block list shapes from `config/site.yml`;
  `_shell_csv` normalizes them (and `COPS_MGMT_*` env values, including
  JSON literals) to canonical comma-separated strings; `_sh` sanitizes
  every substituted value so a crafted Host header or config string can
  never inject shell syntax.
- **Tests**: `tests/test-install-netselect.py` (10 — executes the real
  embedded selector with fixture `ip`/sysfs; spec §10/§12 A–F),
  `tests/test_edge_substitution.py` (12 — real cops-api parsers),
  `test_netselect.py` +2 (malformed CIDR fail-closed, CIDR-alone
  non-promotion); fresh-node E2E **40/40** incl. real selector on the
  one-command path, begin-500 fail-closed, and no-legacy-fallthrough
  assertions.

### Agent resiliency pass (2026-09-18, self-healing rollout + authoritative profiles)

- **Package self-repair** (`agent/cops_updater/pkg_integrity.py`):
  generic RECORD-driven inspection classifies
  `healthy`/`degraded`/`corrupt`/`absent` — missing files, broken
  dist-info, `~`-prefixed pip remnants, import failure.  The comp303
  class (interrupted pip uninstall/install) is repaired by backup →
  quarantine (`/var/lib/cops-updater/quarantine/<req>/`, never delete)
  → `pip install --ignore-installed --no-deps --no-index` → import +
  file verification → dist-info reconciliation; rollback restores only
  a verified-healthy backup.  `install.sh` runs the same preflight —
  no special-cased filenames anywhere.
- **Wheel gate** (`bin/cops-repo-publish`): every built wheel is
  validated (RECORD completeness + hashes + required modules +
  isolated-extraction import) and recorded in
  `pypi/files/release-manifest.json` before the index can reference
  it — an incomplete wheel fails publication outright.
- **Staged rollout** (`agent/cops_updater/stager.py`): the update
  transient unit is now a thin wrapper over a Python state machine —
  STAGING → PACKAGE_VALIDATING → EXISTING_INSTALL_CHECK →
  INSTALLING|REPAIRING → IMPORT_VERIFYING → DISTINFO_RECONCILING →
  RESTARTING → SERVICE_VERIFYING → PROFILE_RECONCILING → HEARTBEAT →
  COMPLETED — persisted per-request under `$JOBS`.  Same `request_id`
  replays the existing job; `update_busy` refuses a second in-flight
  update; stale running records reconcile after `COPS_UPDATE_STALE_S`;
  auto-mode `detected != effective` fails
  `profile_reconciliation_failed`.  Management refresh maps
  `pj$stage`/`reason`/`repair_mode`/`missing_files` into update_jobs
  state/detail/error_code (REPAIRING → INSTALLING with a repair
  detail; ROLLED_BACK distinct from FAILED).
- **Authoritative profile detection**: `profile_mode` (default `auto`)
  — `refresh_profile()` re-detects every heartbeat and reconciles
  `effective = detected` with hysteresis (high-confidence immediate,
  else 3 consecutive matches), state in
  `/var/lib/cops-agent/profile-state.json`, live collector swap via
  `scheduler.reconfigure()`.  `profile_mode: locked` pins an operator
  profile (`cops-agent setup <role>` writes the lock; `setup auto`
  clears it); bare legacy `profile:` migrates to
  `previous_configured_profile`.  Storage = strictly `>70%` occupied
  physical bays (`disk_bay_facts()`: sysfs enclosure → storcli →
  ssacli → arcconf; unknown totals never classify; raw TB is evidence
  only).  Heartbeat carries profile_mode/source/previous/
  operational_role; the registry auto-syncs and the Agent detail card
  shows mode/detected/source/previous + a real
  `PROFILE RECONCILIATION FAILED` badge.
- **Any-interface edge failover**: `probe_edge_path()` probes every up
  non-loopback source against every candidate edge address — fabric
  and storage NICs eligible, routed edges valid; ranking pinned →
  app-probe → latency → deterministic tie-break.  `avoid_ips` demotes
  a failed path and the heartbeat retries an alternate in-process.
  `COPS_MGMT_DENY_INTERFACES` is the denylist; legacy
  `COPS_MGMT_INTERFACES`/`COPS_MGMT_CIDRS` still gate when configured.
- **Transport**: installer/updater curls are `-k` (upstream owns TLS);
  application authentication and the bootstrap CA fingerprint check
  are unchanged.  `EDGE_IP` still pins the pip index + manifest fetch.
- **Tests**: `tests/test_agent_resiliency.py` (26 — comp303 repair,
  quarantine, resume, wheel-gate, idempotency, update_busy, stale
  recovery, py3.6 surface); `test_agent_profile.py` (23 — bay-occupancy
  matrix, auto/locked reconciliation); `test_netselect.py` (23 —
  denylist/avoid_ips/app-probe/alternates); `test_agent.py` (43);
  fresh-node E2E **43/43** (host site-packages masked so the sandbox
  is genuinely fresh — the host's damaged cops_agent install was what
  the preflight was correctly repairing).
- No SSH/pdsh anywhere in the rollout path; no live-fleet action was
  taken.  (Historical note: the single-node manual live check that was
  then required before fleet rollout is superseded — live checks are
  no longer a verification gate.)

### False-GPU fix + clean reconciliation + immutable rollout (1.1.0.dev21)

- **False GPU root cause**: `profile_detect.py` counted Matrox
  (`0x102b`) as a compute vendor, so CPU nodes with onboard BMC VGA
  (compt401 class) detected `gpu`.  Matrox and ASPEED (`0x1a03`) are
  now `display_devices` (`compute_gpu: false`, purpose
  `server_console_graphics`) — inventory keeps the hardware, profile
  ignores it.  Compute GPU requires NVIDIA `0x10de` or AMD `0x1002`;
  the lspci fallback needs the same vendors — generic "3D controller"
  no longer qualifies.
- **Detector schema v2**: `DETECTOR_SCHEMA_VERSION = 2`,
  `SCHEMA_CHANGE_REASON = detector_v2_false_bmc_graphics_fix`.
  `profile-state.json` from an older schema is invalidated
  (detected/effective/candidate/count dropped; agent_id, tokens,
  asset bindings, operator locks preserved) and re-detected — the old
  false-GPU state cannot survive this rollout.  A post-reconcile
  schema mismatch fails `profile_schema_stale`.
- **Identity vs profile**: reuse logs `existing identity found -
  reusing agent_id` + `profile will be re-detected`; payloads carry
  `detected_profile`/`effective_profile`/`profile_mode`/
  `profile_source`/`operational_role`/`detector_schema` — never a
  conflated "role".  A management-resolved profile is registry
  metadata and never rewrites local config.
- **Auto install stays auto**: `install.sh` removed
  `ROLE="$PDET_PROFILE"` — `setup auto` writes `profile_mode: auto`,
  no `profile:` line; `setup auto --lock` exits 2; only explicit
  `setup <role> --lock` creates a lock.  `cops-agent
  profile-reconcile` re-derives effective profile on demand.
- **Same-version split**: healthy `installed == desired` →
  `ALREADY_CURRENT` (no pip; detection + reconciliation still run).
  Corrupt same-version — e.g. `/usr/local/bin/cops-agent` missing
  (compt298/300/302) → `REPAIRING` via `--ignore-installed`, never a
  normal uninstall.  Integrity now includes `entry_points.txt`
  console-script presence (sysconfig scripts + `/usr/local/bin` +
  `/usr/bin` + prefix-derived bins; fixture roots stay confined).
- **Immutable releases**: `cops-repo-publish` builds into scratch with
  deterministic ZIP timestamps → identical bytes re-index, different
  bytes under the same version fail `release_version_collision` and
  never overwrite.  Agent/updater are `1.1.0.dev21`; dev18 is sealed,
  dev19 was withdrawn before any deploy, and dev20 carried a stager
  self-corruption bug (below) — never publish it further.
- **Site-root alias dedup (dev21, found live on compt340)**: the
  fleet's `/usr/local` is a **shared NFS mount** and
  `/usr/local/lib64` is a symlink to `lib` — `pkg_integrity` counted
  the same dist-info via both root spellings, marked the LIVE one
  extra, and `DISTINFO_RECONCILING` quarantined it (self-corruption:
  the active dev20 AND the just-installed dev18 dist-info both ended
  in quarantine).  `site_dirs()`, `_find_dist_infos()`,
  `_find_orphans()`, package-dir resolution, and explicit
  `site_roots` now dedupe by realpath+inode.  Verified live: the
  dev21 same-version job left the active dist-info untouched.
  Operational note: because `/usr/local` is NFS-shared, a node's pip
  install layout (lib vs lib64 roots) is shared state — stagers must
  never treat path aliases as distinct installations.
- **Update-job completion fix — fractional `dispatched_at`**:
  `cops_registry_now()` writes `%OS3` but both `update_jobs` readers
  parsed `%S` → `dispatched_at` = NA → `beat_after_dispatch` never
  TRUE and `age` = `Inf` (no timeout): every successful same-version/
  matching-version job wedged in `HEARTBEAT_WAITING` forever.  Both
  readers now use `%OS`; the compt340 dev21 job completes
  `heartbeat verified version=1.1.0.dev21`.
- **Same-version is node-authoritative**: the management-side
  `already_current` skip was removed — heartbeat `installed_version`
  is metadata truth that survives on-disk corruption (a missing
  console script still reports the version), so only the node-side
  stager can choose ALREADY_CURRENT vs REPAIRING.
- **FLEET STRAND (found live on compt340, fixed in dev20)**:
  `pip-repo.conf` records the index URL with the install-time repo key
  in userinfo — bootstrap keys die ~30 min later, so every
  bootstrap-installed node holds a dead `index_url`.  Old stagers
  (dev16–dev18) prefer the recorded URL unconditionally, so remote
  updates fail `pip failed` (401) forever — verified live: both
  `updater.update` and `agent.update` to compt340 fail identically.
  Fix (dev20+): `stager._rekey_index` always swaps the fresh
  per-dispatch `repo_key` into the recorded endpoint's userinfo, and
  `enroll._write_pip_repo` never downgrades a keyed URL to
  keyless/stale.  **Old-stager nodes cannot self-rescue** — each needs
  ONE node-side `install.sh`/bootstrap re-run to land the dev21
  stager; afterwards remote rollout is immune to conf-key state.
  compt340 was re-provisioned this way (SSH --upgrade to dev20, then
  remote `agent.update` to dev21) and now verifies end-to-end.
- **Updater self-update is now reachable**: `cops_svc_updater_update()`
  + `bin/cops-collect agent-updater-update[ -status]` dispatch
  `POST /api/update-updater` — required ordering for this rollout:
  land the dev21 stager via `updater.update` FIRST, then
  `agent.update`.  Updater jobs poll the node-side record +
  `/api/version` — never `update_jobs` (agent-version-bound contract).
  Preflight's mTLS gate probe now classifies the unwrapped
  `unknown request_id` 404 string as a pass, not a transport failure.
- **New stages**: `ALREADY_CURRENT`, `PACKAGE_REPAIR`,
  `PROFILE_STATE_RESET`, `PROFILE_DETECTING`, `PROFILE_RECONCILING`,
  `HEARTBEAT_WAITING` — journaled and mapped into update_jobs with
  missing-script repair detail; the UI shows DETECTOR VERSION +
  EFFECTIVE on the agent card.
- **Tests**: resiliency 35 (same-version skip/repair, schema-stale
  fail-closed, release collision), profile 34 (Matrox/ASPEED/NVIDIA/
  generic-3D fixtures), agent 45 (identity reuse, `auto --lock`
  rejection), fresh-node E2E **59/59** (healthy ALREADY_CURRENT,
  corrupt repair + post-repair convergence, auto-mode no-lock).

### Policy retirement + per-host venv (1.1.0.dev22)

- **Why**: two fleet-failure classes shared one root — application-side
  network policy and shared package trees.  (a) 95 `edge_unreachable`
  nodes: the installer's embedded selector classified the WORKING
  jumbo NIC (e.g. `ens2f0np0`, Mellanox with an infiniband sysfs
  device) as `fabric` and refused it — TCP to the edge actually
  succeeded from that source; the policy skip was the only failure.
  (b) The NFS-shared `/usr/local` (lib64→lib symlink) meant one
  corrupt pip run damaged every node, and alias-distinct dist-infos
  self-quarantined live installs.
- **CIDR/interface policy retired** (operator requirement: upstream
  network ACLs own source policy): `COPS_MGMT_INTERFACES` /
  `COPS_MGMT_CIDRS` / `mgmt_interfaces` / `mgmt_cidrs` removed from
  the installer embedded selector, `netselect.py`, `config.py`,
  `enroll.py`, `bin/cops-api` substitution + `_edge_bootstrap_cidr_ok`
  gate, `R/site.R`, `R/api_client.R` route filtering, setup wizard
  (now 9 steps), and `agent.yml` persistence.  Any UP non-loopback
  interface is eligible — fabric/storage NICs probe like any other;
  a routed off-subnet edge is valid when the source-bound connect
  succeeds.  `edge_unreachable` now means "nothing answered", never a
  policy refusal.  The exporter listener `allow`/`allow_file`
  (`allow_nets`) is a different feature and survives.
- **Per-host venv install root**: `install.sh` creates
  `/<hostname>_cops_agent` (`python3 -m venv`, ≥3.6; ensurepip →
  get-pip-style seed fallback) and installs `cops-agent` +
  `cops-updater` there.  Console scripts: `…/bin/cops-agent`,
  `…/bin/cops-updater`; systemd `ExecStart` points at them
  (`units._bin_dir()` = `dirname(sys.executable)` first, legacy
  `/usr/local/bin`+`/usr/bin` as migration fallback).  Same for
  `server.py`/`jobs.py`/`stager.py`/`pkg_integrity._script_dirs()` —
  every package/runtime operation resolves the venv interpreter.
  `COPS_AGENT_VENV` overrides the root (tests).  `/etc/cops-agent` +
  `/var/lib/cops-{agent,updater}` unchanged.
- **Legacy sweep**: post-install, a sweep quarantines every shared-site
  `cops_agent*`/`cops_updater*` tree — including interrupted-pip
  `~ops_agent`/`~~ps_agent` orphans and stray `/usr/local/bin` scripts —
  into `/var/lib/cops-updater/quarantine/legacy-<ts>/` (moved, never
  deleted).  The NFS `/usr/local` stops mattering per node as it
  migrates.
- **Integrity preflight** checks the venv (`$VBIN` passed explicitly +
  sysconfig fallback) — console-script presence is judged against the
  venv bin, not the host's.
- **Tests**: `test_netselect.py` 21 (reachable fabric accepted,
  off-subnet valid, no-policy contract), `test-install-netselect.py`
  11, `test_mgmt_routes.R` 16 (all self-reported routes eligible),
  `test_edge_substitution.py` 4 (placeholders provably gone),
  `test_install_modes.R` 28 (fingerprint-verified CA contract replaces
  the stale `--cacert` grep — `-k` has been the design since Part K),
  fresh-node E2E **59/59** with a fabricated venv (stub `python -m
  venv` → shim whose bin dir resolves at runtime).
- **Fleet reinstall** (operator task): every node re-runs
  `install.sh --upgrade` node-side — the run migrates the install into
  `/<hostname>_cops_agent`, sweeps `/usr/local`, refreshes repo.key,
  and detector v2 re-derives profiles.  The no-policy selector lets
  the previously-stranded 95 nodes reach the edge over their fabric
  NICs.

### Async fleet Update-All (2026-09-19)

- `cops_svc_agent_update_all` no longer runs the per-asset preflight
  loop inline — it validates (permission, `COPS_AGENT_UPDATE_ALL` gate,
  version resolution, fleet non-empty), dedups a live run, journals the
  `upd-all-<ts>` parent row, and spawns a detached
  `bin/cops-collect agent-update-all-run` worker, returning in well
  under a second.  The old shape serialized ~300 per-node mTLS
  preflights inside the Shiny observer (8s endpoint timeouts each) —
  the UPDATE ALL AGENTS click froze the app.
- The worker (`cops_agent_update_all_run`) iterates the fleet,
  heartbeat-journaling progress every 10 assets and sealing the parent
  `done`/`failed` at the end; children keep `group_id` linkage.
- `cops_svc_agent_update_all_status(group_id)` /
  `bin/cops-collect agent-update-all-status` report journal state +
  per-state child counts: `DISPATCHING`/`DONE`/`FAILED`/`INTERRUPTED`.
  Liveness is the recorded worker PID checked against
  `/proc/<pid>/cmdline` (PID-reuse safe) — a stale `running` row reads
  INTERRUPTED and is sealed `failed` before the next run is minted.
- The UI polls every 3 s (`invalidateLater`) until the row goes
  terminal; a second click attaches to the live group instead of
  forking.  `tests/test-agent-update-flow.R` §14 covers fast-return,
  spawn, dedup, interrupt-seal, child linkage, and terminal counts.

### In-process browser read API + cursor pagination (2026-09-20, schema v9)

- `app.R` now declares `ui <- function(req)`: `/api/v1/*` returns JSON
  `httpResponse`, everything else falls through to the app page.
  Browser reads hit SQLite in-process — no collector/Rscript subprocess
  on the hot path — and stay same-origin behind the proxy.
- `R/http_api.R` — routing + `X-COPS-Session` auth (`cops_session_validate`)
  + per-route capability checks + `{ok,data,page,meta}` envelope +
  `Server-Timing`/`X-Request-Id`/`ETag→304` + slow-request JSONL +
  per-route p50/p95/p99 (`/api/v1/metrics`, `config:admin`).
- `R/pagination.R` — HMAC-signed keyset cursors (values only, fail
  closed on tamper), `NULLS LAST` both directions, null-aware keyset
  continuation, numeric cursor values stay numeric (TEXT binding on an
  INTEGER column corrupts ordering).
- `R/read_models.R` — route handlers + `inventory_rows` (schema v9):
  racks.csv's indexed SQLite projection, `source_revision`-stamped,
  refreshed lazily on read and eagerly on CSV writes.
- `R/job_store.R` — `job_events` append-only stream
  (`cops_job_event`/`cops_job_events_after`, sanitize-filtered) backing
  `GET /api/v1/jobs/<id>/events?after=`; jobs table gains
  lease/stage/progress columns; legacy JSONL journal imported once.
- Tests: `tests/test-pagination.R`, `tests/test-http-api.R` (auth,
  routing, envelope, cursor errors, ETag, event resume).  Doc:
  `docs/backend-performance.md`.  Remaining planned work: chunked
  maintenance passes, rack-scoped/lazy drawer endpoints.

### API-backed browser-paginated fleet tables (2026-09-20, schema v10)

- **Real-HTTP routing**: `shinyApp()` defaults `uiPattern` to `^/$`
  — only the exact root path ever reached `ui(req)`, so every
  `/api/v1/*` request fell through to httpuv's 404 and the API only
  worked when invoked in-process (tests masked this).  `app.R` now
  uses `uiPattern = "(?:/api.*|/)"`: API paths reach `ui(req)`
  (which already dispatches `/api/` to `cops_http_api`) while the
  app page, static resources, and session/WebSocket handlers run
  earlier in `joinHandlers` and are unaffected.
- **Agents, Active Inventory, and Jobs history**
  are browser-paginated: `www/cops-api-client.js` (session header,
  envelope, AbortController generation guard, ETag/304) +
  `www/cops-paged-table.js` (cursor stack, footer, loading/error
  chrome, per-table renderers, selection across pages, same-cursor
  polling for visible active jobs).  Containers are emitted by
  `renderUI` configs (`agent_ui.R`, `app_server.R`) — no full-table
  server renders, no full-history client loads.
- **Filter binding gotcha**: external Shiny filter inputs bind via
  jQuery-delegated handlers on `document`.  Selectize drives
  `selectInput` changes through `$input.trigger('change')` — a
  jQuery-only event invisible to native `addEventListener` — and
  delegation survives `renderUI` element replacement.
- **Server-side surface**: assets `scope=unracked` + `state`
  (SQL port of `cops_agent_status_label` precedence incl.
  Unplaced/RIP overlays), `profile`, `q`, `identity`, `update`,
  `rack`, sort whitelist; inventory `record`
  (all/incomplete_only/complete_first), `profile`, `q`, `agent`,
  natural-hostname sort via materialized `hostname_nat` (registry
  schema v10: `inventory_rows` + `hostname_nat`/`bmc_user`/
  `bmc_check`, `idx_inventory_rows_nat`); jobs `q`, `state`,
  `type`, `parent`, sort whitelist; job children via indexed
  `parent_job_id` (bounded); detail/events gated on
  `jobs:details`.  KPI strips are SQL aggregates.
- **Bounded lookups**: commission picker, batch-apply preview, and
  pending-asset helpers use indexed `IN ()`/LIMIT queries rather
  than fleet-frame scans.
- **Layout**: `.cops-asset-shell` grid is `minmax(0, 1fr)` with
  `min-width: 0` children — wide tables scroll inside
  `.cops-paged-wrap` without page-level overflow.  Job children use
  `cops-job-children-table` (distinct from `cops-jobs-table`).
- **Tests**: `tests/test-p3-scale.R` (2,000 assets + 100,000 jobs —
  exact cursor sweeps, bounded pages, fast aggregates);
  `tests/test-http-api.R` extended for the new filters; fixture
  `tests/ui/seed.R` seeds 54 assets + 88 jobs; `tests/ui/verify.js`
  drives all four tables in a real browser (181/181).

### Standardized background job engine (2026-09-20)

- **`R/jobs/engine.R` + `bin/cops-jobs-worker`**: durable engine on
  `jobs.sqlite`.  `cops_job_submit()` validates (type spec, per-type
  capability) and inserts `queued`; `cops_jobs_kick()` spawns the
  detached worker — the only handler executor.  Claims are
  `BEGIN IMMEDIATE` + per-type inflight caps
  (`cops_job_type_registry()` — `inventory.reconcile`,
  `profile.batch`, `agent.update`,
  `agent.update_all`, `collection.full`, `collection.node`, plus
  declared-not-implemented `snmp.*`, `report.*`, `inventory.*`).
  Canonical states `queued/running/waiting/cancelling/completed/
  completed_with_errors/failed/cancelled/interrupted` map onto the
  legacy `status` column via `cops_job_engine_status()` — legacy
  journal/mirror rows keep `job_type NULL` and are never claimed.
- **Leases/recovery**: worker heartbeats between chunks
  (`COPS_JOB_LEASE_SEC`/`COPS_JOB_HEARTBEAT_SEC`, same local
  `Sys.getenv` tuning-knob convention as `R/collect.R`); stale leases
  are reaped (`/proc` PID + lease expiry) and resumable jobs requeue
  with bounded backoff (`attempt`/`max_attempts`/`next_attempt_at`).
  `waiting` releases the lease; child reconciliation seals the parent.
- **`R/jobs/chunks.R`**: generic chunked driver — stable-ordered
  enumeration, per-chunk `jc$progress()` events, `checkpoint_json`
  cursor, partial-chunk resume without double-processing.
- **Migrated triggers** (`R/app_server.R`, `R/agent_ui.R`): FETCH DATA
  → `collection.full` (worker runs `bin/cops-fetch-missing`, bridges
  `fetch_status.json` into events, generation-marker verified before
  completion); profile batch → `profile.batch` (per-asset children are plain
  journal mirrors — deliberately non-claimable — reconciled via
  `profile_jobs.group_id`); Update All → `agent.update_all` (children
  carry `group_id`/`parent_job_id`; parent liveness is engine
  state/lease, not a PID file).
- **API**: `POST /api/v1/jobs` (202 + `Location`; `Idempotency-Key`
  dedups in-flight → 200 replay), `POST .../cancel`,
  `POST .../retry` (terminal → 202 + linked job),
  `GET .../events/stream` (SSE-framed).  **Dispatcher fix**: route
  scan continues past method mismatches — 405 only on path-hit/
  method-miss, 404 on no path match (same-path GET/POST pairs now
  work).
- **Live UI**: `R/jobs/stream_server.R` pushes job events on the
  authenticated Shiny WS (`cops_job_stream_sub`/`_unsub`) plus a
  `cops-jobs-active` badge message; `www/cops-job-stream.js`
  subscribes WS-first, falls back to `events?after=` REST polling,
  parses SSE frames, dedups by monotonic event id, seals on terminal,
  and uses relative `api/v1/...` paths (sub-path proxies).  Detail
  cards live-patch `#cops-job-detail-state`/`#cops-job-detail-prog`
  and render the event stream; Cancel/Retry buttons gate on the
  server-side capability.
- **Tests**: `tests/test-jobs-engine.R` (claim/lease/reaper/cancel/
  retry/rollup/idempotency/chunk-resume); `tests/test-http-api.R`
  extended for the write surface + SSE; `tests/ui/seed.R` seeds three
  engine jobs; `tests/ui/verify.js` drives Cancel/Retry/live-patch/
  event rendering + the active badge.  Job-type filter merges
  `cops_job_type_registry()` names with DB-distinct legacy types
  (`cops_job_types()` — do not collapse the two: the registry is a
  spec list, the store fn returns DB strings).

### Lazy node detail + rack-scoped reads + read cache (P7–P9, 2026-09-20)

- **Lazy drawer tabs** (`R/node_ui.R::cops_node_tab_specs`,
  `R/app_server.R`): tab bodies are compute-on-select, load-once per
  drawer session, namespaced per drawer open (`node_lazy_<seq>_<slug>`)
  so a stale render cannot overwrite a different node's drawer; per-tab
  error card + Retry on build failure.  `lazy = FALSE` keeps the eager
  render for unit tests and the static retired-asset modal.
  GOTCHAS that cost a debugging cycle: (1) the lazy observer must react
  ONLY to `input$node_tabs` (isolate `node_data`/seq reads) — reacting to
  drawer-open deps assigns the output before the placeholder element is
  bound client-side and Shiny drops the value (permanent skeleton);
  (2) each lazy output needs `outputOptions(..., suspendWhenHidden =
  FALSE)` — the inactive Bootstrap pane is `display:none`, so a
  suspended output never delivers while a late tab-bind re-hides it;
  (3) the open sequence is bumped inside `node_drawer_live` itself,
  keyed on node identity — a separate observeEvent races the renderUI
  and double-renders every open.  Drawer-lifecycle additions
  (2026-09-21): (4) `node_drawer_live` itself also needs
  `suspendWhenHidden = FALSE` — while the modal is closed the output
  is unbound/suspended, so the NEXT open's bind replayed the client's
  cached value (previous node's drawer) until the fresh render swapped
  it mid-click (eaten clicks, dropped DOM state); (5) both open paths
  defer `showModal()` via `session$onFlushed(once = TRUE)` so the new
  `node_data` render is pushed before the modal binds; (6) a
  `hidden.bs.modal` listener emits `cops_node_drawer_dismissed` tagged
  with `data-cops-drawer-node` — the server clears
  `node_data`/`current_node`/`sel_data` only when the dismissed node
  still matches `current_node()`, and also stops the telemetry child
  (NULL cannot reach `observeEvent(node_data())` under `ignoreNULL`);
  (7) `topo_telemetry()` is isolated in `node_drawer_live` — a live
  node's 1 s poll must not swap the drawer DOM; live topology rides
  `output$cops_topology_main` which depends on the value itself.
- **Domain endpoints** (`R/api/routes_node_domains.R`):
  `/api/v1/assets/<id>/{hardware,sensors,network,storage,gpu,sel,topology,jobs,history}`
  — route-whitelisted segment, snapshot-subtree extraction, bounded
  indexed queries for jobs/history.
- **Rack-scoped reads**: `/api/v1/racks` (aggregate SQL) and
  `/api/v1/racks/<rack>` (`idx_inventory_rows_rack`) — one rack never
  reads the datacenter.
- **Read cache** (`R/read_cache.R`): bounded in-process LRU,
  generation-keyed natural invalidation, env limits
  `COPS_READ_CACHE_MAX_ENTRIES`/`COPS_READ_CACHE_MAX_BYTES`, counters on
  `/api/v1/metrics`.
- **ETag seeds** are per-route hooks evaluated before the handler —
  cheap 304s (`cops_route_etag` + `rt$etag`).
- **Dirty sets**: merge publishes `node_hashes.json` + `dirty.json`
  before `generation.json` (`cops_dirty_diff`, `cops_dirty_set`);
  missing hash map → everything dirty (full-rebuild fallback).
- **Jobs ledger**: the view no longer invalidates on
  `cops_session_jobs()` (flicker fix — table DOM is stable); all
  columns sort via whitelisted `COPS_JOB_SORTS`; `clear-terminal` +
  per-record `delete` endpoints are `jobs:manage` + confirm-overlay +
  terminal-only.
- **Scale bench**: `tests/bench-scale.R` (env-tunable; defaults
  10k assets/100k jobs/1M events) — synthetic only.

### Rack power regression pass (P7–P9 follow-up, 2026-09-20)

- **Root cause of the disappearing Rack View draw**: the P8 reader
  prefers `all.rds`, which preserves `NA`/`NaN`/`Inf` where `all.json`
  serialized them as `null`.  `cops_merge_local_racks()`'s
  `is.numeric()` gate let a non-finite `bmc$power_w` through and the
  rack total became `NA` — header `DRAW —`, summary `NA kW`.  The bug
  predates P8; JSON round-tripping used to mask it.
- **`cops_metric_finite()` (`R/utils.R`) is the single metric read**:
  `{value,status}` envelopes honoured (non-`ok` → NA), plain numerics
  and numeric strings pass, NA/NaN/Inf/missing all NA.
  `cops_metric_value()` (node_ui.R) delegates; `cops_power_draw_w()` /
  `cops_power_draw_status()` sit on top for chassis draw.
- **`cops_rack_power_aggregate()` (`R/rack_config.R`)** iterates the
  layout's `entry$devices` — one record per inventory row, so multi-U
  servers count once WITHOUT `is_origin` bookkeeping, and quarantined
  placements never reach it.  Both `cops_merge_local_racks()` and the
  rack API consume it — UI/API parity is structural, not coincidental.
- **Rack API carries power now**: `/api/v1/racks` rows and
  `/api/v1/racks/<rack>` include `power_w`, `power_servers_reporting`,
  `power_servers_missing`, `power_coverage`, `power_capacity_w`
  (explicit configured-PDU rating only — never site defaults); detail
  placements add per-node `power_w`/`power_state`/`power_status`.
  Missing is `null`, never `0`.
- **Rack ETag seeds BOTH inputs** (`cops_etag_seed_racks`): inventory
  revision + merged generation — a power-only publish must not 304.
  Derivations ride `cops_read_cache` under `racks:list|<rev>|<gen>` /
  `racks:detail|<rack>|<rev>|<gen>`; the snapshot node index is a bulk
  alias query (no per-row `cops_resolve_node` N+1).
- **Scoped snapshot keeps `generation_id`**
  (`cops_filter_snapshot_for_capabilities`): without it the
  `rack_summary|<gen>` read-cache key collapsed to a constant for
  cluster-scoped sessions — stale rack summaries until restart.
- **Helper moves**: `cops_rack_scalar()` → utils.R,
  `cops_rack_pdu_capacity_w()` → rack_pdu.R (API computes the same
  configured rating without loading UI code).
- **Dirty-set unchanged on purpose**: `cops_dirty_diff` hashes the
  serialized node record — `power_w` is inside the hash — so a draw
  change already marks the rack dirty via `all_nodes[[h]]$rack`.
  Regression covered in `tests/test-http-api.R`.

### Rack power live-data mapping audit (2026-09-21)

Live symptom under audit: global `LIVE RACK POWER 3.8 kW`, `17 / 430
servers reporting`, while every visible rack header showed `DRAW —`.
Conclusion: **expected sparse coverage** — the KPI and the rack
headers consume the same `view_data()` merged snapshot
(`rack_workspace_summary` sums `rack$power_*`; `cops_render_rack`
headers render those same fields), so a rack containing a reporter
cannot show `DRAW —` unless a scoped viewer stripped it (which would
zero the KPI too).  The reporters simply resolved to racks outside
the visible page.

Audit tooling added:

- `cops_power_contributors(data, local_layout)` +
  `cops_power_contributors_table(rows)` (`R/rack_config.R`) — one
  record per physical-server inventory row plus unclaimed reporters,
  with identity fields (asset_id/os_hostname/inventory_name/
  slurm_name/fqdn/bmc_ip), `resolved_as` (which canonical name form
  matched), and `resolution_status` ∈ `OK`, `INVALID_POWER`,
  `ALIAS_NOT_RESOLVED`, `DUPLICATE_IDENTITY`, `UNRACKED`,
  `NO_INVENTORY_ROW`, `RACK_NOT_FOUND`.  Diagnostic/test only.
- `LIVE RACK POWER` counts **physically racked reporters only**;
  unracked reporters are excluded from numerator and denominator but
  surface in the trace.  `N/M` denominator = racked server placements
  (`is_server` kinds; switches/PDUs/infrastructure excluded).

Two real bugs found and fixed:

- The merge's location/unracked pass resolved `device_rack` names by
  direct lookup with a dead `slurm_to_legacy` map — a node whose
  snapshot key differed from its inventory name was counted in the
  rack's draw AND listed unracked.  It now resolves through
  `cops_resolve_node()` like the aggregate does.
- `cops_rack_power_aggregate()` had no key-level dedup — two
  inventory rows resolving to one snapshot node double-counted.
  Signature is now `(devices, nodes, resolve_key)`; merge passes
  `cops_resolve_node`, the rack API passes its bulk index
  (`rcx$resolve_key`), so dedup is identical on both paths.

Header contract: `DRAW —` now always carries `0/N reporting` (and the
subtitle prints `power: no data (0/N reporting)`) so sparse coverage
is distinguishable from a broken aggregate.

### Single-profile contract + placement truth + theme persistence (2026-09-21)

Consolidated three drifted concepts into one contract each, documented
as repository skills under `.agents/skills/` (`cops-profile-contract`,
`cops-placement-truth`, `cops-theme-persistence`,
`cops-ui-data-contract`).

- **Profile registry** (`R/profile_registry.R`): `COPS_PROFILES` is the
  single classification table; `cops_profile_normalize()` is the only
  alias resolver (`compute→cpu`,
  `rack-pdu→rack_pdu`, `cluster_head→cluster-head`, …).  `auto` is a
  policy/mode token in `COPS_AGENT_PROFILES`, never a profile;
  `compute`/`custom` are never operator-facing choices.  Retired
  classifications `vm-guest`/`hypervisor`/`generic` (schema v17) fold
  to `auto` at every boundary — they are accepted only as migration
  input, never assigned.  Unknown non-blank values are preserved
  (never silently rewritten) so newer agents survive a downgrade.
  Normalization happens at enroll/heartbeat ingest,
  `agent.set_profile`, batch jobs, commission and inventory import.
  Hostname patterns never infer a profile — blank becomes `auto`.
- **UI contract**: Agents fleet table = Node | Profile | Location |
  State | Agent | …; Active Inventory carries ONE PROFILE column and
  a LOCATION column (`RACK / URu`, `Not placed` when unplaced) with
  live-agent identity badges — there is no separate Unracked surface;
  detected/effective/mode moved to the Identity card's
  `PROFILE DIAGNOSTICS` group.  Rule scope labels read "Profile"
  (`node_type`/`node_profile`/`profile` scope keys all accepted).
- **Placement truth** (`R/identity/identity_registry.R`):
  `cops_placement_exists_sql()`/`cops_asset_is_racked()` — a valid
  placement is a bound `inventory_rows` row with non-empty rack+RU,
  bound via `inventory_rows.asset_id` or exact normalized BMC-IP
  equality with `assets.agent_bmc_ip` — never hostname/alias.
  `assets.inventory_state` is a stale cache — unracked scope, the
  commission search and `cops_inventory_state_counts` all use the
  predicate.  Live sync (`cops_inventory_live_sync()`) refreshes
  `inventory_rows` after each committed write, mirrors rack/ru/height
  onto bound assets, and repairs stale `inventory_state` mirrors; a
  bound row without rack+RU is inventory membership, not a location.
  `cops_inventory_derive` binds `agent_asset_id` by the same
  normalized BMC key.
- **Theme persistence** (`R/color_scheme.R`): canonical section
  `color_scheme$profiles`; load migrates `profiles → node_types →
  colors$hardware → defaults`, save emits `profiles` only.  Palette
  hues are name-anchored per key (registry additions never shift stored
  colors); preset comparison normalizes alias keys/hex case/list order
  so a saved preset never degrades to `custom`.  Fixed the same-mtime
  `cops_load_clusters()` cache returning the pre-save config
  (`cops_save_clusters` bumps `.cops_clusters_cache_mtime`), which had
  reverted saved themes on reload.  `custom`/`unknown` remain editable
  fallback colors; `auto` is never a color row.  `cops_profile_color()`
  / `cops_profile_palette()` are canonical; `cops_type_color()` /
  `cops_node_type_palette()` remain deprecated aliases.
- **Location**: `/api/v1/assets` rows carry a server-resolved
  `location` (`KH03 / U05` from the bound inventory row, else `Not placed`)
  rendered as the Location column.
- **Registry centralization**: all profile token tables live in the
  registry — `COPS_PROFILE_IMPORT_SYNONYMS` (loose inventory-file
  spellings like `server`/`node`/`sw`/`verticalpdu`, never honored at
  service boundaries), `cops_profile_is_managed()` (server/headnode/
  storage kinds + `auto`), `cops_profile_is_infra()` (non-NA `infra`),
  and the derived vectors (`COPS_PROFILE_KIND`, `COPS_RUNTIME_PHYSICAL`,
  `COPS_INFRA_CLASS_MAP`, `COPS_TYPE_PROFILE`).  The importer's
  `synonyms` map, the validator's `COPS_INVENTORY_PROFILES`/
  `is_managed`/`is_infra` lists, `cops_inventory_profile_normalize`'s
  spellings and `rack_config.R`'s four literals were deleted in favour
  of registry delegates; `tests/test-profile-contract.R` greps for
  re-declared token maps.  Canonical keys always pass through
  (`headnode`→`headnode`, `switch`→`switch`), and `auto` can no longer
  overwrite a physical `profile` cell through `COPS_RUNTIME_PHYSICAL`.
  The nine standalone `bin/` collection/inventory scripts and
  `bin/cops-validate-inventory` source `profile_registry.R`.

### GPU auto-detection hardening — detector v3 (2026-09-22)

`agent/cops_agent/profile_detect.py` was treating `nvidia-smi` as a
boolean presence flag only — when sysfs PCI or lspci evidence was
unavailable/incomplete on H100/H200/DGX systems, the GPU candidate set
could collapse to `cpu`.  Detector v3 makes GPU evidence
multi-provider:

- **Providers** (priority): numeric sysfs PCI → numeric `lspci -Dn` →
  `nvidia-smi -L` + `--query-gpu` CSV → `/proc/driver/nvidia/gpus` →
  NVIDIA DGX/HGX DMI platform → textual lspci fallback.  Dedup by
  normalized PCI bus ID (`norm_pci_bus`: `65:00.0`, `0000:65:00.0` and
  `00000000:65:00.0` are one address), then UUID.
- **Gate**: compute vendor (NVIDIA `0x10de`, AMD `0x1002`) AND
  display/3D/processing-accelerator PCI class — vendor alone is never
  evidence (NVSwitch/bridges/NICs excluded); Matrox/ASPEED remain
  `display_devices`.  A DGX platform classifies `gpu` even without PCI
  inventory and reports `gpu_pci_inventory_unavailable`.
- **Failure semantics**: all-providers-failed ⇒ `probe_failed` +
  confidence `low` (hysteresis protects a known-GPU node); broken or
  absent driver never demotes PCI hardware.
- **Precedence**: `gpu` now outranks `storage` — an 8×H200 DGX with
  full NVMe bays is `gpu`.
- **Migration**: `DETECTOR_SCHEMA_VERSION = 3`
  (`detector_v3_gpu_evidence_h200_dgx`) — persisted v2 detected/
  effective/candidate state is invalidated at startup, identity and
  operator locks survive, live detection re-runs; no manual profile
  action needed.  `profile-detect --json` now reports `winning_rule`
  and a `gpu` evidence summary (count/models/sources/probe failures).

### Sign-in + landing fast path (P10, 2026-09-23)

- **Auth context**: `cops_auth_user_context()` /
  `cops_auth_session_context()` / `cops_auth_login_ctx()` in
  `R/auth_core.R` do one `getent`, one `id -nG`, one shared auth-DB
  open per login/restore (was 2+2+~5).  `cops_user_access_state()` takes
  a `con` arg; `cops_password_verify_rows()` verifies from a fetched
  row.  `cops_auth_login()` signature unchanged — the context is an
  attribute on the returned token.
- **Stable asset versions**: `cops_asset_version()` (`R/cache.R`) =
  `mtime:size` — no more per-second `?v=` busts.
- **Minimal login bundle**: HEAD ships design-system/styles/theme +
  `cops-assets.js` only; `window.COPS_ASSET_MANIFEST` drives the
  post-auth common bundle and `tabshown`-lazy feature bundles
  (network-topology.js, docs.js, report-center.js, config.css …).
- **Shell-first render**: `authenticated(TRUE)` after ctx attach;
  `session$onFlushed` sends `cops:ui-ready{authenticated:TRUE}` →
  splash marks `cops_authenticated_shell` and drops.  Job-stream wire,
  `cops_agent_server("agent_mgmt")` (behind `agent_mgmt_ready`),
  retired polling, and the network model
  (`network_structure_id = ""` until the tab opens) are all deferred.
- **Lazy tabs**: hidden `tabPanel` bodies are `uiOutput` placeholders
  `req()`-gated on `input$main_nav` (Config also on `config:view`).
- **Landing**: `GET /api/v1/landing` = `cops_landing_summary()` —
  registry aggregates + `cops_cache_read_cached()` (cache-hit-only,
  never parses `all.json`).  `rack_view` shows `cops-racks-skeleton`
  until deferred hydration, then `cops:first-rack-paint` marks the
  browser timeline.  Full ~50 MB snapshot is off the landing path.
- **Verify**: `tests/test-login-landing-performance.R` (invariants +
  100-login bench with getent/id counters),
  `bin/cops-ui-verify --login` → `tests/ui/login-landing.js`
  (Playwright; 9 checks incl. session restore), `GET /api/v1/landing`
  in `tests/bench-scale.R`.

### BMC-key live inventory synchronization (2026-09-22)

Retired the hostname/alias-based identity-reconciliation service
(`R/services/identity_reconcile.R` deleted; `identity.reconcile` job
type and its handlers removed) and the separate Unracked Assets
surface (`R/unracked_ui.R` deleted).  Live agent→inventory binding is
now a single mechanism:

- `cops_inventory_live_sync()` (`R/inventory_live_sync.R`) binds every
  live agent to `racks.csv` rows by exact normalized BMC IP
  (`agent_bmc_ip`, supplied out-of-band — the agent runs no in-band
  probe; `cops_bmc_ip_normalize()`, moved to `R/utils.R`).  Operator-owned
  fields (rack/RU/height, `bmc_user`/`bmc_check`) are never mutated;
  hostname/profile update to live truth; offline/manual rows are
  untouched; live agents with no BMC match are appended unplaced.
  Sync is dirty-marked by heartbeat/enroll/profile writes and runs
  coalesced on the maintenance tick
  (`COPS_INV_SYNC_MIN_INTERVAL` = 30s); it writes only via
  `cops_inventory_write()` on real content change (`.prev` backup,
  `identity_history` + audit journal), and audits BMC collisions
  (freshest heartbeat wins).
- Placement truth stays `inventory_rows`: `cops_placement_exists_sql()`
  / `cops_asset_placement()` bind via `inventory_rows.asset_id` or
  normalized BMC equality — never names.  `assets.inventory_state`
  remains a stale cache; every unplaced reader (API `scope=unracked`,
  landing/dashboard counts, commission search) uses the predicate.
- Active Inventory is the single inventory table: LOCATION column
  (`RACK / URu`, `Not placed`), one PROFILE column, live-agent badges,
  placed/not-placed filter.  Commission uses a bounded row search
  (`cops_inventory_unplaced_search`) instead of an embedded picker;
  placed assets are never offered.
- `tests/test-inventory-live-truth.R` covers upsert-by-BMC, placement
  preservation, offline rows, appends, no-change no-write, collisions;
  `tests/ui/verify.js` verifies the new surface end-to-end (227/227).

### Canonical profile registry cleanup (2026-01-24)

Final consolidation of the profile contract: 20 canonical profiles
(`auto` policy + 19 stored keys), one registry
(`R/profile_registry.R`), one vocabulary everywhere.

- **Registry**: `COPS_PROFILES` gains `ups`, `environmental`,
  `cooling`; drops canonical `login`/`headnode`/`switch`/
  `infrastructure`.  Exact operator-facing labels (`pdu` = "Vertical
  PDU", `rack_pdu` = "Rack PDU").  `auto` stays a detection policy —
  never stored; custom/commission/edit paths reject it as a resolved
  profile.  `agent` capability is explicit per profile — infra keys
  (`network`, `pdu`, `rack_pdu`, `ups`, `environmental`, `cooling`,
  `oob` telemetry) never appear in the Target Agent install selector.
- **Boundary aliases** (`COPS_PROFILE_ALIASES`):
  `login→cluster-login`, `headnode→cluster-head`, `switch→network`,
  `compute→cpu`, `verticalpdu→pdu`, `horizontalpdu`/`rack-pdu→rack_pdu`,
  plus `cluster_head`/`cluster_login`/`vm_guest` spelling variants
  (`vm_guest`/`hypervisor`/`generic` fold to `auto` — retired, never
  operator-facing).
  Honored at import/enroll/set-profile/migrate only — never operator
  selectors.  `infrastructure`/`infra`/`auto` are deliberately
  unresolvable (`COPS_PROFILE_UNRESOLVABLE`) — imports flag them, the
  migrate tool resolves them from evidence.
- **Geometry kinds renamed**: `RACK_KINDS`/`COPS_RACK_KINDS` now
  `server/head/storage/network/device/pdu/rack_pdu` — derived from
  profile via `cops_kind_from_profile`, never a second vocabulary.
- **Frontend**: `www/cops-paged-table.js` dropped its local
  profile-label map; labels come from the server (`profileLabels =
  cops_profile_label_map()` in both paged-table configs) with a
  title-case fallback for forward-compat tokens only.
- **Agent**: `PROFILES` = canonical set; `PROFILE_ALIASES` normalizes
  legacy `agent.yml` values at load; `setup` default and self-heal
  re-enroll use `auto`; `agent.set_profile` validates against the
  canonical set + aliases; `ROLE_PROFILE` collector names (`compute`,
  `login`, …) are internal plumbing, not profile keys.
- **Inventory migration**: `bin/cops-inventory-migrate profiles
  [--check|--apply]` → `cops_inventory_migrate_profiles()`
  (`R/inventory_migrate.R`) — runs through `cops_inventory_mutate()`
  (lock + live-truth overlay + validation + timestamped backup +
  atomic write + audit), idempotent, preserves row count/placement,
  groups old→new counts.  Legacy `infrastructure` rows resolve by
  evidence order: `snmp_assets.csv` class → `rack_pdus.csv` bay →
  registry `physical_profile` → bay-shaped RU → else preserved +
  flagged for operator review.  `--apply` refuses non-canonical
  inventory paths (write path refreshes the production
  `inventory_rows` projection).
- **Reports/theme**: report classification and rack/PDF legends are
  registry-derived; stored palette keys migrated
  (`headnode→cluster-head`, `rds→storage`, `switch→network`,
  `infrastructure→` successor hues `ups`/`oob`) — hues preserved.
- Tests: `test-profile-contract.R` (canonical set/order/labels,
  auto-policy, alias table, no shadow maps, no stored `auto`),
  `test-inventory-profile-migrate.R` (aliases, evidence resolution,
  review flagging, idempotency, fixture isolation), plus rack-PDU and
  live-truth suites.  `config/racks.csv` (311 rows) was already
  canonical — `config/racks.csv*.bak` files are historical artifacts,
  intentionally untouched.

### Full-system consolidation pass (2026-10-18)

Deep review + implementation across API, notifications, updates,
profile/inventory, login-node workloads, and performance.  Details:
`docs/review/full-system-consolidation-review.md` and
`docs/review/full-system-verification.md`.

- **API mutation guards** (`R/http_api.R`): after auth+authz, before
  the handler — `413` past `COPS_API_MAX_BODY` (1 MiB default,
  `cops_api_body` caps its rook-stream read at limit+1 so absent/
  understated length can't bypass), `415` for non-JSON mutation
  bodies, `429` + `Retry-After` past `COPS_API_MUTATE_LIMIT`/
  `COPS_API_MUTATE_WINDOW` (120/60 s default) counted per-user AND
  per-source-IP in the auth-runtime sliding window (fails open on
  store error — authz already ran).
- **API Health** (`R/read_models.R`, `R/api_health_ui.R`):
  `cops_api_metrics_payload()` returns route stats + dependency
  probes (registry DB, auth runtime, collector snapshot, outbox
  backlog) + active limits; served at `GET /api/v1/metrics`
  (`config:admin`) and rendered in Config → API Health.
- **Agent Updates workspace**: one channel/policy authority —
  release/channel/policy selectors, eligibility counts, preview,
  per-agent progress, retry/resume, rollout, history.  Update
  completes only on verified post-install recovery.
- **Notification rule editor**: structured selectors (metric
  registry, clusters, nodes, racks, profiles, services, operators,
  severities, recipient groups, event categories), typed thresholds
  with units, guided stepper, diagnostics (last eval/event/delivery/
  next run), Templates tab with preview + gated test email.  Same
  engine/DB/outbox — no second dispatcher.
- **Users & Workloads** (`R/workload_*.R`): login-node workload
  policy engine (CPU/mem/long-run/accelerator/AI-signature kinds,
  per-node+per-profile scope, per-user aggregation, allowlists,
  persistence/recovery/cooldown, severity, dry-run, expiring
  exemptions).  Findings enter the event → incident → outbox
  pipeline via `workload.*` categories — detection-only, never
  kills.  Dedicated capabilities (`workload:*`) + audit.
- **Profile diagnostics**: Identity card PROFILE DIAGNOSTICS shows
  detected profile, confidence, `profile_mode`, `profile_source`,
  `profile_previous`, `detector_schema` (+stale marker), expandable
  evidence.  `detection_gpu` flows agent → enroll/heartbeat →
  `detection_json`.
- **Inventory editor** (`R/inventory_edit.R`): profile/rack
  dropdowns (blank placeholder, `__new__` rack sentinel), RU/height/
  bmc_user/bmc_check fields, ownership captions, staged save →
  `cops_browser_confirm()` diff preview → nonce + in-lock snapshot
  re-check → `cops_inventory_mutate()`.  Live rows render identity
  fields as static text; `CONFLICT:` reopens with canonical values.
  Per-row History via `cops_audit_recent()` (bounded 256 KiB tail).
  New capability `inventory.row.edit` (`inventory.commission`).
- **Perf pass**: session-touch write coalescing (60 s), 5 s
  capability memo + one-slot auth-config memo (numeric-epoch
  stamps), schema v14 indexes (`idx_inventory_rows_asset`,
  `idx_inventory_rows_complete`, `idx_jobs_list_default`),
  vectorized frame→JSON transforms, rack node-index long-form table,
  dirty-diff on serialized JSON.  p50 at 2k assets: /assets 127→27,
  not_placed 296→28, /jobs 105→42, /landing 225→38, /racks cold
  1514→411 ms; flat scaling to 10k.  See
  `docs/backend-performance.md` P11.
- **Topology**: LLDP volatile keys stripped from fingerprints (no
  rebuild on metric churn), per-interface/host evidence freshness
  (`stale`/`evidence_state`/`host_evidence`), evidence chips,
  keyboard + ARIA on expand/collapse.
- **DataTables invariant**: empty DT renderers return named-column
  zero-row frames — `data.frame()`/`NULL` serializes `{x:null}` and
  poisons `Shiny.bindAll` for later outputs (recorded in AGENTS.md).
- **Deployment backup** (`bin/cops-deployment-backup`): worktree tar
  retries once on mid-read churn; dir copies fall back to a
  per-entry walk skipping transient sqlite `-wal`/`-shm`/`-journal`
  and vanished entries; manifest verification names mismatching
  files.  `tests/test-deployment-tools.R` sweeps day-old
  `Rtmp*/cops-deploy-*` dirs at startup (leaked trees once filled
  `/` to 100%).

### Update-All consolidation + metric-integrity pass (2026-10-22)

- **Update-All has one implementation**: `cops_svc_agent_update_all`
  submits the `agent.update_all` engine parent job (idempotency key
  dedupes repeated clicks); the detached `agent-update-all-run` worker,
  `upd-all-*` journal protocol, `COPS_AGENT_UPDATE_ALL` /
  `agent_update_all` gate, and the `/proc` liveness probe are deleted.
  `cops_svc_agent_update_all_status` reads the engine row; a legacy
  `upd-all-*` row still "running" reports INTERRUPTED.
- **Eligibility has two semantics, one authority** (`agent_release_policy.R`):
  `manual` (operator dispatch — single update + Update-All; the `fleet`
  token folds to it) excludes only `no_agent`/`status_ineligible`;
  `rollout` (unattended sweep) keeps `policy_pinned/manual/notify`
  + `already_current`.  An explicit command is itself the policy —
  pinned assets and same-version nodes still dispatch (Update-All is a
  clean reprovision; the node-side stager decides ALREADY_CURRENT vs
  repair).  `plan$counts$current` reports already-at-target count.
- **PACKAGE_NOT_FOUND root cause + fix**: `pip-repo.conf`'s embedded
  install-time repo key had expired (2026-09-20) and the conf/agent.yml
  edge could be stale; the dispatch body now carries `edge_ip` (the
  install-proven management address from heartbeat `network_json`) on
  all three dispatch routes (update-agent, update-updater,
  set-profile).  Node-side plumbing already existed — `_env_with_index`
  rewrites `PIP_INDEX_URL` to the pin and `_default_fetch` adds
  `--resolve`; jobs.py validates the IPv4 shape into the env file.
  The fresh per-dispatch repo key re-keys the recorded index URL.
- **Memory 0.0% fix**: `cops_derive_node_metrics` now derives
  `os$memory_pct` from the `free(1)` total/available counters
  (`hardware$memory_mb`, ssh domain) ahead of the IPMI SDR reading —
  145 nodes carried a real recorded `MEM Usage | 0 percent` from a dead
  Dell iDRAC SDR while OS counters showed ~6.6%.  Order: current agent
  >0 → counter-derived → SDR → stale agent → unavailable.  Stale ssh
  still yields explicit status, never a number.
- **Sanity check**: new `Node-card metric integrity` section audits the
  merged snapshot — every `ok` envelope carries a finite value,
  counter-disproven memory zeros are FAIL, missing CPU/memory/GPU
  readings on collected nodes are WARN.  65 PASS / 0 FAIL on the live
  snapshot.

### Jobs Ledger parent/child integrity (2026-10-23)

- **Production incident**: two `agent.update_all` parents sat
  `cancelling` forever with zero ledger children.  Root cause found in
  `audit.log`: `job_records_clear` (the Jobs tab "Clear finished"
  button) purged *every* terminal row — including `upd-*` mirror
  children of still-running parents — then the operator cancelled the
  parents.  `cops_jobs_parent_refresh` early-returns on zero children
  and `cops_jobs_refresh_waiting_parents` only visits parents that
  *have* children, so nothing could ever seal them.
- **Purge guard**: `cops_jobs_purgeable_where()` (job_store.R) is the
  shared predicate — terminal rows are purgeable only when they have
  no non-terminal parent.  Applied to `cops_jobs_clear_terminal`,
  `cops_jobs_retention`, and `cops_jobs_journal_compact` (all three
  delete paths).
- **Self-heal**: `cops_jobs_parent_refresh` on zero children now calls
  `cops_jobs_parent_recover_children` — looks up the parent's
  `job_type`, and for `child_resync` spec types rebuilds mirror rows
  from the authoritative ledger (`agent.update_all` →
  `cops_agent_update_journal_sync` over registry `update_jobs`;
  `profile.batch` → `cops_profile_job_journal_sync` over
  `profile_jobs`), then rolls up normally.  A `cancelling` parent with
  truly no children seals `cancelled`; `queued`/`running` are left
  alone (handler may still dispatch).  Mirror rows are
  INSERT-OR-REPLACE keyed on job_id — resync is idempotent.
- **Sweep reach**: `refresh_waiting_parents` unions child-parents with
  non-terminal `child_resync` job_types, so the 15s worker pass
  repairs already-stale parents without waiting for a child write.
- **Diagnostics**: `cops_agent_update_journal` and
  `cops_profile_job_journal_mirror` still never fail the caller, but a
  mirror failure now emits `[jobs] … mirror failed` to the log.
- **Verified on a production copy**: replaying the sweep over a copied
  jobs.sqlite rebuilt all 8 `upd-*` children for the two stale groups
  (`failed` + `[PACKAGE_NOT_FOUND]` detail preserved) and sealed both
  parents `cancelled` — exactly the repair the live DB needs on the
  next worker run.

### Update-All fanout UI lag fix (2026-10-23)

- **Incident**: during a 313-asset Update-All (~8 min serial dispatch)
  the whole software lagged.  Two mechanisms: (a) every agent-detail
  view + the 2.5s job-status poll ran
  `cops_agent_update_jobs_refresh` **synchronously on the serving
  path** — per-open-job agent HTTP at 8s timeouts × route candidates
  against agents mid-reinstall (dark) → ~24s+ stalls on the single
  Shiny event loop → all sessions froze; (b) worker-side write
  amplification — ~4 mirror writes/asset each running a 5-statement
  journal compact plus a full child-scan parent refresh.
- **Bounded interactive reconcile**
  (`cops_agent_update_jobs_refresh(interactive = TRUE)`): heartbeat /
  registry evidence is evaluated BEFORE any agent HTTP — a job the
  heartbeat already proved completes with zero probes.  Interactive
  probes use `timeout = 3L` under a `COPS_AGENT_PROBE_BUDGET_S` (5s)
  wall-clock budget threaded through `cops_agent_fetch_first`'s
  new `budget_s` deadline, and an asset whose probe round produced
  zero contact cools off for `COPS_AGENT_PROBE_COOLDOWN_S` (15s) —
  repeated polls serve registry state.  `interactive = TRUE` wired
  into `cops_svc_agent_get` + `cops_svc_agent_update_status` (the two
  serving-path callers); `cops_agent_update_jobs_reconcile` (daemon)
  keeps `interactive = FALSE` — full timeouts, no cooldown, it stays
  the authoritative reconciler.
- **Deferred parent rollup**: `cops_jobs_parent_defer /
  _is_deferred / _flush / _undefer` (engine.R) — `agent.update_all`
  and `profile.batch` defer their own parent across the
  `cops_run_chunked` loop; `cops_agent_update_journal` +
  `cops_job_child_write` skip the per-write refresh while deferred;
  `on_chunk` + `on.exit` flush replay the rollup per chunk + once at
  end.  Reconcile-path mirrors are never deferred → the last terminal
  child still seals the parent immediately.
- **Journal compact throttled**: `cops_jobs_journal_compact` now runs
  via `cops_jobs_journal_compact_throttled` —
  `COPS_JOBS_JOURNAL_COMPACT_MIN_S` (60s) per process instead of per
  write.  Housekeeping cadence, not correctness.
- **Pre-dispatch wedge fixed**: a child killed in `PREFLIGHT` has
  `dispatched_at = NA` — `%||%` only coalesces `NULL`, so the
  reconciler produced `age = Inf`, every timeout branch stayed
  unreachable, and the child + parent sat non-terminal forever (the
  production `ae98bd6778` parent wedged this way for ~1.6h until the
  fix sealed it `completed_with_errors` at 313/313).  Both
  `cops_agent_update_jobs_refresh` and
  `cops_agent_profile_jobs_reconcile` now fall back to `created_at`
  on an `NA` `dispatched_at`.  Regression-covered in
  `tests/test-agent-update-flow.R`.
- **Reconcile drain raised**: daemon reconcilers now visit 200 assets
  per pass (was 32) — evidence-first ordering makes heartbeat-proved
  assets free, so the asset cap, not probe cost, was the drain limit
  during a fleet fanout.  `budget_s` still bounds wall-clock.
- **Also found**: `cops_agent_verify_update` (the 300s poll loop) is
  dead code — zero callers — left in place, flagged.

### One-line install command + DNS-less /etc/hosts pin (2026-10-23)

- **Merged install line**: `cops_agent_install_commands` now renders
  ONE line — `{ curl -fsSL http://<name>:<port>/cops-agent.sh || curl
  -fsSL http://<ip>:<port>/cops-agent.sh; } | sudo bash` — the braced
  `||` group feeds one pipe, so a failed name fetch falls back to the
  management IP without ever delivering an empty script to bash.
  `cmds$hostname` carries the merged line; `cmds$direct_ip` keeps the
  IP-only form; Agent Management renders one block.
- **Tagged /etc/hosts pin (reverses the prior never-touch rule)**:
  `cops_hosts_sync()` in `packaging/agent-repo/install.sh` appends
  `<PIN_IP> <names> # cops-agent` ONLY when the name has no resolution
  at all — a working resolver is never shadowed.  Refresh is
  strip-then-probe: the tag is removed before re-checking so a healed
  resolver drops out of the pin; still-unresolvable names re-pin to
  the CURRENT proven edge IP.  `COPS_HOSTS_FILE` overrides the path
  for tests.  Names covered: `_HHOST` (post-begin HTTPS edge),
  `MGMT_FQDN`, `MGMT_NAME`, `MGMT_HOST`.
- **Runtime maintenance**: `heartbeat.py:_sync_mgmt_hosts_pin` runs
  each beat — appends the record when the configured edge name does
  not resolve, rewrites it when the proven `edge_ip` moves, and never
  writes when unchanged (no churn).  The agent never needs the record
  itself (edge_ip per-request pin); it exists for every other consumer.
- **Tests**: `test_install_modes.R` (merged shape, pin confinement +
  conditional guard assertions), `test_agent.py` (MgmtHostsPinTests),
  `test-bootstrap-integrity.R` (merged contract), `verify.js`
  (single rendered command, length bound 120→170).

### Fast-cycle reconcile, label-affinity fix, name authority (2026-10-23)

- **Fast-cycle reconcile (`update-sweep-active` flag)**: `rollout-tick`
  only ran at the end of a node cycle (30min `cycle_min`) — and node
  cycles skip whenever `agent.json` is fresh, so during a fanout the UI's
  own polls starved the reconcile pass and finished children sat
  `DISPATCHED` up to a full cycle.  Now `cops_agent_update_job_create` /
  `cops_profile_job_write` arm `<cache_dir>/update-sweep-active`, and
  `bin/cops-refresh` runs `bin/cops-collect reconcile-tick` on every
  ~2min pass while the flag exists.  Reconcile (daemon mode — full
  timeouts, evidence-first) re-derives and clears the flag when nothing
  is open.  Ring advance still lives in `rollout-tick` on the node
  cycle — rollout pacing unchanged.  Files: `R/services/
  agent_update_service.R` (flag path/arm/sync + reconcile calls),
  `R/agent_store.R` (arm at job create), `bin/cops-collect`
  (`reconcile-tick` mode + arg whitelist), `bin/cops-refresh` (flag-gated
  call after the Slurm cycle).
- **"Unplaced" mislabel — SQLite type-affinity bug**: the label CASE in
  `R/read_models.R` compared `COALESCE(in_inventory,0) != 1` — the
  column is TEXT ('1'), and COALESCE drops the column's TEXT affinity so
  `'1' != 1` evaluated TRUE → every live placed asset overlaid
  "Unplaced" (251 rows live).  Direct column compares
  (`WHERE in_inventory = 1`, `asset_lifecycle.R:147`) DO get affinity and
  were always correct.  Fixed with `COALESCE(CAST(col AS INTEGER),0)` —
  same for the `inventory_present`/`retired-in-inventory` branch that
  never could fire.
- **Operator asset name wins display** (`inventory_name` > canonical >
  os_hostname): the agent-reported canonical hostname previously led
  every display chain — fleet `Node` column (`www/cops-paged-table.js`),
  the `hostname` sort key + name list (`R/read_models.R`), the
  `inventory_rows.hostname` projection feeding the Nodes table and
  `racks.csv` export (`R/identity/identity_registry.R`), the BMC-assign
  modal + pending-assets table + history snapshots
  (`R/app_server.R`, `R/agent_ui.R`, `R/asset_lifecycle.R`), and the
  workload exemption picker (`R/workload_ui.R`).  All now lead with
  `inventory_name` (operator-authored); `canonical_hostname`/
  `os_hostname` remain agent-owned identity facts, still drive routing
  and search aliases, and still appear in the Identity card.
- **`cops_inventory_derive` hostname overwrite removed**
  (`R/rack_config.R`): a bound live agent whose `os_hostname` differed
  from the row had `frame$hostname` rewritten to the agent's report —
  silently renaming operator rows in the Nodes table AND exported
  `racks.csv`.  Rows now always keep their configured name.
- **`cops-updater` lazy `edge_ip` reload** (`agent/cops_updater/server.py`
  `Handler._edge_ip`): dev-era daemons cached `AgentConfig` at startup;
  nodes where the agent persisted `edge_ip` *after* `cops-updater`
  started (install ordering race, observed on the class* segment) served
  `EDGE_IP=""` on every staged job → pip fetch hit an unresolvable
  `pip-repo.conf` index hostname → `PACKAGE_NOT_FOUND`.  Resolution is
  now body `edge_ip` → cached cfg → one-shot `_load_cfg()` reload that
  patches `cfg.edge_ip` in place.  Live repair for already-deployed
  dev21 daemons: `systemctl restart cops-updater` re-reads
  `/etc/cops-agent/agent.yml` (which already carries
  `edge_ip: 192.168.223.215`) — no code push needed.
- **Tests**: `test_agent.py` gained
  `test_edge_ip_body_wins_then_cfg_then_lazy_reload` (precedence,
  malformed-value rejection, cfg adoption, empty case).
- **`EDGE_IP` export bug — the real `PACKAGE_NOT_FOUND` root cause**
  (`agent/cops_updater/jobs.py` `_UPDATE_SCRIPT`): the transient-unit
  wrapper sourced the job env file with a bare `.` — shell-local
  assignments, never exported, so `EDGE_IP` never reached the stager's
  `os.environ` and `_env_with_index` never rewrote the index host.
  `REPO_KEY` survived only via its `--repo-key` arg.  Every wheel
  ≤1.1.0/dev24 carried this; invisible on segments where the index
  hostname resolves, fatal where it doesn't.  Fixed with `set -a`
  around the source; regression test runs the real wrapper script and
  asserts the child env receives `EDGE_IP`.
- **Canary protocol + ring rollout fully removed (2026-10-23)**: no
  blessed nodes — the `compt340/344/349` sequence is gone from
  `global_rules.md`, `AGENTS.md`, `RULE.md`.  (The one-approved-node
  live-validation gate that followed was itself later superseded —
  there is no live verification gate now.)  Runtime `canary` folds deleted
  from `cops_update_policy_normalize` (unknown → `manual`) and
  `cops_svc_agent_policy` (rejected outright).  The v18 channel/policy
  migration is deleted too — stored legacy values are inert (channel
  is never read; an unknown stored policy normalizes to `manual`).  The
  profile-derived ring system (`COPS_UPDATE_RINGS`,
  `cops_update_ring_for`, per-ring fleet-plan columns, ring-paced
  rollout ticks, ring KPIs) is replaced by a flat sweep —
  `rollout-tick` dispatches up to `max_dispatch` pending assets per
  pass in hostname order.
- **`1.2.0` published + registered (2026-10-23)**: carries the
  `EDGE_IP` export fix + `_sync_mgmt_hosts_pin`; `latest` resolves it.
  The interim `1.1.0.dev25` build was re-cut as the `1.2.0` semver —
  dev25 wheels removed from the index, its release row RETIRED.
  (wheels ∩ releases-table rule — registration is what makes a
  published wheel the Update-All target).  `cops` node + the 5 extra
  NODNS hosts (`gpu036t`, `hpc11`, `hpc-db2`, `hpc-ww2`,
  `markov3-trnsfer`) pinned + updated.
- **gput051 BMC collision fixed (2026-10-23)**: `sanity-check` flagged
  `gput051`/`gput052` sharing `192.168.180.61`.  Root cause: gput051's
  BMC channel 1 was statically set to `.61` while its channel 8 held
  the correct `.60` (fleet convention: both channels = `180.<os
  octet>`).  `ipmitool lan set 1` realigned it, agent re-detected,
  `cops_asset_bmc_assign` stamped the operator value.  Sanity green.
- **Live repair 2026-10-23 (34 class-segment nodes)**: `pip-repo.conf`
  index host `hpcmgmt1t` does not resolve on that segment — appended
  `192.168.223.215\thpcmgmt1t # cops-agent` to `/etc/hosts` on the 34
  reachable NODNS nodes (identical to `cops_hosts_sync` semantics:
  conditional, tagged, idempotent), then re-dispatched `1.1.0` per
  node.  All 34 `COMPLETED` with `agent_version=1.1.0` verified by
  post-update heartbeat.  Chicken-and-egg note: nodes on the broken
  dev21 wrapper could not fetch *any* wheel — the pin breaks the
  deadlock because it makes the index hostname resolve without needing
  the `EDGE_IP` rewrite.  Remaining `PACKAGE_NOT_FOUND` nodes
  unreachable via SSH (class24t, classc014t, classc030t-32t + 7 infra
  hosts) need the pin applied by other means (reinstall or console).

## Important files

| Path | Purpose |
|---|---|
| `AGENTS.md` | Repository/agent constraints and architecture migration rules |
| `app.R` | App/UI bootstrap |
| `R/app_server.R` | Server behavior/action orchestration |
| `R/api_client.R` | API/exporter/BMC/console client helpers |
| `R/collect.R` | Collection orchestration/parsers/merge |
| `R/services/` | Service boundaries |
| `bin/cops-exporter` | Native node/head HTTP exporter |
| `bin/cops-collect-http` | Default fleet HTTP collector |
| `bin/cops-collect` | Dispatcher |
| `bin/cops-refresh` | Background refresh |
| `bin/cops-api` | Loopback backend façade |
| `docs/data-acquisition.md` | Canonical transport/command map |
| `docs/api-migration.md` | Migration state/remaining cleanup |
| `tests/test-api-first-migration.R` | API-first regression tests |

## Before changing collection architecture

1. Inspect current source rather than relying on historical comments.
2. Identify whether the change belongs to NodeProvider/exporter, SlurmProvider, BmcProvider, or future SnmpProvider.
3. Keep execution local to the data owner when practical.
4. Keep fallback explicit and observable.
5. Preserve independent source timestamps/failures.
6. Update documentation and regression tests in the same change.

Minimum focused tests:

```bash
Rscript --vanilla tests/test-collection.R
Rscript --vanilla tests/test-api-first-migration.R
Rscript --vanilla tests/test-power-safety.R
Rscript --vanilla tests/test-docs.R
```

### Production deployment — 2026-11-04 23:30 EST, cops-mgm1

User-authorized deploy onto `cops-mgm1` (the active prod node; mgm2/3
carry checkouts but no shiny unit — untouched).  Method per the Oct-25
procedure: hash-compared the full `R/`+`www/`+`app.R` surface between
`/opt/COPS` and HEAD — exactly 6 files diverged — then installed
candidates with rollback copies at
`/var/backups/cops/manual-20261104-233014/`:

`R/http_api.R`, `R/api/routes_users.R`, `R/api/routes_workloads.R`,
`R/workload_policy.R`, `R/services/workload_service.R`,
`www/cops-paged-table.js` — all sha256-verified == `95c9f2d2`.

`systemctl restart cops-hpc-ops-shiny` → PID 3591284, active, listening
127.0.0.1:3838, clean journal (benign loadcmp/locale warnings only).
Smoke: login 200; served `cops-paged-table.js` hash == deployed;
anonymous `/api/v1/assets`+`/api/v1/metrics` → 401 with `X-Request-Id`/
`no-store`/`nosniff`; deployed source contains `scoped_latest` +
`not_implemented`; tunnel + edge (python3 :443 → 200) healthy.
Residual observations — resolved 2026-11-05: `www/brand/*` synced to
mgm1 (rsync `-a`, backup-dir same path; `www/favicon.ico` sha256
`0eda1a79` == HEAD).  `R/identity_correlation.R` removed — it was a
pre-move top-level leftover absent from HEAD; the live referenced
module `R/identity/identity_correlation.R` verified intact +
sha256-matched (`a542820b`) before removal, backup kept at
`identity_correlation.R.bak`.  Post-hygiene full-surface recount:
**0 drift** vs HEAD.  Stage dir `/tmp/cops-deploy-stage` removed.

Registry truth check (read-only, same session): `hpc5`–`hpc8` each
carry a dead `merged` row (agent 1.2.1, `last_seen` NULL) beside the
live `registered` row (1.3.3, heartbeating).  Latest
`workload_samples` for all four: `ok=1`, ~2 min old — the sweep
reaches live agents and the earlier STALE chips predated the fix.
`compt390`–`compt394` show `registered`+`inventory_only` pairs; one
hostname-less `slurm_only` pair exists.  `cops-serve` showing
`activating` on mgm3 is **by design**: the single-writer lease is
held by cops-mgmt1 and the unit parks until failover — not a fault.

Crashwatch fix (2026-11-05 ~04:45Z, `ee263982`): dead-code sweep
`e245a75f` gutted module-local plumbing in `cops_user_dir_server` —
removed `selected`/`refresh` reactiveVals, the `focus` observeEvent,
and `can_hist`/`can_reset`/`can_review` while ~15 call sites remained,
so every Users & Workloads session errored `could not find function
"selected"` (observer `#47`).  Restored the block verbatim minus
`can_warn_view` (zero callers — genuinely dead).  Deployed to mgm1 +
both standbys (sha256 `76960335`); shiny restarted (PID 3601658),
**zero errors since** — last error was on the old PID seconds before
shutdown.  Full audit of both sweep commits: 108 removed top-level
fns + module-local removals + `1d2411e6` constants all checked for
dangling calls/string dispatch — `user_ui.R` was the sole casualty.
Detection note for future sweeps: module-local `x <- reactiveVal`/
helper removal needs call-site checking *within the module scope*,
not just repo-wide grep — the removed names collided with common
identifiers (`selected`, `refresh`, `card`, `fmt_*`) elsewhere.

Transitive sweep `749f75a8` (22 R fns, 6 Py consts, orphan CSS):
audited same-session before deploy — all 22 removed functions have
zero call sites AND zero string-dispatch refs; per-file partial-
removal scan clean (sole hit was base-R `c()` false positive).
Deployed 13 files to mgm1 + both standbys (11 R + 2 CSS, all
sha256-verified); shiny restarted → PID 3615019, zero errors,
login 200 / api 401.  Swept-area tests green: rule-engine,
service-rules, network-report, report, node-drawer-ui.  Pre-deploy
state = `ee263982` (committed) — rollback via `git show` restore.

Jobs purge semantics (`0a99a44e`, same session): terminal job rows now
purge **regardless of parent state** — the `NOT EXISTS` parent
exemption in `cops_jobs_purgeable_where` stranded Clear finished and
both retention sweeps whenever a parent sat stuck.  All three purge
paths (journal compact, operator clear-terminal, retention) reselect
victims per batch and post-refresh affected parents — childless
parents resolve per the `recover_children` contract (mirror resync /
cancel seal / waiting left alone).  Test contract flipped in
`tests/test-jobs-engine.R` (done child of live parent now purged;
waiting parent unsealed).  Deployed to all 3 nodes, hashes verified;
shiny restart clean, 0 errors.  jobs-engine / http-api / pagination /
p3-scale all OK.

update_jobs retention (`6479a2e7`, same session): the registry mirror
ledger (`update_jobs`) survived every purge by design and grew
unbounded — prod held 1,476 terminal rows.  `cops_update_jobs_retention`
hooks `cops_agent_update_jobs_reconcile` (the existing ~2min/node-cycle
tick): hourly throttle, 500-row batches, 30-day window matching
`COPS_JOBS_JOURNAL_MAX_AGE_DAYS`; open rows never touched.  Prod drains
in ~3 hourly passes.  Regression in `test-agent-update-flow.R` covers
old-terminal purged / fresh-terminal kept / open-kept / repeat-pass
zero.  Same-class gap noted, not fixed (low volume): `profile_jobs`
(50 rows) has no purge path either.

Job-drawer "no exporter host" fix (`7b2ff1e1`, same session): the
banner was a lookup failure, not a config problem — pioneer's
clusters.json entry (`head_node: hpcmaster1`) resolved correctly
standalone, endpoint healthy (200/15ms).  Root cause: `identical()`
in `cops_cluster_exporter` (and `cops_cluster_display`) rejected
cluster args carrying a `names` attribute — snapshot values
(`data$nodes[[n]]$cluster` via `cops_or_dash`'s `as.character`)
arrive named, print identically, compare FALSE → `host=""` →
"Cluster 'pioneer' has no exporter host" on every live sbatch fetch.
Switched to `==` + `unname()`; regression in `test-collection.R`
covers named/plain/missing args.  Deployed all 3 nodes
(sha256 `72972415`), restart clean.  Reopen a pioneer job drawer to
see live sbatch detail/script from `hpcmaster1:3835`.

Registry cleanup (operator-authorized, 2026-11-05 ~04:40Z): deleted
**10 dead tombstone rows** from `agent-registry.sqlite` — the 4
`merged` stubs behind hpc5–8 (`node-985ca329/-d5f49480/-672ebd76/
-9b5d073e`), 5 field-empty `inventory_only` orphans whose `registered`
sibling carries strictly more data (compt390–394), and 1 lone `merged`
row (`node-f33ffce6`/class25t, merged by correlation at 03:08Z).
Deletes were `status`-guarded inside `BEGIN IMMEDIATE` with
`busy_timeout` (first attempt without it lost the COMMIT to a lock —
the live app heartbeats constantly).  Backups: full DB + `assets`
table dump + post-hpc snapshot under
`/var/backups/cops/manual-20261105-registry-cleanup/`.
`asset_history`/`provenance` audit rows deliberately retained.
**Post-cleanup duplicate-hostname scan: zero.**  Verified live:
hpc5/6/7 wrote fresh `ok=1` samples (04:38:31Z) after the delete;
shiny `active` throughout.  Left in place by design: 286 singleton
`inventory_only` records (legit non-agent inventory), 15 `stale`
agents (managed lifecycle — they may re-register), 1 `retired`
(compt217), 2 distinct `slurm_only` records (unenrolled slurm nodes,
not duplicates).

Standby parity (same session): `cops-mgm2` (first-boot setup in
progress — no app services running) and `cops-mgm3` (full unit set,
all inactive) held stale flat copies (~109-file drift).  Synced
`R/`+`www/`+`app.R` additively (no deletes) with rollback copies at
`/var/backups/cops/manual-20261104-pre-sync/` on each node.  **Catch:**
the initial rsync carried the concurrent agent's 9 uncommitted WIP
files (`api_client.R`, `auth_mode.R`, `network*.R`, `node_ui.R`,
`recommendations.R`, `rule_engine.R`, `topology*.R`) — corrected by
extracting `git archive HEAD` over exactly those paths; both nodes now
show **zero drift** vs HEAD across the R/www/app.R surface.  No
services restarted on standby nodes.

### REST auth-policy parity + API hardening (2026-11-04, on e04f55a0, uncommitted)

Multi-agent handoff.  Files owned/changed by this pass — disjoint from
the concurrent agent-side profile-detection/group-assignment work
(`R/admin_shell.R`, `R/agent_store.R`, `R/agent_ui.R`, `R/app_server.R`,
`R/node_ui.R`, `R/read_models.R`, `R/workload_store.R`, `agent/**`,
`packaging/**`, `tests/test-workload-api.R`, `tests/test_agent*.py`,
`tests/test_install_modes.R`, `tests/test-group-assign.R` — untouched):

- `R/http_api.R` — `/api/v1` now applies the browser restore policy per
  request: auth-mode control file `NORMAL` (else `503 auth_unavailable`
  + `Retry-After`), live session (`401`), `user_access` state resolved
  through the canonical `cops_user_access_state_read` — explicit
  non-`ALLOWED` row OR **no row at all** (falls back to the configured
  `access_policy.default_state`, i.e. `PENDING`) answers
  `403 access_denied`; only then the route capability.  No-row→default
  is the parity fix: previously a sessioned account whose access row was
  deleted kept REST access while the 15 s browser timer logged it out.
  Documented residual (in `docs/security.md` + the function comment):
  REST skips per-request getent/password-state reads; managed revocation
  paths revoke the shared session row so REST dies with the browser.
  `cops_api_authenticate()` is the resolver; `cops_api_actor()` is a
  thin wrapper.  Also: per-route metrics keyed on the route template
  (unbounded per-id/404 growth fixed), duration ring via `utils::tail`
  (NA placeholder fixed), `X-Content-Type-Options: nosniff` on every
  response, malformed percent-encoding → `400 invalid_query`.
- `R/api/routes_workloads.R` — finding `ack`/`suppress` POSTs read the
  JSON body (`note`/`until`; query params remain a fallback); malformed
  JSON is `400`.
- `R/workload_policy.R` — `cops_workload_finding_suppress()` no longer
  500s on a missing/empty/free-text `until` (returns FALSE → `400`).
- `www/cops-paged-table.js` — failure banner copy by structured code
  (`access_denied`, `auth_unavailable`/503, 429) with next-step text;
  **and a successful fetch now re-hides the status banner** — previously
  only the Retry button cleared it, so a server push/poll/page change
  that recovered the table left a stale "paused for maintenance" banner
  over fresh rows.
- `bin/cops-ui-verify` — `COPS_UI_RESULTS` relocates the evidence bundle
  (needed while `/` is over the 60 % quota; artifacts went to
  `/tmp/cops-ui-results`).  `COPS_UI_NODE_PATH`/`COPS_UI_BROWSER` were
  already supported; this pass used a `/tmp` Playwright+Chromium
  install because the repo root FS is at ~79 %.
- New browser driver `tests/ui/api-auth-policy.js` — drives the REAL
  fixture stack: REST policy flips (MAINTENANCE/missing/corrupt mode
  file, PENDING access row, invalid_query, dead token) plus the Fleet
  paged-table 503 banner + Retry recovery in light AND dark themes.
  Latest run: 27/27 checks, 4 screenshots under
  `/tmp/cops-ui-results/api-auth-policy/` (light+dark banner/recovered).
  Harness: `COPS_UI_NODE_PATH=/tmp/cops-ui-harness/node_modules
  COPS_UI_BROWSER=/tmp/cops-ui-harness/browsers/chromium-1248/chrome-linux64/chrome
  COPS_UI_RESULTS=/tmp/cops-ui-results COPS_UI_DRIVER=api-auth-policy.js
  bash bin/cops-ui-verify`.
- Fixtures: `tests/test-http-api.R`, `test-api-hardening.R`,
  `test-user-api.R`, `test-p3-scale.R`, `bench-scale.R`,
  `test-workload-api-actions.R` now write an explicit `NORMAL`
  auth-mode file (`COPS_AUTH_MODE_FILE`), call `cops_auth_init_db()`,
  and seed an `ALLOWED` `user_access` row per sessioned fixture account
  (no-row now denies — see `R/http_api.R` above).
  New: `tests/test-api-auth-policy.R` (incl. no-row→PENDING case),
  `tests/test-workload-api-actions.R`.  Docs: `docs/security.md`,
  `AGENTS.md` verification list.
- Workload overview duplicate-node anomaly (production screenshot —
  `hpc6`/`hpc7`/`hpc8` rendered twice as identical STALE chips):
  `cops_workload_scope()` matched rows, not hosts — two asset rows
  resolving to one hostname (duplicate enrollment/alias collision;
  this box's registry has none — production data) were swept twice in
  one pass, writing two samples with the same `node`+`collected_at`,
  and `cops_workload_latest_nodes`' `MAX(collected_at)` join returns
  both tied rows (double fetch, double evaluate, double chip).
  `R/workload_policy.R` now keeps the first fleet row per resolved
  hostname and drops identity-less rows, and exports
  `cops_workload_latest_dedupe()` — the shared collapse (newest
  `sample_id` wins, node-sorted output) applied at every
  `cops_workload_latest_nodes` call site: `cops_svc_workload_nodes`
  (Shiny + REST `/api/v1/workloads/nodes`),
  `cops_svc_workload_overview` (monitored/unreachable counts), the
  evaluator, and `nodes_react()` as belt.  Existing tied samples
  collapse on read until retention prunes them.
  Second anomaly in the same strip (`hpc4x`/`hpcmaster1` chips not in
  the protected list): the node list served raw sample HISTORY — a
  node removed from fleet/scope kept rendering as a monitored chip
  until retention.  `cops_workload_scope_hosts()` +
  `cops_workload_scoped_latest()` (workload_policy.R) now filter to
  the CURRENT scope at the service boundary — overview counts,
  nodes list (Shiny + REST), and the evaluator (via its scope) —
  and synthesize `ok=0`/`no_sample` rows for protected nodes with
  no sample yet, so chips show UNREACHABLE—no_sample instead of
  silently dropping them.  NULL scope resolution degrades to
  pass-through (fixture/minimal harness without cops_agent_fleet).
  Regressions in `tests/test-workload-policy.R` (scope collapse,
  dedupe helper, scope_hosts/scoped_latest).
  **Residual for `R/workload_store.R` owner:** a `MAX(sample_id)`
  secondary key inside `cops_workload_latest_nodes` itself remains
  the canonical fix for any future direct caller of the raw query.
- `tests/test-workload-api.R` (other agent's file) — applied the two
  documented fixture additions after they went unlanded post-commit:
  `COPS_AUTH_MODE_FILE` + `NORMAL` mode file, and an `ALLOWED`
  `user_access` row per `mk_session` user (guarded by a
  `sqlite_master` table check matching the file's own caps-insert
  style).  Fixture setup only — zero assertion changes.
  `workload api tests: OK`.

## Current documentation order

Start with:

1. `README.md`
2. `docs/documentation-center.md`
3. `docs/architecture.md`
4. `docs/deployment-architecture.md`
5. `docs/data-acquisition.md`, `docs/collectors.md`, `docs/data-flow.md`
6. `docs/inventory-canonical.md`, `docs/target-agent.md`
7. `docs/architecture/target-architecture.md` (implementation versus release target)
8. provider-specific docs (`slurm.md`, `ipmi.md`, `gpu.md`)

Historical changelog/review documents can describe older SSH-era designs and should be read as history, not as current runtime truth.

## 2026-11-05 — cluster-exporter hardening round 2 + latent cops_or_dash crash

- `49942385` — `cops_cluster_exporter`/`cops_cluster_display` now
  `unname()+trimws()` cluster args (snapshot fields can carry whitespace
  that prints identically). All 6 "no exporter host" emit sites render
  the raw arg via `encodeString()` so hidden chars are visible in the
  banner itself if resolution still fails.
- `f1846398` — `workload_ui.R:765` latent crash: 3-arg `cops_or_dash`
  (helper takes 2). Pre-existing since `83aa1045`; fired on failed
  userdir opens.
- Both deployed to mgm1/2/3 (hash-verified), shiny restarted clean —
  login 200, zero errors on new PID.

## 2026-11-05 — cluster alias resolution (`ef96000b`)

- Real root cause found via operator: Slurm `ClusterName` is `smaster2`;
  `pioneer` is only the COPS display/config name. Job records carry
  `smaster2`, which matched nothing.
- `cops_cluster_internal` now matches a per-cluster `aliases` list
  (exact + case-insensitive); `cops_cluster_exporter` routes through it
  after unname+trimws normalization.
- `/etc/cops-hpc-ops/clusters/clusters.json` on all 3 mgmt nodes:
  pioneer gains `"aliases": ["smaster2"]` (backups `*.bak-20261105`).
- Verified live: smaster2 / pioneer / PIONEER -> hpcmaster1:3835;
  unknown stays empty. Restart clean, 0 errors.

## 2026-11-05 — exporter pin-independence + site.yml path fix (`f7dac45c`)

- `cops_cluster_exporter` no longer trusts the source-time
  `COPS_CLUSTERS_CFG` pin (empty under shiny autoload when api_client.R
  runs before site.R); resolves via live `cops_load_clusters()`.
- Tracked `config/site.yml` had `clusters_config: /etc/cops-hpc/...`
  (nonexistent, legacy prefix) — corrected to `/etc/cops-hpc-ops/`.
  Prod's deployment site.yml was already right.
- Verified under true alphabetical autoload emulation on mgm1 (182
  files): pin=4 clusters, all name forms -> hpcmaster1:3835. Restart
  clean, 0 errors.

## 2026-11-05 — agent script endpoint mTLS parity (pending agent rollout)

- Drawer "job script requires X-COPS-Token": `/api/v1/slurm/jobs/<id>/script`
  checked `token_ok` only; siblings use `action_authenticated` (mTLS or
  token). Management mTLS reaches the endpoint fine — verified by replay
  — but is ignored by the token-only guard.
- Patched to `action_authenticated` (server.py). 59 agent tests pass.
- PENDING: agent package rollout to hpcmaster1 (and other slurm heads)
  via the update path — needs named-node operator approval.

## 2026-11-05 — agent 1.3.4 rolled to hpcmaster1 (operator-approved)

- Published cops_agent/cops_updater 1.3.4 via cops-repo-publish on
  mgm1 (pyproject bumped; wheel verified to carry the
  action_authenticated script guard at server.py:518).
- Dispatched `cops_svc_agent_update("node-14864fca", "1.3.4")` —
  job upd-20261105-005935-1293 COMPLETED, "heartbeat verified
  version=1.3.4".
- Verified: management mTLS GET /api/v1/slurm/jobs/1/script now
  returns ok:true (was permanent 403).  Job drawer sbatch section
  functional for pioneer jobs.
- markov01/hpc11 still on 1.3.3 — same latent script-endpoint gap;
  update when their script fetches matter or on next fleet cycle.

## 2026-11-05 — 1.3.4 rollout follow-up (hpc11 dispatched, markov01 N/A)

- hpcmaster1: 1.3.4 verified (job upd-20261105-005935-1293 COMPLETED;
  mTLS script fetch returns ok:true). Pioneer drawer fully functional.
- hpc11 (node-3a6ad274): dispatched upd-20261105-010217-3501, still
  DISPATCHED after several minutes — hpc11's updater poll/outbound
  comms are the known-flaky direction (empty last_seen, FQDN
  intermittently unresolvable). Job reconciles when its updater polls;
  not a code fault.
- markov01 (node-595c9fac): inventory_only — NO registered agent; no
  dispatch possible. Markov's script fetches will hit the same
  endpoint gap until markov01 gets an enrolled agent on >=1.3.4.

## 2026-11-05 — markov01 enrollment kit issued (manual install pending)

- Issued single-use cluster-head enrollment token + repo key for
  markov01 (no agent; requires operator-run installer — no SSH/agent
  path exists by design). Token TTL 24h, repo key no-expiry.
- Handed bootstrap command + CA out-of-band copy step to operator.
- hpc11 1.3.4 update remains DISPATCHED pending its updater poll.

## 2026-11-05 — profile-open chain fully fixed

- user_identity.R: `existing <- NULL` before dcfg block — the
  stale-fallback read it unconditionally; NULL dcfg crashed with
  'object existing not found' (the toast in the screenshot).
- user_service.R: `cops_svc_users_focus` now resolves the registry
  asset (canonical/os/slurm hostname, inventory_name, fqdn) before
  cops_user_sync — the bare hostname stub had no routes_json/fqdn so
  agent lookup always hit no_route.
- Verified live on mgm1: focus('yxs1432','hpc7') -> canonical_user_id.
  Both suites green; restart clean.

## 2026-11-09 — Time Machine settings simplified + prod architecture note

- Modal: 7 numeric fields -> 2 primary (history days, restore days)
  + collapsed <details>Advanced</details> with interval/heartbeat/row
  cap/payload cap/prune batch.  Read panel split the same way.
- Retention verified NOT 48h: 3,988 history records Nov 1->10 (~8.5d,
  toward the 30d tier), 164 restorable points Nov 3->10 (=7d tier).
- ARCHITECTURE CHANGED over the weekend: cops-mgm1 is now a Proxmox
  host; app runs inside LXC CT 100 (cops-core) as cops-app.service —
  bound 10.77.10.100:3838.  /opt/COPS inside CT 100 is the live tree
  (host tree is separate).  Deploy = pct push into CT 100.
  cops-mgm2/mgm3 currently unreachable.

## 2026-11-10 — Documentation Center and README architecture refresh

- README.md/README.txt, Documentation Center and architecture entry points now
  separate current application/Core CT 100 deployment, six-role appliance intent,
  direct SQLite consumers and unverified release/HA gates. Updated installation,
  development, agent, inventory, provider and affected operator guidance,
  contributor/release instructions and architecture/data-flow SVGs.
- `R/docs_ui.R`: 39-guide catalog (+ deployment, canonical inventory, Target
  Agent, workloads, target boundary, database isolation and AI design); stable
  existing IDs, explicit category grouping, Architecture quick start. The same
  catalog feeds Shiny and the curated public site.
- Fixed documentation sanitizer quadratic copying/Unicode prefix rescans with
  byte-offset slicing and preallocated output, preserving tag/URL policy.
  Existing 804 KB Unicode/security regression: nine checks, 11.559 seconds.
- `www/public-docs.css`: scoped border-box sizing and shrinkable public article
  grid item fix real desktop overflow/mobile hidden clipping. New actual browser
  checks assert article scroll/client widths, not just body overflow.
- Final isolated browser `documentation-architecture.js`: 160/160, zero
  console/page errors; all 39 guides in both readers, links/search/download,
  WebSocket, native print, theme SVGs, reload and 12 responsive screenshots.
  Evidence: `tests/ui/results/documentation-refresh-completed-proof/`.
- Docs integrity/UI/security/public-builder/diagram checks and collection,
  inventory-fastpath, HTTP API, app authorization, deployment-tools and site-config
  regressions passed. Broader `verify.js` stopped after 37 passing assertions
  on the unchanged Config nav toggle (invisible during Agents navigation).
  Sanity: 52 PASS / 22 WARN / 3 FAIL / 4 SKIP; missing 6080 listener, SNMP
  credentials and configured production HTTP response. No system repair attempted.
- Full evidence/limits: `docs/review/documentation-refresh-2026-11-10.md`.
  PARTIALLY VERIFIED; NOT DEPLOYED / URL DELIVERY BLOCKED pending separately
  authorized publication. No service/node operation, commit, push or branch.
  Documentation/test/runtime ownership released; changes remain uncommitted.

## 2026-11-10 — Operator-authorized documentation publication

- Follow-up “go ahead” authorized publishing commit `a2eccad4`; clean main,
  37/37 source files matched the prior tested manifest. No new commit/push.
- Published 30 scoped documentation/reader files through the existing
  cops-mgm1 → pct push → CT 100 /opt/COPS path, after exact baseline checks and
  a rollback backup. Restarted ONLY `cops-app.service`, in a separate command.
- Added the previously missing, tested CHANGELOG.md as file 31 and rebuilt the
  curated public docs with the existing publisher, without another restart.
- Live evidence: 31/31 source hashes; 39 public guides; TLS-verified index/two
  guides/CSS/SVG; served HTML equals Core publisher artifact; CSS/SVG equal
  tested source; valid anonymous WebSocket HTTP 101/accept handshake.
- Native Chromium smoke remains NOT VERIFIED (site CA trust missing; private
  profile import unsuccessful). No existing authorized production login session
  was available. TLS was never bypassed; curl explicitly trusted the public
  server certificate obtained through existing strictly verified SSH hops.
- Full application browser/Config and local sanity limits from the source phase
  remain open. No locale, proxy, credentials, databases, agents or node changes.
- Rollback: CT 100 `/var/backups/cops-docpub/cops-docpub-a2eccad4-20261110T203558Z/`
  contains previous.tar.gz + receipt.json with exact before/added file lists.
  Own host/container staging files were cleaned; backup retained.
- Receipt/evidence: tests/ui/results/documentation-publication-20261110/.
  Report: docs/review/documentation-refresh-2026-11-10.md. PUBLISHED/ACTIVATED,
  delivery PARTIALLY VERIFIED; documentation ownership released.


## 2026-11-10 — ASCII diagrams converted and published

- Converted 23 diagrams into 46 native color SVGs (13 old text-only SVG pairs,
  ten fenced diagrams); repaired standalone paint/theme/background in 20 other
  SVGs. Maintained stable paths and accessible detailed node/edge descriptions.
  Seven guides use new figures/full-size links. Actual commands remain code.
- Added reviewed JSON models + deterministic native renderer under
  `docs/infographics/regenerate/`; all 130 published SVGs audited, no text-only
  SVG left. `--check` verifies reproducibility and idempotent export repair.
- Both readers handle nested guide links and theme-aware full-size links. Paired
  content versions refresh image caches. Public build signatures also include
  renderer/SVG content to invalidate unchanged-guide HTML after diagram edits.
- Final isolated `documentation-flowcharts.js`: 692/692, zero console/page
  errors, all 39 authenticated guides/both themes, affected public guides at
  desktop/phone widths, all 66 assets standalone, actual SVG popup/theme checks.
  Evidence: tests/ui/results/documentation-flowcharts-release-proof/.
- Targeted docs/cache/security/diagram checks and HTTP API/authorization/report
  regressions pass. Broader driver stopped after 37 passing assertions on the
  existing invisible Config nav toggle; sanity 52 PASS/22 WARN/3 FAIL/4 SKIP
  (6080, missing SNMP credentials, configured local HTTP). Full COPS green is
  not claimed. See docs/review/documentation-flowcharts-2026-11-10.md.
- Published authorized scoped update (77 files) to cops-mgm1 → CT 100 /opt/COPS;
  restarted ONLY cops-app.service separately. Active process rebuilt 39 guides.
  77/77 source hashes and 108/108 public TLS-verified HTTP artifact hashes match;
  anonymous Shiny WebSocket upgrade/accept valid. Source base a2eccad4, dirty
  payload fingerprint 123853d70ed9b1c8d0394245a60c7e47d66f87f9228012725a32673b0c692beb.
- Rollback: CT 100 /var/backups/cops-docpub/cops-flowcharts-20261110T212508Z/
  previous.tar.gz + receipt.json. Owned remote staging archives removed.
  Publication evidence: tests/ui/results/documentation-flowchart-publication/.
- PUBLISHED / ACTIVATED; PARTIALLY VERIFIED. Native production browser trust
  and authenticated-session limits remain; no TLS bypass or credential/system
  changes. No commit/push. Documentation/test ownership released after handoff.


## 2026-11-21 — Frontend scan and polish (repository only)

- Corrected compact navigation current marker/label, sticky offset, short-screen
  menu scrolling and keyboard focus. Mobile administration closes its outer
  drawer on selection/Escape while retaining active nested groups.
- Removed obsolete rack KPI grid columns; summary and collapsed telemetry use
  full width. Shrinkable workspace grid/wrapping controls prevent phone clipping.
  Four headline and eight detailed metrics retained.
- Shared confirmation now traps keyboard focus, restores the opener (including
  busy staging buttons), and keeps header/footer reachable while details scroll.
  Overflowing details participate in the Tab order; replacement dialogs retain
  focus. Nonce/capture/busy/retry/dismiss behavior remains covered.
- Docs print is visible in public reader, uses dark ink in both themes; fixed
  header offsets, section hash/history, long titles and reader focus after Shiny
  replacement. Reduced motion and loading accessibility states are honored.
- Browser evidence: final shell/racks/paging 41/41; docs 18/18; confirm 41/41;
  URL-state 39/39; theme 275/275; layout scan 125/125 across 9 workspaces / 27 admin
  sections in both themes. Targeted R and API/authorization/report checks pass.
- Broad interaction run recorded 277 PASS / 1 stale KH05 pagination assertion before
  command-session termination 143 near final history checks; final result bundle
  unavailable. Pagination repaired and reverified in both themes, but no claim
  of a complete green full-app suite. See docs/review/frontend-polish-2026-11-21.md.
- All work used main and isolated fixtures. No production deployment/restart or
  commit/push. Source and evidence paths are listed in the review; ownership
  released. Existing live certificate/login limits were not changed.

## 2026-11-25 — HA edge + table accessibility publication to Core CT 100

- Operator approved a read-only Proxmox check and production deployment.
  Read-only cluster facts: three Proxmox nodes online/quorate; CT 100
  `cops-core` is running on `cops-mgm2` under HA state `started`; CTs 110
  and 160 are also HA-started on mgm2, CT 140 runs on mgm3. No migration,
  HA, node or container configuration was changed.
- Deployed seven scoped runtime files from clean `main` revision
  `fd9990b6ff891d25eec8316a3bba5f32a475f351` through the existing
  cops-mgm2 → `pct push` → CT 100 `/opt/COPS` path: `R/site.R`,
  `R/agent_store.R`, `R/node_ui.R`, `R/agent_ui.R`, `www/cops-shell.js`,
  `www/styles.css`, `bin/cops-api`. 7/7 sha256 values matched after
  extraction.  Production `config/site.yml` was intentionally not copied
  because it carries deployment-specific mail/AI values.
- Rollback: CT 100
  `/var/backups/cops-docpub/cops-ha-ui-fd9990b6ff89-20261125T201702Z/`
  contains `previous.tar`, before/after manifests and `receipt.json`.
  Temporary host/container payload files were removed; backup retained.
- Restarted only `cops-api.service` (20:17:55 UTC) and then only
  `cops-app.service` (20:18:06 UTC).  All four checked services
  (`cops-api`, `cops-app`, `cops-refresh`, `cops-websockify`) were active
  afterward.  cops-api startup regenerated the stale edge certificate:
  missing SANs `192.168.216.44` and `192.168.223.215` were added, legacy
  wildcard `0.0.0.0` is gone, and openssl verification with the public
  Agent CA plus `-servername cops-mgmt` returned `Verify return code: 0`
  through both `192.168.216.44:3836` and `192.168.223.215:3836`.
- Bounded public smoke used the public leaf as a pinned trust anchor
  because this development host does not trust the private COPS Root CA:
  `https://cops.case.edu/` 200; served `styles.css` and `cops-shell.js`
  sha256 exactly match deployed source; anonymous `/api/v1/assets` is a
  correct 401; `/websocket/` returns HTTP 101 with a valid
  `Sec-WebSocket-Accept`.  No TLS bypass, credential use, state-changing
  click, load test, or production write was performed.
- Authenticated production browser workflows remain NOT VERIFIED: no
  existing authorized production browser session/credentials were
  available.  Agent package publication/rollout was not part of this
  activation; the management edge and UI are live, while agents receive
  canonicalization/failover behavior only through a separately released
  and operator-dispatched agent update.

## 2026-11-25 — Agent 1.3.5 release published and fleet rollout dispatched

- Operator explicitly approved fleet-wide rollout to the 277 eligible assets
  after the release plan count was shown. Release source is `main` fd9990b6
  plus uncommitted version/changelog bump to 1.3.5; no commit/push was made.
- Deployed 36 agent/packaging source files into CT 100 `/opt/COPS`; all 36
  sha256 values matched. Backup: CT 100
  `/var/backups/cops-docpub/cops-agent-release-1.3.5-20261125T202845Z/`
  with previous source files, `agent-repo-before.tar`,
  `agent-registry-before.sqlite`, `jobs-before.sqlite`, and receipt.
- Published full release wheels through `cops-collect release-publish`:
  `cops_agent-1.3.5` sha256
  `735f9538fb744b5877f016233ce654552a361b533ff9952ad01830de6c40ea94`,
  `cops_updater-1.3.5` sha256
  `4d6a5b9aa1e64c57524b8d540e7e262a0675c1cc7a4d12395d20663572162e92`.
  Both exactly matched the deterministic local fixture build and the release
  manifest. Installer stamp matches source install.sh sha256
  `10b42997db4f200d742684b2f3b6dc7fa2af5169a487b0fcc21a64d5a6a7a1ba`.
  Registered 1.3.5 as production AVAILABLE.
- Regression: `test_agent.py` 64 OK; `test_cops_api.py` 88 OK;
  `test-edge-failover.R` OK; installer publish 6 OK; install netselect 13 OK;
  edge substitution 4 OK; Python compile OK; isolated repo publish OK.
  `test-fresh-node-e2e.sh` is environment-BLOCKED here because bwrap
  `pivot_root` is not permitted; failures were sandbox startup, not product
  assertions.
- Fleet dispatch group `job-agent-update-all-77be8e3ea0` started at about
  20:32 UTC. At last check dispatch reached all 277 planned assets: 207
  COMPLETED, 26 FAILED, 41 DISPATCHED, 1 DOWNLOADING, 2 HEARTBEAT_WAITING;
  parent state `waiting`, message `dispatched 251/277 update jobs — children
  verify via heartbeat`. 248 assets already reported agent_version 1.3.5.
  Verification/reconcile is still in progress; do not report fleet rollout
  complete until active children finish.
- Failure reasons must be reported, not auto-fixed. 25 failures are updater
  endpoint connection refusals plus `hpc5` had `update upd-dryrun already in
  flight`. The key failure is `lab4t`: TLS hostname verification failed —
  it is still on the legacy pinned edge path and cannot update itself into
  the failover-aware release. This is the unresolved `.207.215` operator
  decision: either `.207` is a valid edge that must be added to config/SANs,
  or it is retired and lab4t needs exactly-one-node approved remediation.
  Do not mutate lab4t or production site.yml without explicit operator choice.

## Agent edge: direct high-speed path only (2026-11-25 directive)

**Policy: agents communicate with the management edge over the
highest-speed link available, directly — no middlemen, no proxies, no
silent fallback. If the path is blocked, the agent fails honestly.**

- CT 100 owns a fabric-overlay interface `eth3` (`192.168.212.100/20`,
  bridged into the `labfab` SDN overlay — the same L2 broadcast domain
  as the node fabric NICs). The agent edge listens there natively.
- `mgmt_edge` in `config/auth.yml`/`site.yml` advertises
  `https://192.168.212.100:3836`; new enrollments pin `cops-mgmt` to the
  direct fabric address and never learn a proxy exists.
- The hpcmgmt1t `.223.215` forwarder is **legacy transition state**:
  it exists only until the last pre-migration agent is re-pinned, then
  must be removed. Do not add new forwarders/proxies for agent traffic;
  a reachability failure is a real network fault and must surface as one.
- Link selection when multiple paths exist: prefer the fabric/overlay
  (mtu-9000 high-bandwidth) over the 1G management network; the 1G path
  is a management convenience, not the agent data path.

### Production deployment — 2026-12-02 21:29 UTC, cops-mgm1 → CT 100

- User-authorized deploy of source fix commit `efcd0939` ("correct API
  health, LDAP transport, and SEL timestamp handling"). CT 100 `cops-core`
  currently runs on **cops-mgm1** (migrated back from mgm2 — verified via
  `pct list`; mgm2 has no 100.conf).
- Scoped payload, 4 runtime files via `pct push` into `/opt/COPS`:
  `R/issues_ui.R`, `R/app_server.R`, `R/directory_ldap.R`,
  `docs/reputation.md`. 4/4 sha256 matched source inside CT 100.
  `config/site.yml` intentionally NOT pushed (deployment-specific values);
  `tests/*` not runtime.
- Rollback: CT 100 `/var/backups/cops-docpub/cops-issuesfix-efcd0939-20261202T212924Z/`
  `previous.tar` + `receipt.json`. Host staging `/tmp/cops-deploy-efcd0939` removed.
- Restarted ONLY `cops-app.service` (21:29 UTC). Post-restart ~90s R
  source-load window (loadcmp warnings benign); then login 200,
  :3838 listening 192.168.196.100, cops-api/cops-refresh active.
- **Live-verified on prod (authenticated browser, same session):**
  Hardware Issues SEL `First/Last detected` now ISO-normalized with
  **zero inverted rows** (was string-sorted inversion on every row);
  Config → API Health renders real diagnostics ("request metrics,
  per-route latency percentiles, error counters…") instead of the
  permanent `Metrics payload unavailable` ERROR card.
- Whole-app click-test sweep completed same session pre-deploy: all 9
  tabs + node drawer, every interactive element except power control,
  mutating actions to confirm/interlock boundary only — no defects
  beyond the two shipped fixes. Job detail panel, DT scrollHead sort,
  disabled-during-collect buttons all confirmed working as designed.
- PUBLISHED / ACTIVATED. Agent-side `directory_ldap.R` node lookups are
  source-tested only (13 lifecycle tests); no live agent lookup was
  exercised.

## Deploy — jobs detail warning fix (2026-12-02)

- **Commit:** `09ebb409` — `R/app_server.R` job-detail `dur` guard;
  `fmt()`'s "\u2014" sentinel for empty started_at/finished_at was fed into
  `as.POSIXct()` → `as.POSIXlt` warned on every detail render with a
  missing timestamp (the lone unlocated prod-journal warning). Now
  `parse_job_ts` guards `!nzchar` → NA and suppresses non-ISO parse
  warnings; identical rendered output. Contract test added to
  `test-jobs-engine.R` (pins `!as.POSIXct(fmt(` + `parse_job_ts`).
- **Deploy:** CT 100 `cops-core` on cops-mgm1; `pct push` of
  `R/app_server.R` — sha256 `7a4a769f…` matched source. Skipped
  `tests/*` per procedure. Rollback:
  `CT100:/var/backups/cops-docpub/cops-jobsfix-09ebb409-20261202T214637Z/`
  (`previous.tar` + `receipt.json`).
- **Restart:** only `cops-app.service`; ~90s R-load window then
  :3838 listening, cops-api/cops-refresh untouched and active.
- PUBLISHED / ACTIVATED.

## Deploy — switch fabric diagram (2026-12-02)

- **Commit:** `6db41ee5` (operator-authored) — peer-verified switch
  fabric view. New `R/network_switch.R`: `cops_switch_fabric()` builds
  switch nodes/edges only from peer evidence (nic$lldp remote_system/
  port_id, nic$ib peer_switch/peer_port — links never inferred),
  normalizes switch identities (FQDN/hyphen/underscore fold) and
  matches them to registry assets by inventory_name/os_hostname/fqdn;
  `cops_switch_fabric_layout()` + `cops_switch_fabric_svg()` render a
  Cisco-style two-tier diagram (switches top, hosts grouped below,
  LLDP solid / IB dashed edges with port labels). New "Fabric" pane
  under Network Topology. With zero peer evidence the pane honestly
  reports coverage and lists registered switch assets (59 on prod,
  profile "network") as "registered · no link evidence yet".
- **Deploy:** CT 100 `cops-core` on cops-mgm1; `pct push` of
  `R/network_switch.R` (new), `R/app_server.R`, `R/network_ui.R`,
  `R/app_sources.R`, `www/network-topology.css` — 5/5 sha256 matched.
  Rollback: `CT100:/var/backups/cops-docpub/cops-fabric-6db41ee5-20261202T220344Z/`
  (note: network_switch.R is new — delete it to fully revert).
- **Restart:** only `cops-app.service`; ~100s R-load window then
  :3838 listening; journal clean (benign locale warnings only).
- **Live-verified:** deployed module executed in CT100's R env with a
  fixture — fabric/edges/inventory-match/layout/SVG all correct
  (edges:1 switches:1 matched:1, svg ok).
- **Data gap:** prod merged collection carries 0 lldp/ib peer records
  across 1306 NICs — nodes don't run lldpd; the empty state says so.
  SNMP bridge-table walk is the zero-agent-change alternative but
  needs switch SNMP enrollment (no snmp_assets.csv on prod).
- PUBLISHED / ACTIVATED.

## Deploy — SNMP FDB evidence path (2026-12-02)

- **Commit:** `9445926e` + `f4c4e32d` (post-deploy source fix: source
  collect.R for cops_write_json_atomic — caught by live smoke run).
  `R/services/switch_fdb_service.R`: FDB walk through cops_snmp_exec —
  dot1qTpFdbPort (<vlan>.<m1..m6> index) + dot1dTpFdb* fallback,
  bridge-port -> ifIndex -> ifName join, sysName read; reads only,
  creds via the 0600 conf boundary. `bin/cops-switch-fdb-collect`
  sweeps enabled switch/fabric/router snmp_assets.csv rows into
  `collection/switch-fdb/<asset>.json` + fdb-status.json; scheduled by
  `run_fdb_cycle()` in cops-refresh (detached flock, own lock/log).
  Fabric model joins learned MAC -> owning node interface
  (evidence "snmp_fdb"), corroboration-dedups vs LLDP/IB edges, counts
  ownerless MACs unresolved — never fabricates links.
- **Deploy:** CT 100 `cops-core` on cops-mgm1; `pct push` of 7 files —
  sha256 matched (service file initially pushed to R/ root, moved to
  R/services/ — verified). Rollback:
  `CT100:/var/backups/cops-docpub/cops-fdb-9445926e-20261202T225744Z/`
- **Restart:** cops-app.service + cops-refresh.service (bin changed).
- **Live-verified:** collector executed in CT100 — honest status
  written: `unavailable / no enabled switch/fabric/router rows`.
  Activates the moment the operator adds switch rows + a switch cred
  ref to snmp_creds.json. Classic-Cisco per-VLAN community indexing
  is a documented scope note (base-context walk only in v1).
- PUBLISHED / ACTIVATED (inert until switch enrollment).

## 2026-12-02 — `57c32369` agent link-evidence deployed to CT 100

- Payload: `agent/cops_agent/legacy.py` (lldpctl fallback + `___NET_LLDPAD___` lldptool TLV section), `R/collect.R` (marker + `cops_parse_net_lldpad` + attach fallback), `R/network.R` (`neighbor_macs`), `R/network_switch.R` (`arp_gateway` edges + stats), `R/services/switch_fdb_service.R` + `bin/cops-switch-fdb-collect` (`bridge_mac`), `www/network-topology.css` — 7/7 sha256 verified inside CT 100
- Backup: `cops-mgm1:/var/backups/cops-docpub/cops-agentll-20261202T231533Z/` (7 pre-deploy files)
- Restart: `cops-app.service` + `cops-refresh` — both active, :3838 listening, journal clean (locale warnings only)
- Live-verified: `cops_parse_net_lldpad` executes in CT100 R env (sysname/port parse correct)
- Activation: node agents emit lldpad TLVs on next agent refresh wherever `lldptool` exists (no lldpd needed); `arp_gateway` edges appear once switch `bridge_mac` records exist (needs `snmp_assets.csv` switch enrollment — still operator-side)

## 2026-12-02 — `10a9e81f` blank-profile collection-gate fix deployed to CT 100

- Bug: `cops_inventory_derive` blanks `auto` profiles for display; `cops_inventory_servers` treated `profile=""` as unmanaged → agent-bound servers dropped from BOTH the node sweep and the OOB lane. Prod blast radius: 10 live-agent servers (cops, hpc-ww1, hpc-db3t, lab2t-lab9t) — `AGENT OK` + all sections `NOT COLLECTED`, no ssh/ipmi record ever written.
- Fix: `agent_asset_id`-bound non-infra rows are managed regardless of display-blanked profile (`R/collect.R`). Verified on prod data: 389 -> 400 servers, zero infra rows included.
- Payload: `R/collect.R` — sha256 `1b70ae77…` verified inside CT 100; backup `CT100:/var/backups/cops-docpub/collect-pre-10a9e81f.R`
- Restart: `cops-app.service` + `cops-refresh` — both active, :3838 listening
- Verified live: 23:31 sweep `total=400` (was 389), `ssh/cops.json` written (155KB), merged record now carries inventory/os/hardware/utilization — `ssh_status=reachable`, `health=HEALTHY`, `sources.ssh=collected`

## 2026-12-02 — Agent 1.3.6 release published + fleet rollout dispatched

- Operator authorized fleet rollout ("roll out"). Release source `main` `33674bf6`:
  `packaging/pypi/cops-agent` bumped 1.3.5→1.3.6 + CHANGELOG entry.
- Deployed 8 stale files into CT100 `/opt/COPS` (agent BMC-provisioning era:
  `bmc_provision.py` [new], `bmc_detect.py`, `cli.py`, `heartbeat.py`,
  `collectors/{hardware,user_activity}.py`, `cops-agent.sh`, pyproject) —
  8/8 sha256 matched. Backup `cops-mgm1:/var/backups/cops-docpub/cops-rel136-20261202T234626Z/`.
- `release-publish`: `cops_agent-1.3.6` + `cops_updater-1.3.7` wheels added,
  index rebuilt; verified `___NET_LLDPAD___` + lldpctl fallback inside the
  published wheel payload.
- `release-register`: 1.3.6 production AVAILABLE (one malformed empty-version
  row from a quoting error was deleted immediately — registry clean).
- `agent-update-all` group `job-agent-update-all-09bd37ebb2` dispatched at
  ~23:52 UTC; jobs_total=268; children verify via heartbeat.
  Verification pending — do not call rollout complete until children finish.
- Rollout final (policy: outcomes compared after dispatch, failures reported
  not auto-fixed): 287 children → 250 COMPLETED, 16 DISPATCHED (heartbeat
  window), 21 FAILED — 20 `updater endpoint refused the connection`
  (classct001-006, classt03/05/07/08/09, compt373, gput053/055, lab2t/3t/6t/7t/8t/9t —
  powered-off or no updater listener) + hpc5 `update upd-dryrun already in
  flight` (same node blocked the 1.3.5 rollout — stale dry-run lock, needs
  operator clear on that node).
- **266 assets report agent_version 1.3.6**; 13 remain 1.2.1, 8 on 1.3.3.
- Post-rollout sweep (23:55): 1318 NICs still carry 0 LLDP — agents emit the
  sections but no node has lldpd/lldpad installed. Remaining activations are
  operator-side: (a) install lldpad on fleet (package change), or (b) enroll
  switch rows + creds in snmp_assets.csv/snmp_creds.json for the deployed
  FDB collector → fdb edges + arp_gateway edges (265 nodes carry ARP
  neighbors today).

### Hardware Issues tab crash — FIXED + DEPLOYED (a2a56823, 2026-12-03 ~00:30 UTC)

- **Symptom**: Hardware Issues tab rendered only "character string is not in
  a standard unambiguous format" (operator screenshot).
- **Root cause** (journal stack): `as.POSIXlt.character` → `stop()` inside
  `.cops_sel_event_time` (R/issues_ui.R:57) via
  `cops_hardware_issues_summary` → `output$issues_view`.  Prod SEL events
  carry `timestamp` values outside the six tryFormats (bare sequence
  numbers from FreeIPMI CSV column variants on ~9 nodes: compt337/338/341/
  343/344/345/348/371, wmaster).  `as.POSIXct(tryFormats=...)` still
  `stop()`s when NO format matches — `suppressWarnings` cannot contain a
  `stop()`.
- **Fix**: tryCatch → NA at every bare `as.POSIXct(x, tz=)` site lacking
  format/tryFormats — .cops_sel_event_time (fallback-to-string-order
  contract restored), retired inventory summary, audit-table day filter,
  collection freshness gate, TM projection, agent enrolled ordering,
  workload retention ref.  Files: R/issues_ui.R, R/app_server.R,
  R/collect.R, R/admin_sections.R, R/agent_ui.R, R/workload_store.R.
- **Test**: tests/test-issues-ui.R + contract block — "395"/"17"/"PostInit"
  stamps must not crash and must order as strings.  Suite green.
- **Deploy**: backup `/var/backups/cops-docpub/sel-parse-guard-20261203T002432Z`;
  6/6 sha256 match; cops-app + cops-refresh active; live-verified inside
  CT100 R env: `cops_hardware_issues_summary` → **243 grouped records /
  2,032 events / 34 affected nodes** (tab now renders the full SEL table).
- **Open data-quality note**: those nodes' event `timestamp` fields hold
  record indices, so First/Last columns show integers for those records —
  producer column mapping for that ipmi-sel output variant is worth a
  follow-up (informational only; ordering no longer crashes).

### SEL N/A stamps + four-field raw fallback — FIXED + DEPLOYED (8f453b39, 2026-12-03 ~01:15 UTC)

- Follow-up to F9/F10: prod SEL events carried literal `"N/A N/A"`
  timestamps (FreeIPMI emits `N/A` for date/time on records logged before
  the BMC's RTC synced — the actual crash trigger, not integer ids).
  Also found: `cops_freeipmi_parse_sel`'s legacy raw emitted four-field
  lines while `cops_parse_sel_raw` demanded six — every persisted raw in
  the snapshot silently parsed to zero events on the fallback path.
- **Fix**: `N/A` sentinels normalize to honest empty at the producer
  (`cops_freeipmi_parse_sel`), at the `cops_sel_events` boundary
  (persisted events), and in `cops_parse_sel_raw`.  Producer now emits
  the documented six-field `id | date | time | sensor | event | state`
  shape; parser accepts the four-field shape so existing raws still work.
- **Tests**: N/A→"" + six-field raw in test-freeipmi-adapter.R;
  boundary normalize + 4/6-field raw parse in test-issues-ui.R —
  freeipmi-adapter, issues-ui, sel-live, sel-oob all green.
- **Deploy**: backup `/var/backups/cops-docpub/sel-na-normalize-20261203T011040Z`;
  2/2 sha256 match; cops-app + cops-refresh active; :3838 listening.
  Live-verified: **0 events carry N/A stamps**; summary → 243 records /
  **2,035 events** / 34 nodes (+3 events recovered by the now-working
  raw fallback).

### Jobs-engine locked-store containment — FIXED + DEPLOYED (ef3f4de7)

- Deep-review finding: `cops_job_submit` documented `list(ok=...)` for
  every failure mode, but its `BEGIN IMMEDIATE` ran outside the
  tryCatch — a locked/busy jobs store threw through the function into
  the fleet-update-all observer and POST /api/v1/jobs as an unhandled
  error. Same latent class in `cops_jobs_claim`.  COMMIT/ROLLBACK now
  degrade identically (submit -> store_error, claim -> NULL + log).
- Locked-store regression test: write lock + busy_timeout=0, asserts
  neither path throws.  jobs-engine, http-api, app-authorization,
  pagination all green.
- Deploy: backup `/var/backups/cops-docpub/jobs-tx-guard-<ts>`;
  sha256 match; cops-app + cops-refresh active; :3838 listening.

### as.Date stop/length-zero guard sweep — FIXED + DEPLOYED (a949f74d)

- Deep-review finding: the F9 parse sweep covered `as.POSIXct` but not
  `as.Date`, which has identical uncontained semantics — `as.Date` with
  `tryFormats` still `stop()`s when no format matches
  (`suppressWarnings` cannot contain a stop), and `as.Date(NULL)`
  returns a length-0 Date whose `is.na()` yields `logical(0)`, making
  `if (is.na(day))` throw "argument is of length zero".
- Three latent sites fixed: `tm_restore_date` observer in
  `app_server.R` (length+NA guards cover both modes),
  `cops_rd_bios_date` in `report_data.R` (one unparseable vendor BIOS
  stamp -> honest NA instead of a dead report build), and
  `cops_lc_bios_date_score` in `report_lifecycle.R` (per-element parse
  so one bad stamp can't NA-poison the whole lifecycle score column).
- Tests: RED contract in test-report.R (unparseable BIOS date ->
  NA report field, not a throw).  test-report green.
- Deploy: backup `/var/backups/cops-docpub/asdate-guard-<ts>`;
  3/3 sha256 match; cops-app + cops-refresh active; :3838 listening.

### Mail links IP->DNS + digest badge tables — FIXED + DEPLOYED (e4b4a010)

- Operator report: digest mail "Open in COPS" links redirected to the
  raw fnd IP (192.168.216.44), not the registered DNS name; tables were
  plain-text cells.  Root cause: every mail-link site rendered
  `cops_site()$fnd` verbatim and prod configures fnd as a bare IP.
- New `cops_public_url()` (site.R) — precedence: `public_url`/
  COPS_PUBLIC_URL -> fnd URL-or-hostname -> `auth.cas.service_url`
  (only when fnd is a bare IP — an IP means "no name configured") ->
  fnd IP verbatim.  All mail link sites route through it
  (cops_email_link default, template samples, `data$cops_url` default,
  warning-engine app urls, brand wrapper {{cops_url}}).
- Shared `cops_email_badge()` pill extracted from the events-table
  sev_badge; `cops_email_table_html` now renders severity/state/status/
  result columns as tone badges (conservative vocabulary map in
  `cops_email_badge_tone`) and host columns bold-mono — digest, rule
  and event tables read as one system.  `config/site.template.yml`
  documents `public_url`.
- Tests: `cops_public_url` precedence + badge-cell contract in
  test-notification-templates.R; dashboard-link assertion now checks
  cops_public_url() instead of raw fnd.  All 8 notification-adjacent
  suites green.
- Deploy: backup `/var/backups/cops-docpub/email-publicurl-badges-20261203T225709Z`;
  6/6 sha256 match; cops-app + cops-refresh active; :3838 listening.
  Live-verified in CT100 R env: `cops_public_url()` -> "https://cops.case.edu",
  digest table emits 2 badge cells/row, `cops_email_link()` carries the
  DNS name.  No site.yml edit needed — the CAS service_url fallback
  resolves it.
- Pre-existing (unrelated): `cops-hpc-ops-backup.service` last run
  `Result=exit-code` while ExecMainStatus=0 — investigate separately.

### Mr. Kelvin unusable_response refusals — FIXED + DEPLOYED (77dfd5b7)

- Operator report: "Check cluster health" refused with
  `unusable_response — Model returned narration-only output`.
- Root cause: **every** ai.chat.request since 2026-11-26 logged
  lat_ms ≈ 60.2–60.5s — the `ai.timeout_s: 60` wall.  curl -m killed
  each SSE stream while qwen3:4b was still in its reasoning channel;
  acc stayed empty, the poll fell back to acc_reasoning, the CoT
  sanitizer stripped all of it, and the refusal surfaced as
  "narration-only" (misdiagnosed — the model was mid-thought, not
  done).  Inference on the CT100 CPU-side ollama (~4-5 tok/s) cannot
  finish a completion inside 60s; earlier successes (Nov 6–21, 28-50s)
  predate the slowdown.
- Verified on prod endpoint: `/v1/chat/completions` cannot disable
  thinking on ollama 0.40.14 (`think:false`,
  `chat_template_kwargs.enable_thinking:false`, `/no_think` all leave
  the reasoning channel populated; native /api/chat honors `think` but
  the model then leaks `<think>` narration into content instead).
- Fix: `cops_ai_chat_poll` now distinguishes a stream cut with no
  finish frame -> `model_timeout` refusal naming the clock + the
  ai.timeout_s knob, from a genuine narration-only completion ->
  `unusable_response`.  Prod `site.yml`: timeout_s 60 -> 420,
  max_tokens 1536, request_overrides.options.num_ctx 16384
  (documented roster window; previously absent -> roster silently
  truncated at the ollama default).  site.template.yml documents the
  ai: block — timeout_s must cover the whole transfer, reasoning
  tokens are invisible before the answer.
- Tests: timeout-cut -> model_timeout, finish-framed reasoning-only
  -> unusable_response.  test-ai-provider 48/48, test-ai-kelvin 21/21.
- Deploy: backup `/var/backups/cops-docpub/ai-timeout-refusal-20261204T000405Z`;
  ai_provider.R + site.template.yml sha256 match; site.yml edited in
  place; cops-app active.
- **Live-verified in CT100 R env**: `cops_ai_chat` -> ok=TRUE,
  "Cluster health: Healthy" in 133s (impossible under the 60s wall).
- Caution found during verification: prod site.yml contains UTF-8
  em-dashes in comments — `yaml::read_yaml` under a C/POSIX locale
  silently truncates at the first such byte (lib_dir, ~line 36, is the
  last parsed key; state_offload/directory/reputation/ai all drop).
  The app is safe — cops-app.service sets LANG=C.UTF-8 — but any
  Rscript/cron path that loads site.yml MUST run with a UTF-8 locale
  or it reads a truncated config.

### LDAP directory enabled + NSS placeholder GECOS stripped — DEPLOYED (a12cae27, bd6ee6a4)

- Operator report: warning-email preview `SENDABLE no — missing_email`
  for mxa1026, and the user card rendered literal "mxa1026 LDAP User"
  as the display name.
- Two roots: (1) prod site.yml `directory.enabled: no` — the CWRU LDAP
  adapter (anonymous-bind verified: uid=mxa1026 -> mail + displayName)
  never ran, so NSS-only profiles carried no mail.  (2) The node's NSS
  GECOS for this user is the service boilerplate "<uid> LDAP User" —
  persisted verbatim as display_name; `cops_uwarn_ldap_fill` only filled
  *empty* fields so the placeholder blocked the real directory name.
- Code: `cops_user_strip_placeholder_name` (user_identity.R) — "<uid>
  LDAP User" -> "<uid>", bare "(LDAP|System|Unix|NSS|AD) User"/"User"
  -> "".  Applied in `cops_user_identity_normalize` (both agent+local
  ingest paths), counted as a fillable gap in `cops_uwarn_ldap_fill`,
  and stripped at render by `cops_uwarn_friendly_name` so stale rows
  clean up on display ahead of their next sync.  exists() guards keep
  partial-source test envs honest.
- Config: prod `directory.enabled: yes` — the block already carried
  ldap.case.edu/base_dn/attrs; comment updated (adapter now supplies
  mail/name/title/dept).  site.template.yml documents the block.
- Tests: strip contract (uid+placeholder/bare placeholder/real name),
  normalize never persists placeholder GECOS, friendly_name strip,
  ldap_fill replaces a placeholder name + supplies mail.
  test-user-warnings/userdir-card/user-api all green.
- Deploy: backup `/var/backups/cops-docpub/ldap-email-gecos-20261204T001851Z`;
  2/2 + template sha256 match; cops-app active.
- Live-verified in CT100: `cops_user_sync` healed all three placeholder
  rows — mxa1026 -> Mostafa Abouzaid <mostafa.abouzaid@case.edu>,
  dxn150 -> Dinh Duy An Nguyen, mxh1029 -> Mohsen Hariri — all
  email_verified=1 source=cwru_ldap; warning previews for them now pass
  the missing_email gate (13 other mail-less profiles fill lazily on
  preview via cops_uwarn_ldap_fill).

### Vendored lldpd rollout — 1.3.7→1.3.9, F4 gate LIT (2026-12-04 ~01:45-02:30 UTC)

- Context: F4 "0 of 1,318 interfaces carry LLDP/IB peer evidence" —
  nodes had no lldpd/lldpad and no reachable package manager.  User
  directed: build lldpd from source, vendor in the agent wheel, roll
  out via agent update.
- 1.3.7 (commit 038a1d5a): vendored lldpd/lldpcli 1.0.23 built on lab1
  (glibc 2.28, embedded libevent, libc-only), `lldpd_ensure` module +
  wheel `payload` support.  Rolled fleet-wide: 266 agents updated.
- **Three live bugs found post-rollout, all fixed:**
  1. `cops_parse_net_lldp` (R side) iterated `names(j$lldp)` but real
     `lldpcli -f json` nests under `lldp.interface` — dict for one NIC,
     array-of-one-key-objects for several.  Every neighbor dropped.
     → unwrap all three shapes (4c95c4f4); deployed to CT100.
  2. `ensure()` raced at serve-start: hook thread vs priming collect —
     copyfile held the staged binary open-for-write while the other's
     execve hit ETXTBSY; both lost the spawn silently (staged, no
     daemon, zero journal lines).  → module lock + atomic tmp/replace
     stage + verified spawn retry (1.3.8, same commit).
  3. **The deep one**: the detached daemon outlives agent restarts —
     every post-update ensure() hit the alive-check early-return
     *before* `_path_prepend`, so the probe's `command -v lldpcli`
     resolved nothing → `___NET_LLDP___` empty forever (verified live
     on dgxt001: daemon answering, snapshot network$lldp empty).
     → unconditional PATH prime at top of ensure() (1.3.9, 0f9c7964).
- **Engine bug found + fixed en route** (43392f75): `cops_jobs_parent_
  refresh` sealed the update_all parent `completed_with_errors` at
  110/287 because a chunk-boundary flush ran when all *existing*
  children were terminal — dispatch continued detached.  Now skips the
  done==total seal while parent stage is DISPATCHING; dead workers
  still reap on lease expiry.  Regression test added; verified live —
  the 1.3.9 parent parked at VERIFYING, dispatched 287/287, sealed at
  full completion.
- Fleet truth (agent-registry.sqlite): **266 on 1.3.9**; 279 NA
  (pre-existing unreachable), 19×1.2.1, 2×1.3.3.  Failures both
  sweeps: classct*/classt*/labNt*/compt373/gput05x/hpc5 =
  UPDATER_UNREACHABLE (environmental, report-only per policy).
- **F4 verified live**: dgxt001 collection.node → `network$lldp` =
  {enp226s0→hpcc-kh08-msn2201 swp4, enp225s0f1→hpcc-leaf-kh08 swp4};
  `cops_switch_fabric` verified_links **2** (was 0) — counter climbs
  as the collection sweep hits remaining nodes on their cycles.
- Deploy: backups under `/var/backups/cops-docpub/lldp-parse-20261204T011701Z`
  (collect.R, engine.R); sha256-verified pushes; cops-app active.
- Note: manual daemons spawned during diagnosis on dgxt001/cradle3215t
  are the same vendored `-r` binaries — ensure() manages them as the
  "running" lane; left in place deliberately.

## 2026-12-04 — F4 actually lit fleet-wide: the ProtectSystem root cause (agent 1.3.11)

- **The real blocker found**: `cops-agent.service` runs
  `ProtectSystem=strict` — `/var/run` is read-only in the agent's mount
  namespace.  Vendored lldpd 1.0.23 compiled its privsep chroot,
  control socket and pidfile under `/var/run/lldpd*`; every
  agent-spawned daemon died at startup ("unable to create chroot
  directory") while `ensure()`'s swallowed OSError kept it silent.
  The three nodes that "worked" (dgxt001, cradle3215t, compt300) ran
  SSH-spawned daemons from my diagnosis — outside the unit namespace —
  which masked the fleet-wide failure.
- **Fix (4c5082f8)**: rebuilt binaries on lab1 with
  `--localstatedir=/var/lib/cops-agent/var` — chroot/socket/pid all
  land inside the unit's `ReadWritePaths`; `lldpd_ensure` mkdirs the
  state-dir chroot + notes spawn/stage failures on stderr (journal
  visible).  Verified live on compt301: fresh 1.3.11 process spawns
  the daemon inside the hardened unit, real neighbors flow.
- **Second bug in the same release (30604792)**: `_stage` compared
  staged vs vendored binaries by SIZE — the rebuild was byte-identical
  in size, so nodes kept old binaries (old socket path) after 1.3.10.
  Now sha256.
- **Updater bug (same commit, cops-updater 1.3.10 published)**:
  `run_staged` gated CLEAN_REMOVING on `resume_at in STAGES[:3]` —
  every first pass has resume_at="QUEUED" (not a stage) so clean
  dispatches silently skipped stop/uninstall/purge.  Gate now skips
  only on resume from CLEAN_REMOVING+.  Fleet updaters remain 1.3.3 —
  the fix propagates whenever an `updater.update` sweep is ordered.
- **Rollout accident worth recording**: `agent.update_all` with empty
  parameters resolves "latest" from registered `releases.state=
  AVAILABLE` rows — 1.3.6 at the time — so two sweeps DOWNGRADED 266
  agents to 1.3.6 (pre-lldpd).  Repaired by explicit
  `parameters=list(version="1.3.11")`.  If releases should track
  "latest", register new versions via `cops_agent_release_register` —
  1.3.10/1.3.11 wheels are published but unregistered.
- **F4 final state**: collection.full sweep post-1.3.11 →
  `nodes_with_lldp` **260/287**, `cops_switch_fabric` stats:
  verified_links **534**, verified_hosts **260**, switches **43**.
  Remaining 27 empty = 21 UPDATER_UNREACHABLE cohort + transient.
- Stale node-side manual daemons cleaned up on compt300/cradle3215t/
  dgxt001 before 1.3.10 landed (old-socket daemons would have blocked
  the alive-check respawn).
- Commits this session: 4c5082f8 (chroot rebuild + clean-gate),
  30604792 (sha256 staging, 1.3.11).  Wheels live in prod repo:
  cops_agent-1.3.11, cops_updater-1.3.10.

## 2026-12-04 — Discovery-sourced switches: commission lane + switch drawer

- **Inventory purge**: all 59 `network`-profile rows decommissioned via
  `cops_inventory_mutate` on CT100 (placements cleared, racks.csv
  regenerated — `csv_exported: TRUE`).  inventory_rows now 428 rows;
  rack_placements 368; parked assets 145.
- **Commission dropdown** (`app_server.R`): `session_fabric` reactive
  (reuses bindCached `network_model()`, else builds from
  `cops_cache_read_full()`; invalidated on `cache_mtime()`); the
  "Place an existing row" picker lists
  `cops_switch_commission_candidates()` — discovered switches only
  (`!in_inventory`); pick sets hostname + pins profile=`network` via
  `commission_switch_pick` → `updateSelectInput`.
- **Switch drawer** (`cops_switch_drawer` in network_switch.R): Node |
  Switch port | Node NIC table from fabric edges; node cells deep-link
  `node_click`.  `input$node_click` routes `device_class=="switch"`
  infra assets to it; unregistered discovered switches get the same
  drawer via the not-found fallback.
- Prod-verified: 43 candidates live, drawer renders 28-row table for
  hpcc-leaf-kh05.  Tests: tests/test-network-switch.R extended
  (candidates/links/drawer).  Deployed: backup
  `/var/backups/cops-docpub/sw-drawer-20261204T043000Z`, sha256-verified
  pushes, cops-app restarted active.

## 2026-12-04 — Switch Fabric tab: hierarchical topology explorer deployed

- **Backend** `R/network_topo_graph.R`: normalized graph on top of
  `cops_switch_fabric` edges — canonical link dedupe (same link from
  lldp+ib_sm+fdb merges, parallel NICs stay distinct), evidence classes
  verified/inferred/corroborated/conflicting/stale, conflict flags for
  NIC-claims-two-switches and port-claims-two-hosts, switch rack/role
  inferred from connectivity + `rack_placements` (never hostnames).
  View payloads: overview (aggregated only), switch star, matrix,
  ports, path BFS, health overlay; `cops_topo_graph_json` full dump.
- **Frontend** `www/topo-explorer.js` + `.css` + vendored
  `www/vendor/cytoscape.min.js` (3.30.4): 8 views, lazy expand,
  focus/neighbor dimming, search, filters, hover port labels,
  inspector, minimap, fullscreen, localStorage prefs, PNG+JSON export.
- **Channel**: `cops:topo-model` push (fingerprinted aggregate) +
  `net_topo_view` request/reply with nonce + fingerprint stale-reply
  rejection; `network_topo_download` exports normalized JSON.
- Contract tests: `tests/test-network-topo-graph.R` (dedupe/evidence/
  conflict/matrix/path) + `tests/test-topo-explorer.R` (payload/
  shell contract) — both green; network-switch suite green.
- Deployed to CT100: backup `topo-explorer-20261204T050516Z`; 8 runtime
  files sha256-verified; cops-app restarted active 05:06Z.
- Live-verified on prod data: graph builds 534 links / 43 switches /
  260 hosts / 22 rack groups (KH00–KH25 + Unracked); fingerprint
  `4b243fd4c9156e72`; payload ~268KB.
- Scope notes (honest): ELK.js/WebGL-worker layout evaluated and
  deferred — deterministic tiered/concentric layout is synchronous and
  sufficient at this fleet size; Sigma/WebGL only needed >>10k nodes.
  Switch-switch (spine↔leaf) edges can't be drawn yet — agent hosts are
  the only link endpoints in evidence; inter-switch links appear when
  switch-side LLDP/SNMP-LLDP-MIB lands via switch enrollment.
- **Deep-review fix round (same day)**: (a) `layeredRun` tier-name vs
  numeric-tier mismatch produced NaN positions → empty canvas; fixed +
  `cy.resize/fit` after tiered renders. (b) Canvas palette was hardcoded
  dark-hex — cytoscape can't evaluate CSS var() — now resolves every
  color from `--cops-*` tokens at style-build and rebuilds on
  `data-theme` flips (minimap + PNG export too). (c) Focus `.dim` and
  filter `.dim` clobbered each other → filter dimming now `.dimf`;
  detached-node focus guarded. (d) `.topo_switch_json` dropped
  `fabrics` → restored; dual-fabric switches filter correctly via
  `fabs[]`. (e) Portless (ARP/inferred) links no longer collide into
  fabricated same-port conflicts. (f) Single-fabric semantics —
  `cops_topo_link_fabric` (ib_sm wins) ends ethernet+IB double-count.
  (g) Overview carries `groups` → Group filter populates pre-expansion.
  (h) `cops_topo_search` unions switch racks with host racks.
  (i) `network_topo_download` gained the `nodes:view` guard its sibling
  handlers enforce. (j) `mk()` path classes hoisted out of `data`;
  rack-view taps lazy-expand switch stars; `+N more` chips expand fully;
  null payloads surface a status warning.
- Redeployed after fixes: backup `topo-fix2-20261204T053746Z`; 4 files sha256-verified;
  re-verified on prod: 534 links / 43 sw / 260 hosts, eth 534 / ib 0,
  conflicting 0, groups populate, search hits switch racks.
- Authenticated browser deep-review (CAS session) found + fixed the
  blank-canvas chain: (k) `buildOverview` pushed the fabric→rack edge
  inside the per-switch loop → duplicate edge ids → `cy.add` threw inside
  Shiny's swallowed `render()` → empty canvas; edges now emitted once per
  (fabric,rack) pair and `render()` is try/catch-wrapped so failures
  surface in the status bar. (l) `output$network_fabric` is a renderUI —
  every `network_model()` invalidation wipes the shell; `boot()` now
  re-renders from cached `state.model` and `populateFilters`/`boot()`
  sync `<select>` values back to persisted `state.*`. (m) model pushes
  fired on every `cache_mtime()` tick → ~25 s `session_topo_graph`
  rebuilds starved `net_topo_view` replies; the mtime trigger is now
  debounced (nav stays immediate). (n) `cops_topo_matrix` returned a
  named list → `switches` serialized as a JSON object → `unname(rows)`;
  JS `arr()` now also unpacks object-shaped arrays and unboxed scalars
  (auto_unbox) across all payload fields.
- Deployed hashes (CT100, sha256): `R/app_server.R` `4fabb9d4`,
  `R/network_topo_graph.R` `b82a19fb`, `www/topo-explorer.js` `70b8e4c8`
  — all match working tree; `cops-app` active.
- Push dedupe (o): `topo_pushed_fp` reactiveVal tracks the last pushed
  fingerprint (NA until first send); debounced `cache_mtime` republishes
  whose rebuilt graph fingerprints identically skip `sendCustomMessage`
  entirely — unchanged snapshots no longer tear down client canvas state
  or resend ~300KB.  Nav changes and explicit `net_topo_request` stay
  forced.  Client mirror: `onModel` skips `render()` when fingerprint is
  unchanged and the canvas is already painted (a DOM-wiped shell re-binds
  a fresh cy → 0 elements → renders normally).
- Live-verified authenticated, light + dark themes — all 8 views:
  overview 131 els (wrapped tier layout), hierarchy 66, rack KH00 5,
  switch star + lazy groups, matrix table (43 sw × 3 groups, cell
  counts), ports 534-row table, path "Found — 2 hop(s)"
  (hpc-ww1→hpcc-kh10-m1-e1→hpc11), health "all clear"; focus/inspector/
  minimap/filters all working; view replies arrive promptly.
- Contrast fix (p): `topo-explorer.css` used the nonexistent token
  `--cops-fg` (10 sites) → fell back to #d7dbe4 → washed-out text on the
  light theme; switched to `--cops-text` and bumped matrix hit-cell fill
  22%→30%. (q) `cops_asset_manifest()` passed `c(...)` vectors into
  length-1 `cops_asset_version` → every manifest asset emitted `?v=0`
  → browsers cached stale JS/CSS indefinitely (the source of every
  "hard-refresh" issue this session); `v()` now maps per-file so all
  deferred bundles carry real mtime+size fingerprints and self-bust on
  deploy. Deployed `www/topo-explorer.css` `a4e7ac75`, `R/cache.R`
  `da2ec2d6` — verified live via natural load (no cache-bust).
- Suites: `test-network-topo-graph.R`, `test-network-switch.R`,
  `test-topo-explorer.R` OK; `node --check` + R `parse()` clean.

## 2026-12-04 — Commission crash fix + full deployment drift audit

- **Commission crash root cause:** `observeEvent(input$commission_run)`
  calls `cops_inventory_mutate_routed()` — CT100's
  `R/data_service_client.R` was Nov-5 vintage, missing the entire routed
  layer (`mutate_routed`, `row_routed`, `live_sync_routed`,
  `live_dirty_routed`, `maintenance_routed`, `inventory_remove`).
  Deployed current file (`6d791c97`); two crash-orphaned COMMISSION jobs
  stuck `running` with NULL leases marked `failed` in
  `/var/cache/cops-hpc-ops/jobs.sqlite` (in-session jobs aren't
  lease-reaped).
- **pct push trap found:** `pct push` runs on the hypervisor and reads
  **mgm1's own `/opt/COPS`** — a stale non-git staging mirror — NOT the
  repo on lab4t. Pushes via `ssh cops-mgm1 "pct push 100 …"` deployed
  mirror-stale bytes while reporting success. Correct transport: tar
  stream (`tar -czf - -T list | ssh cops-mgm1 "pct exec 100 -- tar -xzf -
  -C /opt/COPS"`) or rsync the mirror first. Mirror now synced
  (`rsync -a`); documented in AGENTS.md "Deployment transport".
- **Full drift audit:** new `bin/cops-deploy-audit` — sha256-compares the
  complete deployable file set inside CT100 vs working tree; `--sync`
  streams all DRIFT/MISSING paths in one tar pass. Prod-owned paths
  (config/, deploy/, data/, backups/, dev/, cops-os/, audit/, binary
  payloads, caches, test results/fixtures) excluded by design.
- **Synced to CT100:** 11 stale R files (`admin_shell`, `agent_store`,
  `api/api_server`, `api/routes_bmc`, `auth_email`, `bmc_creds_ui`,
  `docs_ui`, `network_switch`, `services/bmc_creds_service`,
  `services/oob_service`, `setup_wizard`), `bin/cops-api`,
  `bin/cops-collect`, `bin/cops-deployment-paths` (nobody:nogroup-owned —
  stage+rename workaround), `bin/cops-tunnel-start`, `bin/cops-ui-verify`,
  `packaging/iso/{ks.cfg,ks-http.cfg,ks-img-flinger.cfg,img-build.sh}`,
  12+ docs files (infrastructure/, review/, network-topology-explorer.md,
  infographics generator), `AGENTS.md`, `bin/cops-deploy-audit`, ~261 test
  code files. Removed stale `tests/test-ha.R` (HA feature deleted in
  `3fcd1ddc`; backed up to `drift-sync2-20261204T154500Z`).
- **Final state:** `bin/cops-deploy-audit` → `IN SYNC` — deployed tree
  matches working tree across the entire deployable set; `cops-app`
  active. Backups: `drift-sync-20261204T152744Z`,
  `drift-sync2-20261204T154500Z` under CT100 `/opt/COPS/backups/`.

## 2026-12-04 — Violation-mail Cc (hpc-admin) + immediate outbox drain

- Request: violation mail set to automatic; ensure sends happen and
  Cc hpc-admin@case.edu.
- **Cc path added:** `cops_notify_queue(cc=)` → outbox `cc` column
  (migration) → delivery → `Cc:` header via `sendmail -t`.  Validation
  is per-address with self-de-dupe; comma-joined strings supported.
  `cops_uwarn_cfg` gains `cc_recipients` (list) merged from
  notifications.yml `user_warning_email.cc_recipients`.
- **Drain fix:** queued warnings now self-drain via
  `cops_notify_process_outbox(message_ids=)` — there is NO periodic
  outbox timer; previously mail sat PENDING until another notification
  flushed it.
- **Migration sentinel fix:** `cops_notify_init_db` fast-path sentinel
  moved `window_started`(suppression) → `cc`(outbox); old sentinel had
  silently skipped all migrations added after it.  Keep the sentinel at
  the NEWEST migrated column.
- **Config refresh:** `cops_uwarn_cfg` now calls
  `cops_notify_config_refresh()` (mtime stat) — yml edits apply without
  restart.
- **Prod config:** `/etc/cops-hpc-ops/notifications.yml`
  `user_warning_email.cc_recipients: [hpc-admin@case.edu]`
  (backup `.bak-cc-20261204`).  Activated template: `user_ai_policy_violation`
  auto_mode=automatic (Warning Center catalog).
- **Live-verified:** real queue+drain inside CT100 —
  `status=SENT, recipient=mxa1026@case.edu, cc=hpc-admin@case.edu,
  transport=local_sendmail`; migration applied at app boot; 574 SENT /
  0 pending in outbox.
- Deployed hashes verified == working tree (notification_store
  `48fece27`, user_warning_engine `96bbac94`, auth_email `bf178406`,
  notification_delivery, notification_config).  `bin/cops-deploy-audit`
  → IN SYNC.

## 2026-12-04 — User-warning email fallback domain (uid@case.edu)

- Request: when LDAP has no email, send to <user>@case.edu.
- `user_warning_email.email_fallback_domain` (notifications.yml) —
  `cops_uwarn_resolve_email()` returns stored/LDAP email when valid,
  else `<network_id>@<domain>`; unsafe localparts and unconfigured
  deployments fail closed (empty = off).  Fallback satisfies
  `require_verified_recipient` without persisting `email_verified`;
  preview exposes `recipient_fallback` for honesty.
- Prod yml: `email_fallback_domain: case.edu` (with the earlier
  `cc_recipients: [hpc-admin@case.edu]`).
- Live-verified in CT100: user `yxs1432` (NULL email) → resolved
  `yxs1432@case.edu`, `cops_uwarn_gate` origin=automatic → ok:TRUE.
  5+ prod users currently lack stored emails — all now reachable.
- Deployed `user_warning_engine.R` `2eb41346`, `notification_config.R`
  `5c8eea72` == working tree; `cops-app` active; audit IN SYNC.

## 2026-12-04 — LDAP provider suffix stripped from user names

- Prod users rows carried `display_name` like `mxy593 LDAP` — a bare
  provider tag the existing stripper missed (it required `… LDAP User`).
- `cops_user_strip_placeholder_name` now strips a trailing provider tag
  with or without `user` ("LDAP", "System", "NSS", "AD"/"ADFS" …);
  bare-tag records resolve empty → username fallback.
- Write chokepoint hardened: `cops_user_upsert` strips `display_name`
  itself — producers that bypass `cops_user_identity_normalize` can no
  longer persist placeholder names.
- Latent bug fixed: `cops_uwarn_ldap_fill` called the nonexistent
  `cops_user_record_upsert` inside tryCatch — LDAP enrichment upserts
  silently no-oped. Now calls `cops_user_upsert` with `rec$enrich_only`,
  so directory names/emails actually fill empty fields.
- Prod cleanup: 10 `<uid> LDAP` rows reset to the uid
  (backup `backups/users-preldapstrip-20261204.sqlite`); 0 remaining.
- Deployed `5ba25ef1`/`13bfb5a7`/`59bdbce3` == working tree; tests
  `test-user-registry.R`, `test-user-warnings.R` OK; `cops-app` active.

## 2026-12-05 — Automatic templates bypass incident confirm

- Request: skip the manual incident-confirm step when the mapped
  violation-mail template is `auto_mode=automatic` — otherwise mail
  never sends without a second admin click.
- `cops_uwarn_auto_confirm()` (user_warning_engine.R): pending/under_review
  incident + mapped template `automatic` + `require_admin_confirm=0` →
  self-confirm as `system` — same `cops_credit_deduct_incident` +
  atomic `cops_user_incident_transition` + `confirmed_violations` bump
  + audit row as a human confirm, then `cops_uwarn_dispatch_incident`.
  Manual/observe templates still park at `pending`; critical keeps its
  double gate (manual + require_admin_confirm).
- Wired at the single creation funnel `cops_svc_incidents_from_finding`
  (user_service.R) — covers workload-UI promote, `/api/v1` and the
  internal dispatch.  The dedupe path (`cops_incident_from_finding`
  returns the existing row) means re-promoting a pending incident
  auto-confirms it once its template flips to automatic — natural
  backfill for incidents parked while the template was manual.
- Prod state: only `user_ai_policy_violation` is automatic; all
  deduction-bearing violation templates stay manual.
- Test added (test-user-warnings.R): seeded workload finding → promote
  → incident already `confirmed`/`confirmed_by=system`, HIGH deduction
  applied, automatic notice logged; manual template still parks pending.
- Deployed `user_warning_engine.R` + `user_service.R` via tar stream;
  `cops-app` active; `bin/cops-deploy-audit` → IN SYNC.

- Follow-up (same session): zero-touch pipeline — `cops_uwarn_auto_promote`
  (user_warning_engine.R) runs inside `cops_workload_sweep` on every
  `→firing` transition: finding whose mapped template is automatic +
  !require_admin_confirm → incident created → self-confirmed → notice
  dispatched, no promote click.  Capped by
  `notifications.max_events_per_cycle` (20 default); repeat offenders
  re-map to `user_repeat_violation` (manual) and park pending — the
  escalation gate survives.
- `bin/cops-workload-poll` now sources the warning stack (user_store,
  reputation, user_identity, directory_ldap, user_warning_templates,
  user_warning_engine, mail_discovery, auth, auth_email) so promotion +
  sendmail drain happen in the sweep process — cops-refresh invokes the
  poll per tick so no daemon restart is needed; it inherits
  `COPS_NOTIFICATIONS_CONFIG=/etc/cops-hpc-ops/notifications.yml`.
- NOTE: `cops-hpc-ops-notify-worker.timer` DOES drain the outbox
  periodically (`bin/cops-notify process`) — the queue's self-drain is a
  latency optimization, not the only sender.
- Tests (test-user-warnings.R): synthetic transitions → firing finding
  auto-promotes (confirmed/system/deducted/noticed); manual-mapped
  finding creates no incident row.  test-workload-policy.R unaffected
  (exists-guarded call).

## Outbox claim-expiry fix (2026-12-05, session tail)

- Symptom: violation mails went FAILED attempt_count=1 with "Delivery
  outcome unknown after worker claim expired" (12 rows tombstoned); the
  mails had likely been accepted by sendmail but the outcome write never
  landed.
- Root cause: the notify worker holds BEGIN IMMEDIATE across its full
  287-node evaluation (~35s). Any short write in the drain path —
  recover_claims tombstone, claim UPDATE, outbox INSERT, finish_attempt
  UPDATE+INSERT — died at the 15s busy_timeout when it collided. The
  finish write loss was the harmful one: send already happened, claim
  then expired, recovery tombstoned a delivered mail as FAILED.
- Fix: `cops_db_lock_tolerant(fn, timeout_ms)` in utils.R — retries
  savepoint-atomic/idempotent writes through lock-busy for up to 90s.
  `cops_db_begin_immediate` now delegates to it. Applied at every write
  in the mail path: cops_notify_queue (queue INSERT, dedupe-guarded),
  cops_notify_claim_message (claim UPDATE), cops_notify_recover_claims
  (tombstone + exhausted UPDATEs), cops_notify_finish_attempt (outcome
  UPDATE + attempt INSERT). Claim token + savepoints keep every retry
  idempotent — no duplicate sends, no double attempt records.
- Live-verified inside CT100: queue→drain under real worker load now
  records SENT|local_sendmail|ACCEPTED 0 where it previously threw
  "database is locked" or stranded SENDING→FAILED tombstones.
- The 12 pre-fix tombstoned rows stay FAILED by design (duplicate-send
  guard); their real delivery state is unknowable — the tombstone text
  is the honest record. To resend: manually UPDATE those rows back to
  PENDING (operator decision, not automated).
- Remaining known issue: `cops_workload_notify` (admin event feed,
  separate from user mail) still drops transition events on lock
  contention — same retry pattern could be applied there if the event
  feed matters.

## 2026-12-05 — Agent 1.3.12 (uncommitted): SSH cert exchange + in-band VNC lanes

- **Scope**: operator-requested agent rollout items 2+3 (item 1 — agent
  in-band BMC account + random password — was already complete/verified).
- **New agent modules**: `agent/cops_agent/ssh_access.py` (host-pubkey
  report + mTLS-gated apply of user-CA anchor + signed HostCertificates;
  Include-aware sshd drop-in or marked managed block; `sshd -t` validate
  + rollback; reload never restart; `ssh_access.json` 0600 state,
  content-addressed `applied_serial`) and `vnc_provision.py` (local
  racadm iDRAC9/cfgVncServer VNC enable + random 8-char password via
  0600 `racadm -f`; honest disabled reasons; merges `vnc` block into the
  bmc_account state record, re-binds `account_id`, re-arms
  send-until-acked).
- **Wiring**: `heartbeat.py` sends `ssh_access` request + applies reply
  `ssh` block (mTLS re-checked inside apply); `cli.py` `vnc-provision` /
  `ssh-access` subcommands + service-start `needs_vnc` gate;
  `bmc_provision.py` calls VNC under the same flock; `required_modules`
  declares `ssh_access.py` startup-required.
- **Mgmt side**: `R/services/ssh_ca_service.R` (new) — user/host CAs
  under `ssh_ca_dir` (site key, default `/etc/cops-hpc-ops/ssh-ca`,
  env `COPS_SSH_CA_DIR`), host-cert signing for principals from enrolled
  asset identity + reported addresses only, per-node
  `nodes/<host>.json` records, `cops_ssh_console_args` (managed
  `@cert-authority` known_hosts + 30d console cert, honest-degrade empty
  when no CA).  `R/agent_store.R` heartbeat merge + `ssh` reply;
  `bin/cops-api` fast path serves stored records inline, drains to R
  only when signing needed; `R/services/bmc_creds_service.R` sanitizes
  the `vnc` block onto the credential record (dedup-covered);
  `oob_service.R` surfaces `provision_reason` on disabled blocks;
  `zz_console.R` ssh launch prepends console args.
- **Contracts**: heartbeat `ssh_access` request `{applied_serial,
  host_keys[{file,type,key}]}`; reply `ssh` = `{serial,user_ca,
  principals,host_certificates}` or `{serial}` marker.  `bmc_account.vnc`
  = `{enabled,port,password,provider,provisioned_at}` or
  `{enabled:false,reason}`.
- **Tests**: `test_agent_ssh_access.py` (14), `test_agent_vnc_provision.py`
  (9), `test-ssh-ca.R`, `test-bmc-creds.R` vnc block, `test_cops_api.py`
  ssh fast-path (7), `test-agent-identity.R` ssh heartbeat block — all
  green 2026-12-05.
- **Outstanding**: NOT committed, NOT deployed; no live-node
  verification performed or required.  `cops_console_start_ssh` CA args
  only verified via unit-level `cops_ssh_console_args` fixture (no live
  ssh).  Publish path: `release-publish` builds the 1.3.12 wheel from
  `packaging/pypi/cops-agent/pyproject.toml`.

### Agent 1.3.16 — BMC provisioning honest-negative lane — 2026-12-06 (deployed CT100)

- **Gap proven in prod**: 266 registered agents on feature-bearing
  1.3.15 beating live, zero provisioned BMC accounts in the store —
  and no way to distinguish "provision failed" from "not yet attempted":
  `provision()` returned None silently at four gates; compt360's live
  beat carried `"bmc_account": null`.
- **Agent**: `bmc_provision.py` records reason-coded failure records
  (`no_inband_device`, `ipmi_config_missing`, `no_user_slot`,
  `commit_failed`, `provision_error`) in the state file — credential-less,
  so `has_account()` stays false and service restarts retry transient
  causes.  New `provision_status()` mirrors the record as the secret-free
  `bmc_provision` heartbeat field; `sync_reported` never ack-writes
  credential-less records; VNC never merges into one.
- **Mgmt**: drain stores status into a new secret-free `node_provision`
  store section keyed by the pre-beat enrolled name; a landing credential
  clears the stale failure; `cops_bmc_creds_list` surfaces
  `provision_status`; Config → BMC Credentials renders a per-node failure
  table with human-readable causes.  `bin/cops-api` fast path drains
  status beats only on change (mtime-cached store compare — the status
  rides every beat once attempted).
- **Tests**: `test_agent_bmc_provision.py` (19), `test_cops_api.py` (+9
  drain-compare), `test-bmc-creds.R` status block, `test-agent-identity.R`
  drain delivery — all green; full python agent suite 11/11.
- **Deployed**: repo IN SYNC with CT100, `cops_agent-1.3.16` wheel
  published to the edge index, cops-api/cops-refresh/cops-app restarted
  active.  Fleet pickup requires an operator-authorized rollout (or a
  node's next install/update/restart) — nodes still on ≤1.3.15 report no
  status until then.

### Agent 1.3.17–1.3.19 — provision_error detail, read-only /run fallback, commit stderr — 2026-12-06 (deployed CT100, verified end-to-end on compt360)

- **Operator-authorized single-node proof** (compt360 only; rollout
  pause latch lifted momentarily per dispatch and re-armed immediately —
  fleet-wide rollout still requires separate authorization):
  - 1.3.17: `provision_error` failure records carry a sanitized
    exception signature (`detail`, printable ASCII, byte-safe both
    agent-side and mgmt-side — `useBytes` gsub, capped).  First live
    result: `OSError: [Errno 30] Read-only file system:
    '/run/cops-bmcconf-*'` — compt360's /run is read-only.
  - 1.3.18: commit-file staging falls back from /run to the system
    temp on OSError (0600 root-only either way; the password already
    persists in the root-only state file, so nothing new is exposed).
    Result: failure advanced to clean-gate `commit_failed` — staging
    fixed, commit itself then refused.
  - 1.3.19: `_commit` returns the failing verify key or the flattened
    ipmi-config stderr tail + rc as the failure detail (password
    scrubbed defensively).  On re-provision the commit landed cleanly:
    slot 3, privilege echo Administrator.
- **END-TO-END VERIFIED ON REAL HARDWARE** (2026-12-06T02:10Z):
  `node_credentials.compt360` holds the first agent-provisioned BMC
  account fleet-wide (`source: agent_provisioned`, slot 3, account_id
  e5ee87a45954, `superseded_profile: Current-Drac`), and the OOB lane
  authenticated with it — `cops_bmc_creds_test('operator-console',
  'compt360')` → `status: reachable`, `profile: agent_provisioned`,
  `detail: chassis power status succeeded` against 192.168.178.20.
- **Drain-error observability**: `cops_identity_refresh` heartbeat-drain
  failures now log via `cops_swallow_log` (were silently swallowed —
  production-verified invisible stall).  Note: drain merges lag
  minutes behind beat arrival in cops-refresh's long cycle; manual
  flush path is `bin/cops-collect identity-refresh` (idempotent).
- **Releases**: 1.3.17/1.3.18/1.3.19 all registered in the production
  channel; wheels published to the edge index; repo IN SYNC (prod-owned
  RULE.md excepted by design).

### Production deployment — 2026-12-05, installer PIP_CERT + pip-wheel staging (compt360)

- User-authorized deploy into CT 100 (`cops-core` on cops-mgm1) of:
  `packaging/agent-repo/install.sh` (final stamp `a2b15acb…`),
  `bin/cops-repo-publish`, and a local wheel cache
  `packaging/agent-repo/wheels/pip-{21.3.1,25.1.1}-py3-none-any.whl`
  (binaries gitignored/fetched, never committed — manifest pins in
  `PINNED_WHEELS` carry the PyPI sha256 + `files.pythonhosted.org` URL).
- **Root causes fixed (two live failures on compt360):**
  1. `PIP_INDEX_URL: unbound variable` under `set -u` — freeipmi block
     ran before bootstrap exported it (fix committed `ecf53a95`,
     deployed earlier same day, stamp `d3d8e503…`).
  2. `CERTIFICATE_VERIFY_FAILED` on `pip install cops-agent==1.3.15` —
     installer exported `REQUESTS_CA_BUNDLE` which pip does NOT honor;
     correct env is `PIP_CERT` (pip `--cert` = alternate CA bundle).
     Both export sites now carry `PIP_CERT` + `REQUESTS_CA_BUNDLE`.
  3. `No matching distribution found for cops-updater==1.3.15` —
     installer pinned `UPDATER_SPEC="cops-updater==$PIN_VER"` but the
     dists version INDEPENDENTLY (agent 1.3.15 vs updater 1.3.10 —
     agent-only releases never bump the updater pyproject).  Updater
     now resolves the index's newest (`cops-updater` unpinned), same
     contract as the staged updater's own `pip install --upgrade`;
     post-install assert requires agent==pin + updater present.
- **Venv-pip provisioning gap closed:** install.sh expects
  `pypi/packages/pip-{21.3.1,25.1.1}-*.whl` by direct URL to provision
  old/missing venv pip — they were never published (404 seen live).
  `cops-repo-publish` now stages them on EVERY publish path
  (`stage_pinned_wheels`): existing file verified, corrupt file fails
  closed, absent file fetched from the pinned PyPI URL (local
  `wheels/` cache consulted first — offline publish hosts keep
  working), fetch failure warns+skips so startup self-heal survives
  offline.  install.sh also sha256-verifies the fetched wheel
  (`sha256sum -c` against the embedded pins) — the `-k` transport fetch
  no longer decides integrity.
- **Topology correction same day:** `site.yml mgmt_ip`
  `192.168.223.215 → 192.168.212.100` (CT 100's eth3 labfab interface —
  direct edge, native `:3836` listener, already `mgmt_edge`'s URL).
  A socket-proxy on cops-mgm1 `212.43:3836` was created then REMOVED —
  HANDOVER policy: no new forwarders for agent traffic.  Edge cert SANs
  auto-cover advertised IPs (verified: `212.100`, `212.43`, `216.44`,
  `196.100`, …).  UI install line now falls back to
  `http://192.168.212.100:3836/cops-agent.sh`.
- Verified: served artifact stamped `a2b15acb…`, `bash -n` clean,
  `pip` project indexed, wheels 200-reachable in packages/; heartbeat
  edge advertisement leads `192.168.212.100`; site-config 38/38-mode +
  freeipmi 17 + publish 7 tests green.
- Rollback: `/root/cops-deploy-backup-20261205/` in CT 100 (pre-fix
  install.sh source + artifact, old site.yml).  Wheels removal =
  delete the two files in `pypi/packages/` + `--reindex`.
- Outstanding: compt360 re-run is operator-side (root SSH denied by
  design).  `installer build unknown` still prints on prod — the
  deployed tree is not a git worktree; cosmetic.

## 2026-12-06 — Comprehensive audit (5 passes) + fleet purge/ship + BMC drain root cause

- **Fleet operations (operator-authorized):** purged 22 dead-agent
  servers + 3 never-enrolled stubs from inventory; restored 287
  PDU/switch infra devices whose removal had broken rack elevation
  views; shipped agent 1.3.21 — all 270 live agents converged.
- **BMC provision "silent loss" root cause — NOT a code bug:** agent
  retry→beat→merge pipeline verified end-to-end (compt303 SSH: cred
  provisioned 04:27Z, rides every beat). The loss was drain *context*:
  headless `cops_agent_heartbeat` flushes without
  `R/services/bmc_creds_service.R` sourced → the
  `exists("cops_bmc_creds_store_agent")` gate silently skipped the
  lane. Production drain (`bin/cops-collect identity-refresh`) has it;
  backlog converged (agent_provisioned 61→69). Beat ack echoes under
  `data$bmc_account_stored`.
- **Audit fixes (uncommitted on main):**
  - BUG-001 (S2): `ai_provider/ai_context/ai_ui/ai_chat_ui` were in NO
    source list — `cops_ai_assistant_server`/`cops_ai_config_ui`
    unresolvable. Wired into `COPS_R_SOURCES_LATE` (app.R).
  - BUG-002 (S3): startup-guard fixture drift — 5 tests now pin
    `COPS_AUTH_MODE_FILE`/`COLLECTION_FILE`/`LOG_DIR`/`CACHE_DIR`.
  - BUG-003 (S3): `.gitignore` += `config/*creds*.json` (example
    negated) — SNMP secrets can't be committed.
  - BUG-004 (S3): `global_rules.md` Git-section corruption repaired;
    4 dangling `RULE.md` refs in AGENTS.md repointed.
  - BUG-005 (S4): `test-bmc-creds-observers` rewritten to the
    agent-provisioned contract.
  - Hardening: `agent_store.R` emits once-per-process `[heartbeat]`
    message when a beat carries `bmc_account` but the store function
    isn't sourced — silent lane-skip is no longer silent.
- **Verification:** R suite 51/51, pytest 372/372, `bin/cops-ui-verify`
  browser E2E **278/278** (all 9 tabs, zero console errors, production
  immutability asserted; evidence `/tmp/cops-ui-audit`, 23 PNGs).
  Playwright harness provisioned at `/tmp/pw-harness` — set
  `COPS_UI_NODE_PATH=/tmp/pw-harness/node_modules`,
  `PLAYWRIGHT_BROWSERS_PATH=/tmp/pw-harness/browsers`,
  `COPS_UI_BROWSER=.../headless_shell` to reuse.
- **Reports:** `audit/{BUG_HUNT_REPORT,DEAD_CODE_REPORT,SECURITY_REVIEW,
  PERFORMANCE_REPORT,REGRESSION_TEST_REPORT,REPOSITORY_COVERAGE}.md`.
- **Env-blocked:** `test-fresh-node-e2e.sh` needs bwrap capabilities
  this container lacks (12/61 inner checks pass, all failures = bwrap).
- **Outstanding:** commit of the 12 modified + 6 report files is the
  operator's per policy; CT100 flush was converging at handoff.

## 2026-12-06 (cont.) — Cross-boundary audit: 2 production bugs + 2 regression tests

- **BUG-006 (S2):** `cd7602ad` retired `cops_collect_sel_export` under a
  mistaken "zero callers" premise — `bin/cops-collect sel-export`
  (dispatch target of `/api/v1/nodes/<n>/sel/export`) still called it.
  Restored the 11-line shim in `R/collect.R`.
- **BUG-007 (S2):** same commit removed `cops_inventory_import_file`;
  `bin/cops-inventory-import` called it. Inlined the `readLines`
  wrapper preserving the `res$error/report/frame` contract.
- **New regression tests:** `tests/test-bin-call-sites.R` (all 184
  bin→R call sites resolve; guards the R↔bin boundary an R-only grep
  cannot see) and `tests/test-ai-wiring.R` (BUG-001 load-list
  membership+order, negative-verified).
- **Boundaries verified clean:** cops-api COMMANDS→collect dispatch
  (3 legit remaps), JS setInputValue→input$* (32/32),
  R sendCustomMessage→JS handlers (32/32 via direct +
  onMessage-wrapped), JS/R→API URLs (all resolve — slurm/* are
  exporter-facing).
- `RULE.md` live pointers fully repointed (docs/prompts, skills,
  README/CONTRIBUTING); remaining mentions are historical attribution.

## 2026-12-06 (deploy) — audit commit 91b218e7 deployed to CT100

- Committed `91b218e7` (31 files: 7 bug fixes, drain-lane warning,
  2 systemic regression tests, 6 audit reports, docs repoints) and
  pushed to `origin/main` (`7397e529..91b218e7`).
- Deployed to prod container (CT100 `cops-core`) via the tar-stream
  convention: backup at
  `/var/backups/cops-docpub/cops-audit-91b218e7-20261206T061057Z`
  (31 files), all md5s verified post-sync, then
  `systemctl restart cops-app cops-api cops-refresh`.
- **Post-deploy smoke (bounded, read-only) — all PASS:**
  units active (app PID 398765 @ 06:11:06Z); app `200` on
  `http://192.168.196.100:3838/`; agent-edge `/api/v1/health` `200`
  (`edge:true`) on `:3836`; full API `401`-auth-gated on `127.0.0.1:8000`;
  `bin/cops-collect sel-export compt303` returns real SEL CSV
  (BUG-006 route live); app journal clean of `could not find function`
  / errors (only pre-existing cosmetic `loadcmp` locale warnings);
  new `credential lane skipped` warning present but quiet (correct —
  only fires on an actual lane skip).
- **Known pre-existing:** `cops-hpc-ops-backup.service` failed at
  02:33Z (timer-triggered, ~3.5h before this deploy — unrelated).
- Authenticated browser smoke of the deployed URL: NOT RUN (no
  authorized session in this session; fixture E2E 278/278 covers UI).

## 2026-12-06 (cont.) — 10.77.0.0/16 fabric decommissioned

- Symptom: `cops-hpc-ops-backup.service` failed at 02:33Z —
  `ssh: connect to host 10.77.10.1: Network is unreachable`. First
  failure in ≥14d of journal.
- Root cause: a Proxmox web-UI networking apply at ~00:07Z
  (`srvreload:networking` by root@pam) rewrote CT100's container
  config, dropping its fabric legs `net0` (eth0, 10.77.10.100/24 on
  vmbr1) and `net1` (eth1, 10.77.20.100/24 on vmbr2). The 10.77.x
  bridges were host-local (bridge-ports none) — only CT100 used them.
- Operator directive: decommission the fabric, do not restore.
- Removed (prod): `ExecStartPost` mirror step via systemd drop-in
  `/etc/systemd/system/cops-hpc-ops-backup.service.d/no-dr-mirror.conf`
  (keeps local verified backup, drops the DR leg); `COPS_DR_HOST` from
  CT100 `/etc/cops/cops.env`; dead eth0/eth1 stanzas from CT100
  `/etc/network/interfaces`; vmbr1/2/3 kernel bridges on cops-mgm1;
  `/etc/network/interfaces.d/cops-lab` (bridge stanzas); all
  `-s 10.77.0.0/16` SNAT post-up rules from `interfaces.d/cops-oob`
  (host OOB `ip addr add` aliases retained — not fabric-dependent) and
  the copshbw stanza in `interfaces`; six 10.77.x `/etc/hosts` entries
  (bind-mounted into CT100).
- Removed (repo): `ExecStartPost` + DR wording from
  `deploy/systemd/cops-hpc-ops-backup.{service,timer}` so the mirror
  step cannot resurrect on redeploy. `bin/cops-backup-mirror` remains
  as a generic tool (DR_HOST-configurable) but is no longer invoked.
- Note: `bin/cops-backup-mirror`'s DR default target (10.77.20.110)
  and any doc references to "off-CT DR mirror" are now historical —
  there is no DR target until a new fabric/host is designated.

### BUG-008 (S2) — credential store self-duplication (found via backup wedge)

- Symptom: post-teardown backup run wedged 18min+ at 100% CPU on
  `openssl x509 -in /etc/cops-hpc/bmc_creds.json`; the file was 39.4MB
  (2,925 top-level keys — 730 `key.N` generations appended since ~00:11).
- Root cause: `.cops_bmc_creds_read` filled defaults via
  `c(cfg, list(profiles=…, node_credentials=…, username=…, password=…))`
  — duplicated names, and `jsonlite::toJSON` applies `make.unique()`,
  so EVERY read-modify-write appended `profiles.N`/`node_credentials.N`/
  `username.N`/`password.N` copies of the whole store (~54KB/write,
  heartbeat cadence).  In-process consumers read the first match, so
  only the file grew — invisible until the trust-scan probe choked.
- Fix (repo): read now strips `^(profiles|node_credentials|username|
  password)\.[0-9]+$` keys and fills only missing keys — the store
  self-heals on the next write.  Regression block added to
  `tests/test-bmc-creds.R` (no `.N` keys on disk; second cycle
  byte-stable; corrupted file repaired, unrecognized keys preserved).
- Prod remediation: fixed file deployed; creds file surgically deduped
  (snapshot `bmc_creds.json.pre-dedup-1796580184`, 0600 preserved,
  39.4MB → 152KB); `cops-app`/`cops-refresh` restarted; backup unit
  re-ran green in <4min.
- Also noted: the pre-existing `bmc_creds.json.pre-purge-1796533845`
  (11MB) shows the corruption predates the deploy — an operator purge
  at 05:10 snapshotted the already-corrupted file.

### Agent 1.3.22 — BMC provision fallback ladder (uncommitted→committed)

Fleet `node_provision` failure table (22 nodes) → repo fixes in
`agent/cops_agent/bmc_provision.py`:

- `ipmi_config_missing` (7: cradle*/sdle*/hpc-ww1) and
  `commit_failed` (8: rds*/sdle* — "Invalid/Unsupported Config" on the
  bundled Password key): new **ipmitool fallback lane** — runs when
  ipmi-config is absent OR its commit is rejected; own slot scan
  (`user list` parse), `user set password` via **stdin** (never argv),
  `setaccess`/`sol payload`/`user enable`/`user priv=4` sequence, and
  post-commit re-list verify.  ipmitool never overrides ipmi-config's
  "table full" verdict — both tools see the same slots.
- `no_inband_device` (6): `modprobe ipmi_devintf/ipmi_si/ipmi_msghandler`
  attempted before declaring failure — driver is present-but-unloaded
  on many fleet images.
- `no_user_slot` (classt02): NOT repo-fixable — all named slots are
  operators' (never repurposed by design).  Needs an operator to free
  a BMC user slot; the honest-negative record stays correct.
- Tests: 4 new cases in `tests/test_agent_bmc_provision.py`
  (modprobe-then-glob, ipmitool-only path with argv-clean password,
  config-reject→ipmitool fallback, both-tools-absent reason).
  30/30 pass.
- Shipping requires a fleet rollout — operator authorization pending.

## 2026-12-06T18:3xZ — agent 1.3.23: in-band BMC-IP detection reinstated

- Symptom: rds* node drawers show POWER/THERMAL "not collected" —
  6/8 rds assets have no binding BMC IP.  `bmc_detect.py` was a
  cache-only stub since the in-band purge (`320ebd0a`), so agents never
  reported `bmc_ip` and `.cops_inventory_record` had nothing to promote
  into `inventory_rows.bmc_ip` (the `cops_oob_endpoint` "inventory"
  binding).  Only 2 rds nodes retained pre-purge detected values.
- Fix: restored the pre-purge detector (from `4ea5cf1e`) —
  `ipmitool -I open lan print` default channel then 1/8, hourly cache,
  60s fail-retry — as the identity/credential-discovery lane ONLY.
  Power/SEL/thermal remain OOB-FreeIPMI-exclusive; no in-band device
  still reports empty honestly.  Server side needed nothing: heartbeat
  writes `agent_bmc_ip`, projection promotes it, `cops_oob_endpoint`
  binds it — verified intact end-to-end.
- Commit `06ee831b` (agent 1.3.22 -> 1.3.23); tests rewritten for the
  reinstated contract, 442/442 pass.
- Shipped: wheel published, release registered, rollout dispatched
  (group `job-agent-update-all-af2ec2a14c`).

## 2026-12-06T18:5xZ — agent 1.3.24: ipmitool provision 16-byte password fix

- After 1.3.23 landed, all 8 rds nodes re-attempted provisioning at
  service start and STILL failed commit_failed — the ipmitool fallback
  ran but its `user set password` used the interactive/stdin form,
  which emits the 20-byte IPMI 2.0 packet.  The rds Supermicro BMCs
  enforce the 16-byte IPMI 1.5 field: live probe on rdsbes1901 showed
  "Request data field length limit exceeded" for stdin form vs success
  for `user set password <slot> <pw> 16`.  Same boundary rejects
  ipmi-config's Password key ("Invalid/Unsupported Config") — both
  tools hit it, which is why the whole class was stuck.
- Fix: password rides argv with the explicit `16` selector (portable —
  every IPMI BMC accepts 16-byte; 20-byte is the optional extension).
  The `cops` user already exists on these BMCs (username/priv survived
  the partial ipmi-config commits); the password was the only rejected
  write.
- Commit `bd78a3d3` (agent 1.3.23 -> 1.3.24); 442/442 tests pass.
- Shipped: wheel published, release registered, rollout dispatched
  (group `job-agent-update-all-83f34d41fb`).

## 2026-12-06T19:4xZ — agent 1.3.25: CPU utilization self-samples (no warmup)

- Symptom: node drawers flash "WARMUP" for CPU usage after every agent
  restart — the entire fleet lit up warming_up simultaneously during
  rollouts.  `_collect_utilization` held its /proc/stat baseline in
  module-global `_PREV_PROC_STAT`, so the first collect_node() per
  process always reported `cpu_status=warming_up` with no value.
- Fix: switched to `_cpu_util_sample()` — the self-contained 0.2s
  /proc/stat delta `api_cpu`/`api_utilization` already serve — so every
  call carries a real reading and there is no baseline to warm up.
  `warmup` stays in the payload (always false) for schema compat;
  `cpu_status` is now ok/error from this path.  R merge and
  `cops_metric_display` still tolerate warming_up from older agents.
- Deleted `_PREV_PROC_STAT` entirely; also removes a benign
  first-read race under threaded requests.
- Commit `0120933b` (agent 1.3.24 -> 1.3.25); 15/15 util tests + all
  12 agent test files pass; R-side telemetry tests untouched (they
  exercise the merge's warming_up path, still required for old agents).
- Shipped: wheel published, release registered, rollout dispatched
  (group `job-agent-update-all-aaf01d5324`).  Note: a stray earlier
  dispatch to 1.3.24 (`job-agent-update-all-3aaf944d2d`) also ran —
  operator CLI quirk: `bin/cops-collect` payloads are FILE PATHS, not
  inline JSON; a `--data`-style arg silently parsed empty and resolved
  desired_version to "latest"=1.3.24.  Harmless no-op on already-1.3.24
  nodes; empty release row deleted.

## 2026-12-06T20:1xZ — agent 1.3.26: honest slot failures + inert-stub reclaim

- Driver: the `no_user_slot` failure cohort (classt02, hpc-ww1,
  sdle3101-3t) turned out to be ALL misclassification — live probes
  showed empty user tables on sdle and an unenumerable BMC on
  classt02.  Three root causes in `_provision_locked`:
  (1) ipmitool-lane commit rejection left `slot=None` → reported
  no_user_slot instead of commit_failed;
  (2) a user table that could not be READ at all (classt02's BMC
  rejects every in-band command incl. device id, 0xd5) also reported
  no_user_slot → new reason `enumerate_failed`;
  (3) a genuinely full table reported no detail → now carries the
  slot:name occupant map.
- Reclaim ("let provisioning clean up slots"): reusable now includes
  named stubs that are DISABLED + NO ACCESS priv — cannot authenticate
  over LAN, so reclaiming takes nothing from the operator.  Disabled
  accounts holding a privilege stay operator property; User1
  untouchable.  `(name)` placeholders count as empty on both lanes.
- UI: `enumerate_failed` label added (bmc_creds_ui.R); service comment
  updated.  Reason fallback covers any unknown code.
- Commit `275c8874` (1.3.25 -> 1.3.26); 35/35 provision tests.
- Shipped: group `job-agent-update-all-a783f1422a`, 269/269 COMPLETED
  (compt365 skipped at dispatch — still settling from 1.3.25).
- VERIFIED LIVE post-rollout: sdle3101t provisioned slot 3 `cops` at
  19:48Z — the earlier "Unspecified error" rejections were a ~20-min
  transient window, retry-on-restart healed it.  sdle3102t/3103t and
  hpc-ww1 now honestly `commit_failed`; classt02 `enumerate_failed`.
  All 8 rds nodes honestly `commit_failed` (persistent firmware wall —
  NOT the sdle transient; the onboarded-creds/mc-reset decision is
  still open).
- Note: creds/provision status land via the heartbeat_queue →
  `cops_agent_heartbeat_drain` inside the node cycle (~30 min; beat
  dedupes per-agent so the newest payload carries the truth).
- CPU warmup verification: post-1.3.25 sweep shows warmup=0 fleet-wide
  (268 fresh ok samples; 132 older-path records carry no utilization
  block — separate lane, not the warmup defect).

## 2026-12-06T20:3xZ — fleet BMC-provision state resolved (post-1.3.26)

- Fleet uniform 270/270 on agent 1.3.26 (compt365's skipped dispatch
  self-resolved via its in-flight job — heartbeat-verified 1.3.26).
- Creds store sweep: 249 real provisioned `cops` credentials + 69
  legacy profile bindings; provision reasons all honest now:
  `no_inband_device` ×6 (BMC-less VMs — correct negative),
  `ipmi_config_missing` ×3 (cradle3215-17t — neither tool installed,
  node-level packaging need), `enumerate_failed` ×1 (classt02 —
  BMC rejects all in-band commands), `commit_failed` ×11
  (rds×8 persistent firmware wall; sdle3102t/3103t + hpc-ww1
  transient-window rejects — retry only rolls on service restart).
- sdle3101t's earlier misdiagnosis corrected in-file: its "firmware
  wall" was a ~20-min transient rejection window — the 19:48Z retry
  landed slot-3 `cops` + reported via heartbeat_queue drain
  (queue backlogs post-rollout; creds land on drain cadence, not beat).
- rds onboarding path chosen by operator: store the rds BMC `root`
  password as a creds profile, bind to the 8 rds nodes, then verify
  OOB auth over LAN.  Awaiting the password (file drop or paste).

## 2026-12-06T20:4xZ — operator-authorized provision retries (sdle3102t, sdle3103t, hpc-ww1)

- Ran `cops-agent bmc-provision` (one-shot CLI, same provision() path as
  service start) on the three authorized nodes — all returned
  `commit_failed` (`ipmitool set password rc=1 "Unspecified error"`).
  sdle3102t's enumeration recovered since the last probe (reached the
  password stage); writes still refused on all three.  Windows remain
  closed; restart-driven retries keep rolling.
- rds creds: operator decision — deferred; nodes stay on honest
  `commit_failed` until the root password is onboarded.
- Note: `cops-agent bmc-provision` writes the same bmc_account.json
  record and holds bmc_provision.lock — safe alongside the running
  service (serve-time provision is start-only).

## 2026-12-06T20:5xZ — remaining failure-class diagnostics (read-only)

- classt02 `enumerate_failed` root cause: BMC is HUNG — dmesg shows
  `ipmi_si IPI0001:00: KCS in invalid state 7` (host KCS transport
  wedged, driver loaded, /dev/ipmi0 present but every command gets
  0xd5) AND LAN side times out (192.168.180.202 — old_DRAC profile
  auth never reached).  Both planes dead → physical/DRAC recovery
  only; nothing in-band or LAN can fix it.
- cradle3215-17t `ipmi_config_missing` verified honest: /dev/ipmi0 +
  5 ipmi kernel modules present (real BMC, driver healthy) but zero
  userspace tools (no ipmitool/ipmi-config/ipmi-sensors).  x86_64.
  Paths: (a) install ipmitool/freeipmi on the three nodes (external
  change, needs approval), or (b) vendor a static ipmitool into the
  agent like lldpd (`lldpd_ensure` precedent — /var/lib/cops-agent/bin)
  — repo feature, unbuilt.
- Fleet uniform 270/270 on 1.3.26 (agent-registry assets table).

## 2026-12-06T20:5xZ — agent 1.3.27: raw KCS device lane (ipmi_config_missing retired)

- agent/cops_agent/ipmi_kcs.py: pure-Python in-band IPMI client over the
  /dev/ipmi* uapi ioctls (IPMICTL_SEND_COMMAND 0xC028690D /
  IPMICTL_RECEIVE_MSG_TRUNC 0xC030690B on x86_64).  Sends the same
  command bytes ipmitool does: Get/Set User Name, Get/Set User Access
  (all-apply 4-byte form + 2-byte enable form), Set User Password
  (PWD_OP_SET 16-byte + PWD_OP_TEST), Set User Payload Access (SOL,
  best-effort).  Response filter: recv_type==1 && netfn==rq|1 && cmd.
- bmc_provision._provision_locked: when BOTH tools absent the KCS lane
  enumerates the user table (same {slot:{name,ipmi,priv,callin}} shape
  → same _find_slot_ipmitool/_occupant_detail contract), commits via
  the identical verb sequence, verifies (name + priv + ipmi flag +
  password test).  Transport dead → enumerate_failed; table full →
  no_user_slot+occupants; write rejected → commit_failed (BMC-side
  verdicts are transport-independent — coverage, not retries).
- ipmi_config_missing no longer emitted (kept in R label map for older
  agents' reports).  Expected effect: cradle3215-17t self-heal at their
  own rollout restart — the dispatch IS the live validation.
- Tests: tests/test_agent_ipmi_kcs.py (13 — FakeBmc behind mocked
  ioctl/select verifies request packing + cc handling + full commit
  sequence); 7 lane tests in test_agent_bmc_provision.py.  13 files OK.
- Rollout: release-register + agent-update-all via payload FILES
  (/tmp/rel1327.json, /tmp/upd1327.json on CT100) — group
  job-agent-update-all-3b10dfb6bf.

## 2026-12-06T21:xxZ — agent 1.3.28/1.3.29/1.3.30: KCS lane live-debugged on cradle

- 1.3.28 (commit e223ba13): ioctl correctness pass — SEND_COMMAND is
  _IOR not _IOWR (real number 0x8028690D; verified against ipmitool
  headers on sdle3102t), req.addr must carry a
  struct ipmi_system_interface_addr {addr_type=0x0c, channel=0x0f
  (IPMI_BMC_CHANNEL), lun=0} — NULL addr and channels 0/1 EINVAL.
  Live-verified full send+receive on cradle3215t: msgid echo, recv_type=1,
  Get Device ID + 15-slot user enumeration exact (slot2=root/ADMIN,
  slots 3-16 empty NO-ACCESS stubs).
- 1.3.29 (commit 2b00ffbc): commit order fix — cradle ran the lane,
  picked slot 3, but set-password rejected cc=0xcc when the slot was
  still un-named.  Order is now name -> password -> access -> enable
  (matches ipmitool).  Result: slot 3 on cradle3215t now holds "cops" —
  the name write lands.  Password write still rejects cc=0xcc.
- 1.3.30 (commit b1da235c): Set User Password tries the 16-byte field,
  then the 20-byte IPMI-2.0 field on cc=0xcc — shipped, both forms
  still rejected on cradle (recorded honestly).
- 1.3.31 (commit fb594bc0): THE REAL WIRE BUG — my Set-User-* encodings
  had the spec Table 22-35 field placement backwards: byte1 is
  uid|(20B?0x80:0), byte2 is the op (set=2), password from byte3;
  the op does NOT live in byte1 high bits.  Set User Access is
  [0x80|flags|ch, uid, priv, session] (flags in byte1); enable rides
  cmd 0x47 op=1; payload access is 6 bytes.  Verified END-TO-END on
  sdle3102t's real BMC: name->pw(16B)->access->enable all land;
  cops ENABLED/ADMIN on slot 3.
  * MAJOR consequence: `ipmitool user set password`/`setaccess` fail
    "Unspecified error" on the sdle/hpc-ww1 nodes while identical ops
    over raw KCS land — the sdle wall is IPMITOOL-SPECIFIC, not a BMC
    write-lock.  KCS is now the commit fallback for userspace-lane
    rejections (expected to heal sdle3102t/3103t/hpc-ww1 at rollout).
  * Side effect found+fixed: the malformed op disabled uid3 (cops) on
    sdle3102t (no-op — already disabled) and on the dev host's OWN BMC
    (re-enabled immediately, verified 0x42).  Tests now stub
    _kcs_users/_commit_kcs in setUp — no test can open real /dev/ipmi0.
- Rollout 1.3.31 group job-agent-update-all-d0da2d7017.

## 2026-12-06T21:2xZ — agent 1.3.31 rollout: every tool-failure class healed

- Fleet 269/270 on 1.3.31 (compt254 straggler — "updater name does
  not resolve", name-resolution fault not a rollout failure).
- PROVISIONED at rollout (slot 3, channel 1, creds LANDED in
  drain): cradle3215t/3216t/3217t (former ipmi_config_missing — KCS
  lane), sdle3102t/3103t + hpc-ww1 (former persistent commit_failed —
  KCS fallback around the ipmitool-specific write wall).
- rds refined verdict: NOT a full write wall — name/access/enable all
  land in-band on rdsbes1901; only Set User Password is refused with
  cc=0xC8 (INSUFFICIENT PRIVILEGE, not 0xcc) — firmware gates secret
  writes to session-authenticated channels.  LAN-side root-password
  onboarding remains the fix (deferred).  Probe residue cleaned: uid4
  disabled + name cleared (0x82 verify).
- Dev-host BMC safety: setUp stubs in test_agent_bmc_provision now
  guarantee no test opens real /dev/ipmi0 (this host HAS a live BMC
  — an unpatched fallback path issued real writes: uid3 got disabled,
  immediately re-enabled and verified).
- Final fleet provision census (node_provision, 270 entries):
  255 provisioned | enumerate_failed x1 (classt02 dead BMC) |
  no_inband_device x6 | commit_failed x8 (rds 0xC8 privilege gate).
  All seven healed creds verified in store (source=agent_provisioned).
- compt254 straggler resolved: 21:20 dispatch hit a transient
  updater-reachability failure (all endpoint candidates incl. bare-IP
  failed within the budget; both IPs answer :3837 again).  Retried via
  agent-update-retry -> upd-20261206-213618-0086 -> fleet 270/270
  on 1.3.31.
- no_inband_device x6 verified honest: compt297, cops (mgmt VM),
  class11t/12t/14t, gput075 — ipmi_si probes report no BMC silicon
  ("Unable to find any System Interface(s)" / "no BMC at this
  location").  Nothing to fix agent-side.

- UI `BMC FAILED` badge (compt353, reported via screenshot): node IS
  provisioned (slot 3 `cops`, cred in store) — badge reflects OOB lane
  failure, not provisioning.  Root cause is BMC-side LAN death:
  `ipmitool lan print` on-node shows static IP 192.168.178.13 but
  **Default Gateway MAC all-zeros** (BMC never ARP'd its gateway);
  no ICMP or RMCP+ response from CT100.  BMC LAN NIC is down /
  unpatched / unreachable at wire level — physical or BIOS-side fix,
  like classt02.  Credential remains valid; OOB heals automatically
  once the BMC LAN is restored.  Same class as sdle3102t/3103t and
  cradle nodes whose BMC IPs answer partially or not at all —
  per-BMC LAN state drift across the fleet.

## 2026-12-07 (deploy) — workload live-refresh commit 84fc57e5 to CT100

- User-authorized deploy of `84fc57e5` (Users & Workloads console
  self-refresh): R/workload_ui.R + tests/test-workload-live-refresh.R +
  AGENTS.md tar-streamed into CT100 /opt/COPS; backup at
  `/var/backups/cops-docpub/cops-wlrefresh-84fc57e5-20261207T010052Z`;
  all 3 md5s verified post-sync; `systemctl restart cops-app` only
  (UI-module change — cops-api/cops-refresh untouched).
- **Post-deploy smoke — PASS:** units active (app PID 1401552 @
  01:01:13Z); `Listening on http://192.168.196.100:3838`; HTTP `200`;
  `reactivePoll` present in deployed source; journal clean of real
  errors (only pre-existing cosmetic `loadcmp` locale warnings).
- Root cause being fixed: workload console froze at first render —
  plain `reactive()` with no invalidation; parked tabs showed
  render-time-stale data while workload.sqlite stayed current (verified
  22:11:11Z samples + findings).  Now reactivePoll on DB mtime (30 s
  stat, refetch only on sweep land) + cops_paged_refresh fan-out to the
  users/processes/findings tables.  Existing browser sessions pick it
  up on reload.
- Authenticated browser smoke: NOT RUN (no session in this context).
