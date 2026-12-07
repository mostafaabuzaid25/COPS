<!-- markdownlint-disable MD024 -->
<!-- Changelog intentionally repeats category headings per release -->

# Changelog

All notable changes to **COPS — Cluster Operations Platform & Services** are
documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [Unreleased]

### Node drawer — GPU utilization max + progress-bar contrast

- GPU card "Utilization" now reports `gpu.utilization_max_pct` (max across
  devices) instead of the mean `gpu.utilization_pct` — matching the
  canonical `gpu_util` registry metric and the card's own
  `Temperature (max)`/`Power (total)` aggregation.  On multi-GPU nodes the
  mean diluted real activity toward 0 (one busy GPU of eight read ~12%).
- `cops_ds_progress` overlay text no longer sits dark-on-dark: for narrow
  fills the value trails the fill on the empty track in the theme's text
  colour; at ≥45% fill it moves onto the fill in white, and the right-edge
  cap flips white once the fill reaches it (≥85%).

### Audit fixes — module wiring, fixture isolation, secrets hygiene

- Restored `cops_collect_sel_export` (`R/collect.R`) — retired in
  `cd7602ad` under a mistaken "zero callers" premise; the
  `bin/cops-collect sel-export` dispatch (the target of API route
  `/api/v1/nodes/<n>/sel/export`) still called it.
- Fixed `bin/cops-inventory-import` calling the same commit's retired
  `cops_inventory_import_file` — the `readLines` wrapper is inlined so
  the script keeps its `res$error`/`res$report`/`res$frame` contract.
- New `tests/test-bin-call-sites.R` asserts every `cops_*(` call in
  `bin/` (184 sites) resolves against `R/**` or shell definitions —
  the R↔bin boundary an R-only grep cannot see.
- New `tests/test-ai-wiring.R` pins the AI load-list membership + order
  (BUG-001 regression, negative-verified).


- Wired the AI modules (`ai_provider`, `ai_context`, `ai_ui`,
  `ai_chat_ui`) into `COPS_R_SOURCES_LATE` — previously nothing sourced
  them, so `cops_ai_assistant_server` (session start) and the AI
  Provider admin section could not resolve.
- Closed startup-guard fixture drift: five tests now pin
  `COPS_AUTH_MODE_FILE`, `COPS_COLLECTION_FILE`, `COPS_LOG_DIR` (and
  `COPS_CACHE_DIR` where needed) so `startup_guard` no longer trips on
  real production paths.
- `.gitignore` now covers `config/*creds*.json` (negated for the
  tracked `snmp_creds.example.json`) — SNMP community strings can't be
  committed by accident.
- Heartbeat creds lane emits a once-per-process `[heartbeat]` message
  when a beat carries `bmc_account` but `cops_bmc_creds_store_agent`
  isn't sourced — headless drains can no longer drop credentials
  silently.
- Repaired `global_rules.md` Git-section corruption and repointed the
  four dangling `RULE.md` references in `AGENTS.md`.
- `test-bmc-creds-observers` updated to the agent-provisioned
  credential contract (zero-or-one dedup-guarded dynamic observers).

### Switch Fabric tab → hierarchical topology explorer

- The Fabric sub-tab now hosts a Cytoscape-driven progressive-disclosure
  explorer instead of the flat all-edges SVG.  Default view aggregates
  fabrics → racks → switches; host groups and hosts expand lazily per
  switch — the hundreds-of-overlapping-lines rendering is gone.
- New normalized graph layer (`R/network_topo_graph.R`): one canonical
  record per verified link, evidence kinds merged, parallel NICs kept
  distinct, evidence classified `verified` / `inferred` /
  `corroborated` / `conflicting` / `stale`.  Switch roles and racks are
  derived from connectivity and inventory placements — never parsed out
  of hostnames.
- Eight explorer views: fabric overview, hierarchy, rack topology,
  switch explorer (star + expandable host groups), connectivity matrix,
  physical port inventory, path explorer (verified BFS over the
  host↔switch graph), and a health overlay flagging
  conflicting/stale/down links.
- Interactions: zoom/pan, fit-to-screen, fullscreen, canvas minimap,
  hostname/switch/rack/interface search, fabric + group filters, focus
  mode (dims non-neighbors), hover interface labels, inspector panel,
  localStorage layout prefs, PNG/JSON export of the filtered view.
- Server pushes `cops:topo-model` (aggregated, fingerprinted) and
  answers `net_topo_view` requests with nonce-checked payloads — stale
  replies are discarded client-side; `network_topo_download` exports the
  full normalized graph JSON.  Republishes whose rebuilt graph
  fingerprints identically skip the push (and the client skips the
  canvas rebuild), so collection cycles never reset focus/zoom/
  expansion.
- `www/vendor/cytoscape.min.js` vendored (3.30.4, MIT); layout is a
  deterministic tiered/concentric arrangement — ELK.js evaluated and
  deferred (async worker layout unnecessary at fleet scale).

### Switches become discovery-sourced, commissionable assets

- **Rack placement editor**: the "Place an existing row" picker gains a
  discovered-switches lane sourced from live LLDP/IB peer evidence
  (`cops_switch_commission_candidates`) — switches no longer need a
  hand-maintained inventory row to be placed.  Picking a switch fills
  the hostname and pins the profile selector to `network`.
- **Switch drawer redefined**: a network-class asset's drawer now shows
  the verified link table — connected node, switch port, node NIC —
  instead of the electrical-outlet PDU view.  Node cells deep-link into
  the node drawer.  Unregistered-but-discovered switches clicked
  anywhere `node_click` fires get the same drawer.
- **Inventory cleanup**: the 59 hand-maintained `network`-profile rows
  were decommissioned out of the registry (placements cleared);
  switches re-enter inventory only through discovery-driven
  commissioning.

### User-warning mail: real Cc recipients + immediate drain

- **Cc support** (`cc_recipients` under `user_warning_email` in
  notifications.yml): every queued user warning carries configured
  oversight addresses as a real `Cc:` header — outbox `cc` column,
  validated per-address (bad config fails closed), recipient
  self-de-duplication, comma-joined multi-address support.
- **Immediate drain**: `cops_user_warning_queue` now processes its own
  message right after queueing — previously a warning sat PENDING until
  an unrelated notification flushed the outbox (no periodic drain
  exists).
- **Migration sentinel fixed**: `cops_notify_init_db`'s fast path now
  checks the newest column (`outbox.cc`) — the old `window_started`
  sentinel silently skipped all later migrations on existing stores.
- `cops_uwarn_cfg` refreshes routing config on mtime like other readers,
  so yml changes apply without restart.
- **Email fallback domain** (`email_fallback_domain` under
  `user_warning_email`): when LDAP/stored data has no valid email, mail
  goes to `<network_id>@<domain>` instead of being suppressed —
  synthesized addresses satisfy `require_verified_recipient` by
  construction without marking the record verified; unsafe localparts
  still fail closed.
- **Automatic templates bypass incident confirmation**:
  `cops_svc_incidents_from_finding` now calls
  `cops_uwarn_auto_confirm` after creating the incident — when the
  mapped notice template is `automatic` (and not
  `require_admin_confirm`), the incident self-confirms as `system`
  (same deduction + atomic transition + `confirmed_violations` bump as
  a human confirm) and the notice dispatches in the same action.
  Manual/observe templates still park at `pending` for review; the
  dedupe path means re-promoting an existing pending incident
  auto-confirms it once its template flips to automatic.
- **Zero-human-intervention pipeline**: `cops_uwarn_auto_promote` runs
  in the workload sweep (`cops_workload_sweep` → cops-refresh →
  `bin/cops-workload-poll`) on every `→firing` transition — a finding
  whose mapped template is fully automatic becomes an incident,
  self-confirms, and mails the user without a single admin click.
  Bounded by `notifications.max_events_per_cycle`; repeat offenders
  re-map to the manual repeat-violation template and park `pending`
  for review — the escalation gate stays intact.  The poll daemon now
  sources the user-warning stack (`user_store`, `reputation`,
  `user_identity`, `directory_ldap`, `user_warning_*`,
  `mail_discovery`, `auth`, `auth_email`) so promotion and the
  sendmail drain run in the sweep process itself.
- **Delivery outcomes no longer lost to lock contention**: every write
  in the mail path — `cops_notify_queue` (outbox INSERT),
  `cops_notify_claim_message`, `cops_notify_recover_claims`, and
  `cops_notify_finish_attempt` — now retries through lock-busy for up
  to 90s via `cops_db_lock_tolerant` (utils.R). Previously the notify
  worker's ~35s `BEGIN IMMEDIATE` evaluation window killed short drain
  writes at the 15s busy_timeout; a lost finish write left the claimed
  row `SENDING` until recovery tombstoned a possibly-delivered mail as
  FAILED ("Delivery outcome unknown after worker claim expired").
  Claim tokens and savepoints keep every retry idempotent.

### Agent 1.3.12 — SSH certificate exchange + in-band BMC VNC provisioning

- **SSH certificate exchange** (`cops_agent/ssh_access.py`): the agent
  reports its ssh host PUBLIC keys on the mTLS heartbeat and applies the
  reply's signed material — the COPS SSH *user* CA installs as a
  `TrustedUserCAKeys` anchor and each host key gets a `HostCertificate`
  signed by the COPS SSH *host* CA.  sshd config lands via an
  Include-aware drop-in (`sshd_config.d/60-cops-access.conf`) or a
  marked managed block in sshd_config, validated with `sshd -t` and
  rolled back on rejection, then a non-disruptive reload.  Apply is
  mTLS-gated (`cfg.has_mtls()`): a plaintext enrollment-pending beat can
  never write sshd configuration, and the content-addressed
  `applied_serial` makes the exchange send-until-converged.  `ssh-access`
  CLI subcommand prints the request block for diagnostics.
  Management side: `R/services/ssh_ca_service.R` mints the two CAs under
  `ssh_ca_dir` (site key; default `/etc/cops-hpc-ops/ssh-ca`), signs
  reported host pubkeys for principals derived from the *enrolled* asset
  identity + reported addresses (never agent-claimed extras), stores a
  per-node record, and the heartbeat reply carries full material until
  `applied_serial` converges, then a bare `{serial}` marker.  The
  cops-api fast path serves stored records inline and only drains to R
  when signing is actually needed.  `cops_console_start_ssh` prepends
  `cops_ssh_console_args()` — a signed 30-day console user cert plus a
  managed `@cert-authority` known_hosts — and falls back to legacy
  key/known_hosts behavior when no CA is provisioned.
- **In-band BMC VNC provisioning** (`cops_agent/vnc_provision.py`):
  after the `cops` IPMI account commits, the agent enables the BMC's own
  VNC server with a per-node 8-char random password via LOCAL `racadm`
  (`iDRAC.VNCServer.*` on iDRAC9, `cfgVncServer*` on legacy), the
  password traveling inside a 0600 `racadm -f` file — never argv.  A
  node without a VNC-capable provisioning tool records an honest
  disabled block (`vnc_no_provisioning_tool`) instead of fabricating
  success.  The outcome merges into the `bmc_account` state record's
  `vnc` block, re-binds `account_id` over both secrets, and re-arms
  send-until-acked so the result rides the next heartbeat; the store
  sanitizes the block onto the node's credential record where
  `cops_oob_vnc_lookup` resolves it — the VNC console then works
  agent-provisioned end to end.  `vnc-provision` CLI subcommand +
  service-start `needs_vnc` gate handle records provisioned before the
  lane existed.
- `required_modules.py` declares `ssh_access.py` startup-required
  (heartbeat imports it at module level).

### Agent 1.3.21 — provision lifecycle is journal-visible

- After the 1.3.20 rollout, failure-population nodes produced no new
  provision records at all — the daemon provision thread either dies on
  a second restart mid-scan (daemon threads die silently at process
  exit) or wedges on a saturated-BMC KCS call.  The service-start
  thread is now wrapped: `bmc provision attempt starting`, `succeeded`
  / `failed`, or `died: <exception>` all land in the cops-agent
  journal.  A "starting" line with no outcome is the restart-kills-
  thread signature — `journalctl -u cops-agent` on any node now
  distinguishes "never ran" from "ran and died" from "still running".

### Agent 1.3.20 — isolated enable commit beats the iDRAC bundled-write rejection

- **Enable-only commit fallback** (fleet-verified Dec 2026): Dell iDRAC
  firmware rejects the `Enable_User` write when it rides in the same
  `ipmi-config --commit` batch as the password — `rc=1 ERROR: Failed to
  commit: UserN:Enable_User: Invalid/Unsupported Config` — **yet applies
  every other key** (confirmed by LAN checkout on compt303: Username,
  Lan_Privilege_Limit=Administrator, SOL all committed; only
  `Enable_User No` left behind).  The same write committed **alone**
  succeeds (rc=0, checkout `Enable_User Yes`).  `_commit` now falls back
  to a dedicated enable-only commit whenever verification fails only on
  the enable bit — covering both the bundled-rejection class and
  firmwares that accept the file (rc=0) yet leave the user disabled.
  Verification after the fallback re-runs the FULL gate (username,
  privilege echo, password echo), never just the enable bit.  Rejections
  naming a different key skip the fallback and keep their detail.
- Commit-file staging and post-commit verification refactored into
  `_commit_file` / `_verify` helpers shared by both phases; stderr is
  scrubbed with the same password mask and caps in both paths.
- Tests: bundled-rejection recovery (asserts the retry file carries ONLY
  Enable_User — no password re-commit), accepted-but-disabled recovery,
  non-enable rejection skipping the fallback, and enable-phase failure
  detail.  26/26 agent BMC provision tests green.

### Agent 1.3.19 — commit_failed names its cause

- **Commit stderr capture** (production-verified on compt360 — after
  the 1.3.18 staging fallback, provisioning advanced to a clean-gate
  `commit_failed` with no way to tell firmware refusal from an
  unsupported key from a channel error): `_commit` now returns the
  failing verify key or the flattened `ipmi-config` stderr tail +
  rc as the failure detail.  The plaintext password is scrubbed
  defensively before anything rides the record (ipmi-config never
  echoes file content, but the mask is cheap insurance), and `_fail`'s
  printable-ASCII/120-char sanitization applies unchanged.  Verify-key
  mismatches read as plain causes: `privilege echo X not
  Administrator`, `post-commit Enable_User not Yes`, `password echo
  mismatch`.

### Agent 1.3.18 — commit staging survives a read-only /run

- **Staging fallback** (production-verified on compt360 — the first
  1.3.17 `provision_error` detail: `OSError: [Errno 30] Read-only file
  system: '/run/cops-bmcconf-*'`): nodes do ship with `/run` read-only,
  and hard-failing there left the node unprovisioned forever despite a
  writable system temp.  The plaintext commit file still prefers `/run`
  (volatile tmpfs) but falls back to the system temp on `OSError` —
  0600 root-only either way, present only for the commit duration, and
  the account password already persists in the root-only state file,
  so the fallback exposes nothing new.  When both targets fail, the
  error surfaces honestly in the `provision_error` detail.

### Agent 1.3.17 — provision_error names its exception

- **Actionable catch-all** (production-verified gap: compt360's first
  1.3.16 beat reported `provision_error` with no way to tell a missing
  binary from a broken driver ioctl): failure records now carry a
  `detail` field — the sanitized exception signature
  (`TypeError: msg`, printable ASCII, byte-safe, capped at 120 chars,
  never secret material — the password never leaves the node's 0600
  commit file).  The heartbeat mirrors it inside `bmc_provision`, the
  drain stores it, and Config → BMC Credentials renders it under the
  human cause so the operator sees *why* a node failed, not just
  *that* it did.
- **Drain errors are no longer silent**: `cops_identity_refresh`
  swallowed heartbeat-drain failures behind `tryCatch(..., 0L)` —
  production-verified when beats queued for minutes with zero journal
  evidence.  Failures now log through `cops_swallow_log` so lock
  contention and merge defects surface in the cops-refresh journal.
- **Byte-safe status sanitization**: the management-side `detail`
  filter matches bytes (`useBytes`), so non-UTF-8 signatures from the
  wire sanitize instead of erroring the write.

### Agent 1.3.16 — BMC provisioning failures are reported, never silent

- **Honest-negative provisioning lane** (fleet-verified gap: 266 agents
  on feature-bearing 1.3.15, zero provisioned BMC accounts, and no way
  to tell failure apart from not-yet-attempted): `bmc_provision` now
  records a reason-coded failure record — `no_inband_device`,
  `ipmi_config_missing`, `no_user_slot`, `commit_failed`,
  `provision_error` — in the state file, and the heartbeat carries it
  as the secret-free `bmc_provision` status field alongside
  `bmc_account`.  Failure records carry no credential, so
  `has_account()` stays false and a service restart retries transient
  causes (driver loading late, tools installed after first boot).
  `sync_reported` never writes ack state into credential-less records;
  the VNC companion never merges into one.
- **Management drain + panel**: the heartbeat drain stores the status
  keyed by the same pre-beat enrolled name as the credential record
  (forged hostnames can't claim another node's status) into a new
  secret-free `node_provision` store section; a landing credential
  clears the stale failure.  Config → BMC Credentials now renders a
  per-node failure table with human-readable causes, so the migration
  view distinguishes actionable failures (driver, tooling, slot,
  firmware) from pending nodes.

### Agent 1.3.15 — drop-in Include inside a Match block is not coverage

- **Match-scoped Include fix** (production-verified): `Include` is legal
  inside a `Match` block, and a drop-in read there is match-scoped —
  `HostCertificate` rejected by `sshd -t`.  `_include_covers_dropin`
  counted any `Include` line; now an `Include` seen only after a
  `Match` does not cover the drop-in dir and the managed block is
  inserted before the first `Match` instead.

### Agent 1.3.14 — SSH-cert managed block lands inside the global section

- **Match-scoped directive fix** (fleet-verified via 1.3.13
  `apply_result` reporting): nodes whose `sshd_config` has no drop-in
  `Include` and ends inside a `Match` block got the managed block
  appended at EOF — inside the match scope, where `HostCertificate` /
  `TrustedUserCAKeys` are forbidden.  `sshd -t` rejected the config and
  the apply rolled back every beat.  `_install_sshd_config` now inserts
  the marked block immediately before the first `Match` line — the end
  of the global section — falling back to EOF only when no `Match`
  exists.

### Agent 1.3.13 — SSH-cert apply observability + cert-line tolerance

- **Apply outcome reporting**: the `ssh_access` heartbeat block now
  carries `apply_result`/`apply_error` from the node-side state file —
  the silent-by-design apply (bad config is rolled back, never crashes
  the beat) had no management-side failure view.  The merge persists the
  reported outcome onto the node's ssh-ca record
  (`apply_result`/`apply_error`/`apply_reported_at`), and apply
  validation/failure also writes to the agent's stderr (service
  journal).
- **Cert-line tolerance**: `_CERT_RE` accepts an optional trailing
  comment — ssh-keygen on some builds leaves the source path as the
  `-cert.pub` comment field.  Management side now normalizes served and
  stored cert lines to `<type> <base64>` (`cops_ssh_line_norm` at sign
  and serve time; cops-api fast path strips on serve) so 1.3.12 agents
  validate without a required update.
- **Fast-path record compare fix**: `host_key_lines` is stored as a
  filename→line object; the edge's reported-vs-stored comparison now
  reads the values — a key iteration mismatch had queued every beat and
  withheld signed material.
- **Missing service sources**: `bin/cops-collect` now sources
  `bmc_creds_service.R` + `ssh_ca_service.R` — the heartbeat drain's
  `exists()` guards silently skipped both merges before (BMC account /
  SSH cert records never landed through the drain path).

### Agent 1.3.11 — staged-binary staleness check hashes content

- `_stage` compared staged vs vendored binaries by **size** — a rebuild
  that only changes a compiled-in path can land at the same size
  (`--localstatedir` swap: both lldpd and lldpcli did), leaving the
  stale binary staged forever.  Compares sha256 now.

### Agent 1.3.10 — vendored lldpd survives the unit's mount namespace

- Root cause of the fleet-wide missing `___NET_LLDP___` evidence after
  1.3.9: `cops-agent.service` runs `ProtectSystem=strict` — `/var/run`
  is read-only in the agent's mount namespace, and the vendored lldpd
  compiled its privsep chroot/socket/pid under `/var/run/lldpd*`.  Every
  agent-spawned daemon died at startup ("unable to create chroot
  directory"); manually spawned daemons worked only because SSH shells
  sit outside the unit namespace.  Binaries rebuilt with
  `--localstatedir=/var/lib/cops-agent/var` so chroot/socket/pid land
  inside `ReadWritePaths`; `lldpd_ensure` now mkdirs the state-dir
  chroot and notes spawn/stage failures on stderr (journal-visible)
  instead of staying silent.

### Updater 1.3.10 — clean-reprovision gate no longer skips on first runs

- `run_staged` gated `CLEAN_REMOVING` on `resume_at in
  STAGES[:CLEAN_REMOVING]`.  A normal first pass always has
  `resume_at="QUEUED"` — not a stage name — so every clean dispatch
  silently skipped stop/uninstall/purge and went straight to
  `pip install --ignore-installed`.  The gate now skips only on a
  resume from CLEAN_REMOVING or later.

### Agent 1.3.9 — PATH primed before lldpd early-returns

- `lldpd_ensure` now prepends the staged bin dir to PATH *before* the
  daemon-alive early returns.  The vendored daemon is detached and
  outlives agent restarts (including the restart that installed it):
  post-update, `ensure()` saw it alive, returned "running", and never
  ran `_path_prepend` — the probe's `command -v lldpcli` then resolved
  nothing and `___NET_LLDP___` emitted empty on every 1.3.8 node.
  Observed live on dgxt001: daemon answering, snapshot `network$lldp`
  empty.

### Agent 1.3.8 — lldpd spawn race fix; R-side lldpcli JSON shape fix

- `lldpd_ensure.ensure()` is now serialized by a module lock: the
  serve-start hook and the scheduler's startup-priming `collect_ssh`
  raced each other — one's `copyfile` held the staged binary open-for-
  write while the other's `execve` failed ETXTBSY — and both callers
  silently lost the spawn (observed live: staged binaries, no daemon).
- `_stage` publishes atomically (tmp file + `os.replace`) so a running
  or exec-ing path never sees a partial binary; the spawn is verified
  and retried once with a stderr note when it cannot stay up.
- `cops_parse_net_lldp` unwraps the real `lldpcli -f json` envelope:
  records live under `lldp.interface`, a *dict* when one NIC has peers
  and an *array of one-key objects* when several do (singleton collapse).
  The parser previously iterated `names(j$lldp)`, saw the literal key
  `"interface"`, and dropped every neighbor — the F4 gate could never
  light regardless of daemon state.  Flat `lldp.<ifname>` payloads keep
  working.

### Agent 1.3.7 — bundled receive-only lldpd for fleet LLDP evidence

- The wheel now vendors upstream `lldpd`/`lldpcli` 1.0.23
  (`packaging/vendor/lldpd`, embedded-libevent build, libc-only).  Nodes
  have no reachable package manager — the agent's one update channel now
  carries the LLDP daemon itself.
- `lldpd_ensure.ensure()` runs at serve-start and lazily per collection:
  a working system `lldpcli`/`lldpctl` wins; otherwise binaries stage to
  `<state>/bin`, prepend PATH so the probe's `command -v` resolves, and
  `lldpd -r -L <cli>` spawns — **receive-only** (Transmitted stays 0;
  CDP/EDP/FDP/SONMP stay off), privsep `daemon:daemon`, `-L` required
  because upstream starts paused until its client runs startup config.
- `cops-repo-publish` gains a `payload` spec mapping repo dirs onto
  in-package arcnames with exec bits preserved through RECORD.

### Agent 1.3.6 — lldpad link evidence, BMC-provisioned credentials, fabric map

- `___NET_LLDPAD___` section: per-interface `lldptool -V` TLV queries
  (chassisID/portID/sysName/sysDesc/portDesc/mngAddr) emit link evidence
  on lldpad-only hosts where `lldpd` is absent (RHEL fcoe-utils path).
  `___NET_LLDP___` gains an `lldpctl` fallback alongside `lldpcli`.
- NIC→switch detection: `___NET_NEIGH___` ARP neighbor capture and
  InfiniBand sysfs fabric-map fields feed verified switch attachments.
- BMC credential management moves to agent-provisioned accounts:
  `bmc_provision.py` + heartbeat acknowledgment binding to provisioned
  credentials (`0f8fe442`, `d0ca2ed2`).

### Agent 1.3.5 — verified edge failover and canonical management endpoint

- `cops-agent`/`cops-updater` 1.3.5 carries the verified-heartbeat
  canonicalization and measured failover work: enrolled agents may move a
  legacy IP-literal `server:` onto the logical management endpoint only
  after a CA/mTLS-verified heartbeat; server-advertised edge candidates
  persist for reconnects; heartbeat and telemetry pushes retry measured
  alternate edge addresses without relaxing TLS verification.  Plaintext
  enrollment-pending beats cannot rewrite the durable endpoint or failover
  inventory.

### Installer resets stale enrollment on manual install

- `packaging/agent-repo/install.sh` now verifies "already enrolled"
  against the edge instead of trusting local files alone.  A node whose
  registry identity is gone (asset row removed, or cert bound to a
  different agent_id than the local `agent_id` file claims) looks
  enrolled locally but heartbeats 403 forever — it never registers and
  can never be placed.  Before the enrolled-skip, the installer posts a
  read-only heartbeat probe (local agent_id + a deliberately wrong
  `certificate_fingerprint`, so the edge's peer binding answers without
  any registry write): a `peer certificate ...` rejection wipes
  `agent_id`/`agent.crt`/`agent.key`/`repo.key` and the install
  re-enrolls a fresh identity; the `reported certificate_fingerprint
  does not match` verdict means the binding is consistent and the
  enrolled-skip stays.  Inconclusive replies (edge unreachable, TLS
  failure) fail closed — a network blip never destroys a good
  enrollment.  `--upgrade`/`--migrate` are exempt by contract.
  Probe contract pinned in `test_installer_probe_verdicts`
  (`tests/test_cops_api.py`).

### In-band IPMI fully purged — OOB FreeIPMI is the only BMC transport

- **Breaking:** all agent in-band IPMI paths are removed, not just retired.
  `cops_svc_sel_read`/`cops_svc_sel_clear` are OOB-only (no agent leg, no
  `sel_source` knob); `cops_collect_sel`/`cops_collect_sel_clear`/
  `cops_agent_sel_read` and the legacy agent power dispatch in
  `cops_ipmi_power` are deleted; `bin/cops-sel-discover` and
  `bin/cops-sel-fanout` are deleted; `bin/cops-sel-live` is OOB-only
  (refresh = `cops-oob-collect --sel`, `--clear` = per-node service
  clear).  Agent `bmc_detect` no longer runs `ipmitool -I open`.
  A BMC unreachable on the management network reports `unreachable`
  honestly — there is no in-band fallback.
- `bin/cops-sel-discover`/`bin/cops-sel-fanout` deleted; tests/docs/SVGs
  updated (`test-sel-service`, `test-sel-oob`, `test-sel-live`,
  `test_agent_bmc_detect.py`, ipmi-oob-migration, architecture,
  data-acquisition, troubleshooting, api-migration, sanity matrix).


### Reports tab retired from global navigation

- The main-nav **REPORTS** tab is retired. Its only unique surface — the
  two published assessment artifacts (Data Center + Network, HTML/PDF) and
  the Regenerate action — moved to **Config → Reports** (Administration
  Center → *Operations & Recovery → Reports*; legacy Config tabset →
  **Reports** tab). The read gate (`inventory:view`) and regenerate gate
  (`collection:run`) are unchanged.
- `?tab=Reports` redirects in-place to `?tab=Config&section=Reports`
  (browser Back/Forward keep working); stale stored navigation state
  normalizes to Config.
- Backend reporting is untouched: `bin/cops-report-prewarm` housekeeping,
  the curated `/reports/` artifact resource, `reports:read` job types, and
  weekly/digest email reporting all remain.

### Swallowed-write visibility sweep (batch 2)

- **Maintenance funnel and reconcile ticks**: `cops_identity_import_inventory`,
  `cops_inventory_reconcile`, `cops_inventory_live_sync_maybe`,
  `cops_csv_sync_process`, `cops_inventory_rows_refresh`,
  `cops_snmp_write_snapshot`, and the `reconcile-tick`/`rollout-tick`
  reconcile/reap calls now log failures via `cops_swallow_log` instead of
  `error = function(e) NULL` — live-truth chain failures are no longer
  invisible.
- **Jobs engine**: a failed `cops_jobs_kick` surfaces `worker_spawn_error`
  in the submit result; cancel-cascade and `profile.batch` ledger-write
  failures emit warning job events; retention/rollup/seal/retry-lineage
  writes log on failure.
- **Fail-closed lock behavior**: `bin/cops-workload-poll` distinguishes
  lock contention (normal skip) from acquire exceptions (logged + sweep
  skipped — it can no longer run unlocked after an error).
- **Honest result fields**: retire path reports `lifecycle_failed`,
  CSV import reports `history_failed` — additive fields, no caller
  breakage.
- **Fixture fix**: `test-snapshot-history.R` stages FK orphans on a
  non-FK connection (the real mechanism) instead of violating the
  constraint on the test connection.

### Operator-only updates — policy, ring, and canary machinery removed

**User-visible changes**

- **Updates are always operator-driven.**  The per-asset update-policy
  surface is gone: no Policies panel, no fleet policy filter, no Policy
  column in the fleet table or dispatch preview, no update-policy row in
  the node drawer.  `agent.update` and `agent.update_all` dispatch
  exactly what the operator selects.
- **No unattended dispatch.**  `cops-collect rollout-tick` now only
  reconciles open update/profile jobs and reaps stale journal rows — it
  never fires an update.  The old ring-advance behavior is deleted.
- **The Updates tab's rollout strip is now "Release adoption"** — a
  read-only coverage readout for the newest registered release.
- **The agent install command is one bare pipe.**  The
  `--install-sig isg-<user>.<expiry>.<hmac>` operator-attribution tail
  is gone: `{ curl -fsSL http://<mgmt>:3836/cops-agent.sh ||
  curl -fsSL http://<mgmt-ip>:3836/cops-agent.sh; } | sudo bash`.
  Installer attribution moves server-side: the Enrollment panel's
  optional *Pre-register a node* field journals a `WAITING_FOR_NODE`
  job under the operator's name and the node's bootstrap-begin claims
  it by hostname (`installed_by`).  Unregistered installs record the
  `agent-bootstrap` service principal; the edge audit line keeps the
  node source address either way.

**Backend**

- `cops_update_eligibility()` has one semantics: an explicit command is
  itself the policy; only `no_agent` / `status_ineligible` exclude.
  Legacy `fleet`/`rollout` mode tokens fold to `manual`.
- `cops_update_policy_normalize()` is an inert shim returning
  `manual`; the stored `update_policy` column remains for schema
  back-compat only (never read for gating).
- `cops_svc_agent_policy()` (the policy write service) is deleted —
  no route or UI consumed it.
- Ring machinery removed earlier in this cycle stays removed; the
  `releases.rollout` API route remains as a read-only eligibility plan.
- Schema v18 canary/development channel folding and the stale-channel
  self-heal are deleted — nothing reads the channel column and stored
  values are inert.
- The install-signature machinery is deleted end to end:
  `cops_install_sig_mint/verify/key`, `COPS_AGENT_INSTALL_SIG_TTL`,
  `install.sh --install-sig` / `COPS_INSTALL_SIG`, and the
  `install_sig` bootstrap-begin field.  `installed_by` now resolves
  from the claimed pre-registration job instead of a MAC'd wire claim.

### Fleet update drain, asset-name authority, and package-fetch diagnosis

**User-visible changes**

- **Verified update children seal within minutes, not half an hour.**
  The update/profile reconcile previously ran only at the end of the
  ~30-minute node collection cycle — and was skipped entirely while an
  interactive poll kept agent data fresh — so a node that finished its
  install could sit in `DISPATCHED`/`Updating` for up to a full cycle.
  A new flag file (`<cache_dir>/update-sweep-active`) is armed whenever
  an update or profile job exists; while armed, `cops-refresh` runs a
  bounded `reconcile-tick` on every ~2-minute pass.  The flat
  rollout sweep still paces to the node cycle via `rollout-tick`.
- **Placed nodes no longer mislabel "Unplaced".** The SQL state-label
  CASE compared `in_inventory` (a TEXT column) to integer `1`; under
  SQLite comparison rules `'1' != 1`, so every live placed asset got the
  Unplaced overlay.  The comparison now `CAST`s the column — 251 live
  placed assets regain their true labels.
- **The operator's asset name wins every display.** An agent-reported
  OS hostname previously displaced the inventory (`racks.csv`) name on
  the Nodes table, the Agents fleet `Node` column, inventory exports,
  and history snapshots when the two diverged.  The inventory name is
  now the display name wherever it exists; the reported hostname stays
  as the canonical/os_hostname identity facts and search aliases.
  `cops_inventory_derive` no longer rewrites a bound row's hostname to
  the agent's report — a DNS/hostname divergence can no longer rename
  an operator row in the UI or a `racks.csv` export.
- **Updater self-heals a stale cached `edge_ip`.** `cops-updater`'s
  HTTP handler previously read `edge_ip` only from the config loaded at
  daemon start; an agent that persisted `edge_ip` after the updater
  came up left `EDGE_IP=` empty on every staged job, and the package
  fetch fell back to a possibly-unresolvable index hostname
  (`PACKAGE_NOT_FOUND`).  The handler now prefers the dispatch body's
  `edge_ip`, falls back to the cached value, and — when both are empty
  — reloads the config once and adopts a valid `edge_ip` without a
  service restart.
- **Staged update exports `EDGE_IP` to the stager process.** The
  transient-unit wrapper sourced the per-job env file with a plain
  `.` — the assignments stayed shell-local, so `EDGE_IP` never reached
  `cops_updater.stager`'s environment and the pip index host was never
  rewritten to the proven edge IP (`REPO_KEY` survived only because it
  is re-passed as `--repo-key`).  On segments where the index hostname
  does not resolve this produced `PACKAGE_NOT_FOUND` even though the
  dispatch carried a correct `edge_ip` and repo key.  The wrapper now
  sources the env file under `set -a`, matching the intent of every
  wheel ≤1.1.0/dev24 that carried the feature.
- **Live repair: tagged `/etc/hosts` pin on DNS-less nodes.** 34
  class-segment nodes whose `pip-repo.conf` index hostname did not
  resolve were repaired by appending `192.168.223.215 hpcmgmt1t
  # cops-agent` — the same conditional tagged record the installer and
  heartbeat maintain — then re-dispatched to `1.1.0` (all 34
  `COMPLETED`, `agent_version=1.1.0` verified by post-update
  heartbeat).  The runtime pin in `cops-agent`'s heartbeat keeps the
  record fresh on the proven `edge_ip` going forward.
- **Canary protocol, ring rollout, and legacy compatibility
  removed.**  There are no blessed canary nodes — live validation is
  one explicitly approved node at a time (`MANUAL LIVE TEST REQUIRED`
  + name).  The runtime `canary` policy special-cases are gone
  (`cops_update_policy_normalize` falls through to `manual`,
  `cops_svc_agent_policy` rejects the token), the v18 schema migration
  that folded stored legacy channel/policy values is deleted (stored
  values are inert — the channel column is never read and an unknown
  stored policy normalizes to `manual`), and the profile-derived ring
  system (`COPS_UPDATE_RINGS`, `cops_update_ring_for`, per-ring
  fleet-plan columns and counts, ring-paced dispatch, ring KPIs) is
  replaced by a flat sweep: `rollout-tick` dispatches up to
  `max_dispatch` pending assets per pass in hostname order and the
  rollout status is a single fleet KPI.  `live-drawer.js`,
  `live.js`, and `live-fetch.js` now require `COPS_UI_LIVE_NODE`
  explicitly — no blessed default.  Canary-era test fixtures are
  renamed to neutral `node3NN`/`node3NNt` t-variant pairs (the
  alias-collision class coverage is unchanged).  Rules/docs updated
  (`global_rules.md`, `AGENTS.md`, `RULE.md`, `docs/target-agent.md`,
  `docs/installation.md`).
- **`1.2.0` published + registered.**  First wheel carrying the
  `EDGE_IP` export fix and the heartbeat hosts-pin self-heal;
  registered `AVAILABLE` on the production channel so `latest` and
  Update-All resolve to it.  The interim `1.1.0.dev25` build was
  superseded by this semver cut — its wheels and release row are
  retired.

### One-line install command + /etc/hosts pin for DNS-less nodes

**User-visible changes**

- **One install line fits DNS and no-DNS nodes.** Agent Management now
  renders a single command —
  `{ curl -fsSL http://<mgmt>:<port>/cops-agent.sh || curl -fsSL http://<mgmt-ip>:<port>/cops-agent.sh; } | sudo bash`
  — that fetches the installer by name first and falls back to the
  management IP inside the same pipe group, so a failed DNS lookup can
  never hand bash an empty script.  The separate "No DNS / direct IP"
  line is folded in.
- **`/etc/hosts` gets a tagged pin only when the name cannot resolve.**
  The prior "never touch /etc/hosts" rule is narrowed: on a node where
  the management name has no resolution at all, the installer appends
  one tagged record (`<proven-edge-ip> <names> # cops-agent`) so the
  name resolves for every post-install consumer.  Re-runs strip the
  tag and re-probe first — a name that resolves on its own drops out
  (a healed resolver is never shadowed), and the record is repinned to
  the current proven edge address.  The running agent keeps the pin
  fresh: each heartbeat rewrites the record when the proven `edge_ip`
  moves.  The agent itself still never needs the record — its edge
  calls ride the per-request `--resolve`-equivalent pin.

### Jobs Ledger parent/child integrity

**User-visible changes**

- **"Clear finished" can no longer orphan a live parent job.** All
  terminal-record purge paths — the operator clear, the hourly
  retention sweep, and the per-write journal compaction — now keep a
  terminal child row while its parent is still non-terminal.  Those
  rows are the parent's rollup input; deleting them stranded fleet
  parents in `running`/`waiting`/`cancelling` forever (the two stale
  `agent.update_all` sweeps observed in production).
- **Parents self-heal from the authoritative ledgers.** A non-terminal
  parent found with zero ledger children now rebuilds its mirror rows
  from the subsystem truth — `agent.update_all` from registry
  `update_jobs`, `profile.batch` from `profile_jobs` — before rolling
  up, so a purged mirror re-seals with the correct terminal state
  instead of hanging.  A `cancelling` parent with genuinely nothing in
  flight seals `cancelled`; `queued`/`running` parents are untouched
  (a live handler may still dispatch).
- **The worker sweep reaches childless mirrored parents.** The 15s
  `refresh_waiting_parents` pass now visits `child_resync`-typed
  parents (`agent.update_all`, `profile.batch`) even when they have no
  ledger children — stale parents repair on the next sweep instead of
  persisting until a child happens to change.
- **Mirror failures are logged, not swallowed.** The update/profile
  journal mirrors still never fail the dispatch path, but a failed
  write now emits a `[jobs]` diagnostic message.

### Update-All consolidation, proven-path package fetch, memory-metric fix

**User-visible changes**

- **Update-All is a single jobs-engine path.** The detached
  `agent-update-all-run` worker, the `COPS_AGENT_UPDATE_ALL` /
  `agent_update_all` gate, and the `upd-all-*` journal protocol are
  retired — `cops_svc_agent_update_all` submits the standardized
  `agent.update_all` parent job, whose engine handler runs the one
  fleet plan and fans out chunked per-asset dispatches.  A repeated
  click attaches to the in-flight sweep via the idempotency key; a
  legacy "running" `upd-all-*` row reports INTERRUPTED (dead worker),
  never a stale success.
- **An explicit Update-All excludes only what it cannot reach.** The
  merged eligibility authority now has two semantics — operator
  dispatch (`manual`; the retired `fleet` token folds to it) excludes
  only `no_agent` and `status_ineligible` (enrollment_pending /
  inventory_only / slurm_only).  Update policy and installed version
  never exclude an agent-bearing node: the operator's click is itself
  the policy, and a same-version node still dispatches a clean
  reprovision (the node-side stager decides ALREADY_CURRENT vs repair).
  The unattended rollout sweep keeps the policy gates
  (pinned/manual/notify/already_current).
- **Package fetch pins to the proven edge.** Every update/set-profile
  dispatch now carries `edge_ip` — the install-proven management address
  the heartbeat persists on the asset.  The node-side stager rewrites
  the pip index host to it and `--resolve`-pins the PEP503 curl
  fallback, while the fresh per-dispatch repo key re-keys the recorded
  index URL — a stale/expired `pip-repo.conf` key or a stale `agent.yml`
  edge can no longer strand the download (`PACKAGE_NOT_FOUND` class).
- **Memory utilization no longer reports a fabricated 0.0%.** The
  metric merge derives memory from the `free(1)` total/available
  counters collected beside the hardware record — the same MemAvailable
  formula the agent reports — and ranks them above the chassis SDR
  reading.  Dell iDRAC's dead `MEM Usage | 0 percent` sensor (145 nodes
  carried a real recorded zero) can no longer win over real OS
  counters; a zero nothing disproves remains an honest report, and
  stale/missing sources still render their status instead of a number.
