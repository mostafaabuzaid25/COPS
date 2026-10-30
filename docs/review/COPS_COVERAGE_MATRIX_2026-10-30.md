# COPS Software-Wide Coverage Matrix — 2026-10-30

Review stream: **Stream D — software-wide review + performance evidence**.
Repository: `/opt/COPS`, branch `main`, HEAD `0a661ff277d82499d8ccde577428bc9f081792a3`.
Method: read-only static audit + synthetic-fixture performance measurement. No
source, test, or infrastructure changes were made. Production service on
`127.0.0.1:3838` was observed read-only (`GET /` → 200 login page;
`GET /api/v1/jobs` unauthenticated → **401** — API boundary live-enforced).

Status vocabulary: `IMPLEMENTED` (wired end-to-end, evidence in code),
`TESTED` (implemented + automated test coverage located), `NOT VERIFIED`
(surface exists but coverage/trace could not be confirmed), `BLOCKED`
(verification could not be attempted under the review constraints).

---

## 1. Measured inventory-mutation performance

Command (executed twice in this session; second run completed all scales):

```
cd /opt/COPS && Rscript --vanilla tests/test-inventory-mutation-perf.R
```

Environment: `Rscript --vanilla`, primary checkout; the test seeds isolated
fixture paths (`COPS_AGENT_REGISTRY`, `COPS_COLLECTION_DIR`, `COPS_AUDIT_LOG`,
`COPS_BASE`, temp `racks.csv`) — no production state touched.

| scale | frame path (`cops_inventory_mutate`) | fast path (`cops_inventory_mutate_asset`) | speedup (median) | budget |
|---|---|---|---|---|
| 500 assets | 56,237.0 ms (1 rep) | median 85.0 ms, p95 431.0 ms, max 431.0 ms | 661.6× | n/a |
| 2,000 assets | 299,940.0 ms — hit ~300 s elapsed cap | median 258.0 ms, p95 328.0 ms, max 328.0 ms | 1162.6× | median ≤ 300 ms PASS; p95 ≤ 1,000 ms PASS |
| 10,000 assets | skipped by harness — quadratic baseline impractical | median 1,182.0 ms, p95 1,228.0 ms, max 1,228.0 ms | n/a | n/a |

Correctness gates inside the benchmark (targeted-row placement, projection
agreement vs whole-frame result, settled `csv_sync_events`) all passed:
`inventory mutation benchmark: OK`.

Sub-timings (lock/resolve/expected-check/transaction/projection/outbox/export):
**not emitted by the harness** — the test reports aggregate median/p95/max
only. The internal stages are visible in `R/inventory_live_sync.R:954-1262`
(fixture guard → file lock w/ timeout → registry DB + `on.exit` close → busy
timeout → target resolution → expected-value/live-bound checks → single txn
covering asset + placement + projection + outbox + export enqueue). No
per-stage timings exist to report; reported as unavailable rather than
inferred.

Fast-path contract confirmation:

```
cd /opt/COPS && Rscript --vanilla tests/test-inventory-fastpath.R
→ "inventory fast-path mutation tests: OK"  (ok=TRUE, conflict=character(0), placed=TRUE, changed=TRUE)
```

---

## 2. Coverage matrix

Column meanings: `entry point` = nav/control that reaches the surface;
`producer` = server renderer/function; `persistence` = durable store;
`API` = HTTP route or agent call; `cache/worker` = reactive cache, poll, or
async job; `permission` = capability gate(s) — `cached` = session cache,
`fresh` = re-check at execution, `svc` = service/API-layer check;
`UI consumer` = the widget/client that renders it.