- **Sanity check validates node-card metrics.** A new section of
  `bin/cops-sanity-check` audits the merged snapshot: every `ok`
  envelope must carry a finite value, a 0% memory reading contradicted
  by live counters is a FAIL, missing CPU/memory/GPU readings on
  collected nodes report WARN, and envelope shape is verified for all
  node-card fields (`cpu_pct`, `memory_pct`, `memory_total_mb`,
  `memory_available_mb`, `ncpu`, `load_1/5/15`, `power_w`,
  `inlet_temp_c`, `cpu_temp_max_c`, GPU device fields).

### Update-All fanout no longer stalls the UI

**User-visible changes**

- **Serving-path reconcile is bounded.** Agent-detail views and the
  2.5s job-status poll ran the per-asset updater reconcile inline —
  synchronous agent HTTP with 8s timeouts per open job, multiplied by
  every route candidate.  During a fleet fanout most agents are
  mid-reinstall and dark, so every poll stacked ~24s+ of connect
  timeouts on the single Shiny event loop — the whole app lagged for
  every session.  `cops_agent_update_jobs_refresh(interactive = TRUE)`
  now evaluates heartbeat/registry evidence **before** any HTTP (a job
  the heartbeat already proved costs zero probes), bounds probes to a
  3s timeout under a 5s wall-clock budget
  (`COPS_AGENT_PROBE_BUDGET_S`), and cools an unreachable asset off for
  `COPS_AGENT_PROBE_COOLDOWN_S` so repeated polls serve registry state.
  The rollout-tick daemon keeps the full timeouts — it remains the
  authoritative reconciler; interactive calls are only a freshness
  accelerator.
- **Journal write amplification reduced.** `cops_job_journal_write`
  ran the five-statement retention compaction on every write —
  thousands of DELETE scans across a fleet fanout, churning the jobs
  WAL that UI/API readers share.  Compaction now runs on a
  per-process cadence (`COPS_JOBS_JOURNAL_COMPACT_MIN_S`, 60s) —
  retention is housekeeping, never correctness.
- **Parent rollup is coalesced during dispatch.** Mirrored child
  writes refreshed the parent rollup per write (~4 child-scan +
  parent-update passes per asset).  Fleet dispatch handlers
  (`agent.update_all`, `profile.batch`) now defer their own parent's
  rollup and flush once per chunk boundary plus once at exit; mirrors
  from the reconcile path still refresh immediately, so the last
  terminal child seals the parent without delay.
- **Pre-dispatch jobs can no longer wedge the rollup.** A child killed
  in `PREFLIGHT` (dispatch never ran) carries `dispatched_at = NA`;
  the reconcile coalesced it with `%||%`, which only falls through on
  `NULL` — `age` became `Inf`, `beat_after_dispatch` stayed `FALSE`,
  and no timeout branch could ever fire, so the child and its parent
  sat non-terminal forever (and "Clear finished" kept protecting its
  siblings).  Both the update and profile reconcilers now fall back
  from an `NA` `dispatched_at` to `created_at`, so pre-dispatch jobs
  age out honestly.
- **Reconcile drain sized for a fleet fanout.** The daemon reconcilers
  capped each pass at 32 assets — fine per tick, but a 300-node
  fanout left hundreds of `DISPATCHED` children to drain over many
  cycles even when heartbeats had already proved them (evidence-first
  ordering makes those free).  `cops_agent_update_jobs_reconcile` and
  `cops_agent_profile_jobs_reconcile` now visit 200 assets per pass;
  the wall-clock budget remains the real guard on dead-agent stalls.

### Single production update channel (registry schema v18)

**User-visible changes**

- **One update channel: `production`.** `canary` and `development` are
  retired as agent update channels — development happens on the
  Development git branch and ships as `.devN` wheels; a *registered*
  release is production by definition.  There is exactly one update
  route for single-agent update, Update-All, and the rollout engine.
- **Channel choice removed from Agent Management.** The release picker
  labels entries `<version> · <state>` (unregistered wheels
  `<version> · unregistered`) led by `Latest release`; the channel
  selector, per-asset channel column, override checkbox, and the policy
  panel's channel selector are gone.  `latest` resolves to the newest
  registered `AVAILABLE` production release whose wheel exists in the
  package index — an unregistered wheel is never the `latest` target
  but stays dispatchable by exact version (the dev-canary escape
  hatch: build, push to a canary node by name, then register).
- **Update policies unchanged where meaningful.** `manual`, `notify`,
  `automatic`, `pinned` remain per-asset fleet-sweep policy; a stored
  `canary` policy folds to `automatic` (its early-wave semantics died
  with the channel).
- **Migration is non-destructive (schema v18).** Stored
  `update_channel` values of `canary`/`development`/blank normalize to
  `production` on init; release rows normalize the same way; the
  `canary` policy folds to `automatic`.  Nothing is deleted.
- **API compatibility.** `channel`/`override_channel` request fields on
  `agents.update` and the fleet preview are accepted and ignored — they
  decide nothing.  `releases.register` writes `production` regardless
  of caller input.  `agent.update.channel_override` is retired from the
  capability registry.

### Profile/virtualization separation (registry schema v17)

**User-visible changes**

- **`vm-guest`, `hypervisor` and `generic` are retired profiles.** They
  no longer appear in any profile dropdown, detector output, agent setup
  menu, API validation, or label map.  Every spelling (`vm_guest`,
  `hypervisor`, `generic`, case/separator variants) normalizes to `auto`
  — the unresolved state — instead of a stored profile.
- **Profiles are operational roles; virtualization is discovered.**
  A VM guest keeps its real role (`cluster-login`, `cpu`, …); a libvirt
  host can run any profile.  The VM tab (kanban) is driven by
  `assets.virt_json` discovery records — `kind`/`is_guest`/`hv_active`/
  `guests` — never by profile membership, and confirmed hosts get a
  column before any guest enrolls.
- **Explicit rejection, not silent folding.** `set-profile`/batch
  profile requests carrying a retired token fail with a clear message
  (a request for `vm-guest` never meant "clear the override").  The
  node-side alias fold to `auto` remains for legacy `agent.yml`/CLI
  compatibility.
- **Guest self-protection moved to evidence.** A node whose own virt
  record says `is_guest` can never enumerate or control the host's VMs
  (`/api/v1/vms` returns empty; `vm.*` actions refuse) — replacing the
  old vm-guest profile gate.
- **Migration is non-destructive (schema v17).** Assets carrying a
  retired effective profile recompute to `detected_profile` when valid,
  else `auto`; a locked pin on a retired value releases to auto mode;
  queued `desired_profile` values on retired tokens are dropped.
  History, `virt_json`, placements and VM relationships are untouched;
  every recompute is audit-trailed (`profile_migrated`).
- **Detector schema v4** invalidates persisted detection state so stale
  `vm-guest`/`hypervisor`/`generic` results re-detect on next beat —
  PROFILE DIAGNOSTICS shows `(stale)` until the agent reports again.
- `bin/cops-inventory-migrate profiles --apply` is a legacy-file
  normalizer again: it rewrites the profile column of the file it is
  given (lock + `.prev` + atomic rename) and now *refuses* the canonical
  `racks.csv` — that file is the derived 4-column export; stored
  profiles migrate in the registry (v17) or via per-asset assignment.

**Files**: `R/profile_registry.R` (`COPS_PROFILE_RETIRED`, normalize →
`auto`, labels/defaults pruned), `R/identity/identity_registry.R`
(schema v17 + `cops_registry_migrate_v17`), `R/agent_store.R` (boundary
comments), `R/services/agent_update_service.R` (explicit retired-token
rejection), `R/services/agent_release_policy.R`, `R/node_ui.R`,
`R/vm_ui.R`, `R/agent_ui.R` (detector schema 4, virt-keyed cards),
`R/rack_config.R`, `www/cops-paged-table.js` (`auto` fallback),
`agent/cops_agent/profile_detect.py` (`DETECTOR_SCHEMA_VERSION=4`,
virt as evidence), `agent/cops_agent/config.py` (retired→`auto`
aliases, `virt_*` collectors on every profile), `agent/cops_agent/
collectors/identity.py` (`_virtualization()` pipeline-B record),
`agent/cops_agent/collectors/virt.py` (guest self-protection),
`agent/cops_agent/server.py`, `agent/cops_agent/cli.py`,
`agent/cops_agent/enroll.py`, `packaging/agent-repo/install.sh`,
`R/inventory_migrate.R` (legacy-file apply semantics),
`tests/test-profile-contract.R`, `tests/test_agent_profile.py`,
`tests/test_agent.py`, `tests/test_hardware.py`,
`tests/test-agent-ui.R`, `tests/test-inventory-profile-migrate.R`,
`docs/target-agent.md`, `docs/api-migration.md`,
`docs/configuration.md`, `docs/data-acquisition.md`.

### Profile changes and Update All are clean reprovisions

**User-visible changes**

- **Assigning a profile reprovisions the agent.** `agent.set_profile`
  no longer runs `cops-agent setup <profile>` in place — the updater
  stages a `CLEAN_REMOVING` pass (uninstall package + purge runtime
  state, keeping `agent_id` and `/etc/cops-agent/` credentials),
  reinstalls the desired version, then applies the role via
  `setup <profile>` (`PROFILE_APPLYING`) before restart/heartbeat
  verification.  The desired profile is still journaled first, so an
  unreachable agent converges on next check-in exactly as before.
- **Update All reinstalls clean.** Every eligible child dispatch
  carries `clean=true`; a pending `desired_profile` rides the same
  dispatch so the node lands on the operator's profile in one pass
  instead of reinstalling the old role then re-setting it.  Manual
  single-node updates keep the healthy same-version `ALREADY_CURRENT`
  optimization — clean mode is explicit, never a silent retry loop.
- **Durable, honest job state.** The staged job records `clean`,
  `profile`, `clean_purged`, `profile_applied` and the new stages in
  its durable ledger; the management reconcile maps `CLEAN_REMOVING`
  and `PROFILE_APPLYING` onto real progress rows instead of generic
  repair/install labels.
- **Desired-state convergence reprovisions.** An agent that checks in
  with a pending `desired.profile` (or an `auto` clear-override intent)
  runs the same clean path via `agent.update` `clean`+`profile`
  request fields — validated request fields only, no shell strings.

**Files**: `agent/cops_updater/jobs.py` (`clean`/`profile` params on
`stage_update`, shared `_canon_profile`), `agent/cops_updater/server.py`
(set-profile → staged clean reprovision), `agent/cops_updater/stager.py`
(`CLEAN_REMOVING` + `PROFILE_APPLYING` stages, runtime-state purge with
`agent_id` preserved), `agent/cops_agent/server.py`,
`agent/cops_agent/updater.py`, `agent/cops_agent/cli.py` (validated
clean/profile forwarding + desired-state convergence),
`R/services/agent_update_service.R` (`clean` on `cops_svc_agent_update`,
profile-aware dispatch bodies, stage mapping), `R/jobs/handlers.R`
(Update All → `clean = TRUE`), `R/agent_ui.R` (step labels),
`tests/test_agent_resiliency.py` (CleanReprovision fixtures),
`tests/test-agent-update-flow.R`, `docs/target-agent.md`.

### SEL reads are LANplus-primary

**User-visible changes**

- **SEL collection now leads with OOB LANplus.** `site$sel_source` /
  `COPS_SEL_SOURCE` controls the transport order in
  `CopsSelService.read`: `oob_first` (new default — `sel elist` against
  the verified BMC endpoint, agent in-band read as fallback),
  `agent_first` (the previous order), `oob_only`, `agent_only`.  The
  in-band `ipmitool -I open` path can block for tens of seconds on some
  BMCs; LANplus-first applies only to explicit operator reads — no timer
  polls SEL — so it never becomes BMC polling.  Nodes without a verified
  BMC endpoint or an `oob.sel.read` grant transparently fall back to the
  agent under the `*_first` orders.  Result provenance (`AGENT` /
  `OOB LANPLUS` badge, `fallback_from`) is unchanged.
- **SEL drawer timeout covers both transports.** The UI job waited 15s —
  shorter than even one in-band read attempt — so the drawer reported
  "SEL collection timed out / the collector did not respond within 30
  seconds" while the fallback leg was still running.  The job now waits
  140s (60s LANplus + 70s agent + margin) and the timeout message names
  the real budget; a genuine dual failure reports `sel_unavailable` with
  both legs' errors.
- SEL clear semantics unchanged (agent-first, archive-then-clear,
  single-provider execution).

**Files**: `R/site.R` (`sel_source` default + `COPS_SEL_SOURCE`),
`R/services/sel_service.R` (configurable transport order),
`R/app_server.R` (SEL job timeout 15s → 140s),
`R/api_client.R` (dynamic timeout message + `job_timeout` in check
result), `tests/test-sel-service.R` (order matrix coverage),
`docs/troubleshooting.md`.

### Canonical inventory addendum (registry schema v16)

**User-visible changes**

- **racks.csv is now exactly `hostname,KH,RU,H`.** The retired
  five-column export dropped `bmc_ip` — BMC identity never belonged in
  the placement artifact.  Imports accept only the four-column header:
  the old five-column file is rejected with `legacy_5col`, the legacy
  eight-column file with `legacy_schema`, any other header with
  `bad_header`.  Row binding is hostname-only (canonical/os/inventory
  names + active aliases), still all-or-nothing.
- **Durable CSV sync outbox.** New `csv_sync_events` table: every
  committed placement mutation queues an event inside the same
  transaction, so a committed DB change can never leave racks.csv
  permanently stale.  `cops_csv_sync_process()` drains
  `pending`/`failed`/stale-`processing` rows **path-scoped**, skips
  the write when the rendered text matches, and is fully idempotent.
  Status is exposed at `GET /api/v1/inventory/csv-sync` and in the
  inventory UI; `bin/cops-inventory-reconcile --sync` retries the
  backlog (plain reconcile stays read-only).  Automatic drains never
  write an empty placement set over a populated file — that torn
  pre-migration state defers instead.
- **Operator-owned BMC assignment.** New `assets.bmc_ip_assigned`
  (+ `_at`/`_by`/`bmc_ip_verified_at`) separates the canonical BMC
  assignment from the agent-reported `agent_bmc_ip`.
  `POST /api/v1/assets/<asset_id>/bmc` (`asset:bmc:manage` capability)
  assigns/clears it — normalized, audited (`asset_bmc_assign`/
  `asset_bmc_unassign`), conflict-checked against other assignments,
  and preserved across heartbeat/enrollment.  The effective BMC read
  model is `COALESCE(assigned, agent, legacy bmc_ip)`; live-binding
  identity still uses `agent_bmc_ip` only.  Inventory APIs and the
  drawer/commission surfaces show assigned-first values with the
  detected value labeled separately.
- **v16 migration** backfills pre-v16 operator `bmc_ip` into
  `bmc_ip_assigned`, marks matching agent reports verified, indexes the
  assigned address, and queues an outbox event so a five-column file
  is rewritten to the four-column contract on the next drain.


### Agent heartbeat liveness notifications

**User-visible changes**

- **`AGENT_OFFLINE` incidents from the registry heartbeat.** The
  notification engine now diffs each agent-bound asset's `assets.last_seen`
  against the shared `agent_stale_sec`/`agent_offline_sec` thresholds
  (`cops_agent_status_label()` — the same liveness contract the dashboards
  use; SSH/BMC reachability is never consulted). An `ok`/`stale` → `offline`
  transition opens one deduplicated WARNING incident on the
  `hardware_alerts` feed; a return to `ok` sends `agent_recovered` only
  while an incident is open.
- **Baseline seeding, not first-boot alert storms.** An asset first
  observed already offline is seeded silently — the pass alerts only on a
  transition from a previously seen non-offline state. The tracked
  per-asset map persists on the notification snapshot checkpoint, so
  worker restarts resume comparisons instead of re-firing.
- **Lifecycle filtering.** Decommissioned/retired/merged assets,
  agentless (`inventory_only`/`slurm_only`) rows, assets without an
  `agent_id`, and enrollment-pending rows never alert; a tracked asset
  that is retired resolves any open incident silently. While an open Slurm
  maintenance incident covers the node, the offline fire is suppressed and
  the tracked state frozen so a heartbeat that never resumes still alerts
  once the window closes.
- **New templates** `agent_offline` and `agent_recovered` render through
  the shared email design system (hostname, asset id, last heartbeat,
  offline threshold, profile, cluster) and appear in the Templates tab
  preview and pinned-recipient test send.
- **Credential hygiene.** `error_summary` / `transport_response` values
  written to `outbox` and `delivery_attempts` now pass through
  `cops_sanitize_error()` — password/token/JWT/Bearer/Basic, URL userinfo,
  `enr-`/`repo-` tokens, and ipmitool `-P` secrets are redacted before
  persistence so audit surfaces never carry SMTP/mail/BMC secrets.

### CPU utilization telemetry — agent /proc/stat deltas + honest status

**User-visible changes**

- **CPU % is now measured, not parsed from Dell SDR text.**  The target
  agent reads `/proc/stat` twice (a cached baseline + a fresh read) and
  reports a real utilization delta on every `GET /` and
  `/api/v1/snapshot` payload.  CPU utilization therefore works on
  non-Dell hardware where `CPU Usage | ... percent` never exists, and
  no longer depends on the BMC subsystem at all.
- **Honest status semantics — no fabricated zeros.**  Missing CPU
  readings render `--`, a first-sample window renders `WARMUP`, aged
  evidence renders `STALE`, collector failures render `ERROR`, and only
  a genuine idle measurement renders `0.0%`.  The node drawer die bar,
  utilization card, GPU diagram tooltips, and topology CPU blocks all
  follow the new `cops_metric_display()` contract
  (`value + status + label`).
- **Resolution order** in the merge: agent `utilization` block → Dell
  IPMI SDR `CPU Usage`/`MEM Usage` text → the agent's own status
  (`warming_up`/`error`) → the IPMI source state.  `modes$cpu` credits
  `agent` or `ipmi_sdr` accordingly; snapshot history stores `NA` for
  missing values as before.
- **Memory-used %** ships in the same block (`/proc/meminfo`
  `MemAvailable`-based), preferred over SDR `MEM Usage` — it works
  fleet-wide instead of only on Dell nodes.
- **New read-only diagnostic** `bin/cops-telemetry-audit` classifies
  every commissioned/live agent asset by failure stage
  (`agent_offline`, `collector_not_enabled`, `no_agent_metric`,
  `ipmi_only`, `warming_up`, `stale`, `error`, `ok`) with `--json`
  support — it never contacts a live agent.

**Agent payload contract** (`legacy.py` `collect_node()`): the snapshot
now carries `utilization = {cpu_utilization_pct, memory_used_pct,
sampled_at, warmup, cpu_status}` plus a top-level `cpu_status`
(`ok`/`warming_up`/`error`).  An invalid `/proc/stat` interval (counter
delta ≤ 0, e.g. after a reboot) yields `None`/`error` — never `0.0`.

### Canonical rack placement (registry schema v15)

**User-visible changes**

- **Registry is placement truth.** New `rack_placements` table (one row
  per placed asset: rack, RU, height, placed_by/at, source) joined to
  `assets`.  `inventory_rows` is now a transactionally rebuilt
  projection of that join (+ registered empty racks); `racks.csv` is a
  controlled **export/import artifact** — exactly
  `hostname,KH,RU,H,bmc_ip`, commissioned placements only,
  deterministic order, atomic temp+rename with a `.prev` backup.
  Nothing reads the CSV for placement truth anymore.
- **Lifecycle states**: `assets.lifecycle_state` is `discovered` /
  `commissioned` / `decommissioned`; legacy `retired`/`merged` are
  parked synonyms — never exported, never auto-placed, never
  resurrected by an inventory write (only
  `cops_asset_recommission()` revives them).
- **Live sync stops writing the CSV**: agent hostname/profile/BMC live
  on `assets` via heartbeat/enroll; an unplaced agent is simply an
  asset without a placement and surfaces under **Not placed**.  The
  CSV is re-exported only when its text changes.
- **One write funnel**: `cops_inventory_mutate()` now reads the
  canonical frame from the registry and applies diffs in ONE
  transaction — placement upserts/deletes, operator-field writes, and
  lifecycle transitions are all-or-nothing.  Same-rack RU-span overlap
  (`[ru-height+1, ru]`) is rejected inside the transaction.  Server
  hostnames are agent-owned (rename rejected); infra hostnames rename
  freely; `profile`/`bmc_*` write through to the asset.
- **Honest export failures**: if DB placement commits but the CSV
  export fails, results carry `csv_exported = FALSE` and the UI/CLI
  says `placement saved; racks.csv export FAILED: …` — audited, never
  claimed as full success.  Applies to commission, rack add/remove,
  node RU edits, bulk save, CSV import, clear and delete flows.
- **Import contract**: only the 5-column header is accepted — a legacy
  8-column file is rejected with `legacy_schema`.  Rows are
  all-or-nothing: `unmatched`, `ambiguous` (duplicate asset hostname),
  `bmc_mismatch`, decorated `KH<digits>` hostnames, or overlap errors
  abort the import.
- **`bin/cops-inventory-migrate`**: converts a v14 registry (dry-run on
  a temp copy by default; `--apply` writes), creates
  `<lib_dir>/migrations/agent-registry.pre-v15.sqlite` and a JSON
  report (`v15-placements-<ts>.json`) with placed/infra_created/
  unmatched/conflicts/placeholders/blank/pdu_bay counts.  Bound rows
  become placements; unmatched rows become `infra` assets
  (case-insensitive hostname match binds instead of duplicating);
  vertical-PDU bay rows (`1.1`–`1.4`) are reported as `pdu_bay` and
  stay authoritative in `rack_pdus.csv`.  Idempotent re-runs.
- **`bin/cops-inventory-reconcile`**: read-only registry/CSV
  consistency report — CSV-only hostnames, duplicate-name assets,
  never-seen infra assets, stale discovered registrations, orphaned
  placements, invalid FKs (`--json`).
- New `docs/inventory-canonical.md` documents the model, the
  lifecycle diagram, and rollback (restore the pre-v15 backup +
  `racks.csv.prev`).

### Notification & email system refactor

**User-visible changes**

- **Slurm PLANNED/RESERVED/power transitions no longer alert**: they are
  LOGGED activity rows routed to the new `slurm_activity` feed, which
  defaults to a 2-hour digest (`[COPS][INFO][SLURM] N scheduler events |
  <date>`).  Only incident-class transitions mail immediately via
  `slurm_alerts`.
- **Slurm classification policy** (`R/notification_slurm.R`): token-wise
  state parsing (never substring), a 9-rule first-match table —
  unreadable/`INVALID_REG` → data-quality (no incident), NOT_RESPONDING →
  WARNING, DOWN/FAIL → CRITICAL (INFO maintenance under maintenance
  context), FAILING/ERROR → HIGH, drain → WARNING (or maintenance),
  power transitions / PLANNED / RESERVED → LOGGED activity, healthy bases
  → recovery only when a tracked incident clears.
- **Severity escalation mail**: a worsening transition on a tracked
  incident (e.g. `DRAIN → DOWN`) now bypasses suppression and mails with
  the new severity tag instead of being swallowed by the anti-flood
  window.