| surface | entry point | producer | persistence | API | cache/worker | permission | UI consumer | tests | finding | status |
|---|---|---|---|---|---|---|---|---|---|---|
| Racks workspace | Nav tab `Racks` → `cops_racks_workspace_ui()` (`app.R:418-457`) | `output$rack_view` + `rack_layout()` reactive `R/app_server.R:1113-1119`; merge in `view_data()` (~1140-1171) | `config/racks.csv` via `cops_load_local_racks`; placement truth in registry `rack_placements` + `inventory_rows` via `cops_inventory_mutate_asset` + `csv_sync_events` outbox (`R/inventory_live_sync.R:954-1262`) | `/api/v1/racks`, `/api/v1/inventory` (`R/http_api.R`) | `layout_trigger()` invalidation; `view_data` bindCache keyed on snapshot+layout+caps | `racks:view` fresh for downloads; `*` for rack add/remove, `edit_ru`, PDU bays; `inventory:commission` for commission | rack grid UI (`R/rack_ui.R`, `R/racks_workspace_ui.R`) | `test-racks-workspace-ui.R`, `test-rack-pdu.R`, `test-rack-placements.R`, `test-inventory-fastpath.R`, `test-inventory-mutation-perf.R` | F3 (open node drawer keeps stale rack/RU after `edit_ru_save`) | TESTED |
| Rack RU edit modal | `edit_ru` buttons in rack cells | `observeEvent(input$edit_ru_save)` `R/app_server.R:2461-2560` | registry txn → placement + projection + outbox → `racks.csv` export; honest warn when export fails | — | `layout_trigger+1` re-reads racks.csv → `view_data` → re-render | `*` fresh via `cops_guard_capability` | modalDialog | covered via inventory mutation tests | — | TESTED |
| Rack PDU bay modal | vertical PDU slot click → `rack_pdu_edit` | `observeEvent(input$rack_pdu_save)` `R/app_server.R:1885-1908`; reset flow 1910-1934 | `cops_save_rack_pdu_slot` sidecar (verified PDU placement) | — | `rack_pdu_trigger+1` | `*` cached at open, `*` fresh at save/reset + browser confirm nonce | modalDialog | `test-rack-pdu.R` | — | TESTED |
| Rack commission modal | `rack_commission` control | `commission_open`/`commission_run` → `cops_inventory_mutate_asset` | same canonical inventory txn | — | async + `layout_trigger` | `inventory:commission` cached at open, fresh at run | modalDialog | `test-inventory-fastpath.R`; `cops-ui-verify` scenario (not run — integrator owns it) | — | IMPLEMENTED |
| VMs tab | Nav tab `VMs` → `output$vms_body` `R/app_server.R:206-209` | `cops_vms_workspace_ui()` (`R/vm_ui.R`); host VM data via `cops_svc_vm_list` `R/services/vm_service.R:12-27` | none (live agent query) | agent `GET /api/v1/vms` over mTLS (`cops_vm_agent_url`) | — | `vm.read` svc check; `vm.control` svc check for start/shutdown/stop/reset | VM board (`vm_ui.R`) | `test-mission-control-vm-table.js` (browser), `test-agent-ui.R` | no Shiny VM lifecycle controls found — control ops reachable only via service/API layer | TESTED (read surface) |
| Clusters tab | Nav tab `Slurm`/`Clusters` → `output$slurm_body` `R/app_server.R:210-216` | `cops_clusters_workspace_ui()` (`R/clusters_ui.R`); cluster cards | snapshot + Slurm/collector state | collector/exporter routes | tab-lazy render (`req(main_nav)`) | snapshot filtered by `cops_filter_snapshot_for_capabilities`; cluster-scoped `cluster:<name>:view/operate` in read models | cluster cards UI | `test-clusters-ui.R` | — | TESTED |
| Users & Workloads tab | Nav tab `Workloads` → `output$workload_body` `R/app_server.R:221-227` | `cops_workload_ui/server` (`R/workload_ui.R`); workload svc | workload store + findings DB | `/api/v1/workloads/*` | lazy mount on first activation | `workload:view` cached at render; granular perms in `/api/v1/workloads` matrix | workload module UI | `test-workload-policy.R`, `test-workload-api.R` | — | TESTED |
| User directory modals (profile/reputation/warnings) | workload row/user actions | `R/user_ui.R` + user svc | user store, reputation, warnings | `/api/v1/users/*`, `/incidents`, `/warnings` | — | `user.profile.view/manage`, `reputation.*`, `user.warning.*` svc-level | modals | `test-user-*.R`, `test-workload-api.R` masked/reveal readers | — | TESTED |
| Hardware Issues tab | Nav tab → `output$issues_view` `R/app_server.R:4808-4823` | `cops_hardware_issues_summary` + `cops_issues_merge_agent`; refresh/clear observers `R/app_server.R:4925-4980` | SEL snapshot; live SEL read/clear via OOB FreeIPMI jobs | `/api/v1/sel*` via sel service | `issues_refresh_trigger`; async journaled SEL jobs | `sensors:view` render; `collection:run` (refresh), `bmc:power` (clear, confirm-gated) | `R/issues_ui.R` | `test-issues-ui.R`, `test-sel-live.R`, `test-sel-oob.R` | F2 (refresh guarded by `collection:run` vs registry `sel.read`→`sensors:view` drift) | TESTED |
| Network Topology tab | Nav tab → `output$network_body` `R/app_server.R:217-220` | `cops_network_tab` (`R/network_ui.R`); model reactives `R/network.R`, `R/network_tree.R`, `R/topology.R`; structural IDs only while tab active `R/app_server.R:1187-1198` | none — read/derived surface; no topology write path found | — | bindCache on structural fingerprints; cold until tab opened | `nodes:view` (render, subnet/node clicks, csv/json/report downloads fresh-checked) | `www/network-topology.js` canvas | `test-network-tree.R`, `test-network-flow.R`, `test-topology-psu.R`, `test-network-report.R` | none found; read-only surface — no persistence leg exists (see trace §4.2) | TESTED |
| Jobs tab | Nav tab → `output$jobs_view` `R/app_server.R:12533-12592` | `cops_jobs_table_ui` + `jobs_api_table` (keyset-paginated API table), detail panel + stream wire | jobs DB (`R/jobs/engine.R`, job store) | `GET /api/v1/jobs` (keyset), `POST /api/v1/jobs/<id>/cancel|retry`, `DELETE` | `reactivePoll` 4 s while rows active; `jobs_selected_trigger` | render `jobs:view`; delete/clear `jobs:manage`; **cancel/retry/install-retry: NONE at Shiny boundary** — see F1 | job table + detail | `test-jobs-engine.R`, `test-job-store-contention.R`, `test-http-api.R`, `test-pagination.R`, `test-p3-scale.R` | **F1 HIGH** | IMPLEMENTED with gap |
| Documentation tab | Nav tab → `output$docs_view` `R/app_server.R:12678+` | docs catalog + markdown render (`R/docs_ui.R`, `R/docs.R`) | `docs/*.md` static files | — | — | view open; `docs_download` `R/app_server.R:12723-12734` has **no capability check** (catalog allowlist bounds content) | docs.js reader | `test-docs.R`, `test-docs-ui.R`, `test-public-docs.R` | F5 LOW | TESTED |
| Config/Administration shell | Nav tab `Config` → `output$config_view` `R/app_server.R:6980-7039` | legacy tabset or `cops_admin_shell_ui()` when `cops_admin_center_enabled()` | site config files (`site.yml`, `security.yml`, `notifications.yml`, snapshot settings) | — | lazy subtab placeholders `cfg_lazy_*` | open: any of `inventory:view`, `auth:audit:view`, `auth:users:view`, `notifications:view/manage`, `*` (cached); per-section fresh guards | config tabs | `test-admin-*.R`, `test-config-ui.R`, `test-mission-control-url-state.js` | — | TESTED |
| └ Infrastructure / Inventory editor | Config → Infrastructure → Inventory | `output$inventory_view` + `cfg_inv_*` observers; row-save staged confirm path | registry via `cops_inventory_mutate_asset` (expected-value + live-bound inside lock) | — | `inv_table_trigger` | `*` / `inventory:commission` fresh at confirm; `agent:profile:manage` for profile set/batch | inventory table | `test-inventory-fastpath.R`, `test-inventory-live-truth.R`, `test-inventory-sync.R` | `inv_batch_confirm` re-checks nonce only — stage used cached `agent:profile:manage`; worker handler `cops_job_run_profile_batch` (`R/jobs/handlers.R:21+`) re-validates inputs but not permission (bounded by stage check + nonce TTL) | TESTED |
| └ Agents (fleet/enrollment/updates) | Config → Infrastructure → Agents | `cops_agent_ui` module (`R/agent_ui.R`); `agent_update_service.R:833-840` perm check | registry + jobs journal | `/api/v1/agents/*`, install/update routes | async journaled updates | `agent:read/enroll/manage/update`, `agent:profile:manage` svc re-checks | agent mgmt UI | `test-agent-*.R` suite, `test-agent-identity.R`, `test_install_modes.R` | — | TESTED |
| └ BMC Credentials | Config → Infrastructure → BMC Credentials | `R/bmc_creds_ui.R` + creds service | cred store file | — | `.obs_seen` dedup `R/bmc_creds_ui.R:104-112` (positive lifecycle pattern) | `bmc:creds:manage` cached + svc | cred table | `test-bmc-creds.R` | — | TESTED |
| └ Collection | Config → Infrastructure → Collection | `cops_config_collection_ui` | collection settings | collector control | — | `collection:*` / `config.admin` | collection UI | `test-collection.R`, `test-collection-lease.R` | — | TESTED |
| └ Backup & Restore | Config → Backup & Restore (`cfg_lazy_backup`) | `R/backup_ui.R` + `cops_call("backup-*")` service | backup manifests + archive dir | service dispatch `cops_call` | `refresh()` reactiveVal re-reads list | `authorized()` cached inside row handlers `R/backup_ui.R:132` | backup table | none found — `cops-ui-verify` scenario only | **F4** observer stacking `R/backup_ui.R:123-153` | NOT VERIFIED (no automated test located) |
| └ Auth Status / Security / Users & Access / User Activity | Config lazy tabs | auth admin observers (`auth_user_*`, `perm_*`, `invite_*`) | auth DB, sessions, invites | — | — | `auth:users:view/manage`, `auth:enrollment`, `auth:sessions:revoke`, `auth:mail:test` | auth UIs | `test-user-permissions.R`, `test-invitations.R`, `test-auth-*.R` | — | TESTED |
| └ Notifications / Rules | Config lazy tabs | `R/notification_ui.R`, `cops_rule_server` | notify DB + `notifications.yml`; rules store | — | — | `notifications:view/manage/test`; rule guards | notify/rule UI | `test-notification-*.R`, `test-rule-engine.R`, `test-service-rules.R` | — | TESTED |
| └ API Health | Config → API Health (`cfg_lazy_api_health`) | `R/api_health_ui.R` + `cops_api_metrics_payload` | in-process metrics | `/api/v1/health`, metrics | poll | `config:admin` / `api.health.view` → `config.admin` | health UI | `test-http-api.R` (partial) | — | TESTED |
| └ AI Provider | Config → AI Provider | `R/ai_ui.R`; `cops_ai_save_config` → `site.yml` `ai:` block (0600) | site.yml | provider egress (allowlisted) | — | `ai:admin` via `can_admin()` `R/ai_ui.R:72,107-127`; `ai:use` for test prompt | provider form | `test-ai-provider.R` | — | TESTED |
| └ Time Machine | Config → Time Machine | `R/snapshot_history.R` + `tm_*` observers | snapshot store + settings | — | — | `*` fresh for capture/return/edit | TM UI | `test-snapshot-history.R`, `test-snapshot-sync.R` | — | TESTED |
| Reports (Config section) | Config → Reports → `output$reports_body` `R/app_server.R:11683-11688` | `cops_reports_page_ui`; regen observer `R/app_server.R:11705-11713` → `do_report_regen` | report artifacts dir + `cops_report_latest_path` cache; public site via `cops_reports_build_public_site` | — | `invalidateLater(30000)`; async regen proc | `inventory:view` render + downloads; `collection:run` fresh for regen | reports page | `test-report.R`, `test-network-report.R`, `test-reports-retirement.R`, `test-public-reports.R` | — | TESTED |
| Exports / downloads | buttons: `export_report_btn`, `export_report_pdf_btn`, `rack_pdf`, `sel_export`, `cfg_inv_export*`, `network_*` downloads, `docs_download`, backup manifest | `downloadHandler`s `R/app_server.R:12737-12755` et al. | report artifacts, generated CSV/PDF/JSON | — | — | fresh cap check in every handler **except `docs_download`** (F5); contract test asserts `inventory:view` on report downloads | browser download | `test-app-authorization.R` (download contract) | F5 | TESTED |
| Login / CAS | unauthenticated shell | `R/auth_ui.R`, `R/auth_core.R`, `R/auth_cas.R`, `R/auth_password.R`, `R/auth_rate_limit.R` | auth DB, sessions, rate-limit ledger | CAS endpoints | — | n/a (pre-auth surface); rate limits + no account disclosure | login page | `test-auth-cas.R`, `test-auth-hardening.R`, `test-password-auth.R`, `test-login-landing-performance.R` | — | TESTED |
| Enrollment / reset / password change | login-adjacent flows | `R/auth_enrollment.R`, `R/auth_identity.R`, `R/auth_email.R` | auth DB, invite/reset tokens | — | — | token-gated, not capability-gated (by design) | forms | `test-invitations.R`, `test-auth-*.R` | — | TESTED |
| Setup wizard | first-run gate → `cops_setup_wizard_ui()` `R/setup_wizard.R:22`; server `R/setup_wizard.R:202`; mounted `R/app_server.R:145,163` | setup wizard steps | writes initial site config | — | — | `setup.wizard` → `config.admin` declared `R/capability_registry.R:302`; token/setup-state gated (`R/setup_state.R`) | wizard UI | `tests/ui/setup.js` browser scenario (not run in this review) | — | IMPLEMENTED |
| Node drawer shell | `node_click` (rack/net/inv rows) → `current_node`/`node_data` | `output$node_drawer_live` `R/app_server.R:2795-2831`; lazy tab bodies `2839-2874`; dismissal emits `cops_node_drawer_dismissed` | snapshot + registry `agent_detail` | — | seq-keyed lazy env `node_lazy_rendered` | `nodes:view` via `session_data_allowed` | drawer DOM | `test-node-drawer-ui.R`, `test-node-ui-helpers.R` | F3 | TESTED |
| ├ Overview / Agent / Cluster|Group / History / Topology / Jobs / Services | tabset `node_tabs` | `cops_node_tab_specs` builders (`R/node_ui.R`) | snapshot, history DB, registry | — | `node_history_data` 15 s poll (`R/app_server.R:2876-2885`); restore-points 60 s (`*` cached, 2887-2897) | per-tab read perms (`sensors:view` etc.) | tab panes | `test-node-drawer-ui.R` | — | TESTED |
| ├ Maintenance / OOB console | Maintenance tab | `cops_tab_console`; power/SOL/VNC/BMC-web handlers; refresh `R/app_server.R:3602-3647`; BMC assign `6340-6373` → `cops_asset_bmc_assign` `R/identity/identity_registry.R:1626-1695` | registry BMC fields (txn + collision check + audit) | OOB/console services; websockify for VNC | async refresh job (1 s poll, temp files unlinked) | `collection:run` refresh; `oob:power:*`, `bmc:power`, `sol:interactive`, `bmc:vnc:open`, `bmc:web:open`, `asset:bmc:manage` (UI + svc + registry txn) | console tab | `test-vnc-console.R`, `test-generic-bmc-console.R`, `test-console-security.R`, `test-oob-*.R` | F3 (card stale after assign until next `node_data`) | TESTED |
| ├ SEL tab | SEL tab | `cops_tab_sel`; refresh/clear/export | SEL snapshot + OOB jobs | sel service | async jobs | refresh `collection:run` (F2 drift vs `sel.read`); clear `bmc:power` + confirm; export guarded | SEL pane | `test-sel-live.R`, `test-sel-oob.R` | F2 | TESTED |
| ├ Activity / Virtual Machines tabs | role/profile-dependent tabs | `cops_tab_activity` → `cops_svc_agent_user_activity`; `cops_tab_vms` → `cops_svc_vm_list` | none (live agent queries) | agent API | — | `user.activity.read`; `vm.read` svc | tab panes | `test-agent-ui.R`, `test-workload-api.R` | — | TESTED |
| PDU / infra drawers | PDU/infra row clicks | `R/pdu_ui.R` + infra resolver (`R/infra*.R`); `cops_infra_poll_async_start` refresh | SNMP-normalized state + registry | SNMP collector (mock-covered) | bounded async poll, temp files cleaned | `monitoring.read` declared; refresh gate `collection:run` (F2 drift family) | infra drawer | `test_infra_drawer.R`, `test_snmp_collector.R` | F2 | TESTED |
| Shared confirm overlay | any `pending_action` stage | `R/browser_confirm.R` + `confirm_action` executor `R/app_server.R:6809-6901` | in-session nonce | — | single-use nonce | per-type capability map `R/app_server.R:6829-6839` — `job_cancel`/`job_retry`/`install_retry` → **NULL** | modal | `repro-confirm.js`, runtime-hardening tests | **F1** | TESTED w/ gap |
| Notifications (toasts/centre) | global | `cops_notify_*` modules; `showNotification` calls | notify DB | — | — | `notifications:view` cached gate passed to modules (`test-app-authorization.R` contract) | toasts | `test-notification-ui.R` | — | TESTED |
| AI chat | appbar shell `uiOutput("ai_assistant_shell")` `app.R:463` | `R/ai_chat_ui.R:197-245` begin/poll; `cops_ai_chat_begin` `R/ai_provider.R:863-929` | per-session memory; bounded history | provider egress via curl subprocess w/ concurrency limit + allowlist | async inference + queue caps | `ai:use` **fresh** at preflight `R/ai_provider.R:868-877`; context capability-filtered | chat panel | `test-ai-provider.R`, `test-ai-eval.R` | — | TESTED |
| Role-dependent views | login role → capability set | `cops_is_permitted`, `cops_redact_snapshot_fields`, `cops_filter_snapshot_for_capabilities` (`R/auth_permissions.R`, `R/read_models.R`) | auth DB roles | API per-route caps | cached + fresh paths | wildcard `*` = admin; cluster-scoped `cluster:<n>:view/operate` | all surfaces | `test-capability-registry.R`, `test-capability-scope.R`, `test-app-authorization.R` | — | TESTED |
| Public docs/reports sites | `/public*` resource paths | allowlisted build outputs only | built artifacts | — | — | none (public by design); private report dir never web-mapped (contract-tested) | static | `test-public-docs.R`, `test-public-reports.R` | — | TESTED |
| HTTP API surface | `/api/v1/*` | `R/http_api.R` route table; `cops_actor_can` `R/http_api.R:204-208` | registry/jobs/stores | all routes | SSE stream | per-route caps; job mutations guarded per-type via `cops_api_job_action_guard` (`R/read_models.R:873-917`) — stronger than Shiny path (F1) | API clients | `test-http-api.R`, `test-pagination.R` | route-table `cap="jobs:view"` on job mutation rows `R/http_api.R:387-393` is the *outer* check; comment says `jobs:manage` — cosmetic mismatch (F9) | TESTED |