- **CRITICAL/recovery priority**: priority mail bypasses the hourly
  recipient cap and gets a doubled pending cap; a tripped doubled cap
  surfaces an explicit error rather than a silent drop.
- **Display timezone**: all rendered times, digest windows, and
  daily/weekly scheduling use `display_timezone` (config →
  `COPS_NOTIFY_DISPLAY_TZ` → site → `America/New_York`); canonical storage
  is UTC `Z` and legacy `%z` rows still parse.
- **Every email rebuilt on one design system** (`R/notification_email.R`):
  one structured `cops_email_message` contract → `cops_email_render()`
  produces branded HTML + genuine plain text for all 16 template kinds;
  tone banner/label for every severity (SECURITY distinguishable without
  color); `[COPS][TONE][SCOPE]` subjects stripped of CR/LF and capped at
  120 chars; tables capped at 40 rows and total HTML under ~200 KB.
- **Deliveries audit view**: paginated/filterable outbox (status, type,
  recipient/subject search, date presets, 25/50/100 pages) with
  sendmail-acceptance semantics ("Accepted ≠ inbox delivery"),
  delivery-attempt trail, related-incident links, rendered-body preview
  for managers, and confirm-gated audited retry of FAILED messages.
- **Settings & Routing**: per-feed repeat presets
  (Immediate/5m/15m/Hourly/2h/Daily/Weekly/Custom… — same stored keys),
  `slurm_activity` feed row, OlsonNames timezone picker, per-group
  recipient validation with inline errors, and an aria-live save result
  listing what changed.
- **Rule editor**: four disclosure blocks (Details & trigger / Recovery /
  Notification behavior / Recipients) over the existing ten steps, a
  one-line condition sentence, searchable context-aware scope selectize,
  and health pills.

**Internals**

- New modules: `R/notification_email.R` (renderer + builders +
  `COPS_EMAIL_TONES` + `cops_email_build_digest`), `R/notification_slurm.R`
  (parse/classify/policy), `R/notification_time.R` (timestamp/parse/
  display zone); `R/notification_store.R` gains
  `cops_notify_outbox_page()` (parameterized, `%`-safe search),
  `cops_notify_outbox_retry()`, `COPS_NOTIFY_STATUS_ORDER`, and the
  idempotent `idx_outbox_created` index.
- Retired: `www/brand/email/*.html` body fragments, the fragment loader
  and fallbacks in `R/zzz_brand_email.R`, `cops_rule_batch_table_html()`/
  `cops_rule_batch_table_text()` — all mail flows through builders.
- `cfg_notify_save` validates a candidate config (per-group
  `cops_email_valid`) before persisting; invalid input can no longer
  corrupt the active configuration.
- Config compatibility: new keys `display_timezone`, `slurm.*`,
  `rules.slurm_activity`; no schema migration; repeat keys unchanged.

### Profile detection roles + no-BMC inventory records

- **Detector role evidence** (`agent/cops_agent/profile_detect.py`):
  `cluster-head` now classifies standby/failover controllers — the
  `slurmctld` package installed with `slurm.conf` and no `slurmd` is a
  head node even while the daemon is down (active `slurmctld` still
  high-confidence).  `xcatd` active → `management` (installed-but-dead
  proves nothing).  `slurm.conf` + submission clients (`sinfo`/`srun`/
  `sbatch`) with no Slurm daemon anywhere → `cluster-login`.  All
  signals are package/process/configuration shape — no hostname reads.
- **No-BMC inventory records** (`R/inventory_live_sync.R`,
  `R/rack_config.R`, `R/app_server.R`, `R/inventory_edit.R`): live
  agents reporting no BMC address get Not-placed records keyed by
  canonical hostname (32 unracked agents were previously invisible to
  the inventory — under v15 these are registry assets rather than CSV
  rows; see "Canonical rack placement" above).
  `cops_inventory_derive()` binds `agent_asset_id` by hostname only
  when row AND asset both lack a BMC key — placement still requires
  operator rack+RU and binds through the normal
  `inventory_rows.asset_id` predicate.  Same-named
  rows are never duplicated; hostname-collided agents never bind
  (same fail-safe as collided BMC keys).  Edit surfaces treat
  hostname-bound rows as live-bound (identity read-only), including
  the snapshot save-time check.
- **Update channel**: `production` confirmed as the default channel —
  blank/unrecognized values normalize to `production` and enrollment
  seeds it; documented in `docs/target-agent.md`.

### Agent Updates workspace + update channel/policy authority

- **One update authority** (`R/services/agent_release_policy.R`):
  `COPS_UPDATE_CHANNELS` (`production`/`canary`/`development`),
  `COPS_UPDATE_POLICIES` (`manual`/`notify`/`canary`/`automatic`/
  `pinned`), `COPS_UPDATE_RINGS` (`ring0`–`ring5`), per-channel
  audience, and `cops_update_eligibility()` — the single resolver the
  API routes, rollout engine, preview and fleet sweep all share.
- **Agent Updates workspace** (`R/agent_ui.R` +
  `R/api/routes_agent_updates.R`): release picker bound to verified
  published versions, channel and policy editors (single-asset and
  multi-asset), fleet eligibility view, rollout preview, ring plan,
  per-agent dispatch progress and update history.  Done requires
  post-restart health + exact version + fresh heartbeat — an update
  never completes on dispatch alone.

### Notification rule editor modernization

- **Structured rule creation** (`R/rule_ui.R`, `R/rule_server.R`):
  dropdown scope selectors, typed metric thresholds with valid
  operator sets, a guided stepper, suggested-name preview and email
  validation — free-form expressions no longer reach the engine.
- **Diagnostics + template preview** (`R/rule_engine.R`,
  `R/notification_templates.R`, `R/notification_ui.R`): rule
  evaluation diagnostics, a Templates tab with rendered preview and a
  capability-gated test send; delivery status vocabulary is documented
  in `docs/notifications.md`.

### Users & Workloads — login-node policy monitoring

- **Detection-only workload engine** (`R/workload_policy.R`,
  `R/services/workload_service.R`, `bin/cops-workload-poll`): samples
  per-user/per-process activity from protected login/head nodes via
  the agent API (`/api/v1/agent/user-activity`, `/api/v1/processes`),
  persists rollups to `workload.sqlite`, and evaluates configurable
  policies (cpu/memory/elapsed/accelerator/AI-job signatures) through
  a `pending → firing → recovering → resolved` finding state machine
  with acknowledged/suppressed operator states.  The engine never
  kills, suspends, migrates or mutates any process, job or scheduler.
- **Policy config** (`config/workload_policies.yml`): per-policy
  `protected_nodes`, thresholds, dry-run mode, exemptions and
  allowlists; `notifications.max_events_per_cycle` caps per-cycle
  event fan-out.
- **API + workspace** (`R/api/routes_workloads.R`, `R/workload_ui.R`):
  `/api/v1/workloads/*` overview/users/findings/policies routes behind
  `workload.view` / `workload.policy.manage`; user identities are
  masked unless the session holds `workload.users.reveal`.  Findings
  enter the standard event → incident → outbox → notification
  pipeline as category `WORKLOAD` (dry-run findings emit suppressed
  events only).

### Profile diagnostics + canonical inventory editor

- **PROFILE DIAGNOSTICS** (`R/agent_ui.R`): the Identity card shows
  detected profile, confidence, source, prior profile, detector
  schema/staleness and provider evidence; `detection_gpu` evidence now
  crosses the agent config → enrollment → heartbeat → registry path
  (`agent/cops_agent/config.py`, `enroll.py`, `heartbeat.py`,
  `R/agent_store.R`).
- **Inventory editor** (`R/inventory_edit.R`): canonical rack/RU/
  height/profile fields from registry vocabulary (`auto`, `compute`
  and retired keys rejected), live-owned identity fields read-only, a
  staged `cops_browser_confirm` preview, optimistic snapshot/conflict
  check inside the mutation lock, and audited writes with a bounded
  recent-history view (`cops_audit_recent()`).

### API hardening + API Health

- **Mutation guards** (`R/http_api.R`): `cops_api_mutation_guard()`
  runs after authn/authz and before every mutating route — `413
  payload_too_large` above `COPS_API_MAX_BODY` (1 MiB default),
  `415 unsupported_media_type` for non-JSON bodies, and `429
  rate_limited` with `Retry-After` from per-user **and** per-IP
  sliding windows (`COPS_API_MUTATE_LIMIT`/`COPS_API_MUTATE_WINDOW`).
  `cops_api_body()` (`R/read_models.R`) caps the read at limit+1 even
  when `Content-Length` is absent or understated.
- **API Health** (`GET /api/v1/metrics`, `R/api_health_ui.R`): route
  request/error/latency stats plus dependency probes (registry DB,
  auth runtime DB, snapshot generation/age, notification backlog);
  Config → API Health renders it for `config:admin` only.

### Backend performance (P11) + topology evidence

- **Vectorized serialization** (`R/read_models.R`, `R/job_store.R`,
  `R/collect.R`): data-frame→JSON assembly for assets, inventory,
  jobs, children, history and domain endpoints replaces per-row
  loops, preserving the `NA → null` wire shape.
- **Indexes** (registry schema v14): placement-existence probes,
  complete-placement expression sort, `jobs(started_at DESC,
  updated_at DESC, id DESC)` default listing — EXPLAIN shows no
  remaining temp B-trees on the benchmark routes.
- **Write-path amortization**: per-request session touches coalesce to
  a 60-second threshold (`R/auth_sessions.R`); capability checks carry
  a 5-second memo with immediate eviction on in-app permission changes
  (`R/auth_permissions.R`); auth config memoizes on file stat
  (`R/auth_config.R`); rack node lookup uses a candidate table +
  environment instead of repeated scans (`R/rack_config.R`).
- **Dirty-diff correctness** (`R/collect.R`): the publish hash is
  computed over serialized JSON with volatile timestamp keys removed —
  R-object hashing missed JSON-visible changes and LLDP evidence
  timestamps rebuilt the network model every cycle.
- **Topology polish** (`R/network.R`, `R/network_tree.R`,
  `www/network-topology.js`/`.css`): evidence/freshness provenance
  chips separated from the cacheable topology structure, plus keyboard
  interaction and ARIA state on interactive controls.
- **Measured** (synthetic 2,000-asset / 20,000-job / 60-rack fixture):
  `/assets` 127→27 ms p50, `/assets?placement=not_placed` 296→28,
  `/inventory` 111→54, `/jobs` 105→42, `/landing` 225→38, cold rack
  build 1,514→411 ms; readers stay at ~28 ms under a concurrent
  writer; scaling is flat-to-mild through 10,000 assets
  (`tests/bench-scale.R`, `docs/backend-performance.md`).

### Deployment backup resilience + consolidation review

- **`bin/cops-deployment-backup`**: per-entry resilient copy retries
  past vanishing SQLite `-wal`/`-shm` siblings and lock files in live
  runtime sources, worktree `tar` retries "file changed as we read
  it", and manifest verification names the failing entries instead of
  a bare mismatch count.  `tests/test-deployment-tools.R` sweeps stale
  `cops-deploy-*` tempdirs left by killed runs (the leaked-dir disk
  exhaustion that made the suite flaky).
- **Review deliverables**:
  `docs/review/full-system-consolidation-review.md` and
  `docs/review/full-system-verification.md` document the audit,
  consolidation decisions, measured results and remaining
  manual-canary gates.

### Per-feed repeat intervals (dd/hh/mm) for built-in event feeds

- Every built-in feed under **Config > Notifications > Settings & Routing >
  Built-in Event Feeds** now carries `Repeat every` day/hour/minute
  dropdowns.  `0/0/0` keeps native behavior (event feeds dispatch each
  event immediately; `daily_digest`/`weekly_report` keep their clock
  schedule).  A positive interval converts the feed into a scheduled
  digest: matching events accumulate and the worker sends one batched
  summary per interval, deduplicated via `report_runs` and routed to the
  feed's normal recipient groups (`R/notification_digest.R`,
  `cops_notify_feed_digest`).  For the two report feeds a positive
  interval replaces the clock schedule without changing report content.
- Engine: the event→feed category mapping is extracted into
  `cops_notify_feed_for_event()` so live dispatch and digest windows
  classify events identically; `cops_notify_rule_match()` returns
  non-immediate when a feed has an interval configured.
- Validation: `repeat_days` (0–365), `repeat_hours` (0–23),
  `repeat_minutes` (0–59) are validated per rule in
  `cops_validate_notification_config`.
- `bin/cops-ui-verify` gains `--driver <file>` so focused drivers
  (`tests/ui/notify-feeds.js`) reuse the isolated fixture.

### Frontend audit fixes + verification harness hardening

- **`rack_view` hydration race**: `output$racks_view` read
  `rack_paint_marked()` and then wrote it in the same render — the
  reactive self-invalidation queued a second render that collided with
  the in-flight one, producing client-side "unexpected state" errors.
  The read is now `isolate()`d (`R/app_server.R`), preserving the
  once-only paint message without re-queuing.
- **UI verifier stale-fixture trap**: `bin/cops-ui-verify` defaulted to
  fixed port `43838`; a leftover fixture holding that port made the
  readiness loop accept the stale instance and drove mutated state
  (cancelled jobs, cleared SEL markers) as phantom test failures.  The
  harness now binds an ephemeral port by default and asserts the
  spawned PID is alive before accepting readiness.
- **Responsive overflow**: every `.shiny-input-container` carried
  Bootstrap's fixed `300px`; grid/flex tracks (`1fr`, implicit `auto`)
  used the control's max-content as their minimum, so toolbar rows
  blew past the viewport at ≤1024px.  Global shrink cap plus
  `minmax(0,1fr)`/`flex-wrap` on racks, slurm, network, jobs, config
  toolbars and the admin appbar — responsive sweep `81/81` across
  eight widths with zero console errors.
- **Paged-table listener leak**: re-rendered tables left document
  listeners attached.  Handlers are now namespaced per instance
  (`Paged._nsSeq`) and self-remove when their table is detached
  (`www/cops-paged-table.js`); confirm-modal `focusin` propagation no
  longer steals input focus inside Bootstrap modal contexts
  (`www/confirm-modal.js`).
- **Audit deliverables**: `docs/review/{frontend,backend,agent-rollout}-audit.md`,
  `docs/review/verification-matrix.md`, and closing sections in
  `docs/review/baseline-inventory.md` + the UI-harness trap note in
  `docs/troubleshooting.md`.

### Single-profile contract, placement truth + theme persistence

- **Canonical profile registry** (`R/profile_registry.R`):
  `COPS_PROFILES` is the single asset-classification table —
  key/label/rack-kind/agent-capability/default-color per profile —
  plus `cops_profile_normalize()` (the only alias resolver:
  `compute→cpu`, `vm_guest→vm-guest`, `rack-pdu→rack_pdu`,
  `cluster_head→cluster-head`, …), `cops_profile_label()`,
  `cops_profile_is_known()`/`cops_profile_is_managed()`/
  `cops_profile_is_infra()` (the only membership predicates),
  `COPS_AGENT_PROFILES` (agent-capable keys + the `auto` policy token),
  `COPS_PROFILE_IMPORT_SYNONYMS` (loose file-boundary spellings —
  `server`/`node`/`store`/`sw`/`verticalpdu`/`horizontalpdu` —
  accepted only in inventory files, never at service boundaries) and
  `COPS_PROFILE_DEFAULTS`/`COPS_PROFILE_COLOR_KEYS`/
  `COPS_PROFILE_KIND`/`COPS_RUNTIME_PHYSICAL`/`COPS_INFRA_CLASS_MAP`
  (all derived from the registry).  `auto` is policy/mode, never a
  profile; `compute` is never an operator-facing choice.
  Normalization is applied at the enrollment, heartbeat, set-profile,
  batch-job, commission and inventory-import boundaries.
- **Registry centralization**: every shadow token table was folded into
  the registry — `inventory_import.R`'s `synonyms` map,
  `inventory_validator.R`'s `COPS_INVENTORY_PROFILES`,
  `cops_inventory_is_managed`/`cops_inventory_is_infra` lists and
  `cops_inventory_profile_normalize` spellings, and `rack_config.R`'s
  `COPS_TYPE_PROFILE`/`COPS_PROFILE_KIND`/`COPS_RUNTIME_PHYSICAL`/
  `COPS_INFRA_CLASS_MAP` literals are now derived delegates.
  Canonical keys always pass through (`headnode` stays `headnode`,
  `switch` stays `switch` — previously some paths coerced them to
  `cluster-head`/`network`/`management`), and `auto` can no longer
  overwrite a physical `profile` cell via the runtime-physical check.
  The nine standalone `bin/` inventory/collection scripts and
  `bin/cops-validate-inventory` source `profile_registry.R`.
- **One Profile in the UI**: the Agents fleet table shows `Profile` +
  `Location` (was `Role`), the Unracked table shows a single `PROFILE`
  column, and the agent detail card shows `Profile` (+ optional
  `Profile source`) — the `Detected`/`Effective`/`Mode` trio moved to
  the Identity card's `PROFILE DIAGNOSTICS` group.  A reconciliation
  failure is now named `PROFILE APPLY FAILED`.  Profile filters and
  batch/profile dropdowns read from the registry.
- **Placement truth** (`R/identity/identity_registry.R`):
  `cops_placement_exists_sql()` / `cops_asset_placement()` /
  `cops_asset_is_racked()` define ONE authoritative predicate — a valid
  `inventory_rows` row with non-empty rack+RU bound through controlled
  identity (asset_id, canonical/os/inventory/slurm/fqdn name, or an
  active alias).  `scope=unracked`, `cops_unracked_assets()`,
  `cops_unracked_choices_db()` (commission picker) and
  `cops_inventory_state_counts()` all use it — a stale
  `assets.inventory_state` can neither hide nor fabricate placement.
  `cops_inventory_rows_refresh()` moved to the schema owner so
  reconcile/read paths always query a current projection.
- **Stale-state repair** (`R/services/identity_reconcile.R`): reconcile
  repairs a stale `inventory_state=unracked` to `racked` when placement
  truth binds (audited `inventory_state_repaired`), mirrors
  rack/ru/height from the authoritative row, and clears mirrored
  placement + inventory flags when the row is gone.  A bound row
  without rack+RU is inventory membership, not a location.
  `cops_inventory_derive()` now binds `agent_asset_id` through the
  controlled `aliases` table so alias-named rows carry placement.
- **Location**: `GET /api/v1/assets` rows carry `location`
  (`KH03 / U05` from the bound `inventory_rows` row, else the registry
  mirror, else `Unracked`).
- **Profile color themes** (`R/color_scheme.R`): the categorical
  section is `color_scheme$profiles` — reads migrate
  `profiles → node_types → colors$hardware → defaults`, writes emit
  `profiles` only.  Preset comparison normalizes alias keys, hex case
  and list order so a saved preset never degrades to `custom`; palette
  hues are name-anchored (stable across registry additions) and
  achromatic profiles stay neutral.  Fixed the same-mtime
  `cops_load_clusters()` cache returning a stale config immediately
  after `cops_save_clusters()` — the cause of saved themes reverting
  on reload.  `cops_profile_color()` / `cops_profile_palette()` are the
  canonical helpers (`cops_type_color()` / `cops_node_type_palette()`
  remain as deprecated aliases).  `custom`/`unknown` remain editable
  fallback colors; `auto` is never a color row.
- **UI labels**: Color Scheme section is `Profiles`; rule scope
  selectors read `Profile` (`node_type`/`node_profile`/`profile` scope
  keys accepted); Unracked copy reads "no current rack/RU placement";
  rack legend renders from `profile`.
- **Blank-profile fill**: unclassified inventory rows default to
  `generic` — hostname patterns never infer a profile (rule 10 of
  `.agents/skills/cops-profile-contract`).
- **Project skills** (`.agents/skills/`): `cops-profile-contract`,
  `cops-placement-truth`, `cops-theme-persistence`,
  `cops-ui-data-contract` document the invariants, anti-patterns,
  files-to-inspect and required tests so the consolidated model is not
  reintroduced.

### GPU auto-detection hardening (detector v3)

- **Multi-provider GPU evidence** (`agent/cops_agent/profile_detect.py`):
  `gpu_facts()` now combines independent local providers — numeric
  sysfs PCI (primary), numeric `lspci -Dn`, `nvidia-smi -L` +
  `--query-gpu` enumeration, `/proc/driver/nvidia/gpus`, NVIDIA
  DGX/HGX DMI platform identity, textual lspci fallback — deduplicated
  by normalized PCI bus ID (`norm_pci_bus`, then UUID) so one H200
  seen through four providers is one GPU.  This fixes H200/DGX nodes
  falling through to `cpu` when sysfs/lspci evidence was incomplete:
  a successful `nvidia-smi -L` is now real positive evidence.
- **Vendor-class gate**: NVIDIA `0x10de` / AMD `0x1002` must also carry
  a display/3D/processing-accelerator class — NVSwitch, bridges and
  NICs from the same vendor never classify.  Matrox `0x102b` /
  ASPEED `0x1a03` remain `display_devices` inventory.
- **DGX/HGX platform evidence**: DMI `sys_vendor=NVIDIA` + a DGX/HGX
  product name classifies `gpu` even when PCI enumeration is
  unavailable — `gpu_pci_inventory_unavailable` reports the missing
  inventory instead of hiding it.
- **Precedence**: `gpu` now outranks `storage` — a DGX/H200 with
  highly-occupied NVMe bays is `gpu`, not `storage`.
- **Probe health**: `sources`/`probe_failed`/`probe_failures` are
  reported per provider; when every GPU enumeration provider fails the
  result is `low` confidence (hysteresis protects a known-GPU node from
  transient probe outages) rather than a false "no GPU" reading.
- **Schema v3** (`detector_v3_gpu_evidence_h200_dgx`): persisted v2
  detected/effective/candidate state is invalidated at startup,
  identity + operator locks survive, live detection re-runs.
- **Diagnostics**: `profile-detect --json` reports `winning_rule` and a
  `gpu` summary (count, models, sources, probe failures, platform).

### Lazy node detail, rack-scoped APIs, read cache + dirty sets (P7–P9)

- **Lazy node drawer tabs** (`R/node_ui.R`, `R/app_server.R`): tab
  bodies are compute-on-select and load-once per drawer session via
  `uiOutput` placeholders; output ids are namespaced per drawer open so
  a stale render can never land in a different node's drawer.  Failed
  tab bodies show a per-tab error card with Retry; the drawer shell and
  sibling tabs stay usable.  `cops_node_drawer(lazy = FALSE)` keeps the
  eager render for tests and the static retired-asset modal.
- **Domain endpoints** (`R/api/routes_node_domains.R`):
  `GET /api/v1/assets/<id>/hardware|sensors|network|storage|gpu|sel|topology`
  (snapshot subtree, generation-cached), plus `/jobs` (indexed
  asset/target union) and `/history` (node_history rows).
- **Rack-scoped reads**: `GET /api/v1/racks` (aggregate SQL, never a
  fleet walk) and `GET /api/v1/racks/<rack>` (indexed `rack = ?`
  placement rows).
- **Bounded read cache** (`R/read_cache.R`): in-process LRU keyed on
  generation/revision — `COPS_READ_CACHE_MAX_ENTRIES` (128),
  `COPS_READ_CACHE_MAX_BYTES` (64 MiB); counters exposed on
  `/api/v1/metrics`.
- **ETag fast path**: route entries carry per-route seed functions
  evaluated before the handler runs — a matching `If-None-Match` is a
  304 without body serialization (snapshot generation, inventory
  revision, jobs `MAX(updated_at)` seeds).
- **Dirty-set derivation** (`R/collect.R::cops_dirty_diff`): merge now
  publishes `node_hashes.json` + `dirty.json` (changed_asset_ids /
  removed_asset_ids / changed_racks) before the generation commit
  marker; missing hash map = full-rebuild fallback.
- **New indexes**: `jobs(asset_id, started_at)`, `jobs(target, started_at)`,
  `assets(os_hostname)` — the inventory page's legacy hostname-fallback
  join was an unindexed nested scan (12.8 s → 0.1 s at 10k assets).
- **Drawer focus restore**: the node drawer re-renders in place when
  node data refreshes; the DOM swap dropped the focused element, which
  silently broke Bootstrap's Escape-to-close (its keydown handler is
  bound on the modal element).  The drawer now emits a small script
  that refocuses the modal container when focus landed outside it —
  never steals focus from an in-modal input.
- **Synthetic scale bench** (`tests/bench-scale.R`): 10k-asset /
  100k-job / 1M-event class datasets; p50/p95/p99, payload bytes,
  EXPLAIN QUERY PLAN, RSS, cold/warm + 304, dirty-diff cost, reader
  latency under a concurrent writer.

### Sign-in + landing fast path (P10)

- **Stable asset versioning** (`cops_asset_version()`, `R/cache.R`):
  `mtime:size` tokens replace wall-clock `?v=` busts — unchanged assets
  stay cacheable across reloads; feature JS moved out of the anonymous
  HEAD entirely.
- **Minimal login bundle + deferred loader**
  (`cops_asset_manifest()` + `www/cops-assets.js`): the anonymous page
  ships only login-critical CSS/JS; authenticated bundles inject after
  `shiny:sessioninitialized`, tab-scoped bundles lazy-load on
  `tabshown` and idle-preload.  The loader piggybacks the existing
  `cops:ui-ready` handler rather than registering a second one (Shiny
  keeps a single handler per message type).
- **Auth context consolidation** (`cops_auth_user_context()`,
  `cops_auth_session_context()`, `cops_auth_login_ctx()`,
  `R/auth_core.R`): one `getent`, one `id -nG`, and one shared auth-DB
  connection per login/session-restore — previously two Linux lookups
  each plus ~5 DB opens.  `cops_user_access_state()` accepts a shared
  connection; `cops_password_verify_rows()` verifies from an already
  fetched credential row.  `cops_auth_login()` is unchanged for
  compatibility; the context rides along as an attribute.
- **Shell-first authenticated render**: `authenticated(TRUE)` flips only
  after the resolved context is attached, and `session$onFlushed`
  emits `cops:ui-ready` on the first shell flush so the splash marks
  `cops_authenticated_shell` and drops immediately.  Job-stream wiring,
  the agent-fleet module, retired polling and the network model are
  deferred (network stays cold until its tab opens).
- **Lazy tab bodies**: hidden `tabPanel` bodies are `uiOutput`
  placeholders gated on `input$main_nav` (+ `config:view` for Config),
  so unopened tabs construct no renderers, no network model, and no
  module servers.
- **Lightweight Racks landing**: `GET /api/v1/landing`
  (`cops_landing_summary()`) serves registry aggregates plus
  cache-hit-only snapshot state (`cops_cache_read_cached()` — never
  parses the file); the KPI strip uses it while `rack_view` shows a
  skeleton until deferred snapshot hydration, then emits
  `cops:first-rack-paint`.  The full ~50 MB snapshot is off the landing
  critical path.
- **Login UX**: submit disables immediately after the Shiny click event
  (double-submit safe), restores idle on response/error, and the
  browser timeline is marked (`cops_login_visible`,
  `cops_login_submit`, `cops_authenticated_shell`,
  `cops_first_rack_paint`).
- **Verification**: `tests/test-login-landing-performance.R`
  (architectural invariants + 100-login/100-restore fixture benchmark
  with per-transaction `getent`/`id` counters),
  `tests/ui/login-landing.js` + `bin/cops-ui-verify --login`
  (Playwright: pending state, shell swap, RACKS active, skeleton→cards,
  session restore, waterfall, console/page errors), and
  `GET /api/v1/landing` added to `tests/bench-scale.R`.

### Rack power regression hardening

- **Non-finite draw no longer poisons rack totals**: the P8 snapshot
  reader prefers `all.rds`, which keeps `NA`/`NaN`/`Inf` alive where
  `all.json` serialized them as `null`.  The merge's `is.numeric()`
  gate passed them through and summed the rack into `NA` — the header
  rendered `DRAW —` while nodes reported watts.  `cops_metric_finite()`
  (`R/utils.R`) is now the single envelope-aware numeric read —
  non-`ok` status, missing, and non-finite values are all `NA` —
  shared by `cops_metric_value()` (`R/node_ui.R`) and
  `cops_power_draw_w()`.
- **One aggregation for UI and API**: `cops_rack_power_aggregate()`
  (`R/rack_config.R`) walks the layout's device list — one record per
  inventory row, so multi-U servers count once and quarantined rows
  never reach it.  `cops_merge_local_racks()` and `/api/v1/racks` +
  `/api/v1/racks/<rack>` produce identical `power_w` /
  `power_servers_reporting` / `power_servers_missing`; the API adds
  `power_coverage` and `power_capacity_w` plus per-placement
  `power_w`/`power_state`/`power_status` provenance.
- **Rack ETag tracks both inputs**: `cops_etag_seed_racks()`
  (`R/http_api.R`) seeds `inventory revision | merged generation` —
  a power-only publish (same racks.csv, new generation) no longer
  answers 304.  Rack list/detail derivations ride the read cache under
  `racks:list|<rev>|<gen>` / `racks:detail|<rack>|<rev>|<gen>`.
- **Scoped viewers keep the generation marker**:
  `cops_filter_snapshot_for_capabilities()` now propagates
  `generation_id` (top-level + `meta`), so the `rack_summary|<gen>`
  cache key rotates for cluster-scoped sessions instead of pinning to
  a stale empty-generation entry.
- **`cops_rack_scalar()` → `R/utils.R`, `cops_rack_pdu_capacity_w()` →
  `R/rack_pdu.R`**: shared helpers moved out of the UI file so the rack
  API computes identical figures without loading render code.
- **Coverage**: `tests/test-racks-workspace-ui.R` (NA/NaN/Inf merge
  regression, scoped generation), `tests/test-http-api.R` (power
  contract, API↔merge parity, power-only-publish ETag move),
  `tests/ui/seed.R` + `tests/ui/verify.js` (0.95 kW / 4-5 coverage
  header across mode/search/paging/drawer, in-place 0.95→1.21 kW
  refresh on republish).

### Rack power live-data mapping pass

- **`cops_power_contributors()`** (`R/rack_config.R`) — diagnostic
  trace emitting one record per physical-server inventory row plus
  one per reporting snapshot node no device claims: node_key,
  asset_id, hostname, os_hostname, inventory_name, slurm_name, fqdn,
  bmc_ip, rack, ru, power_w, power_status, `resolved_as` (which
  canonical name form matched), and `resolution_status` — `OK`,
  `INVALID_POWER`, `ALIAS_NOT_RESOLVED`, `DUPLICATE_IDENTITY`,
  `UNRACKED`, `NO_INVENTORY_ROW`, `RACK_NOT_FOUND`.  Registry
  enrichment is best-effort (`cops_power_contributor_asset()`);
  `cops_power_contributors_table()` renders the deterministic audit
  table.  Test/diagnostic only — never on a UI path.
- **Alias-resolved nodes are no longer falsely unracked**: the
  merge's location/unracked pass now resolves `device_rack`
  inventory names through `cops_resolve_node()` — the same registry
  mapping the power aggregate uses — replacing a dead
  `slurm_to_legacy` lookup that assumed snapshot keys equal
  inventory names.  An inventory `compNNN` ↔ snapshot `comptNNN`
  divergence now gets `location` and stays out of `unracked`.
- **Duplicate identity claims count once**:
  `cops_rack_power_aggregate()` now takes `(devices, nodes,
  resolve_key)` and dedupes on the resolved snapshot key — two
  inventory rows resolving to one physical server contribute once
  and count once in the expected denominator.  The merge passes
  `cops_resolve_node`; `/api/v1/racks` passes its bulk index
  (`rcx$resolve_key`), so UI and API dedupe identically.
- **Zero-coverage racks are self-diagnosing**: a rack with zero
  reporters renders `DRAW —` **plus** `0/N reporting` (header) and
  `power: no data (0/N reporting)` (subtitle) — sparse coverage is
  visibly distinct from a broken aggregate, never a fake `0.00 kW`.
- **`LIVE RACK POWER` semantics documented**: the KPI sums
  physically racked reporters only; unracked reporters surface in
  the contributor trace as `UNRACKED`/`NO_INVENTORY_ROW` and are
  intentionally absent from both the numerator and the `N/M`
  denominator (racked server placements only — switches, PDUs, and
  infrastructure rows are excluded).
- **Browser fixture** (`tests/ui/seed.R` + `verify.js`):
  registry-seeded `comp345` → `compt345` alias case — KH05 renders
  `0.31 kW` `1/4`; zero-reporter filler racks render `DRAW —`
  `0/3 reporting`; the global KPI is captured and reconciled
  (`5 / 34 servers reporting`).

### Node drawer lifecycle hardening

- **Stale drawer no longer lands in the next open**: while the modal
  was closed, `uiOutput("node_drawer_live")` was suspended — renders
  computed between opens were held, and the next bind replayed the
  client's cached value (the *previous* node's drawer) before the
  fresh render swapped it in mid-interaction.  Element handles went
  stale mid-click and DOM state was dropped.  Three coordinated fixes:
  `output$node_drawer_live` now sets `suspendWhenHidden = FALSE` so
  every render streams to the client's output cache immediately; both
  drawer-open paths defer `showModal()` to `session$onFlushed(once =
  TRUE)` so the fresh render is pushed before the modal binds; and a
  `hidden.bs.modal` listener emits `cops_node_drawer_dismissed` with
  the dismissed node's identity, letting the server clear
  `node_data`/`current_node`/`sel_data` — guarded so a late dismissal
  from a replaced modal cannot blank the drawer that follows it.
- **Telemetry poll stops on dismiss**: clearing `node_data` cannot
  reach `observeEvent(node_data())` (it ignores NULL), so the dismiss
  observer now calls `cops_telemetry_stop()` + `topo_telemetry(NULL)`
  directly instead of leaving the child to its 10 s self-kill guard.
- **Telemetry no longer re-renders the drawer shell**:
  `output$node_drawer_live` reads `topo_telemetry()` under `isolate()`
  — the 1 s poll used to swap the whole drawer DOM every cycle,
  resetting the tabset.  Live topology still streams through
  `output$cops_topology_main`, which depends on the telemetry value
  itself.
- **Coverage**: `tests/ui/verify.js` lazy-tab block (per-open
  namespaced output ids, hidden tabs not calculated, lazy render on
  activation, load-once reuse across tab round-trips) now passes
  deterministically across repeated drawer opens for different nodes.

### Jobs ledger fixes

- **Flicker**: `jobs_view` no longer re-renders on every session job
  event — the paged-table DOM is stable; live detail/KPI updates ride
  separate outputs and same-cursor `cops:paged-refresh`.
- **All columns sortable** through the whitelisted server-side keyset
  sorts (`COPS_JOB_SORTS`): Started, Finished/Updated, User, Type,
  Target, Command, Status, Progress, Message.
- **Clear job records**: `POST /api/v1/jobs/clear-terminal` (bounded
  purge of terminal rows) and `POST /api/v1/jobs/<id>/delete` — both
  `jobs:manage` + confirm overlay; active jobs refuse (409).

### Reverse-tunnel port collision + BMC console TLS policy (1.1.0.dev28)

- **Tunnel remote HTTP port moved to 8388** (`config/site.yml`,
  `deploy/systemd/cops.env`, `deploy/nginx/cops-ssl.conf`): on frontend
  hosts that are also managed nodes, `cops-updater` holds
  `0.0.0.0:3837`, so the reverse forward `-R 127.0.0.1:3837` always
  failed (`remote port forwarding failed` → crash-loop, 502 via nginx).
  `COPS_TUNNEL_HTTP_REMOTE_PORT=8388` and the nginx upstream
  `proxy_pass http://127.0.0.1:8388;` restore the path.
- **`COPS_TUNNEL_KEY` defaults to `/root/.ssh/id_rsa`** in the env
  template (the deployed `id_ed25519` path did not exist; ssh fell back
  to `id_rsa` anyway — now explicit).
- **`bmc_console_insecure_tls: "true"` site policy** (`config/site.yml`):
  BMC web consoles present self-signed certificates that kiosk-mode
  Chromium cannot click through; the opt-in flag emits
  `--ignore-certificate-errors --allow-insecure-localhost` on every
  `bmc_web` session launch and is recorded in the audit log.

### Standardized background job engine (1.1.0.dev27)

- **Durable job engine in `jobs.sqlite`** (`R/jobs/engine.R`,
  `R/job_store.R`): every long-running operator action is now a
  `queued` engine row with `job_type`, `request_id`,
  `idempotency_key`, `payload_json`, lease fields
  (`worker_id`/`worker_pid`/`lease_until`/`heartbeat_at`),
  `attempt`/`max_attempts`/`next_attempt_at`, `cancel_requested`,
  `checkpoint_json`, and `result_json`.  Legacy `jobs.jsonl` rows
  import once and stay non-claimable (no `job_type`).
- **Detached worker** (`bin/cops-jobs-worker`): the only executor for
  engine handlers.  Atomic claims under `BEGIN IMMEDIATE`, per-type
  inflight caps, lease heartbeats between chunks, stale-lease reaping,
  resumable requeue with bounded backoff + jitter, cooperative cancel
  (`cancel_requested`), retry as a fresh linked job, and bounded-batch
  retention cleanup — never auto-VACUUM.
- **Canonical states**: `queued`, `running`, `waiting`, `cancelling`,
  `completed`, `completed_with_errors`, `failed`, `cancelled`,
  `interrupted`, mapped onto the legacy UI `status` vocabulary.
  `waiting` is an explicit state (parent whose children still verify)
  that releases the lease — never a false failure.
- **Parent/child rollups**: child transitions recompute the parent in
  the same transaction; journal-mirrored children (profile batch,
  per-asset updates) refresh/seal waiting engine parents via the
  `cops_agent_update_journal`/`profile_jobs` hooks.
- **Migrated flows**: FETCH DATA → `collection.full` (worker drives
  `bin/cops-fetch-missing`, bridges `fetch_status.json` into
  progress/events, verifies the generation marker before completing —
  `SYNC → LIVE` without reload); Sync live agents →
  `identity.reconcile` (chunked, batched racks-CSV commits pinned to
  the inventory revision); profile batch → `profile.batch` with
  per-asset mirror children; fleet Update All → `agent.update_all`
  with per-asset `agent.update` children — the Shiny observer no
  longer blocks on serial fleet work.
- **Write-side API**: `POST /api/v1/jobs` (202 + `Location`,
  `Idempotency-Key` dedup → 200 replay), `POST
  /api/v1/jobs/<id>/cancel`, `POST /api/v1/jobs/<id>/retry` (terminal
  only → 202 + new linked job), `GET /api/v1/jobs/<id>/events/stream`
  (SSE-framed deltas).  The dispatcher now scans past path-matched
  method misses so same-path GET/POST pairs coexist — 405 only when a
  path matched but no method did.
- **Live browser delivery** (`www/cops-job-stream.js` +
  `R/jobs/stream_server.R`): job events push over the authenticated
  Shiny WebSocket (`cops_job_stream_sub`), with REST
  `events?after=` polling as fallback and SSE framing understood by
  the same parser — relative `api/v1/...` paths throughout for
  reverse-proxy sub-path deployments.  Job detail panels patch state
  and progress in place (`cops-job-detail-state`,
  `cops-job-detail-prog`), render the last 50 events plus live deltas,
  and expose Cancel/Retry gated on server-side capability checks.
  A `cops-jobs-active` message drives the Jobs-tab active-count badge.
- **Chunk framework** (`R/jobs/chunks.R`): stable-ordered enumeration,
  per-chunk events + checkpoints, partial-chunk resume (no
  double-processing), cooperative cancel/heartbeat between chunks.

### API-backed browser-paginated fleet tables (1.1.0.dev26)

- **Four large server-rendered tables converted to API-backed,
  browser-paginated surfaces**: Agents fleet, Active Inventory,
  Unracked Assets, and Jobs history now fetch bounded keyset pages
  from `/api/v1/assets`, `/api/v1/inventory`, and `/api/v1/jobs`
  instead of receiving full-table server renders.  Page size 25,
  cursor-stack Prev/Next, server-side filters/sorts, and SQL-side
  aggregates keep every request bounded at fleet scale (verified
  against 2,000 assets / 100,000 jobs — `tests/test-p3-scale.R`).
- **`www/cops-api-client.js`**: shared fetch layer — session header
  (`X-COPS-Session` from `localStorage.cops_session_token`), query
  serialization, `{ok,data,page,meta}` envelope unwrap,
  `AbortController` generation guard (a superseded fetch can never
  overwrite newer page state), and `ETag`/`If-None-Match` → 304
  cache reuse.
- **`www/cops-paged-table.js`**: shared controller — cursor stack,
  footer (row count/Page N/Prev/Next), loading+error chrome,
  per-table renderers (agents/inventory/unracked/jobs), selection
  that survives page navigation and same-cursor revalidation,
  same-cursor polling for visible active job rows, and external
  Shiny filter binding.  Filter events are bound via **jQuery
  delegation on `document`** because selectize drives `selectInput`
  changes through `$input.trigger('change')` — a jQuery-only event
  a native `addEventListener` never sees — and because delegation
  survives `renderUI` element replacement.
- **Real-HTTP routing fix**: `shinyApp()` defaults `uiPattern` to
  `^/$`, so `/api/v1/*` requests previously fell through to
  httpuv's 404 — the in-process API only worked when called
  in-process.  `app.R` now passes
  `uiPattern = "(?:/api.*|/)"`; API paths reach `ui(req)` (which
  already dispatched `/api/` to `cops_http_api`) while the app page,
  static assets, and session/WebSocket handlers are untouched.
- **Server-side filter/sort surface**: assets gains `scope`
  (all/unracked), `state` (SQL port of `cops_agent_status_label`
  precedence incl. Unplaced/RIP overlays), `profile`, `q`,
  `identity`, `update`, `rack`, and a sort whitelist; inventory
  gains `record` (all/incomplete_only/complete_first), `profile`,
  `q`, `agent`, and natural-hostname ordering via a materialized
  `hostname_nat` key column (schema v10); jobs gains `q`, `state`,
  `type`, `parent`, and sort whitelist.  KPI strips read SQL
  aggregates — never page-derived counts.
- **Bounded lookups**: commission picker, batch-apply preview, and
  pending-asset helpers use indexed `IN ()`/LIMIT queries instead
  of scanning the fleet frame; job children resolve through an
  indexed `parent_job_id` query (bounded), and job detail/events
  are gated on `jobs:details`.
- **Layout containment**: `.cops-asset-shell` grid uses
  `minmax(0, 1fr)` with `min-width: 0` on grid/tab children — the
  intentional wide-table scroll stays inside `.cops-paged-wrap`
  (`overflow-x: auto`) and can no longer blow out the page.
  Job-children detail table uses a distinct `cops-job-children-table`
  class (no selector collision with the paginated table).
- **Fixture coverage**: `tests/ui/seed.R` seeds 54 registry assets
  (unracked, conflict, retired, cert-expiring, updating) and 88
  jobs (fleet parent + children); `tests/ui/verify.js` drives all
  four tables through a real browser — navigation, selectize-aware
  filter drivers, pagination, selection persistence, children
  rendering, overflow, and light/dark contrast. 181/181 PASS.

### In-process browser API + cursor pagination + inventory read model (1.1.0.dev25)

- **`/api/v1/*` served in-process by Shiny**: `app.R` exposes
  `ui <- function(req)`; requests under `/api/v1/` return
  `shiny::httpResponse` JSON instead of the app page
  (`R/http_api.R`).  Reads hit SQLite directly — no collector/Rscript
  subprocess on the hot read path — and stay same-origin behind the
  existing tunnel/reverse-proxy (no new listener, port, or auth
  surface).  Non-API paths fall through to the normal app page.
- **Keyset/cursor pagination** (`R/pagination.R`): wire cursors are
  `base64url(JSON values).HMAC-SHA256` — values only, never SQL.
  Tampered/malformed cursors fail closed as `invalid_cursor` (400).
  Ordering is deterministic (unique tiebreaker) and NULL-safe via
  explicit `NULLS LAST` in both directions; nullable sort columns are
  flagged per call so NULL positions survive keyset continuation.
  Numeric cursor values round-trip as JSON numbers (a quoted "5"
  bound against an INTEGER column compares by type and would corrupt
  continuation).  Page size: default 50, hard max 250.
- **Authenticated, capability-gated routes**: `X-COPS-Session` (the
  app's own session token) resolves the actor; every route declares
  its capability before a row is read — 401 unauthenticated,
  403 forbidden, 404 unknown, 405 wrong method.  Initial surface:
  `GET /api/v1/assets[/<id>[/identity-history]]`,
  `/api/v1/identity-history`, `/api/v1/inventory`,
  `/api/v1/jobs[/<id>[/events]]`, `/api/v1/profile-jobs`,
  `/api/v1/dashboard/summary`, `/api/v1/metrics`.
- **Instrumentation**: every response carries `Server-Timing`
  (db/serialize/total) + `X-Request-Id` + `Cache-Control: no-store`;
  ETag/`If-None-Match` → 304 on assets and inventory; slow requests
  (`COPS_API_SLOW_MS`, default 500) log JSONL; per-route
  n/mean/p50/p95/p99 back `GET /api/v1/metrics`.
- **Registry schema v9**: `inventory_rows` — racks.csv's normalized
  SQLite projection (indexed; `source_revision` = file sha256,
  refreshed lazily on read when the file revision moved and eagerly
  on `cops_inventory_write`/`cops_inventory_identity_commit`) — plus
  hot-path indexes on assets/profile_jobs/identity_history.
- **`job_events` table** (jobs store): append-only per-job event
  stream backing live progress — `cops_job_event()` emits
  sanitize-filtered events; `GET /api/v1/jobs/<id>/events?after=<id>`
  is the REST resume contract (Last-Event-ID equivalent).  The jobs
  table gains lease/stage/progress columns for the standardized
  background-job engine; the legacy JSONL journal is imported once
  and renamed (never deleted).
- **Tests**: `tests/test-pagination.R` (sweep coverage, mid-sweep
  insert stability, NULL ordering both directions, NULL-tail
  continuation, tampered/malformed cursors, query plans) and
  `tests/test-http-api.R` (401/403/404/405, envelope, cursor errors,
  ETag→304, event resume, metrics).

### BMC-IP canonical identity + unracked commissioning + desired-state profiles (1.1.0.dev24)

- **Agent-reported BMC identity**: `agent/cops_agent/bmc_detect.py`
  detects the node's own BMC address in-band (`ipmitool -I open lan
  print`, cached hourly in `state_dir/bmc-ip.json`, 60 s retry on
  failure) and reports `bmc_ip`/`bmc_ip_source`/`bmc_ip_detected_at` at
  enrollment and every heartbeat.  Management lands it on
  `agent_bmc_ip` — the inventory `bmc_ip` column is never overwritten.
- **Registry schema v8**: `inventory_state`, `identity_state`,
  `desired_profile`, `agent_bmc_ip`, `bmc_ip_source`,
  `bmc_ip_detected_at`, `canonical_id`, `last_reconciled_at` on assets;
  new append-only `identity_history` table plus `profile_jobs`
  desired-vs-effective dispatch ledger.
- **Canonical reconciliation** (`R/services/identity_reconcile.R`):
  every live agent matches `racks.csv` on the normalized BMC IP
  (`cops_bmc_ip_normalize()` — strict IPv4, expanded lowercase IPv6,
  unspecified/loopback/IPv4-mapped rejected).  Match → `racked` with
  operator placement mirrored into the registry; no match → `unracked`;
  contested identity → `identity_state=conflict`, fail closed.
  Reconcile runs on heartbeat/registration and changed-only fleet
  passes; `Sync live agents` forces a full pass.
- **Controlled identity writes**: `cops_inventory_identity_commit()` is
  the only service permitted to auto-correct `hostname`/`bmc_ip` in
  `racks.csv` — atomic temp→rename, post-write validation may only
  repair (never worsen) the file, every edit journaled to
  `identity_history` + audit (`hostname_corrected`, `bmc_ip_corrected`,
  `identity_reconciled`, `unracked_detected`).  `rack`/`ru`/`height`
  remain operator-owned forever.
- **Unracked Assets workspace**: Config → Inventory tab lists live
  agents with no CSV placement — fully operational (metrics, updates,
  profiles).  `Assign to Rack` opens the shared commission modal
  prefilled with the agent's hostname/BMC IP/profile; the submitted BMC
  IP must match the agent-reported value.  Inventory KPIs now count
  racked/unracked/conflict from registry truth.
- **Desired-state batch profiles**: checkbox selection + shared
  confirmation overlay on both Active Inventory and Unracked Assets
  writes `desired_profile`, journals per-asset `profile_jobs`
  (`PROFILE_QUEUED → DISPATCHING → APPLYING → VERIFYING /
  HEARTBEAT_WAIT → COMPLETED|FAILED`), and dispatches
  `agent.set_profile` per asset — offline nodes fail only themselves,
  identity-conflicted assets are skipped.  Completion is
  heartbeat-evidenced: locked profiles complete on effective match,
  `auto` completes on reported `profile_mode=auto`; verify deadline
  failure lands `PROFILE_VERIFY_FAILED`.  `desired_profile` stays
  visible until the agent confirms.
- **Permissions**: new generic grants `inventory.view`,
  `inventory.commission`, `inventory.identity_reconcile`,
  `agent.profile.manage` with capability-registry entries and legacy
  role bridges — viewing never implies commissioning, commissioning
  never implies profile authority.
- **Agent fix**: `bmc_detect._lan_print()` returned `None` on ipmitool
  failure while the caller unpacked a tuple — a node where the probe
  fails would crash detection; now returns `(None, None)`.

### Management-network policy retirement + per-host venv install (1.1.0.dev22)

- **Application-side CIDR/interface policy retired**: upstream network
  ACLs now own source policy end-to-end.  Removed `COPS_MGMT_INTERFACES`
  / `COPS_MGMT_CIDRS` / `mgmt_interfaces` / `mgmt_cidrs` enforcement
  from the installer embedded selector, `agent/cops_agent/netselect.py`,
  `config.py`, `enroll.py`, `bin/cops-api` (substitutions +
  `_edge_bootstrap_cidr_ok` gate on `bootstrap/begin`), `R/site.R`,
  `R/api_client.R` route filtering, the setup wizard (10 → 9 steps),
  and `agent.yml` persistence.  Any UP non-loopback interface — fabric
  (InfiniBand-class) and storage NICs included — may carry COPS
  traffic; a routed off-subnet edge is valid when a source-bound TCP
  probe succeeds.  This fixes the 95-node `edge_unreachable` fleet
  failure where the working jumbo NIC (`ens2f0np0`-class) was refused
  as "fabric" despite reaching the edge.  `edge_unreachable` now means
  "no path answered", never a policy refusal.  The exporter listener
  `allow`/`allow_file` (`allow_nets`) allowlist is unrelated and
  unchanged.
- **Per-host virtualenv install root**: `install.sh` creates
  `/<hostname>_cops_agent/` (`python3 -m venv`, Python ≥ 3.6 with
  ensurepip → seed fallback) and installs `cops-agent` + `cops-updater`
  into it — never shared site-packages.  Each node owns its package
  tree, eliminating the shared-NFS `/usr/local` fleet-corruption class
  (lib64→lib alias dist-info self-quarantine, cross-node pip damage)
  and confining interrupted-pip damage to the node's own venv.
  Console scripts and both systemd units resolve
  `/<hostname>_cops_agent/bin/` (`units._bin_dir()`,
  `pkg_integrity._script_dirs()`, `stager`, `jobs`, `server` all
  resolve `dirname(sys.executable)` first, legacy paths only as
  migration fallback).  `COPS_AGENT_VENV` overrides the root for
  tests; `/etc/cops-agent` and `/var/lib/cops-{agent,updater}` are
  unchanged.
- **Legacy shared-site sweep**: post-install, every `cops_agent*` /
  `cops_updater*` tree under shared site roots — including
  interrupted-pip `~`/`~~` orphans and stale `/usr/local/bin` scripts —
  moves to `/var/lib/cops-updater/quarantine/legacy-<ts>/` (never
  deleted outright).
- **Integrity preflight now judges the venv**: console-script presence
  is checked against the venv bin dir (passed explicitly), not the
  host's sysconfig scripts path.
- **Tests**: netselect 21 + installer-selector 11 assert the
  no-policy contract (reachable fabric NICs accepted, off-subnet
  valid); `test_mgmt_routes.R` 16 keeps every self-reported route
  eligible; `test_edge_substitution.py` proves the retired
  placeholders are gone; `test_install_modes.R` 28 realigned to the
  fingerprint-verified CA contract; fresh-node E2E 59/59 against a
  fabricated venv.

### False-GPU fix + clean profile reconciliation + immutable rollout (1.1.0.dev21)

- **Matrox/ASPEED are not compute GPUs**: `profile_detect.py` removes
  `0x102b` (Matrox) from compute-vendor classification and explicitly
  excludes ASPEED (`0x1a03`) — server-console/BMC VGA is recorded under
  `display_devices` (`compute_gpu: false`) and can never produce a
  `gpu` profile.  Compute GPU now requires NVIDIA (`0x10de`) or AMD
  (`0x1002`) accelerator evidence; the lspci fallback requires those
  vendors too — a generic "3D controller" no longer qualifies
  (compt401-class false `gpu` fixed).
- **Detector schema v2**: `DETECTOR_SCHEMA_VERSION = 2` with
  `SCHEMA_CHANGE_REASON = detector_v2_false_bmc_graphics_fix`.  Stored
  profile state from an older schema is invalidated (detected/
  effective/candidate/hysteresis dropped, identity and operator fields
  preserved) and re-derived from hardware — stale false-GPU state
  cannot survive the rollout.
- **Identity ≠ profile**: re-enrollment logs `existing identity found -
  reusing agent_id` + `profile will be re-detected`; the detected
  profile is never reused as configuration and never sent as an
  enrollment "role".  Enrollment/heartbeat payloads carry
  `detected_profile`/`effective_profile`/`profile_mode`/
  `profile_source`/`operational_role`/`detector_schema` separately.
- **Installer can no longer lock detection**: `install.sh` keeps
  `ROLE=auto` for automatic installs — detection is evidence, not
  configuration.  `cops-agent setup auto` writes `profile_mode: auto`
  and no `profile:` line; `setup auto --lock` is rejected (exit 2);
  explicit `setup <role> --lock` is the only lock path.  A management-
  resolved profile is registry metadata and never rewrites local
  config.  `cops-agent profile-reconcile` re-runs detection +
  reconciliation on demand.
- **Same-version rollout split**: `installed == desired` + integrity
  `healthy` → `ALREADY_CURRENT` — pip is never invoked; detection and
  profile reconciliation still run.  Same-version `corrupt`/`degraded`
  (e.g. missing `/usr/local/bin/cops-agent`) → `REPAIRING` with the
  staged exact wheel via `--ignore-installed` — never a normal pip
  uninstall (compt298/300/302 class).
- **Console entry-point integrity**: `pkg_integrity` and the installer
  preflight verify every `entry_points.txt` `[console_scripts]` binary
  exists (sysconfig scripts dir + `/usr/local/bin` + `/usr/bin` +
  prefix-derived bins); a missing script is `corrupt` even when every
  package file is present.  Fixture/site-root checks stay confined —
  host `/usr/local/bin` can never pass a fixture.
- **Immutable releases**: `bin/cops-repo-publish` builds into a scratch
  dir with deterministic ZIP timestamps, compares bytes against the
  published artifact — identical bytes re-index idempotently, different
  bytes under an existing version fail `release_version_collision` and
  the published wheel is never overwritten.  Agent/updater bumped to
  `1.1.0.dev21` (dev18, the withdrawn dev19, and dev20 are sealed).
- **Site-root alias dedup — live dist-info can no longer quarantine
  itself**: on the fleet `/usr/local` is a shared NFS mount and
  `/usr/local/lib64` is a symlink to `lib` — `pkg_integrity` saw the
  SAME dist-info via both root spellings, classified the live one as
  an extra, and `DISTINFO_RECONCILING` retired it (self-corruption,
  proven live on compt340: the active dev20 dev18 dist-infos both
  landed in quarantine).  `site_dirs()`, `_find_dist_infos()`,
  `_find_orphans()`, package-dir resolution, and explicit
  `site_roots` now deduplicate by realpath+inode, so aliases can
  never mark the active distribution extra.  `1.1.0.dev21` carries
  the fix; the dev20 stager itself could corrupt a healthy install
  and was replaced before fleet use.
- **Update-job completion — fractional `dispatched_at` parse fix**:
  `cops_registry_now()` stamps `%OS3` (`…04.461Z`) but both
  `update_jobs` readers parsed `%S` — `dispatched_at` came back NA,
  `beat_after_dispatch` was never TRUE, and `age` was `Inf` (no
  timeout either): every job whose node-side record reported
  success + matching version wedged in `HEARTBEAT_WAITING` forever
  (only failures escaped to terminal states).  Both readers now use
  `%OS`.  Verified live: the compt340 dev21 same-version job now
  completes `heartbeat verified version=1.1.0.dev21`.
- **Same-version dispatch is node-authoritative**: the management-side
  `already_current` short-circuit was removed — heartbeat
  `installed_version` is package-metadata truth that survives on-disk
  corruption (a missing console script still reports the version), so
  only the node-side stager can tell ALREADY_CURRENT (healthy, no
  pip) from REPAIRING (corrupt).  A metadata skip would have made the
  repair path unreachable for exactly the class it was built for.
- **Stranded-fleet fix — dead `pip-repo.conf` key**: the recorded index
  URL embeds the install-time repo key in userinfo, and bootstrap keys
  expire ~30 min after install — every bootstrap-installed node ended
  up with a dead `index_url` that both old stagers preferred
  unconditionally (`pip failed` on every remote update, proven live on
  compt340).  `stager._pip_index` now keeps the recorded endpoint but a
  fresh per-dispatch `repo_key` always re-keys the userinfo
  (`_rekey_index`); `enroll._write_pip_repo` never downgrades an
  existing keyed URL to keyless/stale.  Nodes still on pre-dev20
  updaters run the old stager — they need ONE node-side
  `install.sh`/bootstrap re-run to receive the new stager, after which
  remote rollout is immune to conf-key state.
- **Updater self-update dispatch**: `cops_svc_updater_update()` +
  `bin/cops-collect agent-updater-update[ -status]` reach
  `POST /api/update-updater` — the endpoint existed on every node but
  nothing management-side ever called it.  Updater jobs poll the
  node-side record + `/api/version` (never `update_jobs`, whose
  completion contract is agent-version-bound).  Preflight's
  mTLS-gate probe now classifies the unwrapped 404 string correctly
  (`unknown request_id` = gate pass, not transport failure).
- **Registry/UI**: `detector_schema` persisted on assets; Agent
  Management shows PROFILE MODE / DETECTED / EFFECTIVE / DETECTOR
  VERSION / PROFILE SOURCE; update-job stages cover
  `ALREADY_CURRENT`, `PACKAGE_REPAIR`, `PROFILE_STATE_RESET`,
  `PROFILE_DETECTING`, `PROFILE_RECONCILING`, `HEARTBEAT_WAITING` with
  missing-script detail in repair diagnostics.

### Agent resiliency pass — self-healing rollout, authoritative profile detection, any-interface edge failover

- **Package self-repair (comp303 class)**: `cops_updater/pkg_integrity.py`
  inspects an installed distribution via dist-info `RECORD` — missing
  files, malformed/absent metadata, orphan `~`-prefixed pip remnants,
  import failure — and classifies `healthy`/`degraded`/`corrupt`/
  `absent`.  Corrupt/degraded installs update through a REPAIRING path:
  backup → quarantine COPS-owned remnants into
  `/var/lib/cops-updater/quarantine/<request_id>/` (never deleted, never
  foreign packages) → `pip install --ignore-installed --no-deps
  --no-index <staged wheel>` → import + file-manifest verification →
  dist-info reconciliation.  Rollback restores a backup only when the
  backup itself verifies healthy — corruption is never restored and
  called success.  `install.sh` runs the same generic RECORD preflight
  (no special-cased filenames).
- **Wheel validation at publication**: `bin/cops-repo-publish` inspects
  every built wheel (valid RECORD, all listed files present with
  matching sha256, critical modules shipped, isolated-extraction import
  check) and writes `pypi/files/release-manifest.json` (wheel name,
  version, sha256, size, file count).  An incomplete wheel fails
  publication — it can never become a rollout candidate.
- **Staged rollout state machine**: `cops_updater/stager.py` replaces
  the shell monolith — STAGING → PACKAGE_VALIDATING →
  EXISTING_INSTALL_CHECK → INSTALLING|REPAIRING → IMPORT_VERIFYING →
  DISTINFO_RECONCILING → RESTARTING → SERVICE_VERIFYING →
  PROFILE_RECONCILING → HEARTBEAT → COMPLETED, every transition
  persisted to `$JOBS/<request_id>.json`.  Same `request_id` returns the
  existing job (idempotent); one open update per node (`update_busy`);
  stale running records reconcile after a lease; auto-mode profile
  mismatch fails `profile_reconciliation_failed`.
- **Authoritative profile detection**: `profile_mode` (default `auto`)
  makes hardware detection control the effective profile —
  `AgentConfig.refresh_profile()` re-detects every heartbeat and
  reconciles with hysteresis (high-confidence evidence immediately,
  else `PROFILE_HYSTERESIS_COUNT` consecutive matches).  Mutable state
  in `/var/lib/cops-agent/profile-state.json`; `profile_mode: locked`
  pins an operator profile and a bare legacy `profile:` migrates to
  `previous_configured_profile`.  Live changes reconfigure collectors
  via `scheduler.reconfigure()` — no agent restart.  Heartbeat reports
  `detected`/`effective`/`configured`/`profile_mode`/`profile_source`/
  `operational_role` and the registry auto-syncs them.
- **Storage = >70% bays occupied**: `disk_bay_facts()` discovers
  total/occupied bays from sysfs enclosure, storcli, ssacli, or arcconf
  (read-only, only when already installed).  `storage` requires
  `total_bays > 0` and `occupied/total > COPS_STORAGE_BAY_OCCUPANCY_PCT`
  (default 70 — strictly greater; exactly 70% is not storage; unknown
  totals never classify).  Raw TB capacity stays evidence-only;
  `COPS_STORAGE_PROFILE_MIN_TB` is retired as a classifier.
- **Any-interface edge failover**: `netselect.probe_edge_path()` treats
  every up non-loopback interface/address as a candidate — fabric and
  storage NICs included — and a routed (off-subnet) edge is valid when
  a source-bound TCP connect succeeds.  Ranking: pinned path →
  application-probe-verified → lowest latency → deterministic
  tie-break.  `COPS_MGMT_DENY_INTERFACES` is the opt-in denylist;
  `COPS_MGMT_INTERFACES`/`COPS_MGMT_CIDRS` still gate when configured.
  Heartbeat invalidates a failed pinned path, re-probes (`avoid_ips`),
  and retries a proven alternate — no restart, no `/etc/hosts` or route
  mutation.
- **Transport**: COPS does not own Agent/Edge certificates — generated
  curl uses `-k`, pip uses `PIP_TRUSTED_HOST`; application-level
  authentication and the bootstrap CA fingerprint check are unchanged.
- **Tests**: `tests/test_agent_resiliency.py` (26) — comp303-class
  corruption detection + repair, quarantine, interrupted-pip resume,
  wheel-incomplete publication failure, idempotency, update_busy,
  persistence, py3.6 surface; `test_agent_profile.py` (+bay-occupancy
  matrix, auto/locked reconciliation); `test_netselect.py`
  (+denylist/avoid_ips/app-probe/alternates); `test-fresh-node-e2e.sh`
  masks host site-packages so the sandbox is genuinely fresh.

### Global browser confirmation overlay — one shared destructive-action modal

- **Shared overlay component**: `cops_browser_confirm()`
  (`R/browser_confirm.R` + `www/confirm-modal.js` + `www/styles.css`)
  renders a custom browser overlay that *stacks over* the node drawer —
  Shiny `showModal` owns a single modal container and would replace the
  drawer, so confirmations are driven by `sendCustomMessage` instead.
  Supports title/body/confirm/cancel labels, `info|warning|danger`
  severity, and optional detail rows + captured inputs.  The drawer DOM
  never reflows; inline confirmation cards are gone.
- **Server-side staging + single-use dispatch**: every staged action
  carries a 32-byte nonce (`cops_confirm_new_nonce`); CONFIRM echoes the
  nonce and the dispatch observer consumes staged state *before*
  executing — forged/replayed confirm inputs are no-ops.  Power actions
  additionally re-validate the drain interlock, evidence id, actor, and
  request age at confirm time (`cops_power_confirmation_validate`).
- **Double-submit protection**: CONFIRM disables both buttons and shows
  a spinner client-side; the server drives dismissal
  (`cops_confirm_dismiss`) or re-enable + toast on validation failure
  (`cops_confirm_reenable`).  `www/action-busy.js` independently
  auto-restores `data-cops-busy` action buttons after a timeout.
- **Migrated surfaces**: OOB power on/off/reset/cycle, SEL clear, Slurm
  drain/resume, Clear-All-SEL, asset retire (reason+ack captured in the
  overlay), Time Machine restore, rack removal, inventory delete,
  cluster removal, BMC credential-profile removal, notification-rule
  and custom-rule deletion, auth user remove/ban/revoke, invite revoke,
  extra-permission clear, inventory wipe, and PDU bay reset.  Results
  arrive as notifications/Jobs, never a second dialog.

### Served installer integrity — published artifact can never go stale

- **One authoritative source**: `packaging/agent-repo/install.sh` is
  rendered by `bin/cops-repo-publish` into
  `agent-repo/files/install.sh` with an embedded build stamp
  (`COPS_INSTALLER_GIT_SHA` / `COPS_INSTALLER_SHA256`, logged at install
  start as `[cops-install] installer build …`).  Publication is
  temp-write → validate → atomic rename.
- **Fail-closed serving**: cops-api `_installer_sync_status()` compares
  the published artifact's embedded hash against the repository source
  at startup (self-heal re-publish once) and at *every* `GET
  /cops-agent.sh`/`/install.sh` — a stale or unstamped artifact returns
  `503 installer_out_of_sync` instead of bootstrap code that predates
  the running revision.  `release-publish` already invokes the
  publisher in the normal deployment flow.
- **curl construction hardened**: every installer `curl` uses Bash
  arrays (`CURL_NET[@]`, `RESOLVE_ARGS[@]`, `CA_ARGS[@]`,
  `PIN_ARGS[@]`, `ENR_ARGS[@]`) — no unquoted expansions that could
  split a multi-word selector into phantom hostnames (`Could not
  resolve host: hes/it` class).  `mgmt_ip`/`mgmt_interfaces`/
  `mgmt_cidrs` selectors are normalized to canonical comma-joined
  strings before substitution, and per-host probe values are sanitized.
- **One-command contract**: `curl | sudo bash` enters
  `MODE=one_command` only — bootstrap begin, CA trust, network
  selection, package install, enrollment and service start each fail
  closed with typed errors (`bootstrap_begin_failed`,
  `bootstrap_network_denied`, `bootstrap_invalid_response`,
  `NO_MGMT_NETWORK`, `PREFLIGHT`, `PACKAGE_INSTALL`, `ENROLLMENT`,
  `SERVICE_START`, `VERIFY_MISMATCH`); the legacy "mint one in Agent
  Management" fallthrough can never appear from a no-argument install.
  The e2e harness now serves the *published* artifact and executes it
  under Bash (the script is Bash — `sh` was never valid).

### Profile autodetect fix — bare metal no longer reports vm-guest

- **Root cause**: Xen-aware kernels create `/sys/hypervisor` as an
  *empty* kset directory on bare metal (verified on physical PowerEdge
  R440s).  `virt_facts` treated the directory's existence as a
  hypervisor fact, so every physical node detected `vm-guest` and lost
  the `slurm_local`/`ipmi`/`hardware`/`policy`/`gpu` collector surface.
  The flag now requires populated attribute files (`type`, `uuid`,
  `version`) — a running hypervisor's signature, absent on bare metal.
- **vm-guest collectors aligned to spec**: the profile is documented as
  "compute minus in-band IPMI assumptions + guest facts" but also
  dropped `gpu`, `policy`, `slurm_local`, and `hardware` — a
  virtualized Slurm worker lost its node-identity surface.  It now
  keeps everything `compute` has except `ipmi` (which reports
  `device_missing` honestly on guests anyway), plus `virt_guest`.
- **Same-version stale builds self-heal**: dev wheels are republished
  under the same `X.Y.Z.devN` version, so `pip install --upgrade`
  reported "already satisfied" and kept code that predates
  `profile-detect`/edge pinning (classc024 enrolled `auto`/`generic`
  with `profile detected: unknown`).  The installer and the updater's
  staged-update script now pass `--force-reinstall` — the wheels are
  tiny and dependency-free, so the node always lands the published
  build.

### Edge burst starvation — fd limit + native progress + dispatch bound

- **Root cause**: the running edge carried a **1024-fd soft limit** —
  the unit file's `LimitNOFILE=262144` sat in `[Install]` (silently
  ignored; it belongs in `[Service]`).  A fleet install burst of ~366
  nodes needed thousands of concurrent fds (one socket per connection +
  subprocess pipes per dispatch), so `accept()` failed EMFILE and
  clients saw `edge unreachable`.  The amplifier: every `begin`/`claim`/
  `enroll`/`progress` POST spawned a **~1.5s Rscript subprocess** —
  ~4400 spawns of pure CPU serialized behind client timeouts.
- **`_raise_nofile()` at startup**: cops-api lifts its own
  `RLIMIT_NOFILE` soft limit to the hard limit — no privilege needed,
  robust regardless of unit-file section placement.
- **Native bootstrap-progress path**: `agent-bootstrap-progress` posts
  (~10 per node — the dominant spawn volume) are journaled straight into
  `jobs.sqlite`, replicating `cops_agent_install_job_stage()` exactly
  (stage vocabulary, progress map, log format, credential redaction,
  token scope/expiry checks) with a collector fallback on error.
- **Bounded dispatch**: a `threading.BoundedSemaphore`
  (`COPS_API_DISPATCH_CONCURRENCY`, default 2×cores) caps concurrent
  Rscript spawns — a burst queues in cheap client sockets instead of
  fork-storming processes.
- **Installer surfaces pip output**: `pip install` output is captured
  and echoed through installer stdout (same fix as `cops-agent setup`)
  — TLS/connectivity failures no longer hide behind "repo access
  denied".

### Locale-safe agent CLI — ASCII fleet shells can no longer kill setup

- **Root cause**: fleet shells (`xdsh`, `pdsh`, cron) run `LC_ALL=C`,
  which leaves `sys.stdout` as ASCII strict on Python 3.6.  The
  enrollment-reuse path printed an em-dash
  (`existing enrollment found — reusing identity`) → `UnicodeEncodeError`
  → exit 1.  The reuse check itself had already passed — every
  already-enrolled node crashed *after* passing it, and `xdsh ...
  2>/dev/null` hid the traceback behind the installer's generic
  `enrollment/setup refused or failed`.  Reproduced live on comp325.
- **Fix**: all `print`/`stderr` messages in `enroll.py` are ASCII-only;
  `cli._harden_stdio()` (called first in both `cops-agent` and
  `cops-updater` `main()`) re-wraps non-UTF-8 stdio buffers as UTF-8
  `errors=replace`, so no future message can ever crash the CLI under a
  POSIX/C locale.
- **Installer surfaces setup output**: `cops-agent setup` stdout+stderr
  is now captured and echoed through the installer's own stdout — the
  real traceback/refusal reason reaches fleet logs even when stderr is
  discarded, instead of a bare `enrollment/setup refused or failed`.
- Ships in `cops-agent`/`cops-updater` `1.1.0.dev18`.

### Measured multi-fabric edge path selection — begin/claim fabric pinning

- **Root cause fixed**: the management name (`hpcmgmt1t`) can resolve to
  several addresses across fabrics (stale DNS/`/etc/hosts` records kept
  the retired `192.168.207.215` answer alive alongside the jumbo
  `192.168.223.215` one).  The installer picked its interface by
  single-address subnet containment and `bootstrap/begin` /
  `bootstrap/claim` re-resolved the name independently — a session
  could open on one fabric and the HTTPS claim could land on a fabric
  the node cannot reach (`bootstrap claim FAILED — edge unreachable`,
  or `bootstrap_begin_failed` when the fetch fabric was unreachable).
- **Measured selection replaces subnet containment**: the embedded
  selector and `agent/cops_agent/netselect.py` `probe_edge_path()` now
  TCP-probe *every* resolved edge address through *every* eligible
  local source address (parallel `connect()` with latency measured).
  Ranking is deterministic: jumbo-frame interfaces (MTU ≥ 9000) first,
  then the pinned address (hysteresis), then lowest latency.  Policy is
  unchanged — `COPS_MGMT_INTERFACES`, `COPS_MGMT_CIDRS` (edge *and*
  source must be inside), fabric-interface refusal, and fail-closed
  `invalid_management_cidr` all still gate candidacy before probing.
- **Proven-path pinning**: the winning edge IP rides every installer
  call via `curl --resolve` (fetch → begin → claim → wheels →
  enrollment); the pip index URL is rewritten to the IP literal (edge
  cert IP SANs make verification hold); `edge_ip:` is persisted to
  `agent.yml` and journaled in `NETWORK_SELECTED` (iface, source, edge
  IP, MTU, latency).  `begin`/`claim` retry transport failures (3
  attempts, pinned — a retry can never migrate fabrics) and HTTP 403 is
  reported as `bootstrap_network_denied`, distinct from transport
  `edge_unreachable`.
- **Burst-hardened edge listener + retries**: `bin/cops-api`'s
  `EdgeServer` performed the TLS sniff/wrap synchronously in its accept
  loop and kept socketserver's default listen backlog (5) — a fleet-wide
  `xdsh` install burst overflowed the queue, kernels RST'd overflowed
  SYNs, and nodes saw `bootstrap_begin_failed (HTTP 000)` even though
  their raw probe had connected.  The sniff now runs inside the worker
  thread (`finish_request`) so `accept()` stays O(1), the listen backlog
  is sized for the herd (`request_queue_size = 1024`), and stalled
  senders hold a worker, never the loop.  Installer `begin`/`claim`
  retries now back off with jitter (decorrelates the herd), capture the
  curl error string into the failure line, and all edge curls bypass any
  configured proxy (`--noproxy '*'`).
- **Runtime pinning + self-heal**: `agent/cops_agent/edgeconn.py`
  provides `--resolve`-equivalent requests (TCP to the literal,
  SNI/hostname verification on the name) for heartbeats
  (`heartbeat.py`), the management-CA fetch (`mgmt_ca.py`) and
  enrollment (`enroll.py`, `COPS_AGENT_EDGE_IP`).  Each heartbeat
  re-probes the full candidate set and persists a new `edge_ip` when
  the proven path changes — a stale pin heals itself on the next beat.
  The staged updater pins the pip index and mgmt-CA refresh to the same
  proven address (`cops_updater/jobs.py`).

### Console — real server-side VNC replaces the KVM abstraction

- **VNC CONSOLE replaces KVM CONSOLE**: `vnc` is the canonical console
  type.  A native `vncviewer` on the management host connects to the
  asset's real BMC VNC endpoint on a dedicated Xvfb display, exported
  through x11vnc + websockify into the same noVNC popup — noVNC is
  presentation only.  `bmc_web` (Chromium) and `vnc` use separate
  launchers; `kvm` is a deprecated alias that resolves to `vnc` and fails
  `vnc_not_configured` when no VNC profile is configured — never
  `bmc_web`.  Availability requires an explicit
  `vnc{enabled,port,password}` block on the bound credential profile
  (never vendor-inferred) plus host binaries; missing pieces surface
  explicit reasons (`vnc_not_configured`, `vnc_disabled`,
  `vnc_port_missing`, `vnc_password_missing`, `vnc_client_missing`,
  `provider_missing`, `endpoint_missing`, `credential_missing`,
  `permission_denied`).
- **VNC secret stays server-side**: the profile's `vnc.password` lives
  only in the root-owned 0600 BMC credential store
  (`COPS_BMC_CREDS_FILE`), resolves into a per-session
  `.<sid>.vncpw` file (mode 0600, unlinked at teardown), and feeds
  `vncviewer -passwd` — never argv, URLs, DOM/JS, Shiny inputs,
  WebSocket paths, Jobs, logs, audit, or browser storage.  The file
  holds the standard VNC obfuscated form (DES-ECB of the NUL-padded
  8-byte password under the fixed `e84ad660c4721ae0` key — byte-identical
  to `vncpasswd`/`x11vnc -storepasswd` output) written by
  `cops_vnc_write_password_file()` through `openssl enc` on stdin;
  TigerVNC rejects plaintext password files.  List/API responses expose
  `password_configured`/`vnc.password_configured` booleans only.
- **Credential profiles carry a `vnc` block**: `bmc.creds.upsert`
  accepts `vnc_enabled`/`vnc_port`/`vnc_password` (blank preserves the
  stored secret); the Config → Infrastructure → BMC Credentials table
  gains a VNC column and the edit form gains VNC enabled/port/password
  (write-only); the Setup Wizard inherits both through the shared
  component.  `bmc.creds.test_vnc` performs a read-only TCP/RFB probe.
- **Shift+Insert / PASTE TEXT operator paste**: clipboard text is typed
  into the session's own Xvfb VNC viewer via `xdotool` keystroke
  injection (`console.paste` API / `console_vnc_paste` Shiny input) —
  independent of the remote VNC clipboard protocol.  Owner-validated
  (`console_session_forbidden`), size-capped
  (`console_paste_max_bytes`, `paste_too_large`), single-flight
  (`paste_busy`), aborts on session close (`console_session_closed`),
  CRLF/CR normalize to `Return` and `\t` to `Tab`.  Payload is
  ephemeral — byte-count audit only, never logged/stored/echoed.
  Missing `xdotool` reports `paste_tool_missing` honestly.
- **Permissions**: `bmc.vnc.open` / `bmc:vnc:open` is canonical
  (`config/permissions.yml`, `COPS_PERMISSIONS`, capability registry
  `oob_vnc_console`); `bmc.kvm.open`/`oob.kvm.open`/`oob:kvm:open`
  remain deprecated grant aliases.
- **Console teardown scoping fix**: `cops_console_kill_processes()`
  no longer `pkill`s `chromium-browser` host-wide — BMC-web Chromium
  carries a per-session `--user-data-dir=…/.chromium-<sid>` marker and
  only that session's processes are terminated (this also fixes profile
  singleton collisions between concurrent BMC web sessions).
- **Dependencies**: first-install/preflight checks now include
  `vncviewer` and `xdotool` alongside Xvfb/x11vnc/websockify/Chromium;
  absent pieces degrade to explicit reason codes, never silent.

### Productionization — authoritative inventory, no mock runtime, OOB UI completeness

- **`config/racks.csv` is the authoritative physical inventory**:
  version-controlled manual desired state.  All runtime write-back is
  removed (`cops_inventory_agent_sync` now reconciles registry
  facts/provenance only; `cops_update_inventory_facts` deleted).
  Explicit operator actions (commission, edit, retire, migration) remain
  the only writers.  Unmatched agents stay UNPLACED.
- **Inventory validator**: `bin/cops-validate-inventory` — blank
  rack+RU rows are "unplaced" warnings (matching the rack view's
  unracked list); malformed rows, bad coordinates and rack overlaps
  error.  The committed inventory was repaired for four truncated rows;
  two physical rack overlaps remain flagged for operator resolution.
- **No production mock/test seams**: `COPS_SNMP_MOCK_DIR` removed from
  `R/services/snmp_service.R` — tests inject `exec_fn`/`mock_dir`
  explicitly (`tests/fixtures/snmp_mock.R`).  `COPS_TEST_MODE` /
  `COPS_TEST_EMAIL` production branches removed; harnesses seed explicit
  state instead.
- **Startup contamination guard**: `R/startup_guard.R` +
  `bin/cops-api`/`bin/cops-collect`/`bin/cops-refresh`/`app.R` refuse to
  boot when test env vars are set or resolved state paths point into
  tempdir/tests/ — `COPS_DEV_INSTANCE=1` is the explicit dev escape.
- **OOB capability split**: `cops_oob_capabilities()` reports
  `caps_detail` — iDRAC/KVM need verified endpoint + Dell + permission
  (no LANplus credential); LANplus power/SEL/SOL additionally need the
  bound credential.  Fixed two causes of hidden iDRAC/KVM: caps were
  gated behind `has_cred`, and `cops_oob_endpoint()` rejected merged
  node *records* (name-only validator) so the endpoint never resolved
  from the drawer.
- **Maintenance UI**: permanent "Out-of-Band Management" section on
  server-class assets — provider, BMC address, vendor, credential
  profile/state, reachability and per-capability rows with disabled
  controls + reasons (never silently hidden).  Power section separates
  IN-BAND (Target Agent) from OOB (LANplus).  SEL tab shows the OOB SEL
  state with a jump into Maintenance.
- **UI completeness contract**: `R/capability_registry.R` declares every
  user-facing capability (permission, ui_surface, control, browser
  coverage); `tests/test-capability-registry.R` fails on orphans.
- Browser verification: `bin/cops-ui-verify` 102/102 — Dell OOB with and
  without credential, PDU drawer + first-poll state, SYNC→LIVE.

### Simplified agent bootstrap — tokenless HTTP install + node-initiated enrollment

- **Primary install command** is now the static, credential-free line
  `curl -fsSL http://<mgmt>:3836/cops-agent.sh | sudo bash` (or the
  management IP when DNS is absent).  No `bst-*`/`repo-*`/`enr-*` token,
  CA fingerprint, or SPKI pin appears in the URL — nothing leaks into
  shell history, URL logs, proxy logs, or browser history.  The Agent
  Management card renders the two lines with Copy buttons; the Generate
  step, role picker, and connection-mode selector are gone (auto profile
  detection is unconditional).