---

## 3. Findings (verified, with severity)

**F1 — HIGH · Missing Shiny-boundary authorization on job cancel/retry/install-retry.**
Chain verified end-to-end:
- Stage observers carry no capability check — only `req(jobs_selected())` +
  `cops_tm_blocked()`: `job_engine_cancel` `R/app_server.R:12323-12330`:
  `R/app_server.R:12343-12350` (`job_engine_retry`), `R/app_server.R:12488-12495`
  (`job_install_retry`).
- The shared confirm executor maps these types to `NULL` capability — the
  `switch(act$type, …)` at `R/app_server.R:6829-6839` has no
  `job_cancel`/`job_retry`/`install_retry` arm → `cops_guard_capability`
  is skipped; dispatch at `R/app_server.R:6882-6887` calls the executors.
- `jobs_selected` itself is set by an unguarded `observeEvent(input$jobs_row)`
  (`R/app_server.R:12315-12318`).
- The executors pass only `actor` — `cops_job_cancel` (`R/jobs/engine.R:736`),
  `cops_job_retry` (`R/jobs/engine.R:817+`), `cops_agent_install_retry`
  (`R/agent_store.R:2519+`) contain no permission check.
- Contrast: the **API** equivalents enforce per-type capability via
  `cops_api_job_action_guard` (`R/read_models.R:873-917`; routes
  `R/http_api.R:387-393`). The in-app comment at `R/app_server.R:12321-12322`
  claims "the route equivalents enforce the same per-type capability" — true
  for routes, but the Shiny path itself is unguarded.