- **Plaintext bootstrap lane**: the edge sniffs each connection — TLS
  ClientHello → full HTTPS routing; plaintext → a method/path allowlist
  (`GET /cops-agent.sh`, `/install.sh`, the public CA fetches, and
  `POST /api/v1/bootstrap/begin`).  Everything else fails closed 404.
  `COPS_MGMT_CIDRS` gates source prefixes, `begin` is per-source
  rate-limited, and `COPS_AGENT_EDGE_ALLOW_HTTP=0` disables the lane.
  The initial fetch rides the approved private management network by
  design; it is not cryptographically authenticated.
- **Node-initiated enrollment**: `install.sh` POSTs
  `/api/v1/bootstrap/begin` (hostname + candidate networks), the edge
  binds/creates the `agent.install` job and mints the short-lived
  job-scoped bootstrap token into the response body; the script
  establishes CA trust, switches to HTTPS, and claims the token over the
  verified channel — plaintext claim/enroll is refused.  The agent
  private key is generated on the node and never transmitted; the CSR
  exchange returns the signed certificate + CA chain.  After enrollment:
  HTTPS/mTLS only, no HTTP telemetry/action/updater fallback, no
  SSH/pdsh path, no `/etc/hosts` writes (`--resolve` hints instead).
- **Deprecated compatibility**: `GET /cops-agent.sh/<bst-hex>` still
  serves already-issued URLs; `repo-*`/`enr-*` minting survives under
  the collapsed Advanced section only.
- **Update Jobs vocabulary**: updates emit `HEARTBEAT_WAITING` while
  awaiting post-restart evidence and `COMPLETED` on verified success
  (`SUCCESS` remains accepted as a legacy terminal equivalent);
  classified failure codes include `PIP_FAILED`, `PACKAGE_NOT_FOUND`,
  `VERSION_MISMATCH`, `HEARTBEAT_TIMEOUT`, `UPDATER_UNREACHABLE`.
  Rollout stays updater-API-only: exact `pip install --upgrade
  "cops-agent==<desired>"`, no `-y`, staged restart, running-version +
  fresh-heartbeat verification, never a re-run of bootstrap/enrollment.
- **Supersedes** the pinned-HTTPS generated-command model below: the
  `--cacert`/`--pinnedpubkey`/`bst-*` command shape was replaced before
  release by the tokenless HTTP bootstrap; the embedded-CA substitution
  (`__COPS_CA_B64__`) remains in the served script as the trust anchor
  for the begin→HTTPS transition.

### Agent bootstrap TLS — CA carried in command + embedded in script

- **Root cause**: the edge SSL context loads the agent CA via
  `load_verify_locations()` for optional client-cert verification;
  OpenSSL auto-completes the served chain from that store, so the edge
  presents leaf **+ self-signed CA**.  libcurl only lets
  `--pinnedpubkey` override depth-0 verification errors, so on
  RHEL-vintage curl the depth-1 `self-signed certificate in certificate
  chain` error aborts before the pin is checked — every generated
  install command failed with curl error 60.
- **Generated command** (`cops_agent_install_command()`): all three
  modes now carry `--cacert <(echo '<agent-ca-b64>' | base64 -d)`
  alongside `--pinnedpubkey`.  The CA is public bootstrap material
  (already served unauthenticated at `/api/v1/agents/ca`); the pin still
  authenticates the leaf key, so a substituted CA cannot forge trust.
  No `-k`/`--insecure`; hostname/SAN checks unchanged.
- **install.sh**: the edge now embeds the agent CA (`__COPS_CA_B64__`)
  into the served script.  The embedded PEM is fingerprint-verified
  against `__COPS_CA_FP__` before trust, replacing the old pin-only
  https CA fetch that hit the same depth-1 chain failure.  Operator
  `--ca`/`COPS_CA_PEM` and an installed `/etc/cops-agent/ca.crt` still
  win; the `--ca-fp` fetch remains as fallback with a plaintext-lane
  retry for when the public GETs are open.
- **e2e**: the sandbox edge now serves the production-faithful leaf+CA
  chain (`CERT_OPTIONAL` + `load_verify_locations`), renders the script
  placeholders like the real edge, and runs the exact generated-command
  shape (pin + embedded `--cacert`) end-to-end — the previously-red
  `--ca-fp` scenarios pass via the embedded anchor.

### PDU routing fix — physical class decides the drawer/provider

- **Root cause**: `node_click` resolved `data$nodes` first and only tried
  the SNMP asset lookup when no node matched — so a PDU with a stale
  merged-node row (e.g. `hpcc-pdu-KH06`) opened the generic server
  drawer showing `SOURCE: AGENT`, `AGENT UPD FAIL`, CPU/memory/kernel.
- **Physical-class dispatch**: `cops_infra_resolve_asset()`
  (`R/services/snmp_service.R`) classifies a name as infrastructure from
  `snmp_assets.csv`, `racks.csv` profiles (`COPS_INFRA_CLASS_MAP` in
  `R/rack_config.R`), `rack_pdus.csv` bay bindings, and the identity
  registry — exact relationships only, never hostname guessing.  Both
  the `node_click` and `rack_pdu_slot_click` observers resolve
  infrastructure before node resolution, so physical class always wins
  over merged-node presence.
- **Classification vs configuration**: a physical PDU with no SNMP asset
  row still opens the PDU drawer with `SNMP_ASSET_NOT_CONFIGURED`; a
  configured-but-unpolled asset shows `awaiting_first_poll` plus
  `REFRESH PDU`.  Per-class labels (`REFRESH SWITCH`/`UPS`/…) follow the
  resolved device class.
- **Refresh action**: `REFRESH PDU` runs
  `cops-snmp-poll --asset <id> --cadence all --write` as a background
  job via `cops_infra_poll_async_start()` (API allowlist `snmp-poll` or
  direct detached spawn) — never a blocking call inside the Shiny
  observer; Jobs journal + busy state track the lifecycle.
- **Scheduled polling**: `bin/cops-refresh` now runs a detached
  `cops-snmp-poll --schedule --write` pass under `/run/cops-snmp-poll.lock`
  on every cycle; the poller decides due cadences from
  `snmp_poll_fast_sec`/`_normal_sec`/`_slow_sec` against persisted
  `.last-{fast,normal,slow}` stamps, so restarts never cause a poll
  storm and the node/Slurm cycle never blocks on a slow device.
- **Common pipeline**: the merge publishes infrastructure assets in a
  dedicated `infrastructure` snapshot section — never inside `nodes` —
  preserving `source_type=snmp`/`collector=cops-snmp`;
  `cops_notify_diff_infra()` turns quality transitions
  (unavailable/recovery) into normalized SNMP-category notifications.
- **Regression coverage**: `tests/test_infra_drawer.R` (17 assertions —
  resolver precedence, all three drawer states, server-field absence,
  refresh command shape); `tests/ui/seed.R` gains the exact production
  fixture (`hpcc-pdu-KH06` racks row + stale `data$nodes` entry, and
  `hpcc-pdu-KH07` configured-no-snapshot); `tests/ui/verify.js` asserts
  the PDU drawer opens for both with zero server fields and zero JS
  errors.

### SNMP credential model hardening + profile matching fix

- **Profile matching** (`R/snmp_profiles.R`): added explicit
  `sysDescr_regex` (case-insensitive PCRE) alongside literal `sysDescr`;
  `sysObjectID` globs now resolve most-specific-first so a broad
  catch-all arm can no longer shadow a vendor subtree regardless of
  file-order. `vertiv_liebert`, `environmental`, `nvidia_mellanox`, and
  `ups_generic` alternations are now regexes — Liebert/Vertiv/Geist
  descriptions correctly select `vertiv_liebert`.
- **Credential non-disclosure**: `cops_snmp_scrub()` strips known secret
  values from Net-SNMP stdout/stderr at the exec boundary so a config
  parse error can never echo `defCommunity <secret>` into results;
  `cops_redact_secrets()` (`R/utils.R`) recursively rewrites
  `community`/`auth_*`/`priv_*`/`password`/`secret` fields to
  `[REDACTED]` and is applied at the `--json` boundary of
  `bin/cops-snmp-poll` / `bin/cops-snmp-discover`.
- **PDU drawer state separation**: the SNMP badge now reports
  poll-derived reachability (`reachable`/`stale`/`unreachable`/`no poll
  yet`) instead of implying "Connected" from a configured credential;
  the Source tab shows `Credential` (configured/missing), `Credential
  ref` (e.g. `liebert_ro`), and `SNMP reachability` — never secret
  material.
- **Config model**: `config/snmp_creds.example.json` is the placeholder
  template for the runtime store (`<SNMP-COMMUNITY>` only, with the
  forward-compatible SNMPv3 keys); `config/snmp_assets.example.csv`
  references `liebert_ro`. `./bin/cops-sanity-check` gained an "SNMP
  infrastructure collector" section: credential file exists/parses/
  owner-only mode, every inventory-required ref resolves, referenced
  profiles load, `snmpget`/`snmpgetnext`/`snmpbulkwalk` present — output
  is `<ref> configured` statuses only, never secret values.
- **Tests**: `tests/test_snmp_collector.R` extended to 44 assertions
  covering the full contract — `liebert_ro` resolves v2c, private
  `0700`/`0600` `snmp.conf` carries the secret and is deleted after the
  poll, the community is absent from argv/results/stdout/Jobs-shaped
  JSON/drawer HTML/API JSON, tool stderr is scrubbed, missing refs give
  `unknown_snmp_credential_ref`, no `public`/empty fallback exists, and
  the fake test community is confined to the test file.

### SNMP infrastructure collector + simplified install + auto-profile + PDU drawer

- **SNMP collector** (new): `R/services/snmp_service.R`,
  `R/snmp_profiles.R`, `R/snmp_normalize.R`, vendor profiles in
  `config/snmp_profiles/*.yml` (generic, vertiv_liebert, cisco,
  nvidia_mellanox, ups_generic, environmental), and `bin/cops-snmp-poll`
  / `bin/cops-snmp-discover`.  Assets come from `snmp_assets.csv` with
  `snmp_credential_ref` resolved server-side from `site$snmp_creds_file`
  into a private `0600` `snmp.conf` — secrets never reach argv, logs,
  Jobs, browser state, or URLs.  Read-only (no SNMP SET); infra classes
  only (server profiles refused); failures publish honest
  `unavailable`/`stale` snapshots, never fabricated zeros.  Poll cadence
  classes: `snmp_poll_fast_sec`/`snmp_poll_normal_sec`/`snmp_poll_slow_sec`.
- **Dedicated PDU drawer** (`R/pdu_ui.R`): a rack PDU bound to an SNMP
  asset opens an operational drawer — Overview, Phases & Banks, Outlets,
  Environment, Events, Source — with explicit `SNMP / <profile>`
  provenance, normalized/scaled table values, health badges, and bay
  identity.  Unverified placements keep `PDU BAY REQUIRED`; bay editing
  remains via Edit Bay.  Node drawers now carry a `Source: Agent` pill.
- **Deterministic agent auto-profile**
  (`agent/cops_agent/profile_detect.py`): facts → rules → candidates +
  evidence → fixed precedence `generic < cpu < gpu < storage <
  management < cluster-login < cluster-head < hypervisor < vm-guest`.
  Hostnames are never a signal; an explicit configured profile always
  wins.  Detection + network facts ride enrollment and heartbeats into
  new registry columns (`detected_profile`, `detection_json`,
  `network_json`), surfaced in Agent Management and Jobs.
  `cops-agent profile-detect` prints the evaluation.
- **Management-network policy** (`agent/cops_agent/netselect.py`,
  `cops_agent_route_endpoints()`): `COPS_MGMT_INTERFACES` /
  `COPS_MGMT_CIDRS` / `COPS_MGMT_IP` (site keys `mgmt_interfaces` /
  `mgmt_cidrs` / `mgmt_ip`) restrict agent uplink selection and
  management-side routes to approved interfaces/CIDRs using real
  prefix-length math.  Fabric interfaces (e.g. InfiniBand) are rejected
  by default; enrolled routes are filtered by the same policy; no
  allowed route fails closed as `no_allowed_management_network` — no
  fallback to public/storage/default-route interfaces, no `/etc/hosts`
  or route mutation.
- **Simplified installer**: `GET /cops-agent.sh/<bst-token>` serves the
  bootstrap script with token, management name/IP, network policy,
  agent-CA fingerprint, and edge SPKI pin substituted.  Agent Management
  generates ONE command per management-connection mode — hostname
  (`curl --pinnedpubkey … | sudo bash`), no-DNS (`curl --resolve`
  preserves hostname SNI; wheels fetched individually + `pip install
  --no-index`), and direct-IP (refused unless the edge cert carries the
  management IP SAN).  Zero `-k`/`--insecure` in every path.  New job
  stages `NETWORK_SELECT` and `PROFILE_DETECT`; install jobs journal
  network facts and profile evidence.
- Tests: `tests/test_snmp_collector.R`, `tests/test_agent_profile.py`,
  `tests/test_netselect.py`, `tests/test_install_modes.R`,
  `tests/test_mgmt_routes.R`; Playwright coverage for install-mode
  switching, the PDU drawer, and SYNC→LIVE without reload.

### OOB control plane reintroduced — LANplus, explicit actions only

- **`CopsOobProvider` (`R/services/oob_service.R`)** is the single
  LANplus boundary.  All `ipmitool -I lanplus` execution funnels through
  `cops_oob_exec()` with a fixed allowlist (`chassis power
  status/on/off/reset/cycle`, `sel list/elist/info/clear`, `sol
  info/activate/deactivate`) — arbitrary IPMI subcommands cannot be
  constructed.  It is a control plane only: never a telemetry source,
  never an agent-offline fallback, never scheduled, never sensor/FRU.
  No user action → no LANplus call.
- **Power**: OOB `power.status/on/off/reset/cycle` behind `oob.power.*`
  permissions, the staged confirmation flow, the Jobs journal (intent
  written before dispatch; a journal failure aborts the action), and the
  maintenance interlock — which substitutes only the agent-liveness check
  (`cops_power_interlock(..., oob = TRUE)`), keeping drain/zero-jobs/
  fresh-evidence requirements.  The drawer's OUT-OF-BAND section shows
  `Agent: Offline / OOB: Available` independently.
- **SEL**: `oob.sel.read` reads `sel elist` into the existing SEL table;
  `oob.sel.clear` snapshots the BMC SEL to the archive dir first, then
  clears, journals, audits, and refreshes once.  In-band agent SEL
  remains the telemetry path — no OOB fan-out.
- **SOL**: `sol activate`/`deactivate` inside the existing tmux/noVNC
  session machinery (`oob.sol.open` + `sol:interactive`); early pane
  output is classified so `sol_already_active` surfaces with an
  authorized "deactivate existing session" control.  SOL is interactive
  console only — never scraped.
- **Dell iDRAC/KVM**: `OPEN iDRAC` opens `https://<verified-bmc-ip>/` in
  a new tab (no credentials in the URL, browser TLS policy untouched);
  `OPEN KVM` opens iDRAC with a "Launch Virtual Console" note — KVM is
  not a LANplus capability and no undocumented URLs are constructed.
  Both are gated on verified Dell metadata + `oob.idrac.open`/
  `oob.kvm.open`.
- **Credentials**: the root-only `bmc_creds.json` store
  (`node_credentials` name→profile map + `profiles` list) is read only by
  the provider; the password reaches `ipmitool` exclusively via
  `IPMI_PASSWORD` (`-E`) — never argv, Jobs, audit, API responses, or
  browser state.  Missing store/unbound asset/empty password fail closed
  as `credential_missing`; unreachable BMCs classify as
  `lanplus_unreachable`/`lanplus_authentication_failed`/
  `operation_timeout`.
- **BMC identity** comes from verified asset/inventory metadata or
  exact-key `bmc_map` bindings — no hostname transforms.  Site gate:
  `oob_lanplus` / `COPS_OOB_LANPLUS` (default enabled).
- New permissions `oob.view`, `oob.power.{status,on,off,reset,cycle}`,
  `oob.sel.{read,clear}`, `oob.sol.open`, `oob.idrac.open`,
  `oob.kvm.open` mapped onto the `cops-power` capability; `bin/cops-api`
  dispatches `oob-power-*`/`oob-sel*` with per-command permission checks,
  and `bin/cops-collect` re-checks actor + interlock on direct CLI runs.
- New test suite `tests/test-oob-provider.R`; `test-sel-oob.R` and
  `test-collection-architecture.R` updated so the LANplus vocabulary is
  allowed only inside the provider boundary while the no-telemetry-fan-out
  invariants still hold.

### Target Agent transport hardened — verified HTTPS, fail closed

- **Plaintext HTTP fallback deleted.**  `bin/cops-collect-http` and
  `bin/cops-refresh-node` no longer try `http://` for unknown/pending
  nodes or when the Agent CA is missing.  Exactly one managed-node
  telemetry transport remains: CA-verified HTTPS with the `cops-mgmt`
  client identity.
- **Fail closed on missing trust material** — before any network request:
  `agent_ca_unavailable` (no CA bundle) or `management_identity_unavailable`
  (no mgmt client cert/key).  Route state gates requests: enrolled assets
  only; `enrollment_pending` and `identity_unresolved` are explicit
  failures with zero network I/O.  Wire failures classify as
  `tls_verification_failed`, `certificate_name_mismatch`,
  `connection_timeout`, `agent_unreachable` — never a downgrade.
- **Route authority is the identity registry**: verified agent aliases +
  canonical hostname.  `ssh_host` is console routing only; the
  SSH-era `ssh_target` request parameter is removed from the collector
  and the agent's request parsing (the payload's answered-route field is
  the agent's own hostname).
- **`COPS_AGENT_PORT`/`COPS_AGENT_TIMEOUT`/`COPS_AGENT_CONNECT_TIMEOUT`
  are canonical**; `COPS_EXPORTER_*` spellings remain deprecated
  fallbacks for one release.
- **`.missing` records carry `source=agent` + machine-readable
  `error_code`**, and the R side writes per-code failed domain records so
  unavailability is explicit in the merged model.
- New: `tests/test-agent-transport.R` drives the real collector
  subprocess against a fake `curl` shim to prove no `http://` is ever
  attempted and every failure class maps correctly.

### Management-side SSH/IPMI collection retired (runtime enforcement)

- **The runtime now matches the documented architecture.**  All
  management-side managed-node SSH/pdsh/IPMI collection paths are deleted:
  `bin/cops-collect-one-node`, `bin/cops-collect-parallel`, `COPS_SSH_PROBE`,
  `COPS_NODE_DEPS_PROBE`, `COPS_USE_HTTP_COLLECTOR`, `COPS_NODE_COLLECTOR`,
  and `cops_ipmi_for_node`/`cops_collect_ipmi`/`cops_group_pdsh_lines` are
  gone.  `cops_classify_ssh_error` is renamed `cops_classify_agent_error`
  (it classifies agent-reported probe status, not a transport).
- `cops-collect --ipmi/--ssh/--ipmi-only/--ssh-only` exit nonzero with a
  `retired:` message; `--all`/`--nodes` select the Target Agent API sweep
  (`bin/cops-collect-http`, CA-verified HTTPS for enrolled agents) and
  `--slurm` stays the independent scheduler source.  `cops-fetch-missing`
  got the same flag contract.
- `bin/cops-refresh` has no "full IPMI/SSH cycle" — it runs the fast Slurm
  cycle plus the agent node sweep on `NODE_INTERVAL` (the `cycle_min`
  setting, `COPS_NODE_REFRESH_INTERVAL`), gated by `state/agent.json`
  freshness so a restart with stale data collects immediately instead of
  waiting out a blind interval.
- Per-node freshness derives from agent-stamped `collected_at`; the
  `state/{ipmi,ssh}.json` files remain as payload-domain bookkeeping
  written by the same sweep.  Unreachable agents publish explicit
  failed/offline records with preserved last-known facts — never a hidden
  transport fallback.  UI wording switched from SSH to Agent
  (`AGENT UNAVAILABLE`, "Agent unreachable", source chips Agent/Slurm).
- New regression suite `tests/test-collection-architecture.R` proves the
  retired transports cannot be invoked, `--all` cannot re-enable them,
  offline agents report honestly, console SSH stays operator-only, and
  Slurm/PDU/network monitoring are untouched.

### One-command agent install (`bst-*` bootstrap tokens) + Jobs journal

- Agent Management enrollment redesigned to a single **Install COPS Agent**
  card: role dropdown (`auto` resolves from authoritative inventory facts),
  one **Generate Install Command** button, one rendered command, one Copy
  button.  Repo-key/enrollment-token administration and the legacy migration
  one-liner moved under a collapsed **Advanced** section — never in the
  primary view.
- New credential type: `bst-<hex>` bootstrap tokens — cryptographically
  random, hashed (SHA-256) at rest in registry schema v5
  (`bootstrap_tokens`), single-use, ~15-minute TTL, bound to one
  `agent.install` job and optionally to a role and `asset_id`.  A `bst-*`
  authorizes ONLY its own bootstrap session (`/api/v1/bootstrap/claim` +
  `/api/v1/bootstrap/progress`) — never the package index, never enrollment,
  never any other API.  Claim returns scoped minted material (repo key +
  one-time `enr-*` + CA) that never appears in the operator's shell.
- The generated one-liner preserves the trust model: unauthenticated fetch
  of the PUBLIC agent CA only, SHA-256 fingerprint check before any
  credential or code executes, then `install.sh --bootstrap` over
  CA-verified TLS.  `--insecure` appears exactly once — on the public CA
  fetch; `-k`/`--insecure` are never used for trusted traffic.
- `install.sh --bootstrap` orchestrates the whole fresh-node path —
  CA persistence, exact pinned `cops-agent`/`cops-updater` install,
  enrollment, systemd units, enable+start, running-version verification,
  first heartbeat — posting each stage to its bootstrap job.  Consumed-token
  replay is a clean already-completed no-op; no duplicate identity/job/asset.
- Jobs integration: **Generate** journals a durable `agent.install` job in
  `WAITING_FOR_NODE`; installer stage posts walk it through
  `BOOTSTRAP_STARTED → TRUST_VERIFIED → PREFLIGHT_COMPLETE →
  PACKAGES_INSTALLING → PACKAGES_INSTALLED → ENROLLING → CERTIFICATE_ISSUED
  → SERVICES_CONFIGURED → SERVICES_STARTED → HEARTBEAT_WAITING → VERIFYING →
  COMPLETED` (or `FAILED` with stage + error_code).  One install = one job;
  stage history lives in the job log, rendered as a timeline in Jobs detail.
  **Retry** on a terminal install job invalidates the old token and mints a
  fresh one in the same lineage (new attempt counter).
- `bootstrap_tokens` never store or log the raw secret: jobs journal
  sanitization now redacts `bst-*`, the Jobs table/audit/details carry only
  the hash, and installer output never echoes it.

### Agent update reproducibility + fleet SSH retirement

- `bin/cops-agent-deploy` deleted — no fleet SSH installer exists and none
  may be added. Manual keyed `install.sh` (curl) is the only live
  bootstrap; Agent Management shows install/migrate/setup one-liners with
  the separated `repo-*` (package index) vs `enr-*` (enrollment)
  credential model and never renders a `0.0.0.0` URL.
- Update pipeline made deterministic: exact-version resolution before
  dispatch (updater itself rejects `latest`), AVAILABLE-release gate,
  updater/TLS/trust preflight (`TLS_NAME_MISMATCH`,
  `TRUST_MIGRATION_REQUIRED`, `UPDATER_UNREACHABLE`, …), verified
  route/TLS-server-name selection (`--resolve` semantics, verification
  always on), unique `request_id` per dispatch with parent/attempt
  lineage, retry mints a new attempt + request_id, bounded VERIFYING with
  fresh-post-update-heartbeat as final evidence, classified `error_code`
  on every terminal job.
- `agent-update-manual`, `COPS_AGENT_UPDATE_SSH_FALLBACK`,
  `COPS_LEGACY_SSH_FALLBACK`, and the dead `cops_transport_ssh()` call
  site removed — no SSH update/repair/collection fallback remains;
  `COPS_USE_HTTP_COLLECTOR=0` stays an explicit opt-in only.
- Bootstrap trust model: all `-k`/`--insecure`/TOFU removed from
  supported install paths — `--ca` pins a supplied CA (persisted as the
  node anchor), `--ca-fp` verifies the fetched CA by SHA-256 fingerprint
  against Agent Management, existing `ca.crt` is reused; `cops-agent
  setup --insecure` deleted.  Credential separation enforced end-to-end
  (repo-* = index only, enr-* = enrollment only); `:8001`/`cops-agent.sh`
  bootstrap retired; hostname-regex profile guessing removed
  (`cops_agent_inventory_profile` consults explicit facts only; the
  inventory Profile column shows recorded facts or `unassigned`).
- Fresh-node clean-slate hardening: `cops-agent setup` now writes the
  systemd units before any early return (deferred-enrollment installs no
  longer leave a unit-less node), reuses a complete existing identity
  instead of re-enrolling (single-use enr-* tokens stay intact on
  idempotent re-runs), persists a `--key`-supplied repo key, and reports
  the installed build as `agent_version` at enrollment.  `install.sh`
  makes the "already installed" early-exit version-aware (`--version`
  mismatch on an enrolled node becomes an in-place upgrade, never a
  silent exit 0), persists `repo.key` only after CA trust succeeds, and
  verifies install success through the RUNNING services' own version
  APIs (`:3835/api/v1/agent/version`, `:3837/api/version`) — the
  dev15-on-disk/dev16-running split-brain class now fails loudly.
  Agent Management labels the FRESH NODE path primary and MIGRATION
  legacy-transition; the generated snippet can pin `--version` to the
  newest AVAILABLE release.  New `tests/test-fresh-node-e2e.sh` runs the
  real installer + real agent code + real TLS edge inside a
  user/mount/net namespace — clean-slate install, idempotent re-run,
  upgrade, wrong-CA/missing-CA/bad-fingerprint/bad-token/bad-version
  refusal, and deferred enrollment all verified end-to-end.
- Frontend legacy scrub: SSH username and node naming convention
  ("text before/after number") removed from cluster config UI, runtime
  config, and writers; `RULE.md` added at repo root and referenced from
  `AGENTS.md`. Fleet Update-All gated behind `COPS_AGENT_UPDATE_ALL=1`
  until single-node update is proven reproducible.

### Hardware acquisition: management-side BMC transports retired

- All management-side BMC transports are removed: no Redfish, no LANplus,
  no network IPMI (`ipmitool -H`), no out-of-band fallback. Hardware
  evidence is produced **on each node** by its Target Agent.
- `agent/cops_agent/collectors/hardware.py` now resolves
  `OsNativeProvider` (`/proc`, `/sys`, DMI, hwmon) then
  `IpmiInbandProvider` (`ipmitool -I open` → `/dev/ipmi*`), with
  per-capability provenance and explicit availability states
  (`tool_missing`, `device_missing`, `permission_denied`, `not_supported`,
  `agent_offline`, `hardware_unavailable`, `oob_not_configured`).
- New agent action `POST /api/v1/hardware/power` (allowlisted
  on/off/cycle/reset) runs `ipmitool -I open chassis power <action>`
  locally; `cops_ipmi_power()` posts to it. Power-ON of a fully
  powered-off host is honestly unavailable — no OOB provider exists.
- Removed: `bin/cops-bmc-redfish`, `bin/cops-sel-oob`, the Redfish sweep
  UI, BMC credential-profile reads, and SOL/KVM/iDRAC console transports
  (SOL/KVM/iDRAC now report explicit unavailability).
- SEL is agent-backed end to end: `GET /api/v1/sel`, token-gated
  `POST /api/v1/sel/clear` (verified by re-read), and the in-band-only
  `bin/cops-sel-live` fleet fan-out.
- Identity registry schema v3 adds `migration_state`; new read-only
  `migration-report` (R module + service + API route + edge whitelist +
  Agent Management column) classifies rollout state per asset.
- Docs and SVGs rewritten for the in-band architecture;
  `redfish-collector-path.svg` replaced by `hardware-collector-path.svg`.

### Security and correctness

- `cops_ipmi_cmd()` now tokenises and quotes each subcommand word before
  inserting it into the shell command, removing the chance that a subcommand
  string is reinterpreted.
- `bin/cops-exporter` now compares `X-COPS-Token` with `hmac.compare_digest()`
  to avoid timing side channels, and the `/api/v1/slurm/nodes/<n>/drain|resume`
  route now rejects node names containing commas or bracket ranges that could
  expand to multiple nodes.
- `cops_slurm_maintain()` no longer performs a redundant `COPS_SLURM_HEADS`
  lookup; the exporter host is resolved and validated by `cops_cluster_exporter()`
  inside the action call.
- `cfg_test_lanplus_all` in `app.R` now delegates to the new
  `cops_lanplus_test_all()` helper in `R/collect.R`, removing a duplicated
  `python3 -c json.load(open(...))['password']` credential extraction pattern.
- `app.R` optimistic drain/resume update now also sets `slurm$state_base` and
  `slurm$state_flags` so derived labels stay consistent until the next refresh.
- `docs/rack-view.md` now notes that cluster-scoped users do not see rack-wide
  draw or shared facility details.

### Refactor and cleanup

- The Config page no longer generates a downloadable `cops-exporter-install.sh`; it now displays manual administrator-only deployment instructions for the native node exporter. `docs/installation.md` gained the matching "Deploy the node exporter" section.
- `bin/cops-api` now exposes `power-on|off|cycle|stat` and `slurm-drain|resume` commands, dispatched through `bin/cops-collect` with `COPS_ACTOR` and `COPS_REASON` and audited to the COPS audit log. `cops_ipmi_power()` and `cops_slurm_maintain()` gained a `skip_auth` parameter for trusted backend API calls while preserving the live-decision and time-machine interlocks.
- `R/app_server.R` Slurm drain/resume actions now call `cops_svc_slurm_drain()`
  / `cops_svc_slurm_resume()` (system `curl` to the head-node exporter), then
  `cops_slurm_confirm_state()` re-reads the exporter node list to confirm and
  update the UI.  The central `cops-api` R-curl path is no longer used for
  maintenance clicks, eliminating stale-connection stalls. A spinner is shown
  while the action runs and the result message includes the confirmed state.
- Added `slurm.drain` and `slurm.resume` canonical permissions that map to the
  `node:drain` / `node:resume` capabilities, so operators with only one of those
  capabilities can still drain or resume without needing the combined
  `slurm.admin` permission.
- `do_maintain()` now checks the live exporter state before sending a drain/resume
  action and refuses to re-run when the node is already in the target state.
- Slurm maintenance actions now re-snapshot to the correct cache content id and
  bump a `maint_revision` key, so the rack view and node drawer update
  immediately and are not clobbered by the next `reactivePoll` cycle. A fast
  Slurm-only collection is also triggered so the change is written into the
  on-disk snapshot and becomes visible globally across sessions.
- `R/app_server.R` node power actions now run under `withProgress()` and, after
  an `on|off|reset|cycle` command, send a second `power-stat` call to confirm the
  actual chassis state. The confirmed state is shown in the drawer and used for
  the notification.
- `R/collect.R` partial node collections now preserve the last known `sdr`,
  `sensors`, `fru`, and power evidence for missing/failed workers instead of
  zeroing it out, so rack power and thermal values survive an incomplete full
  refresh. `cops_collect_all()` and `cops_collect_nodes()` no longer treat an
  `incomplete generation` with all workers accounted for as a fatal failure.
- The streaming FETCH DATA progress UI (`fetch-progress.css/js`, per-worker
  active/failed lists, and animated stages) was replaced with a single design
  system spinner and status line. The progress JavaScript and CSS are no longer
  loaded by `app.R`.
- `input$cfg_initiate` (FETCH DATA) and `input$cfg_inv_fetch` (Fetch Missing Data)
  now block the Shiny session under `withProgress()` and poll the background
  process and `config/fetch_status.json` until the collection finishes, so the
  progress bar stays visible until completion is confirmed.
- Manual `Refresh`, `Full Refresh`, and the Clusters page `Refresh` button now use
  `cops_wait_for_refresh()`, which keeps a `withProgress()` bar open and waits for
  the live `all.json` mtime/size to change before clearing. The UI now waits for
  confirmation that the refresh finished loading.
- `output$power_action_output` now shows a spinning icon while the IPMI command is
  in flight, matching `output$maint_action_output`, and displays the confirmed
  power state text on success.
- `cops_wait_for_refresh()` and `cops_wait_for_fetch()` now load the updated
  `all.json` snapshot into `raw_snapshot()` before the `withProgress()` bar
  closes, so the progress bar finishes only after the rack view and UI have
  actually updated.
- Power commands sent from the SOL, KVM, and iDRAC console pop-ups are now
  confirmed with a `window.confirm()` inside `www/sol_terminal.js`.
  `app_server.R` executes the action directly via `do_power()` instead of
  staging it back to the node drawer confirmation box.
- `R/collect.R` no longer defines the dead legacy helpers
  `cops_slurm_batch_command()` and `cops_read_slurm()`.
- `app.R` cache loading is now driven by `reactivePoll` instead of a
  hand-rolled `observe({ invalidateLater(1000, session) ... })`, with the same
  mtime/size gate and content-hash dedup and the authentication guard at the
  top of the poll function.
- `cops_network_build()` in `R/network.R` now collects per-node interface data
  in one pass with `unlist()` instead of repeatedly appending to a flat list,
  removing the quadratic list-growth path for the largest collection.
- `cops_merge_collection()` in `R/collect.R` had its 100+ line live-metric
  derivation block extracted into `cops_derive_node_metrics()`, leaving the
  merge loop focused on source folding, JSON serialization, and snapshot write.
- `cops_build_layout()` in `R/topology.R` was split into focused helpers:
  `cops_topology_layout_inventory()`, `cops_topology_drive_bay_component()`,
  `cops_topology_cpu_dimm_components()`, `cops_topology_gpu_components()`,
  `cops_topology_nic_components()`, `cops_topology_psu_components()`,
  `cops_topology_fan_components()`, and `cops_topology_base_components()`.
- `server()` was moved out of `app.R` into `R/app_server.R` (sourced at the
  end of `app.R` with `local = TRUE` so it shares the same environment as the
  `COPS_*` constants). This is the staging step for splitting the monolithic
  server into per-module server files; `app.R` now only contains the `ui`
  definition and the Shiny launcher.
- Removed the self-signed HTTPS/SSL certificate handling. The login CA
  onboarding page, HTTPS Security config tab, protocol probes, certificate
  snapshots, root-CA email delivery, and related rate-limit/config fields are
  gone. Upstream will provide the TLS boundary. The reverse-proxy source-IP
  helpers (`cops_request_source_ip`, `cops_proxy_secret`) remain.
- `docs/CODEBASE_REFERENCE.md` and `docs/SANITY_CHECK_MATRIX.md` now describe
  the HTTP-exporter-first transport instead of the legacy SSH-first model.

### Collection reachability and messaging

- The HTTP collector (`bin/cops-collect-http`) now tries every resolvable
  alias for a node (`ssh_host`, `high_bw`, `low_bw`, hostname) instead of one.
- Nodes the exporter cannot reach produce a `.missing` record with a clear
  `reason` (e.g. "exporter did not answer on any alias") and the curl errors;
  the parent R collector forwards this to the Fetch Progress UI, replacing
  generic "Worker did not complete" with the actual unreachable evidence.

### API-first architecture — native exporter autonomy

- Removed automatic native exporter deployment from `bin/cops-collect-http`.
  The collector no longer installs, upgrades, or restarts the exporter on
  unreachable nodes. Exporter deployment is now an explicit administrator task.
- `bin/cops-exporter-install` and `bin/cops-exporter-standalone` remain in the
  repository for manual administrator use; they are no longer invoked by any
  runtime COPS collection path.

### UI

- Node drawer Overview tab now shows **OS** (distro + version from
  `node$os$name`/`version`) and **Kernel** (`node$hardware$kernel`).
- Job detail modal now displays **Command** and **Working directory** for
  users with the `jobs:details` capability and redacts them otherwise,
  replacing the "Phase 2 RBAC" placeholder.
- Job detail modal now fetches and displays **Sbatch parameters**
  (`NumNodes`, `NumCPUs`, `NumTasks`, `CPUs/Task`, `ReqTRES`,
  `AllocTRES`, `Features`, `QoS`, `TimeLimit`, etc.) and the original
  **Sbatch script** on demand from the cluster head exporter's
  `/api/v1/slurm/jobs/<jobid>` endpoints.
- Fixed `cops_cluster_exporter()` when `clusters.json` does not include an
  `exporter_port` field; it now falls back to `COPS_EXPORTER_PORT` / 3835
  instead of throwing `missing value where TRUE/FALSE needed`.
- Fixed Slurm **Resume** action on the exporter: it now uses
  `scontrol update NodeName=<n> State=UNDRAIN` instead of the invalid
  `State=RESUME`, which was causing `Invalid node state specified`.
- Replaced Shiny-side R `curl` package calls for Slurm maintenance actions
  and cluster-name discovery with `cops_curl_post_json()` / `cops_curl_get_json()`
  using the system `curl` binary, resolving libcurl "unknown option" errors
  in the Shiny process.
- Rack View now updates immediately after a successful **Drain** or **Resume**
  action by optimistically patching the live snapshot's Slurm state and
  invalidating the `view_data` cache, instead of waiting for the next collection
  refresh.
- New **JOBS** tab shows a Proxmox-style session task queue. Each power,
  Slurm drain/resume, refresh, and FETCH DATA action gets a row with status,
  target, command, message, and an inline progress bar.
- `do_power()` and `do_maintain()` no longer stop at the first `power-stat` or
  `cops_slurm_confirm_state()` result. They poll the exporter or BMC until the
  actual power/Slurm state matches the requested action, updating the in-row
  progress bar and the top-of-page `withProgress()` bar as they wait.
- The old hard "Backend did not respond within 180s" failure is now treated as
  a slow response: the action retries briefly and then continues polling for the
  state change instead of erroring immediately.
- Power and Slurm actions are now asynchronous. `do_power()` and `do_maintain()`
  schedule their work with `later::later()` and update the **JOBS** row between
  each poll, so the main UI is never locked behind a `withProgress()` bar while
  an action is in flight.
- Each job row now records the actor/user who triggered it (like the audit log)
  and the **JOBS** table displays a `User` column.
- Power actions now pause before the first state confirmation poll (2s for `on`,
  10s for `reset`/`cycle`, 12s for `off`) so the BMC/node has time to actually
  change state before it is curled again.
- `cops_wait_for_refresh()` and `cops_wait_for_fetch()` now register their work
  in the session job queue so collection/refresh progress also appears in the
  **JOBS** tab.

### Runtime SSH removed from collection and action paths

- Slurm collection now goes over the head node's native exporter
  (`GET /slurm` via `cops_slurm_exporter_batch`) instead of SSH; the framed
  batch format is unchanged so parsing and staleness semantics are identical.
- Slurm drain/resume (`cops_slurm_maintain`) now POSTs to the exporter's
  token-gated `/api/v1/slurm/nodes/<node>/drain|resume` instead of
  `ssh head scontrol update`. Capability, Time-Machine lock, head-node
  exclusion, reason validation, and audit are unchanged.
- Live node telemetry (`cops_telemetry_fetch_cpu`) fetches `GET /telemetry`
  from the node exporter instead of opening an SSH session; an unreachable
  exporter simply reports telemetry as unavailable.
- Single-node refresh (`bin/cops-refresh-node`) fetches the node's raw record
  over exporter HTTP instead of running `cops-collect-one-node` over SSH.
- In-band SEL live refresh/clear (`bin/cops-sel-live`) uses the new
  `bin/cops-sel-discover` / `bin/cops-sel-fanout` HTTP helpers against the
  node exporters (`GET /api/v1/sel`, token-gated `POST /api/v1/sel/clear`)
  instead of `ssh`/`pdsh -R ssh`. Verified-clear semantics and failure
  evidence are unchanged.
- Watched-service monitoring (`cops_service_monitor_refresh`) queries
  `GET /api/v1/services?names=...` per host instead of a pdsh fan-out.
- Slurm cluster-name discovery on Config > Add Cluster queries the head
  node's exporter (`/api/v1/slurm/cluster_name`) instead of SSH.
- The silent SSH/IPMI fallback for nodes missed by HTTP collection is
  removed; missed nodes are reported failed/missing honestly.
  `COPS_LEGACY_SSH_FALLBACK=1` remains as an explicit operator opt-in for the
  exporter rollout transition.

### API-first architecture finalization

- `bin/cops-exporter-install` now requires the `--install` flag to perform
  remote deployment or upgrade of the exporter.  Without the flag it only prints
  the manual setup steps and exits.  The only COPS UI that calls it with
  `--install` is the new **Config > Infrastructure > Install Exporter** button;
  scheduled refresh, FETCH DATA, and the regular HTTP collector never invoke it.
- A new **Install Exporter** button in **Config > Infrastructure > Node exporter**
  runs `bin/cops-exporter-install --install` on the whole inventory in the
  background.  **Config > FETCH DATA** reverts to starting only the normal
  BMC, operating-system, and scheduler collection cycle.
- The **Monitoring Integration** status table is back and now runs in the
  background via `bin/cops-monitoring-status`.  It saves an RDS file after
  each node so the table populates incrementally, and a 5-second timeout keeps
  unreachable nodes from blocking the UI.
- FETCH DATA **Active workers** now shows node name, state, and log message for
  each active worker, matching the failed-workers layout, instead of only a
  pulsing chip.
- Restarted `cops-hpc-ops-api` to pick up the `slurm-resume` dispatch command;
  **Resume node** was timing out because the running API process was stale.
- `bin/cops-collect` now sources `R/auth.R` so `slurm-drain` can call
  `cops_validate_drain_reason()`.
- `cops_api_slurm_drain()`, `cops_api_slurm_resume()`, and `cops_api_power()`
  now return the full API result object on success instead of `res$data`, so
  the UI shows "Slurm state updated" / "Power action completed".
- Renamed `R/api/routes_slurm.R` functions to `cops_route_slurm_*` to avoid
  shadowing the `R/api_client.R` wrappers (`cops_api_slurm_drain/resume`) that
  `app_server.R` uses to call the backend API.
- Hardened `cops_transport_http()` against stale libcurl connections and
  `100-continue` stalls by forcing a fresh connection (`fresh_connect`,
  `forbid_reuse`), a 10-second connect timeout, and suppressing the `Expect`
  header.
- New `R/monitoring_integration.R` module provides the "Monitoring Integration"
  admin page data and a Shiny module (`cops_monitoring_integration_ui` /
  `cops_monitoring_integration_server`).  It displays exporter status,
  manual installation instructions, recommended configuration, and a "Test Connection"
  button that only checks HTTP connectivity.
- New `config/integrations.yml` centralizes monitoring, Slurm, BMC, console,
  inventory, network, alerting, and reporting endpoints.  Loaded by
  `cops_load_integrations()` in `R/api_client.R`.
- `cops_transport_ssh()` now requires `COPS_USE_TRANSPORT_SSH=1`; the default
  `cops_transport_http()` path is used for all normal COPS API calls.
- New architecture directories created: `R/api/`, `R/services/`,
  `R/integrations/`, `R/auth/`, `R/cache/`, `R/audit/`, `R/ui/`.  Core service
  wrappers added for monitoring, Slurm, BMC, and console with RBAC and audit
  logging hooks.

### Exporter structured API surface

- `bin/cops-exporter` now serves `/api/v1` endpoints with the normalized
  `{ok, data, error}` envelope: `health`, `system`, `cpu` (per-core),
  `memory`, `storage`, `network`, `gpu`, `inventory`, `utilization`,
  `processes`, `users` (sanitized — argv is never exposed), `services`
  (optionally `?names=` filtered, with per-unit detail), `sel`,
  `policy/violations`, and `slurm/*` (`health`, `nodes`, `partitions`,
  `jobs`, `users`, `utilization`, `accounting`, `cluster_name`).
- Token-gated POST actions: `/api/v1/slurm/nodes/<node>/drain|resume` and
  `/api/v1/sel/clear`. Token resolves from `COPS_EXPORTER_TOKEN` or
  `/etc/cops-hpc-ops/exporter.token`; no token configured means actions fail
  closed.
- Protected head/login-node policy: `COPS_EXPORTER_PROTECTED=1` enables
  `GET /api/v1/policy/violations` to report heavy non-system workloads
  (detection only — the exporter never kills or throttles).
- The exporter is now threaded (`ThreadingMixIn`) so slow collectors no
  longer serialize against quick `/api/v1` reads. Legacy `GET /`, `/slurm`,
  `/health`, and the new `GET /telemetry` plain-text endpoints are unchanged.

### Fixes

- `cops_bmc_map_path()` no longer recurses into itself when neither the site
  config nor `COPS_BMC_MAP_FILE`/`COPS_BMC_MAP` provides a path; it now
  defaults to `config/bmc_map.txt`.

### Deployment tooling

- `bin/cops-exporter-standalone` generates a self-contained shell installer
  (exporter embedded, deps + systemd unit + firewall + optional action
  token) downloadable from **Config > Infrastructure & Collection > Node
  exporter** (`collection:run` capability). Run on any node:
  `sudo sh cops-exporter-install.sh [--allow CIDRs] [--token-file F]
  [--protected] [--no-firewall]`.
- `bin/cops-exporter-install` always opens the exporter port in the node
  firewall — firewalld rich rules per allowed source (or `--add-port` when
  unrestricted), with an `iptables` fallback when firewalld is inactive —
  and reports which mechanism applied so verify failures can be attributed
  to host firewall vs upstream ACLs.
- `bin/cops-exporter-install` gained `--hosts` for out-of-inventory targets
  (e.g. Slurm head nodes), deploys the shared exporter action token to
  `/etc/cops-hpc-ops/exporter.token` (mode 600), and writes
  `COPS_EXPORTER_PROTECTED=1` into the unit for configured head/login nodes.

### Docs

- Added `docs/api-migration.md`: the authoritative map of transport paths,
  the `/api/v1` boundary, remaining SSH uses, and migration stages.

### Time Machine picker: calendar + time dropdown

- The appbar restore-point selector is now a `dateInput` calendar (bounded
  to the available restore-point range) plus a time dropdown listing that
  day's captures as plain "hh:mm AM/PM" entries.
- The per-entry reason and "N nodes" text is removed from the picker labels;
  the node count still appears in the activation confirmation dialog.