- Impact: any authenticated session (even one denied `jobs:view` for
  rendering) can forge `jobs_row` → `job_engine_cancel` → `confirm_action`
  (nonce is pushed to the client and echoed back) to cancel or retry ANY job,
  including `agent.install` retry (mints a fresh bootstrap token + command,
  `R/app_server.R:12505-12519`) and `profile.batch`. Vertical privilege
  escalation to `jobs:manage`-equivalent and job-type-specific operations.
- Fix sketch: add `job_cancel`/`job_retry`/`install_retry` arms to the
  `R/app_server.R:6829-6839` switch mapping to the same per-type capability
  the API guard uses (resolve via `cops_job_type_registry()`), or guard the
  three stage observers with `cops_guard_capability(..., "jobs:manage")`
  as `job_record_delete`/`jobs_clear_terminal` already do.

**F2 — MEDIUM · Capability-contract drift between UI gates and the registry.**
- `issues_refresh`/`pdu_refresh`/`sel_refresh` are gated at `collection:run`
  while `COPS_CAPABILITY_REGISTRY` declares reader-level capabilities
  (`monitoring.read`, `sel.read` → `sensors:view`/`bmc:view`). Job registry
  similarly maps `snmp.poll` to `sensors:view`. The same action sits at two
  authorization tiers depending on entry point — viewers who can legitimately
  read SEL cannot refresh it; operators get refresh implicitly.