- The time dropdown refills when the calendar day changes, keeps the active
  restore point selected when it falls on the chosen day, and shows
  "No restore points" on empty days.

### Node names are hyperlinked to the node drawer globally

- Every remaining plain-text node name now opens the node drawer via the
  existing `node_click` path: the **Inventory** table `Node` column, the
  **Network** Interfaces and BMC tables' `Hostname` columns, the
  **Config > Inventory** asset identity cell, subnet "top talker" rows, and
  the **Config > User Activity** `target` column when the target is a known
  node.
- All links reuse the shared `cops_cluster_node_link` style (accent mono
  link + server icon) already used by the Clusters, Jobs, Slurm, Issues, and
  rack views, so the affordance is consistent everywhere.
- The activity audit links only resolved node names; non-node targets are
  HTML-escaped and DT column escaping is preserved for user-entered fields.

### Rack commission box covers full inventory columns

- The rack view commission dialog (click an empty unit) now collects every
  Add Inventory Entry column: Hostname, Rack, RU, Height, Cluster, Type plus
  the previously missing High-BW, Low-BW, SSH Host, BMC IP, BMC User, and
  BMC Check.
- Blank High-BW/Low-BW/SSH-Host still auto-fill from the generated
  SLURM/IPMI names and the hostname; the live preview shows all three
  effective defaults as the hostname is typed.
- The modal is widened to `m` and the written inventory row now carries the
  entered SSH/BMC fields instead of always storing blanks.

### Config > User Activity audit

- New **Config > User Activity** tab renders the operational JSONL audit log
  (`COPS_AUDIT_LOG`, default `/var/log/cops-hpc-ops/audit.log`) as a
  searchable DT table — actor, action, target, cluster, reason, result, and
  session correlation id — newest first.
- `cops_audit_read_jsonl()` reads the last 2,000 entries, skips corrupt
  lines quietly, and is filtered server-side by actor/action substring.
- Gated by the existing `auth:audit:view` capability; reads are read-only and
  the log remains append-only with no secrets recorded.

### Rack view search highlight

- The "Find rack or node" search now highlights matching devices inside the
  rendered racks: hits get the hover-style accent outline, brightness lift,
  and a soft glow while every non-matching slot dims to 38% opacity for the
  duration of the query.
- Matching is the same case-insensitive substring rule already used to filter
  which racks are shown, applied to server and infrastructure slots alike.

### Config > Time Machine settings

- New **Config > Time Machine** workspace shows snapshot-history storage KPIs
  (snapshots, restore points, metric points, payload bytes, active Time
  Machine state) plus the effective retention/cadence values with their
  source (default / settings file / environment).
- `Edit Settings` writes `history_days`, `restore_days`,
  `restore_interval_s`, and `heartbeat_s` atomically to
  `/etc/cops-hpc-ops/time-machine.json` (mode 0600, overridable via
  `COPS_SNAPSHOT_SETTINGS`). Both the app and `bin/cops-snapshot-record`
  resolve each tunable in order: `COPS_SNAPSHOT_*` environment variable,
  then the settings file, then the built-in default.
- Saves are capability-gated (`*`), range-validated, and audit-logged as
  `time_machine_config`.

### Node drawer live-history zoom and point callouts

- Clicking a live-history metric card in the node drawer opens a zoomed
  in-drawer overlay (`node_history_zoom`) with a larger chart, larger axis
  labels, a Y-axis title, more ticks, and a per-point callout that shows the
  exact timestamped reading when a point is clicked.
- The overlay is rendered inside the node drawer rather than via `showModal`
  (Shiny replaces the open modal), so closing it — via the × button, clicking
  the dimmed backdrop, or Esc — returns to the Live history tab.
- Chart cards are keyboard-accessible (`role="button"`, Enter/Space opens the
  zoom overlay) and capped at 400 interactive markers per zoomed chart.

### BMC collection — Redfish-first with legacy IPMI fallback

- `bin/cops-collect-one-node` now tries Redfish HTTPS (`/redfish/v1/Systems` and
  `/redfish/v1/Chassis`) before falling back to legacy `ipmitool -I lanplus` for
  power state, temperatures, fans, FRU, and management-controller information.
- Redfish data is normalized to the existing COPS record schema so downstream
  parsers, merge logic, and UI components consume it the same way as IPMI data.
- SEL data is explicitly represented as unavailable when a Redfish BMC does not
  expose it, preserving the legacy IPMI path as authoritative for system-event
  logs where needed.
- Powered-off nodes still suppress SSH probes; unknown or unreachable BMC states
  do not hide a potentially running operating system.
- Redfish credential profile `redfish` and `lanplus`/`open` profiles are read
  from `/etc/cops-hpc/bmc_creds.json`; credentials never appear in command-line
  arguments or logs.

### HTTP native collection fan-out

- `R/collect.R` defaults to the HTTP native collector; `bin/cops-collect-http`
  fetches raw COPS node records from `cops-exporter` on `:3835` and installs the
  exporter on missing nodes via `bin/cops-exporter-install`.
- `bin/cops-collect-http` writes raw node results to a temporary file and
  atomically renames it to the target `<host>.json`, eliminating the transient
  partial-JSON parse race that previously produced "corrupt raw node file"
  errors.
- The HTTP path falls back to the legacy Redfish/IPMI + SSH collector for nodes
  that are unreachable via the native exporter.

### Collection progress and atomic raw writes

- Added an elapsed-time KPI to the Fetch Data progress panel alongside
  Complete, Active, Remaining, Issues, Throughput, and Estimated time.
- `fetch_progress_summary.json` now emits `elapsed_seconds`, `rate_per_second`,
  and `eta_seconds`.
- Atomic staging and publishing in `bin/cops-collect-one-node` and
  `bin/cops-collect-http` prevent the UI from parsing partially-written raw
  files.

### Inventory validator and code cleanup

- Added `redfish`, `open`, `lanplus`, `unknown`, `bmc_unreachable`, and `-` as
  valid `bmc_check` values in the inventory validator.
- Preserved `local` and `open` IPMI records when the inventory `bmc_ip` is
  `local` or missing, preventing duplicate or invalid BMC IP records.
- Removed dead scripts, unused R functions, legacy archives, and obsolete SVG
  assets identified during the deep-review cleanup.

### Documentation and diagram migration

- Replaced all ` ```mermaid ` and text-based flow diagrams in README, docs, and
  internal handover documents with portable SVG infographics.
- Added new dot-generated SVGs for the architecture stack, collection pipeline,
  network cache flow, canonical node record, runtime architecture, security
  trust boundaries, service monitoring, and per-collector paths.
- Updated `architecture-overview.svg` and `data-flow.svg` to describe
  Redfish-first BMC collection with IPMI fallback and the HTTP exporter path.
- Updated `docs/collectors.md`, `docs/architecture.md`, `docs/data-flow.md`,
  `docs/CODEBASE_REFERENCE.md`, and related documents so prose matches the
  current Redfish-first, HTTP-fan-out, atomic-write architecture.
- Refreshed `docs/infographics/README.md` and
  `docs/infographics/regenerate/README.md` with the canonical asset index and
  Mermaid/dot/R regeneration instructions, including the `--no-sandbox`
  Puppeteer configuration needed when running `mmdc` as root.

### Native COPS node exporter (comp349 prototype)

- Replaced the Prometheus-oriented `cops-exporter` with a lightweight native
  COPS exporter on `comp349:3835`.
- Endpoints:
  - `GET /?host=<name>&ssh_target=<name>&type=<type>` returns a raw node JSON
    record with the same `ipmi` and `ssh` sections `cops_process_raw_node_file()`
    already consumes, using local `ipmitool -I open` and the same node probe the
    SSH collector runs.
  - `GET /slurm` returns the standard COPS Slurm batch sections (`COPS_SINFO`,
    `COPS_SCONTROL`, `COPS_SQUEUE`, `COPS_SACCT`, `COPS_PARTITIONS`) in the
    marker format `cops_parse_slurm_batch_output()` expects.
  - `GET /health` returns `ok`.
- The exporter is no longer Prometheus-compatible and emits only COPS-formatted
  data, matching the existing record schema.
- `cops_process_raw_node_file()` now reports `bmc_check = "open"` when a raw
  node file carries `credential_profile: "open"`, distinguishing local IPMI
  collection from LANplus BMC access.

### Config > Security — frontend access-control panel

- Added a "Frontend access control" panel under **Config > Security** for users
  with the `security:manage` capability.
- Operators can edit the allowed subnets, public HTTP/HTTPS ports, internal
  proxy port, and the HTTPS-only toggle, then push and reload the frontend
  configuration without editing files by hand.
- The panel validates CIDRs, writes `/etc/cops/security.yml`, generates Apache
  and nginx include files, copies them to the frontend over the existing
  `root@cops.case.edu` SSH path, runs `apache2ctl configtest`, `nginx -t`,
  reloads both services, and verifies `https://cops.case.edu:443/` returns 200.
- Added `security:manage` to the `cops-auth-admin` role in both
  `config/permissions.yml` and the default `cops_permission_map()`.

### Frontend HTTPS and access-control hardening

- Locked the public COPS endpoint to the requested trusted subnets on
  `cops.case.edu`: `129.22.0.0/16`, `192.5.110.64/27`, `192.168.208.0/20`,
  `192.168.192.0/20`, `172.20.0.0/16`, and `10.16.4.0/22`.
- Bound the internal nginx proxy to `127.0.0.1:3838` so
  `http://cops.case.edu:3838/` is no longer reachable from the network;
  browser access is HTTPS on port 443 only.
- Moved the Apache `<Location />` allowlist and the nginx `listen` directive
  into `/etc/cops/apache-allow.inc` and `/etc/cops/nginx-listen.inc` on the
  frontend for runtime control.
- Updated repository deployment defaults, `config/site.yml`,
  `deploy/systemd/cops.env`, and `bin/cops-sanity-check` to use
  `COPS_FND_PORT=443` and HTTPS with the configured CA certificate.

### Password authentication and first-time setup

- Replaced TOTP login, QR enrollment, reset codes, master-key handling, and QR/
  OTP dependencies with a username/password flow backed by salted, memory-hard
  libsodium verifiers.
- Added email-delivered cryptographic temporary passwords for first-time setup,
  invitations, and reset; temporary login creates no session and requires an
  immediate permanent-password change through a short-lived single-use token.
- Added generic public responses, per-user and per-source rate limits, a
  15-character minimum and common-password blocklist, reset session revocation
  only after successful replacement, safe delivery-failure rollback, and
  password-change notices.
- Added schema-v2 migration that securely drops obsolete TOTP/token tables and
  revokes sessions created under the former authentication scheme.

### Rack power header and global progress scale

- Replaced the rack-header power hover control with an always-visible observed
  draw, reporting coverage, and compact progress bar beside each rack name.
- Used complete configured PDU current/voltage/phase ratings when available and
  an explicitly identified 30 kW visual reference otherwise.
- Standardized telemetry and capacity progress colors on a dark-green through
  amber to red scale, including activity meters.

### Notification email table layout

- Prevented long rule values such as `NOT_INSTALLED` from overlapping cluster
  names by reallocating table widths and adding email-client-safe wrapping and
  separator break opportunities.

### Root CA access-gate cleanup

- Made the HTTPS root CA an explicitly optional browser-trust utility and
  removed remaining language that implied it unlocked application access.
- Added regression coverage proving the Linux/TOTP sign-in form remains
  available when the configured CA asset is missing, while retaining CA
  validation, fingerprinting, email delivery, resend, and administration.

### Config scheduler removal

- Removed the unused Cron Jobs workspace, its server handlers, scheduler
  module, command-line runner, empty configuration file, dedicated styles,
  tests, and deployable service/timer units.
- Kept production automation explicit in systemd through the collection,
  notification-worker, and weekly-report services and timers.

### Runtime concurrency and reproducibility hardening

- Made the systemd notification timer the single production evaluator owner;
  the optional refresh-triggered compatibility path is disabled by default and
  executes only after releasing the collection lock.
- Acquired the notification worker lock before SQLite initialization and made
  authentication SQLite connections use WAL, foreign keys, and a bounded busy
  timeout. Authentication prerequisites now initialize once per Shiny process
  and fail closed if unavailable.
- Throttled repetitive snapshot diagnostics while preserving structured parse
  failures, replaced a shared remote shell temporary file with a private
  per-command file and cleanup trap, and passed telemetry child inputs through
  arguments instead of generated R source.
- Added missing direct runtime packages to `renv.lock`, sanity-check coverage
  for dependency-lock completeness, and focused contention/recovery tests.
- Corrected collector and notification documentation to match the concurrent
  Slurm fanout and timer-owned notification runtime.
- Made direct `cops-notify` CLI runs load the same deployment environment as
  systemd. This prevents production test mail from silently using repository
  placeholder routing when invoked from an administrator shell.

### Stateful incidents and Service Availability

- Reworked metric rules around a durable incident lifecycle with independent
  trigger persistence, recovery persistence/hysteresis, missing-data policy,
  notification behavior, repeat interval, one-level escalation, grouping, and
  optional aggregation. Existing rules retain their legacy five-minute
  aggregate behavior through schema-versioned additive migration.
- Added first-class read-only systemd Service Availability rules, a persistent
  historical service catalog, scope-ranked searchable coverage, strict unit
  validation, normalized service states, and a Node → Services inventory view.
- Split service discovery from monitoring: full SSH inventory enumerates
  services, while enabled rules share one bounded lightweight `systemctl show`
  fanout whose atomic cache is evaluated by the single notification worker.
- Added node-unreachable/stale dependency suppression, stable incident IDs for
  repeats and recovery, one-worker locking, durable outbox idempotency, catalog
  generation deduplication, collection timing instrumentation, safe SQLite
  migrations, and fixture-based service-rule regression coverage.

### Collection refresh cadence

- Increased the background `cops-hpc-ops-refresh` fast Slurm cycle from ~20 s to
  ~2 min and made `bin/cops-refresh` wait the full interval after an overrun
  instead of collapsing to a 1-second busy loop. The full IPMI/SSH sweep
  remains on its 15-minute cadence. The Slurm freshness window was raised to
  300 s to match. See [Collectors](docs/collectors.md) and
  [Data Flow](docs/data-flow.md).

### Users and Access role markers

- Added `admin`, `operator`, and `root` role markers to `cops_all_capabilities()`
  so they appear in the Users and Access permission editor.
- `cops_user_capabilities()` now expands the role markers: `admin` and `root`
  grant the wildcard `*`, while `operator` expands to the operator capability
  set. This lets administrators grant full admin or operator roles from the UI
  without selecting every individual capability.
- Removed the duplicate `cops_user_capabilities()` definition in
  `R/auth_permissions.R` and added regression coverage in
  `tests/test-user-permissions.R`.

### Native COPS node exporter — fleet rollout and HTTP collection

- Added `bin/cops-exporter-install` to push the exporter to every
  SSH-reachable inventory node. It detects the OS, installs `python3` and
  `ipmitool` when missing, locks `COPS_EXPORTER_ALLOW` to the management host's
  non-loopback IPv4 addresses, and opens matching firewalld rich rules when
  firewalld is active. No reboot is required.
- Exporter now supports `COPS_EXPORTER_ALLOW` and `COPS_EXPORTER_ALLOW_FILE`
  for client CIDR allowlists; empty means allow all.
- Added `bin/cops-collect-http` to fetch raw COPS node records from each
  exporter's `/?host=<name>&ssh_target=<name>` endpoint in parallel.
- `cops-collect-http` checks the exporter on each node, installs the exporter
  and dependencies for missing nodes, then retries. The installer is invoked
  with the `--limit-file` list of missing nodes.
- `R/collect.R` now defaults to the HTTP collector. Any nodes the HTTP path
  cannot reach are automatically collected with the legacy SSH/IPMI collector
  (IPMI power-first, SSH only for reachable/powered-on nodes). Set
  `COPS_USE_HTTP_COLLECTOR=0` to disable the HTTP path entirely.
- `bin/cops-exporter-install` added `--limit-file` for targeted batch installs.
- `R/collect.R` now blanks out invalid `bmc_ip` values (e.g. `local`) before
  writing canonical ipmi records, preventing duplicate/invalid BMC IP warnings.
- `R/network.R` now treats invalid CIDR/IP inputs as `FALSE` in
  `cops_cidr_contains()`, fixing a `missing value where TRUE/FALSE needed`
  crash when `bmc_ip` is non-IP (e.g. `local`).
- Installed and verified the exporter on 308 SSH-reachable nodes. The exporter
  is used as a node-provisioning endpoint; normal collection continues over
  SSH/IPMI. Unreachable infrastructure (PDUs, KVMs, switches, etc.) are skipped.
- Sanity check and `tests/test-collection.R`, `test-network-flow.R`,
  `test-network-tree.R` pass.

## [1.0.0] - 2026-08-31 - Kelvin

### Deep-review hardening (2026-08-31)

- Added a silent exact-capability predicate that validates NORMAL auth mode,
  binds the current username to a non-touching bearer-session lookup, and
  rechecks backend authorization; notification settings, rules, downloads,
  telemetry, and console loops use this boundary rather than trusting a role
  cached at WebSocket open.
- Added server-side snapshot scoping: fleet-view capabilities receive global
  data, cluster-only `cluster:<name>:view`/`:operate` grants receive matching
  nodes and rack slots, and administrative roles without data-view authority
  receive an empty operational snapshot.
- Separated custom-rule remote execution from notification administration with
  `custom-rules:manage` and `custom-rules:execute`, assigned by default only to
  `cops-custom-rule-admin`; scheduled rules are disabled when their recorded
  owner no longer has execution authority.
- Bound console grants to the authenticated session, removed SOL auto-attach,
  rechecked interactive capabilities while capturing, and revoked console
  helpers plus sensitive node/action state on logout, token/policy failure, or
  browser-session end.
- Added a shared PID-owned collection lock, validated run-scoped raw staging,
  bounded process-tree execution, explicit current failure records for missing
  node workers, and `partial` source semantics for incomplete generations.
- Reduced snapshot-history churn with semantic IDs that ignore only collector
  bookkeeping timestamps, preserve event timestamps, remain bounded by the
  restore interval, retain changed-metric/heartbeat history, and avoid
  recompressing an existing restore payload.
- Strengthened the BMC power contract with exact authorization, LIVE-only
  evidence, fresh successful Slurm provenance, explicit completed DRAINED,
  exactly zero jobs, control-plane denial, and one-shot confirmations bound to
  actor, target, command, expiry, nonce, and an evidence hash rechecked at the
  executor boundary.
- Hardened authenticated and public Markdown rendering with raw-HTML escaping,
  server-side tag/attribute/URL allowlists, UTF-8-safe source handling, and a
  browser-side safe-fragment/link pass.
- Added focused offline regression coverage in
  `test-capability-scope.R`, `test-collection-generation.R`,
  `test-console-security.R`, `test-custom-rules.R`,
  `test-docs-security.R`, `test-power-safety.R`, and
  `test-snapshot-history.R`.
- These changes do not by themselves assert production readiness; listener,
  proxy, filesystem, mail, scheduler, BMC, and browser behavior still require
  environment-specific validation before release.

### Retired asset inventory (2026-08-31)

- Rebuilt Config > Inventory as a responsive asset workspace with estate KPIs,
  grouped search/action/pagination controls, explicit record-readiness states,
  theme-aware asset metadata, and a polished retired-evidence view.
- Reworked every remaining Config tab into the same responsive workspace,
  card, control, table, and light/dark theme system; Cron Jobs now refreshes
  its own content after add/delete operations without resetting the main tab.
- Added admin-managed legacy retired assets and editable archived catalog
  metadata with stable record IDs, atomic writes, edit history, active-estate
  collision protection, and audit events.
- Added Active Inventory and Retired Assets sub-tabs to the existing Config >
  Inventory workspace without adding another main navigation item.
- Replaced destructive drawer removal with an admin-only Retire Asset workflow
  requiring a reason and explicit acknowledgement that scheduler/power state
  is not changed.
- Added a durable, root-protected retired asset archive containing the final
  canonical inventory row, aliases, normalized node snapshot, actor, timestamp,
  reason, and recursively redacted sensitive fields.
- Excluded retired aliases from live inventory, topology, totals, reports, and
  future IPMI/SSH collection, including a collector-side defense-in-depth
  filter.
- Added a searchable retired-assets table and a read-only preserved node drawer
  with static topology, archived SEL, hardware evidence, and retirement
  provenance but no operational controls.
- Added `COPS_RETIRED_ASSETS_DIR`, audit logging, atomic archive/inventory
  mutation, duplicate prevention, and regression coverage.

### HTTPS access simplification (2026-08-30)

- Removed the browser certificate/public-key gate that could block valid users
  after authentication when its CA asset was unavailable.
- Removed the client-certificate enrollment service, registry, authorization
  utilities, proxy directives, service units, templates, tests, and diagrams.
- Kept server-authenticated HTTPS and the trusted reverse-proxy boundary;
  application access now consistently uses Linux identity, TOTP, roles, and
  server-side sessions.
- Replaced the Security workspace with server-certificate, hostname, protocol,
  and proxy-boundary checks.
- Added safe distribution of the public self-signed HTTPS root CA: it is
  attached to access-approval mail, allowed users can request a rate-limited
  resend, and administrators can resend it to one or all allowed users. This
  trust onboarding does not issue client certificates or gate login.

### Documentation and public-release readiness (2026-08-30)

- Replaced the Config documentation dropdown/modal with a responsive inline
  Documentation Center featuring categorized navigation, keyword search,
  quick-start cards, document metadata, an in-page outline, working local
  links, Markdown download, and document-only printing.
- Promoted Documentation to the main navigation directly after Reports so all
  authenticated viewers, operators, and administrators can open it without
  entering Config.
- Added a generated, unauthenticated `/documentation/` site with searchable
  curated guides, stable per-guide links, light/dark themes, printing, and link
  copying. The public route excludes arbitrary repository files and runtime
  state.
- Expanded the in-application catalog from 14 to 26 maintained guides and
  added dedicated Documentation Center and Reports guides.
- Added theme-aware documentation styles and responsive handling for diagrams,
  tables, code blocks, navigation, and small screens.
- Strengthened documentation tests to render every maintained Markdown file
  and validate heading hierarchy/spacing, fenced blocks, local links, final
  newlines, UI wiring, catalog uniqueness, and repository path confinement.
- Rebuilt the README, installation, configuration, security, authentication,
  development, feature-reference, user-guide, notification, topology, and
  public-release documentation against the current product behavior.
- Added current architecture, data-flow, topology, notification, and
  report-center SVG diagrams plus their Mermaid regeneration sources.
- Added offline documentation integrity tests for required public files, local
  links, published diagram targets, accessible SVG titles, and valid SVG XML.
- Added public community and security-policy files and a sanitized notification
  routing example.
- Added `COPS_NOTIFICATIONS_CONFIG` so real recipient routing can live outside
  a public source checkout.
- Replaced site-specific HTTPS and certificate defaults with configurable,
  example-safe deployment values while retaining explicit runtime overrides.

### Action-triggered notifications, branded email, and UI cleanup (2026-08-28)

#### Notifications

- Added branded HTML email templates with a shared responsive wrapper:
  `enrollment-token`, `reset-token`, `access-approved`, `access-pending`,
  `enrollment-completed`, `critical-alert`, `recovery`, `sel-alert`,
  `slurm-alert`, `maintenance-alert`, `power-alert`, `audit-alert`,
  `daily-digest`, and `weekly-digest`.
- Added `maintenance_actions`, `power_actions`, and `audit_alerts` notification
  rules in `R/notification_config.R`, `R/notification_rules.R`, and
  `config/notifications.yml`.
- Maintenance actions (Slurm drain/resume) now emit a `maintenance_alert`
  through the normal event/outbox path when the `maintenance_actions` rule is
  enabled.
- Power actions (IPMI ON/OFF/Reset and console-popup power) now emit a
  `power_alert` when the `power_actions` rule is enabled.
- All audit actions logged through `cops_audit_log()` can emit an `audit_alert`
  when `audit_alerts` is enabled. Login/logout, rule triggers, and mail
  transport events are excluded to avoid noise and duplicates.
- `cops_notify_rule_match()` routes `MAINT`, `POWER`, and `AUDIT` categories to
  their dedicated rules and recipient groups (administrators, operators,
  slurm/hardware/security as appropriate).
- `cops_notify_template_for()` maps the new categories to their branded
  templates; `R/zzz_brand_email.R` loads the HTML and provides text fallbacks.
- Notification rules can be enabled or disabled through **Config > Notifications
  > Settings & Routing > Built-in Event Feeds**, and saving writes a validated
  copy back to `config/notifications.yml`.

#### Metric registry

- Trimmed `cops_rule_metric_choices()` to the top 50 most-collected metrics
  while preserving selected metrics outside the standard list.

#### UI cleanup

- Removed live per-second counters from the collection progress panel:
  `cops_fetch_freshness`, `cops_fetch_elapsed`, and the `updateClock()`
  `setInterval` in `www/fetch-progress.js`.
- Removed the sensor `cops_fmt_age()` "Xs ago" display from the node drawer.
- Removed the top-bar `cache_badge` seconds/minutes-since-refresh counter; it
  now shows the COPS animated mark only.

#### Verification

- Added `R/fetch_progress_ui.R` and `www/fetch-progress.js` syntax checks to
  the standard verification list.
- `Rscript --vanilla tests/test-rule-engine.R` and `tests/test-notifications.R`
  pass.

### Network Topology performance architecture and NOC flow (2026-08-27)

#### Performance

- Added bounded CIDR parse / containment memoization cache in `R/network.R` (`COPS_CIDR_CACHE`, `cops_cidr_cache_reset`).
- Vectorized `cops_interfaces_to_df()` and retained precomputed host/interface/subnet and findings indexes.
- Added model and flow structural fingerprints (`cops_network_snapshot_id()`, `cops_network_flow_snapshot_id()`) so unrelated telemetry never invalidates topology and rack-only edits do not rebuild the flow.
- `NETWORK_MODEL_CACHE` stores the normalized model and `NETWORK_FLOW_CACHE` stores the lightweight domain/subnet projection.
- Added search-aligned CIDR/host indexes and `tree_index$flow_rows`, avoiding interface scans during flow creation and interaction.
- Debounced `network_search` to 250 ms.

#### NOC-style Topology flow

- Restored `Topology` as the first Network sub-tab; the Tree is no longer exposed as the primary presentation.
- Reused the approved COPS root, orthogonal connectors, network-domain cards, health state, node/subnet/finding counts, color legend, and clickable subnet rows.
- Added lazy subnet-to-node expansion using stable IDs and compact custom Shiny messages.
- Added fast hostname/IP/MAC/CIDR search and subnet/node/class emphasis without network recomputation.
- Added client-side zoom, fit, pointer/scroll pan, expansion preservation, and repeat-fingerprint suppression.
- Persisted `main_nav` and `network_tabs` independently in browser storage.
- Kept Subnets, Interfaces, Routes, BMC, Health/Findings, downloads, and subnet detail behavior intact.

#### Verification

- 512-node snapshot: normalized model ~4.55 s, warm flow projection ~53 ms, initial shell/payload preparation ~23 ms, representative 4-domain/12-subnet Chromium DOM render ~26 ms, search ~1 ms, payload ~4.5 KB.
- Historical nested findings/NOC rendering measured ~17.47 s; the optimized flow does not execute that path.
- `tests/test-network-tree.R` and `tests/test-network-flow.R` pass.

### Engineering audit and hardening pass (2026-08-24)

#### Performance

- Reduced merged snapshot from ~84 MB to ~19 MB by removing unused
  `ethtool_stats` and duplicate `ssh$inventory` payload (77% size
  reduction, 86% JSON parse time reduction: 5.17s → 0.70s).
- Cached parsed snapshot object in `R/cache.R` keyed on mtime+size,
  eliminating redundant JSON parsing on every 1-second poll.
- Cached `cops_load_clusters()` by file mtime in `R/api_client.R`,
  eliminating 23+ redundant JSON reads per reactive cycle.
- Replaced 575-file per-node JSON reads in inventory UI with the
  already-parsed merged snapshot from `raw_snapshot()`.

#### Rule-Based Notification Creator

- Added an advanced rule builder to `Config > Notifications > Rules`.
  Administrators can now create custom notification rules with
  configurable metric, condition, threshold, duration, scope, severity,
  editable email subject/body, recovery with hysteresis, cooldown, and
  per-rule `Test Rule` that sends through the real mail pipeline.
- Added rule evaluation engine (`R/rule_engine.R`, `R/rule_server.R`,
  `R/rule_ui.R`) using the existing snapshot, outbox, and delivery path.
- Added `notification_rules`, `notification_rule_state`, and
  `notification_rule_events` tables with migration for existing
  notification databases.
- Added automated tests in `tests/test-rule-engine.R`.

#### Rule system hardening

- Fixed rule email not being delivered: `cops-refresh` now runs
  `cops-notify process` after each collection cycle so rule outbox
  messages are actually sent through the configured transport.
- Replaced the fragile per-row JavaScript action buttons with a robust
  selection + action panel (Test Rule, Edit, Duplicate, Enable/Disable,
  Delete with confirmation). Disabled rules are visually marked and
  remain testable; deletion is a soft delete that preserves events and
  delivery history.
- Added explicit condition and email status columns plus a detail panel
  showing rule state, latest events, and latest outbox deliveries with
  transport, attempts, and errors.
- Reworked `Test Rule` to use the real rule evaluator with a synthetic
  matching node, create a `test_mode` event, render the configured
  templates, and pass the message through the real outbox/mail
  pipeline, forced to `<COPS_ADMIN_EMAIL>`. Added `test_mode` columns to
  `outbox` and `notification_rule_events` and suppressed test messages
  from production recipient groups.
- Added `R/metric_registry.R` with a metadata-driven metric catalog.
  The registry includes CPU, memory, GPU, storage, filesystem,
  network, BMC sensors, power/PSU, SEL, availability, and Slurm
  metrics used by notification rule evaluation.

#### Bug fixes

- Fixed inventory UI crash caused by `ssh_host` schema mismatch between
  `R/rack_config.R` (11 columns) and `R/inventory_validator.R` (12
  columns). `nzchar(NULL)` returned `logical(0)`, crashing `if`.
- Fixed notification recovery events not being stored in the database.
  Recovery events were created but never persisted via
  `cops_notify_store_event`, so the events table never showed them as
  resolved.
- Fixed `cops_send_email_mailx`: the `"<"` argument was rejected by
  `cops_safe_process_run`'s shell metacharacter guard, making mailx
  delivery impossible. Now uses the `stdin` parameter.
- Fixed SQLite concurrent write risk: changed `BEGIN TRANSACTION` to
  `BEGIN IMMEDIATE` in `cops_notify_process_snapshot`.
- Fixed a stale notification test that expected a placeholder administrator
  instead of the configured test recipient.

#### Security

- Added `cops_constant_time_eq()` for constant-time token comparison
  to prevent timing attacks on enrollment token verification.
- Removed master key from environment variable. `cops_auth_init()` no
  longer calls `Sys.setenv(COPS_MASTER_KEY=...)`. The key is loaded
  on demand from `<COPS_MASTER_KEY>` (mode 0600).
- Standardized login error messages to "Authentication failed" to
  prevent username/account enumeration.
- Added `cops_sanitize_recipient()` to strip CR/LF from email addresses,
  preventing email header injection in notification delivery.

#### Refactoring

- Removed 430 lines of dead report code from `R/report.R`
  (`cops_report_build`, `cops_report_html`, and all section builders).
  These were superseded by the Quarto-based report pipeline.
- Added Quarto installation check in `cops_report_render()` before
  attempting to render.
- Consolidated 4 duplicate safe extraction helper implementations
  (`cops_rep_or`, `cops_rd_or`, `cops_lc_or`, `cops_rec_or`) into shared
  `R/utils.R` with `cops_safe_or()` and `cops_safe_num()`.

#### Sanity checker fixes

- BMC map duplicate IP check now understands the t-prefix convention
  (cpu-legacy-01/cpu-node-01 share a physical BMC).
- Cross-node BMC duplicate check excludes 0.0.0.0 placeholder.
- R package dependency check excludes `::` matches inside string
  literals (was matching "SSH::" and "BMC::" in notification
  fingerprints as false package names).