- Evidence: `R/app_server.R:4925-4930` family; registry entries in
  `R/capability_registry.R`.
- Fix sketch: pick one capability per action (recommend the registry's
  reader-level caps for refresh; keep `bmc:power`/`sel.clear` for clears) and
  update either the registry or the guards — not both silently.

**F3 — MEDIUM-LOW · Open node drawer keeps stale mutation results.**
- `oob_bmc_assign_save` (`R/app_server.R:6340-6373`) bumps only
  `inv_table_trigger`; the drawer renders `agent_detail` captured at
  `cops_node_tab_specs` build time (`R/app_server.R:2849-2867`), which
  re-runs only on `node_data()` change. `node_data` is set by node
  refresh/open paths (e.g. `R/app_server.R:3508, 3643, 4309`), never by
  `inv_table_trigger`. Result: after a successful BMC assign the operator sees
  the success toast but the open OOB card still shows the previous assignment
  until the next snapshot/refresh. Same class: `edit_ru_save` bumps
  `layout_trigger` (`R/app_server.R:2461-2560`) — the open drawer's
  Overview rack/RU stays stale. Bounded (self-heals on next poll/refresh);
  correctness/read-model lag rather than a break.
- Fix sketch: after successful `cops_asset_bmc_assign` /
  `cops_inventory_mutate_asset`, rebuild `node_data` for the affected node
  (re-enrich from the fresh registry row) so the open drawer repaints.

**F4 — LOW-MEDIUM · Observer stacking in Backup & Restore.**
- `R/backup_ui.R:123-153`: `observe({ b <- backups(); for each row:
  observeEvent(input[[nm]], …) })` — every `backups()` re-evaluation
  re-registers `observeEvent` handlers for the same input ids (the verify
  handler itself bumps `refresh()` at line 149, guaranteeing re-registration).
  Stacked duplicates multiply `cops_call("backup-verify")` executions and
  notifications per click. `R/backup_ui.R:156-178` similarly re-registers
  downloadHandlers (harmless — output assignment replaces — but wasteful).
- Contrast: `R/bmc_creds_ui.R:104-112` dedups dynamic observers with
  `.obs_seen`.
- Fix sketch: apply the `.obs_seen` dedup registry pattern, or hoist the
  observer out of the reactive and dispatch on `input` id inside one handler.

**F5 — LOW · `docs_download` lacks a capability check.**
`R/app_server.R:12723-12734` serves `docs_active()$path` with no permission
gate. Bounded by the docs catalog allowlist (content is documentation
markdown), but inconsistent with every other downloadHandler which re-checks
(`test-app-authorization.R` asserts this contract for report downloads only).
Fix sketch: add `req(session_capability_cached("docs:view"))` or the
equivalent; extend the contract test.