- Branch name check is case-insensitive.
- GitHub remote check inspects origin URL for github.com.

### Production hardening and operations audit (2026-08-24)

- Added `bin/cops-sanity-check` for repository, configuration, security, services,
  and connectivity validation.
- Added `R/recommendations.R` as a centralized, evidence-backed recommendation engine.
- Added `R/report.R` and `R/report_ui.R` for a cached-only Data Center Report export
  with executive summary, inventory, CPU, memory, GPU, storage, network, BMC, Slurm,
  SEL, and recommendations.
- Added `R/sel_library.R` for offline SEL interpretation.
- Added `bin/cops-sel-archive` and wired it into `bin/cops-sel-live` so SEL events are
  archived to `<COPS_SEL_ARCHIVE_DIR>/<hostname>/<timestamp>/` before any clear.
- Added `R/docs_ui.R` and a **Config > Documentation** tab for local, offline docs.
- Added `docs/user-guide.md` role-based operator/administrator/developer guide.
- Added `deploy/systemd/cops-hpc-ops-shiny-dev.service` for an isolated development
  instance on `127.0.0.1:3839`.
- Created `development` and `production` Git branches.

### Network Topology tab (2026-08-24)

- Added a new main **Network Topology** tab to `app.R`.
- New `R/network.R` provides the data model and analysis engine:
  - CIDR math for IPv4/IPv6 using `ipaddress` with a manual IPv4 fallback.
  - Subnet discovery and grouping from real OS `ip address` data.
  - Interface normalization, classification (HPC, Management, BMC, Storage, Bond, Bridge, VLAN, Unknown), and provenance.
  - Network health findings: duplicate IP, duplicate MAC, down interfaces, MTU mismatches, missing default routes, missing BMC, and multi-homed nodes.
  - `visNetwork` node/edge generation with subnet grouping and multi-homed node support.
  - Text report export.
- New `R/network_ui.R` renders the tab:
  - Overview dashboard cards with node/reachability/subnet/interface counts.
  - Toolbar with search, subnet, node, and classification filters plus CSV/JSON/Report downloads.
  - Sub-tabs: interactive topology, SVG network infographic, Subnets, Interfaces, Routes, BMC, and Health/Findings tables.
  - Tables use `DT` with sorting, search, filtering, and CSV export.
- Extended `COPS_SSH_PROBE` in `R/collect.R` to collect:
  - `ip -j -d link`, `ip -j neigh`, `bridge -j link/vlan`, `/proc/net/bonding/*`,
    `nmcli -t device show`, `/etc/resolv.conf`, `hostname -f`, and `lldpcli show neighbors -f json`.
- Extended `cops_parse_ssh_inventory()` and `cops_merge_collection()` to store a new `network` record and enrich `nics` with `link_type`, `parent`, `master`, `vlan_id`, `bridge`, `bond`, `bond_slaves`, `lldp`, DNS, and FQDN.
- Added `library(visNetwork)` and `library(ipaddress)` to `app.R` and wired the new tab into the main `tabsetPanel`.
- Validated `app.R parses OK`, `tests/test-collection.R`, and single-node collection on `cpu-legacy-01`/`cpu-node-01`.

### Live CPU telemetry and topology detail callouts (2026-08-23)

- Added `R/telemetry.R` for live, lightweight node telemetry.
  - CPU: parses per-logical-CPU utilization from two one-second-apart `/proc/stat` snapshots.
  - NIC: samples `ethtool -S` twice and reports per-interface RX/TX rates and errors.
  - Telemetry runs in a background `processx`/`Rscript` child so `ssh::ssh_connect` and
    `ssh_exec_internal` cannot block the Shiny HTTP event loop.
  - Maps logical CPUs to physical cores using `/proc/cpuinfo` and `cpuinfo_max_freq`.
  - Detects SMT, aggregates package-level usage and frequency, and looks up package
    temperature from BMC SDR data.
  - Renders a per-physical-core heat map in the topology detail callout.
- Added `R/topology_detail.R` with click-to-zoom detail renderers for chassis, CPU,
  DIMM, drive, GPU, NIC, PSU, and fan components.
  - Each renderer shows source/provenance labels, sensor bars, and health checks.
  - CPU detail displays live per-core tiles with utilization and frequency.
  - Drive detail includes physical drive list plus `/proc/mdstat` software RAID arrays.
- Updated `R/topology.R` to attach component metadata (`data-id`, `data-type`, etc.)
  to every SVG group and dispatch click events to `app.R`.
- Updated `app.R` to keep `topo_selected` state, render the detail callout, and poll
  live CPU telemetry every 2 s with SSH session reuse and `invalidateLater`.
- Added `www/topology.css` styles for callouts, zoomed SVG, sensor cards, and
  temperature/utilization bars.

### Node dependency bootstrap (2026-08-24)

- `COPS_SSH_PROBE` now starts with `COPS_NODE_DEPS_PROBE`.
- The bootstrap detects the OS brand from `/etc/os-release` and the hardware vendor
  from DMI, then uses the local package manager to install missing tools.
- Tools covered: `dmidecode`, `lscpu`, `lsblk`, `lspci`, `ip`, `ethtool`, `sensors`,
  `smartctl`, `nvme`, `mdadm`, `lshw`, `cpupower`, `turbostat`, and brand-specific
  packages for Dell (OMSA/PERCcli), HPE (SSACLI), and Supermicro (SUM).
- If a tool is already installed, `command -v` returns and the package manager is
  never invoked.
- SSH collection timeouts were raised to 240s so the first-install pass can
  complete without the worker or `pdsh` killing the session.

### Richer SSH inventory probe and parser (2026-08-23)

- Extended `COPS_SSH_PROBE` in `R/collect.R`:
  - `dmidecode -t 7` (cache sizes), `lsblk -J -O` (drive model, serial, media, protocol),
    `ethtool -S` per interface, `sensors` (best-effort), and `/proc/mdstat`.
- Fixed `cops_inv_sub()` to stop one character before the next marker, preventing
  JSON parse failures on `lsblk` output.
- `cops_parse_ssh_inventory()` now extracts:
  - CPU: microcode, signature, voltage, and L1/L2/L3 cache from DMI.
  - Memory: serial, rank, form factor, configured speed/voltage, and ECC.
  - Drives: size in GB, model, serial, media type (HDD/SSD/NVMe), protocol (SATA/SAS/NVMe).
  - RAID: list of `md` arrays, levels, member devices.
- `cops_normalize_inventory()` passes these through and `cops_detail_*()` renderers now
  display the richer fields.

### SOL / Open Console (2026-08-20)

- `R/api_client.R` `cops_sol_start()` now waits 1 s after creating the tmux
  session and re-checks `tmux has-session`; if `ipmitool sol activate` exits
  immediately because the BMC is unreachable or the credentials are wrong the
  function fails fast instead of opening a dead pop-up.
- `R/api_client.R` `cops_sol_stop()` now sends the `~.` escape sequence to the
  running `ipmitool sol` process inside the tmux pane.  `~.` makes `ipmitool`
  exit the SOL session and sends the BMC a Deactivate Payload command, so the
  serial port is freed without needing a second IPMI session.  The tmux
  session is then killed.  Verified end-to-end on `aisc02`: the pop-up starts,
  streams the operational banner, and disconnects cleanly without Shiny
  restarts.

### Head/infrastructure node UI (2026-08-20)

- `R/api_client.R` `cops_is_head_node()` checks `clusters.json` for configured
  `head_node` and `login_node` hosts.
- `R/node_ui.R` no longer renders the **Drain node** / **Resume node** buttons
  for head/infrastructure nodes, and `cops_node_power_control_allowed()` allows
  IPMI power control for those nodes regardless of Slurm state.
- `R/api_client.R` `cops_slurm_maintain()` rejects drain/resume on head nodes
  and `cops_ipmi_power()` permits power actions for them.
- `R/api_client.R` `cops_ssh_term_start()` now uses the merged cache `high_bw`
  as the SSH target instead of blindly calling `cops_slurm_name()`.  This fixes
  `<COPS_SLURM_HEAD_EXAMPLE>` → `cluster-at01` and `gpu-node-01` → `gpu-node-01t` mismatches.  It also
  waits 1.5 s after creating the tmux session and fails fast if the SSH
  session has already exited, so the pop-up does not stay blank.
- `app.R` `input$sol_open_ssh` closes the pending SSH terminal pop-up on start
  failure and shows an error notification.

### Add-rack crash (2026-08-20)

- `R/rack_config.R` `cops_kind_from_type()` now treats `NA` type or device
  values as empty strings, so `inv_frame` and rack loading no longer error
  on placeholder/blank inventory rows.
- `app.R` `inv_frame()` coalesces all `NA` CSV cells to empty strings after
  reading `racks.csv`, preventing `!nzchar()` checks and `grepl()` calls from
  failing on missing values.

### Rack type colours (2026-08-20)

- `R/rack_ui.R` `COPS_TYPE_COLOURS` now includes `smp`, `rds`, and `custom`.
- `R/rack_ui.R` `cops_ru_device()` now uses `slot$node_class` as the type-colour
  fallback when a cache node is not available, instead of `slot$kind` which
  collapses CPU, GPU, and SMP to generic `server`.
- `R/rack_ui.R` slot body background is now `!important` so the hardware-type
  colour remains visible even when the `cops-slot-nodata` hatching class is
  applied (e.g. `ondemand01` as a head node without live Slurm data).
- `app.R` rack type legend now includes `SMP`.
- `R/rack_ui.R` `cops_slot_appearance()` now shows a protocol badge for
  `not_collected` metrics: `[SSH]` when the node is SSH-reachable, `[BMC]`
  when the BMC has a known power state, and `[OFFLINE]` otherwise, replacing
  the generic `NOT COLLECTED` text.

### One-button FETCH DATA (2026-08-20)

- `app.R` Config page now has a single **FETCH DATA** button in place of
  `Initiate`, `Fetch Missing Data`, and `Test Connection`.
- `bin/cops-fetch-missing` now accepts `-v` / `-vv` and runs the merged flow:
  IPMI test to one BMC, then IPMI, SSH, and Slurm collection in that order,
  writing per-source status to `config/fetch_status.json` and detailed `-vv`
  output to `config/fetch_status.log`.
- `app.R` `cfg_fetch_progress` progress bar now displays the latest log line
  as text inside the bar, updating dynamically as the collection runs.
- Real-time node-by-node progress: `R/collect.R` tracks per-node states and
  writes `config/fetch_progress_summary.json`; `app.R` renders an animated
  progress bar, live active-node list, summary statistics, latest finished
  node, and a scrolling activity feed.

### Slurm drain state (2026-08-20)

- `R/collect.R` now maps any `scontrol` state that contains `DRAIN` to the
  same long state `sinfo` uses: `DRAINING` while jobs are still running and
  `DRAINED` once the queue is empty.  This covers both `State=DRAIN` and
  compound states such as `MIXED+DRAIN`, `IDLE+DRAIN`, and `ALLOCATED+DRAIN`.
  `DOWN` and `FAIL/FAILING` keep precedence, and the `DRAIN` flag is dropped
  from the rendered label so the rack view and node badges show one effective
  state.  Verified against `siall` output from `<COPS_SLURM_HEAD_EXAMPLE>` and `<COPS_SLURM_HEAD_EXAMPLE>`:
  `aiscii01` is now `DRAINING` in the merged cache.

### Inventory cache synchronization (2026-08-20)

- Expanded post-merge `cops_update_inventory_facts()` synchronization from
  cluster/status only to all non-secret routing and BMC identity facts:
  `cluster`, `high_bw`, `low_bw`, `bmc_ip`, the **actual matched profile
  username**, and `bmc_check`. Passwords and profile IDs remain exclusively
  in `<COPS_BMC_CREDS_FILE>` and never enter inventory/cache/browser
  data.
- IPMI collection resolves the successful credential profile to its username
  in one password-free helper call, so inventory now records `admin` for
  `aisc01–04`/`dgx001` and `root` for `aiscii01`/cradles instead of a stale
  default username.
- Inventory Config UI watches the canonical `racks.csv` mtime and automatically
  refreshes after merge; no browser reload is required.
- Unchanged cache facts no longer rewrite `racks.csv`, avoiding mtime churn and
  unnecessary rack/config re-renders on fast Slurm cycles.
- Verified current inventory has zero BMC IP/user/check mismatches against the
  latest merged cache.

### Collection reliability and speed (2026-08-20, afternoon)

- **BMC-unreachable nodes are no longer invisible to SSH collection.**
  SSH validation now covers `power=on` PLUS `power=bmc_unreachable`/`unknown`
  nodes; only explicit `power=off` is excluded.  A broken or misconfigured
  BMC (e.g. `aisc01–aisc04`, whose iDRACs reject IPMI sessions) no longer
  hides a running node: `aisc02` now reports OS, kernel, filesystems, and all
  8 GPUs while its BMC remains correctly marked `bmc_unreachable`.  SSH
  success never rewrites the IPMI power state, and reachable node count rose
  from 280 to 295.
- **IPMI detail pass ~29% faster** (138.5 s → 99.4 s for 346 BMCs): replaced
  the `sensor list` full-repository walk (~16 s on iDRAC7/8) with
  `sdr type temperature` (~2 s), and raised `ipmi.max_workers` 24 → 64.
  `cops_ipmi_temperatures()` now parses both output formats and skips
  no-reading/disabled rows.
- **Merge ~40% faster** (17.3 s → 10.3 s): each node record is serialized
  once and the JSON string is reused for both `nodes/<host>.json` and the
  combined `merged/all.json` (re-serializing everything in a second
  `toJSON()` was 86% of merge time); `clusters.json` is no longer re-read
  per node.
- **In-band head-node fallback restricted to `power=on` nodes** whose direct
  SSH failed.  Running it serially for every dead BMC-unknown node added
  ConnectTimeout seconds per node to each sweep.
- `ssh.max_workers` raised 32 → 64; pdsh wall-timeout headroom increased so a
  straggler wave is never killed mid-output.
- Tests: sdr-type temperature parsing, BMC-unreachable + SSH-reachable
  collection, power preservation, and eligibility gating.

### Frontend / Access Architecture (2026-08-20)

- Established `<COPS_FND>` as the official COPS Frontend / Access Layer and
  `http://<COPS_FND>:<COPS_SHINY_PORT>/` as the official COPS endpoint.
- Documented the three-layer architecture (<COPS_FND> frontend → <COPS_MGMT>
  application/operations → managed infrastructure) in README, HANDOVER,
  AGENTS, and `docs/architecture.md`.
- Restricted the COPS Shiny listener on `<COPS_MGMT>` to `127.0.0.1:<COPS_SHINY_PORT>`
  (was `0.0.0.0:<COPS_SHINY_PORT>`); verified with `ss -lntp`.
- Removed direct COPS browser exposure on <COPS_MGMT>: the local nginx proxy on
  port 80 was stopped and disabled (conf kept as
  `/etc/nginx/conf.d/cops-hpc-ops.conf.disabled`).
- The reverse SSH tunnel remains initiated by `<COPS_MGMT>` toward `<COPS_FND>`
  (`cops-hpc-ops-tunnel.service`); the remote forward now binds
  `127.0.0.1:<COPS_TUNNEL_HTTP_REMOTE_PORT>` on <COPS_FND> (was `0.0.0.0:<COPS_TUNNEL_HTTP_REMOTE_PORT>`), so the raw tunnel port
  is no longer publicly reachable — only nginx `:<COPS_SHINY_PORT>` is.
- Added `deploy/systemd/cops-hpc-ops-tunnel.service` to the repository.
- Removed the obsolete COPS passwordless `<COPS_FND> -> <COPS_MGMT>` SSH key from
  <COPS_MGMT>'s `authorized_keys` (verified key auth now denied; timestamped
  backup kept). Trust direction is `<COPS_MGMT> -> <COPS_FND>` only.
- Restricted the tunnel key on <COPS_FND> with
  `no-agent-forwarding,no-X11-forwarding`; verified the tunnel restarts and
  the endpoint (HTTP 200) and WebSocket upgrade (101) still work end-to-end.
- Kept IPMI, pdsh, Slurm, cache, merge, tmux, and SOL operations on
  `<COPS_MGMT>`; <COPS_FND> runs no collectors and is not a jump host.

### Collection hardening (2026-08-20)

- **Kernel version collected**: the SSH probe now runs `uname -r` and the
  merge surfaces it as `hardware$kernel` (the node drawer displayed a Kernel
  field that previously had no collector).
- **Optional tools guarded**: `nvidia-smi`, `systemctl`, and `ip` in the SSH
  probe are wrapped in `command -v` checks so minimal images degrade
  gracefully instead of emitting errors.
- **Per-target pdsh grouping** (`cops_group_pdsh_lines()`): remote stdout,
  remote stderr, and pdsh transport errors (`pdsh@host: target: ...`) are all
  folded into the correct target's record, so per-node failures keep their
  error text for classification (authentication_failed, timeout,
  unreachable) and one bad node never contaminates another's telemetry.
- **Collector durations**: IPMI, SSH, and Slurm `done` state messages now
  include elapsed seconds alongside success/failure counts.
- **`exec_local()` fix**: `timeout` is no longer passed with `wait=FALSE`
  (R's `system2` rejects that combination — "Timeout with background running
  processes is not supported"), eliminating intermittent SOL/terminal errors.
- **Tests expanded** (`tests/test-collection.R`): kernel parsing, pdsh
  per-target grouping (including one-bad-host-among-many), grouped-error
  classification, and Slurm effective display state precedence
  (`MIXED+DRAIN`→`DRAIN`, `DOWN+DRAIN`→`DOWN`, `MIXED+PLANNED`→`MIXED-`,
  `MIXED+RESERVED`→`RESERVED`).

### Added

- **SVG infographics and graphical abstracts** — 7 dark-theme SVG diagrams in
  `docs/infographics/`: feature overview, architecture topology, data
  collection flow, rack/node UI, GPU monitoring, security model, and console
  flow. All render inline on GitHub.
- **Mermaid sequence diagrams** — 9 interactive sequence diagrams added to 7
  docs: SSH terminal connection, full collection sequence, drawer open, power
  control with drain interlock, IPMI collection fan-out, SOL console lifecycle,
  GPU data collection, authorization check, and collector fan-out.
- **Infographics index** — `docs/infographics/README.md` with design system
  reference and usage map.

### Fixed

- **SSH terminal connection** — three bugs prevented the SSH terminal from
  working:
  - Wrong route: SSH terminal went through the Slurm head node via ProxyJump.
    Corrected to go through `<COPS_MGMT>` (OOB host), matching the SSH collector
    and SOL console topology: `<COPS_FND> → <COPS_MGMT> → compute node`.
  - No ProxyJump: the original command `ssh head_node compute_node` ran
    `compute_node` as a command on the head node instead of a second SSH hop.
    Fixed with `-J` (ProxyJump) through `<COPS_MGMT>`.
  - `bash -c` quoting: wrapping the SSH command in `bash -c '...'` caused shell
    quoting issues that killed the tmux session immediately. Fixed by passing
    the SSH command directly to `tmux new-session`.
  - Added `StrictHostKeyChecking=accept-new` for compute nodes on private
    networks (auto-accepts new keys, still rejects changed keys).

### Changed

- **Documentation terminology** — replaced "xCAT-managed" with "out-of-band
  managed" in `README.md` and `HANDOVER.md`. Factual "no xCAT" references in
  `docs/rack-view.md` and `docs/configuration.md` retained intentionally.

### Fixed

- **Node drawer flickering** — rapid flashing caused by tab-restore feedback
  loop. Tab restoration now reacts only to `node_data()` changes; `current_node()`
  set once after resolving; removed CSS opacity transition on modal tab content.

### Improved

- **GPU progress bar text overlay** — value text moved from inside the fill
  element to an overlay sibling, preventing clipping when fill is narrow.
- **Responsive GPU layout** — bars resize correctly; labels, values, and bars
  constrained within container margins.
- **Badge consistency** — unified visual system across GPU, Overview, and GPU
  Test tabs.

### Added

- **Nginx + systemd deployment on <COPS_MGMT>** — Shiny and refresh loop managed
  by `systemd`, exposed on port 80 behind `nginx` with WebSocket support.
- **SSH remote tunnel to <COPS_FND>** — persistent `ssh -R` tunnel managed by
  `cops-hpc-ops-tunnel.service`; `<COPS_FND>:<COPS_SHINY_PORT>` proxies to
  <COPS_MGMT> Shiny with no `hpcmgmt` URL in the end-to-end browser path.
- **In-band SSH fallback through Slurm head nodes** — when direct <COPS_MGMT> →
  compute-node SSH fails, `cops_collect_ssh()` retries through the node's
  cluster head node using the cached Slurm `scontrol` node-to-cluster map.
- **SSH banner and host-key warning suppression** — `connect_remote()` sinks
  stdout/stderr during `ssh_connect()` to prevent CWRU banners and changed-key
  warnings from polluting the app console.
- **Rack-view DRAIN/DRAINING/DRAINED colour** — `modes$slurm$label` now
  includes the `+DRAIN` flag; `R/rack_ui.R` already mapped the variant to the
  maintenance colour `#8A6D1F`.
- **SSH `id_rsa` key priority** — `COPS_DEFAULT_SSH_KEYS` order changed so
  the established `id_rsa` is used before a newly-generated `id_ed25519` for
  head-node authentication.

### Changed

- **Slurm collection parallelism and batching** — `cops_collect_slurm()` now
  runs the three clusters in parallel with `parallel::mclapply` and batches
  all five scheduler commands into one SSH session per cluster, reducing
  collection time from tens of seconds to ~2.5 s.
- **Slurm freshness window** — raised to 120 s so healthy Slurm records are
  not marked stale between fast refresh cycles.
- **SSH known_hosts pre-clean** — `cops_validate_powered_on_ssh()` removes
  stale keys for the full powered-on target set before the parallel fanout
  instead of per-node, eliminating file-lock contention and 4–5 minute sweeps.

### Fixed

- **SSH HOST_KEY_ERROR for reimaged nodes** — `ssh-keygen -R` pre-clean
  lets `StrictHostKeyChecking=accept-new` re-enrol changed compute-node keys.

---

## [1.0.0] - 2026-08-19

### Added

- **COPS v1.0.0 release** — project renamed to COPS (Cluster Operations
  Platform & Services). `VERSION` file, README rewrite with badges and TOC,
  13 documentation files, CHANGELOG, security review, repo cleanup.
- **Interactive CPU/GPU diagrams** — visual hardware state representation:
  - GPU PCB top-down view (die, VRAM modules, fan, PCIe fingers, power connector)
  - CPU package diagram with per-core color-coded utilization grid
  - Diagrams integrated into Overview and GPU tabs
- **SSH terminal** — detachable SSH terminal pop-up for interactive shell
  access to compute nodes via ProxyJump through cluster head node.
- **Detachable SOL console** — Proxmox-style Serial-over-LAN terminal in a
  pop-up window, backed by node-keyed tmux sessions (`cops-sol-{node}`).
  - SOL deactivation before activation (dedup)
  - `IPMI_PASSWORD` env + `-E`, never `-P`
  - Node-keyed tmux sessions survive browser closure
  - Explicit disconnect tears down tmux and deactivates SOL
  - Inline SOL console removed in favor of detached popup
- **Enter-to-send console input** — typing plus Enter replaces Send button;
  Ctrl+C sends `C-c`; Escape sends `Escape`; `tryCatch` guards all tmux calls.
- **IPMI-first collection architecture** — strict power-based SSH targeting:
  IPMI power discovery → power classification → SSH only for `power=on` →
  independent Slurm → merge. Unknown/BMC-unreachable never enters SSH target set.
- **R-based collector orchestrators** — `bin/cops-collect` and
  `bin/cops-fetch-missing` rewritten as modular R collectors with IPMI/SSH/Slurm
  sources and independent state files.
- **Collection performance optimizations**:
  - One SSH session per node (single-session probe + telemetry)
  - Throttled progress writes (~350ms cadence, not per-node)
  - Bounded SEL (`elist last 50`) with `bounded=true` and `window` fields
  - Both `sdr list` and `sensor list` collected (different field shapes)
  - `xargs -P 24` for IPMI, `xargs -P 32` for SSH parallelism
- **Real-time progress tracking** for Fetch Missing Data with live UI updates.
- **Comprehensive documentation** — architecture, installation, configuration,
  security, troubleshooting, collectors, data-flow, GPU, IPMI, Slurm, node-viewer,
  rack-view, development, handover.
- **GitHub Actions CI** — R syntax check workflow.
- **`.gitignore`** — rules for credentials, runtime files, and generated data.
- **Handover documentation** for AI agents.
- **Rack-based infrastructure visualization** — physical 42U rack layout with
  RU placement, node type colors, cluster color badges, and dynamic
  power/Slurm state indicators.
- **Node Viewer** — clickable node drawer with 8 tabs: Overview, Slurm, Jobs,
  Sensors, SEL, BIOS/Hardware, Maintenance, and GPU.
- **IPMI/BMC collection** — out-of-band power-state discovery, SDR sensors,
  SEL events, FRU hardware inventory, and MC information via `ipmitool`.
- **SSH-based node collection** — gated OS/hardware telemetry collected only
  from powered-on nodes via a single-session probe.
- **Slurm integration** — `sinfo`, `scontrol`, and `squeue` parsing for node
  state, partitions, allocations, jobs, users, and GRES/GPU allocation.
- **GPU telemetry** — per-GPU `nvidia-smi` metrics: utilization, memory,
  temperature, power, fan speed, clocks, and P-state with visual card diagrams.
- **GPU test interface** — on-demand GPU health checks with progress tracking.
- **Dynamic status badges** — text badges for GPU utilization, memory,
  temperature, power, test status (Pass/Fail/Warning), and node state
  (Available/Busy/Offline).
- **Progress-bar visualization** — labeled bars with inline numeric values,
  responsive sizing, and high-contrast text at all fill levels.
- **Cluster configuration** — add/edit/remove Slurm clusters with display
  name, internal name, head node, and color identity.
- **Out-of-band configuration** — BMC credential profiles with root-only
  storage, `IPMI_PASSWORD` env + `-E` usage, and never `-P` exposure.
- **Data caching and refresh tooling** — atomic merged snapshots, independent
  collector state files, and `bin/cops-refresh` daemon.
- **Fetch Missing Data workflow** — selectively runs only the collectors whose
  data is missing or stale.
- **Drain-aware power control** — IPMI power actions are interlocked behind
  Slurm DRAIN state to prevent scheduling disruption.
- **Audit logging** — all state-changing operations logged to
  `<COPS_AUDIT_LOG>` without exposing secrets.
- **Role-based authorization** — viewer (read-only), operator (drain/resume),
  admin (power, SEL, config) enforced server-side on every mutation handler.
- **Rack inventory CSV** — operator-supplied rack layout with commission,
  edit, and bulk-replace workflows.
- **Rack PDF export** — printable rack layout diagrams (B/W and color).

### Improved

- **Frontend consistency** — unified badge styling, progress bars, and card
  layout across GPU, Sensors, and other dynamic metric sections.
- **GPU metric visualization** — interactive GPU card diagrams with die,
  VRAM modules, fan animation, and PCIe fingers; CPU package diagrams with
  core grids.
- **Responsive progress bars** — value text stays inside containers at all
  fill levels; bars resize correctly on different screen sizes.
- **Data-source separation** — IPMI, SSH, and Slurm collectors are fully
  independent; one failure never blocks the others.
- **Collection reliability** — parallel fan-out via `xargs -P`, throttled
  progress writes, bounded SEL windows, and one-session SSH probes.
- **Node drawer stability** — snapshot-at-open rendering prevents refresh
  flicker; active tab is preserved across cache updates.
- **Documentation** — comprehensive README, architecture docs, installation
  guides, configuration reference, security guide, and troubleshooting.
- **SEL parser enhancements** — improved field mapping and null guards.
- **Inventory schema** — unified to 11-column canonical format with
  hostname-first ordering; migrated to per-node JSON files.

### Security

- Reviewed configuration and repository for exposed credentials.
- BMC credentials stored in root-only file on OOB host, never in source,
  logs, command-line arguments, or browser responses.
- `ipmitool` uses `IPMI_PASSWORD` env + `-E`; `sshpass` uses `-e`.
- Drain reasons validated against shell metacharacters via `cops_validate_drain_reason()`.
- Node names validated by allowlist and trusted inventory before use.
- Authentication enforced server-side; UI visibility is not authorization.
- Audit logging records all mutations without exposing passwords or secrets.

---

## [0.9.0] - 2026-08-17

### Added

- **Password login layer** — server-side `reactiveVal` authentication gate.
- **Cluster configuration UI** — display name + head node only; app discovers
  cluster name via `scontrol show config` through SSH.
- **Cluster color auto-assignment** — before/after naming convention for
  node name normalization.
- **OOB management node support** — `<COPS_MGMT>` recognized as OOB host, not a
  cluster. Empty cluster config = no data (no silent fallback to defaults).
- **Inventory bulk input** — auto-populate text area with current data on
  page load; CSV export with all fields.
- **IPMI Test All** — parallel lanplus test (`-P 100`, 5s timeout); results
  grouped by power state (ON/OFF/FAILED) and node ranges in OK/FAIL tables.
- **Cluster display names** — preserved capitalization (Cluster C, not Cluster C);
  used in dropdown, cluster mode, inventory, and rack color coding.
- **Config page layout** — rearranged: Inventory → OOB IPMI → Clusters.
- **Page flash fix** — content hash + smoother polling.

### Fixed

- **Data-pipeline and crash bugs** found in full-stack review.
- **Add Cluster crash** — backslash continuation broke SSH command.
- **Slurm cluster filter** — coerce cluster values to character; include all
  cluster values from node data.
- **Config tab crash** — `cl$name` → `cl_name` in unconfigured cluster rows.
- **Cluster remove/re-add** — re-register buttons after config changes.
- **Rack view** — deduplicate CSV entries causing short racks; uniform rack
  widths via CSS `width:100%`.
- **Fresh install** — CSV corruption, parallel lanplus, dual password issues.
- **Apply Inventory crash** — restore clean `racks.csv`.
- **Test All** — pipe node list via SSH stdin; fix parsing and display names.
- **Lanplus** — `system2` quoting, PATH, credential reading fixes.

---

## [0.4.0] - 2026-08-16

### Added

- **App rename** — UECH RCCI Out-of-Band Management & Network Dashboard.
- **Rack layout PDF export** — multiple iterations:
  - Dark theme matching website
  - 4-page landscape matching web grid layout
  - 10 racks per page in 5-column grid
  - R `grid` PDF from `racks.csv` (replaced wkhtmltopdf)
  - Equal 1U height, highlighted server slots
  - U number positions aligned to RU center
  - Professional black background, Slurm legend, larger fonts
  - Mode-aware legend in rack PDF
  - B/W PDF export button for ink-saving printing
- **Hardware Issues tab** — rebuilt as data-center-wide SEL list:
  - Repeat SEL column
  - Collapse identical SEL alerts into single rows with date intervals
  - Split Time interval into From and To columns
  - Widen SEL table columns for horizontal scroll
  - Refresh and Clear All SEL buttons (live, not cache)
  - Always show buttons even when no events
- **Rack management** — add and remove racks (KH) from the Racks toolbar.
- **Commission/edit modals** — hostname, rack, RU, height, cluster, type;
  unified with new type dropdown; all rack records editable.
- **Button styling** — unified to match Slurm mode button style.

### Fixed

- **Hardware Issues event count** and null guards hardened.
- **Hardware Issues buttons** not visible (CSS `margin-left: auto` missing).
- **Log area reset filter** — stopped filtering out Log area reset events;
  then re-added filter to hide noise; then fixed again to show events.
- **SEL field mapping** and subscript out of bounds in live collector.
- **Slow Clear All SEL** — use real node list, skip full refresh cycle.
- **Rack PDF** — use direct coordinates instead of nested grid viewports.

---

## [0.3.0] - 2026-08-16

### Changed

- **IPMI-native pdsh collection** — switched from xCAT commands to IPMI-native
  pdsh collection; fixed rack rendering and console.

---

## [0.1.0] - 2026-08-14

### Added

- **Shiny operations console frontend** (Phase 1, read-only) — initial
  read-only dashboard for HPC cluster operations.