**F6 — LOW · `cfg_inv_csv_preview` parses CSV without any guard.**
Read-only parse (no write), CPU-bound only; noted for completeness.

**F7 — INFO · Admin-draft `can_apply` is authentication-only.**
`R/app_server.R:7124-7126` sets `can_apply = isTRUE(authenticated())`;
`R/admin_draft.R:333-374` dispatches the page's registered handler. Every
existing registered handler re-checks its own capability, so today's
exposure is nil — but the contract is by convention: a future handler that
forgets its own guard is silently executable by any authenticated user.
Fix sketch: have the draft layer require the section's declared capability
(available in the section spec) rather than `authenticated()` alone.

**F8 — LOW · Async-job temp files leak on session death.**
Refresh/SNMP/SEL async jobs write `out/err/pidfile` under `tempdir()` and
unlink them only inside completion observers (`R/app_server.R:3602-3647`
family). A session that dies mid-job leaves the temp files and a
non-terminal journal row until restart/reaper cleanup. Bounded, no
functional defect; worth a janitor pass on session end.

**F9 — INFO · Job-mutation route-table capability annotation mismatch.**
`R/http_api.R:387-393`: job mutation routes declare `cap = "jobs:view"` at
the table level while the adjacent comment says `jobs:manage`; the real gate
is the per-type `cops_api_job_action_guard` inside the handler. Effective
enforcement is correct — annotation is misleading.

**Positive patterns verified (not findings):**
- Confirm-time re-checks: `edit_ru_save`, `sel_clear`, `maint`, `power`,
  `inv_apply/import`, `snapshot_capture`, `tm_return`, `report_regen`,
  `profile_set` all map to capabilities in `R/app_server.R:6829-6839` and
  re-validate via `cops_guard_capability` after nonce OK.
- Defense in depth on BMC assign: UI guard + `cops_asset_bmc_assign` svc
  check + registry txn (`R/identity/identity_registry.R:1626-1695`,
  `on.exit(cops_registry_close(con))`).
- API boundary live-verified: `GET /api/v1/jobs` without auth → 401.
- Job-engine DB handles use `on.exit` disconnect (`R/jobs/engine.R:736-742`,
  `865-871`, `903-909`).
- `.obs_seen` observer dedup in `R/bmc_creds_ui.R:104-112`.
- `suspendWhenHidden=FALSE` + seq-keyed lazy env prevents stale drawer
  replay (`R/app_server.R:2790-2831`).
- Read-only polling uses session-cached caps; process-start boundaries
  re-validate fresh (`test-app-authorization.R` contract).
- `reports_body` 30 s poll gated on `inventory:view`; private report dir
  never web-mapped (`test-app-authorization.R`, `test-public-reports.R`).

---

## 4. Wiring traces (control → observer → service → persist → read-model → re-render)

### 4.1 Racks workspace — RU edit (write path, verified)

`edit_ru` button → `observeEvent(input$edit_ru_save)` (`R/app_server.R:2461`)
→ validates node/rack/profile/placement → `cops_inventory_mutate_asset()`
with `inherit_blank=c("bmc_ip","bmc_user","bmc_check")`, `op="inventory_edit_ru"`
→ `R/inventory_live_sync.R:954-1262`: file lock w/ timeout → registry conn +
`on.exit` close → target resolution → expected-value/live-bound checks →
single txn (asset + placement + projection + `csv_sync_events` outbox) →
inline `racks.csv` export attempt → returns `csv_exported` flag.
Re-render: `layout_trigger()+1` → `rack_layout()` re-reads `racks.csv`
(`R/app_server.R:1113-1119`) → `view_data()` merges snapshot+layout filtered
by capabilities → `output$rack_view` re-renders; notification honest about
export failure (`csv_exported=FALSE` → "placement saved; racks.csv export
FAILED" + outbox badge). **No statically verifiable break** in the write leg;
see F3 for the bounded drawer-staleness gap.

### 4.2 Network topology — read-only surface (no write path exists)

`node_click`/`network_subnet_click`/`cops_topo_click` (`R/network_ui.R`,
`R/topology.R:1548`) → unguarded-for-write (correctly — no mutation);
`session_data_allowed("nodes:view")` on click handlers (contract-tested) →
structural model computed only while tab active (`R/app_server.R:1187-1198`),
bindCache on structural fingerprints → renders `www/network-topology.js`
canvas. Exports (`network_csv/json/report` downloads) re-check `nodes:view`
fresh. **No persistence leg exists** — topology is fully derived from the
snapshot; correctly treated as read-only interaction. Verified: no
`dbConnect`/write path reachable from topology observers.

### 4.3 Node drawer — BMC assignment (write path, verified)

OOB card assign → `observeEvent(input$oob_bmc_assign_save)`
(`R/app_server.R:6340-6373`) → `cops_guard_capability("asset:bmc:manage")`
fresh → `cops_asset_bmc_assign()` (`R/identity/identity_registry.R:1626-1695`)
→ re-checks `asset:bmc:manage` svc-side → registry conn + `on.exit` close →
normalize + collision check → txn write + audit → `inv_table_trigger+1` →
inventory table re-reads registry → table re-renders. **Gap (F3):** the open
drawer's OOB card is built from `agent_detail` captured at tab-build time and
re-renders only on `node_data()` change — the trigger bump does not reach it,
so the card shows the pre-assign value until the next refresh. Write leg
itself is verified correct and transactional.

---

## 5. NOT VERIFIED / BLOCKED surfaces

- **Backup & Restore**: no unit/integration test file located; only a
  `cops-ui-verify` browser scenario exists (not run — integrator owns that
  suite). Surface reachable and wired; coverage status `NOT VERIFIED`.
- **Setup wizard**: wired and capability-declared, but only a
  `tests/ui/setup.js` browser scenario exists (not run). `IMPLEMENTED`,
  automated coverage `NOT VERIFIED` in this review.
- **`bin/cops-ui-verify` browser suite**: explicitly not run per review
  constraints (integrator owns; heavy). Browser-fixture claims such as
  `tests/ui/setup.js`, `repro-confirm.js` are cited as existing coverage,
  not re-executed.
- **Per-stage mutation timings** (lock/resolve/txn/projection/outbox/export):
  harness emits only aggregates — reported unavailable, not inferred.
- **Live-node/canary verification**: not performed and not requested
  (policy: no live verification gate; synthetic fixtures only).
- **VMA/host lifecycle UI controls**: `vm.control` exists at service level;
  no Shiny control located — treated as service/API surface, not a UI defect.

## 6. Suggested focused fixes (not implemented)

1. F1 (HIGH): add `job_cancel`/`job_retry`/`install_retry` arms to the
   confirm-switch capability map (`R/app_server.R:6829-6839`) resolving the
   job's per-type capability, or `jobs:manage` guards on the three stage
   observers — matching `job_record_delete`/`jobs_clear_terminal`.
2. F2: reconcile refresh gates with registry-declared reader capabilities.
3. F3: refresh `node_data` (or just the OOB/Maintenance tab specs) after
   successful drawer-originated mutations.
4. F4: `.obs_seen`-style dedup for `R/backup_ui.R:123-178` row observers.
5. F5: capability check on `docs_download` + contract-test extension.
6. F7: draft-layer `can_apply` should require the section capability.
7. F8: session-end janitor for async-job temp files.
