# Global Busy State — Request-Correlated Contract & Test Matrix

Replaces the client-side blind 30 s busy timeout with a request-correlated,
server-authoritative contract.  A control opts in with
`data-cops-busy="action"` (emitted by `cops_action_button()` in
`R/node_ui.R`); delegated server-action elements are picked up through
`[data-cops-input]` (rack slots, table rows, menu items — dispatched by
`www/rack-interactions.js` / the paged-table delegator).

## Contract

Client (`www/action-busy.js`):

| Stage | Mechanism |
|---|---|
| click | bubble listener queues `mark()` in a microtask — Shiny's binding dispatches the input first, then the control disables + spins |
| duplicate guard | CAPTURE-phase listener swallows repeat activation while `el.__copsBusyId` resolves to a pending entry (covers delegated rows + programmatic `.click()`) |
| server claim | `cops:action-state` `{id, state, job_id, message, seq}` — non-terminal ⇒ `claimed='server'`, keeps the control disabled; terminal ⇒ restore.  Unknown ids and stale `seq` are ignored |
| flush ack | `cops:flush-ack` `{seq}` — emitted by `session$onFlushed` after every processed input batch; restores every still-UNCLAIMED pending entry ⇒ synchronous handlers get click→response busy for free |
| confirm | `cops_confirm` claims the most recent pending control (`claimPending`) and echoes it back as `payload.source`; CANCEL/dismiss restores it; CONFIRM hands it back to the pending pool (`unclaim`) |
| lost response | 120 s net: an entry that saw NO server contact (`claimed === null`) is restored but flagged `data-cops-unconfirmed` + "response unconfirmed — verify in Jobs before retrying".  A server-CLAIMED entry is never silently re-enabled — it stays disabled until the terminal message (honest busy/unknown) |

Server (`R/app_server.R`, `R/utils.R`):

| Helper | Behaviour |
|---|---|
| `session$onFlushed` (top of `server()`) | emits `cops:flush-ack` with monotonic `.cops_flush_seq` after every flush |
| `cops_send_action_state(session, id, state, job_id, message)` (`R/utils.R`) | package-level emitter; per-session monotonic seq in `session$userData$.cops_action_seq` so module servers (setup wizard) share the channel; never throws |
| `cops_action_state(id, ...)` | session-local alias inside `server()` |
| `cops_action_state_for(status)` | maps job statuses: anything not in the terminal set ⇒ `"busy"`; terminal spellings pass through (`done/success/failed/timeout/cancelled/canceled/rejected/interrupted/completed/completed_with_errors/rolled_back/partial/unconfirmed`) |
| `cops_job_add(..., control_id=)` | journals first (persistence failure refuses dispatch), then emits `busy` bound to the job id; idempotent duplicate emits `busy` + "already running" and returns the existing job |
| `cops_job_update(id, ...)` | emits the job's `control_id` state (`busy` non-terminal / terminal pass-through); parent rollup re-emits the parent's `busy` |
| `cops_job_finish(id, ...)` | emits the job's `control_id` terminal state |
| `cops_set_busy(node, kind, on)` | unchanged registry/snapshot/drawer propagation PLUS claim-only echo for stable owning controls: `refresh→node_refresh`, `snmp→pdu_refresh`, `sel→sel_refresh_btn` — never emits release |
| `cops_observe_job(session, job_id, on_terminal=)` | engine-job watcher used by `cfg_initiate`, `inv_batch_confirm` to emit terminal release |
| confirm consumer | `input$*_confirm$source` is copied into `act$source` → `control_id` on the journaled job, or the dispatch is synchronous (flush-ack releases) |

## Control classification

Release paths: **JOB** = journaled job terminal transition;
**CONF→JOB** = confirm-staged then journaled with `control_id=source`;
**SYNC** = synchronous handler, freed by `cops:flush-ack`;
**SKIP** = plain `actionButton`/`actionLink` (never marked — modal openers,
navigation, pagination, dismissals).

### A. Journaled async — server-owned release (JOB)

| Control | Job / dispatch | Terminal path |
|---|---|---|
| `commission_run` | `cops_job_add("asset",…"COMMISSION")` | inline `cops_job_update` same observer |
| `node_refresh` | `cops_job_add("collection",…)` + bg collector | poll observer → `cops_job_update` |
| `pdu_refresh` | `cops_job_add("collection",…)` + bg SNMP | poll observer → `cops_job_update` |
| `sel_refresh_btn` | `cops_job_add("sel",…)` + `cops_sel_async_start` | SEL poll → `cops_job_update` |
| `cfg_initiate` | `cops_job_submit("collection.full")` | `cops_observe_job` → terminal emit |
| `cfg_inv_fetch` | `cops_job_add("fetch",…)` via `cops_wait_for_fetch` | status-file poll → `cops_job_finish` |
| `agent_update_node` | `cops_svc_agent_update` dispatch | update-job poll → `cops_action_state` terminal |
| `oob_power_stat` | `cops_oob_power_stat_async_start` | stat poll → `cops_action_state` done/failed |
| `issues_refresh_btn` | `start_issues_job(… control_id)` bg fleet SEL | issues poll → `cops_action_state` done/partial/failed |
| `setup_admin_create` | `cops_api_async_start("auth-setup-bootstrap")` | bootstrap poll → `cops_send_action_state` |
| `monitoring:refresh` (ns) | `cops-monitoring-status` bg fleet scan | RDS-arrival observer → `cops_send_action_state` done (module dormant — not mounted in app_server) |

### B. Confirm-staged → journaled (CONF→JOB)

Staging click ⇒ `claimPending` holds the control while the overlay is open;
CONFIRM echoes `source`; the consumer journals `control_id=source`.

| Staging control | Confirm input | Consumer dispatch |
|---|---|---|
| `oob_power_on/off/reset/cycle`, power buttons | `confirm_action` | `do_power` → `cops_job_add("power", control_id=act$source)` |
| `maint_drain`/`maint_resume` | `confirm_action` | `do_maintain` → `cops_job_add("slurm", control_id=act$source)` |
| `sel_clear_btn` | `confirm_action` | `cops_sel_async_start_clear` + `cops_job_add("sel", control_id=act$source)` |
| `node_snapshot_capture` | `confirm_action` | `do_snapshot_capture(source)` → `cops_job_add("snapshot", control_id=source)` + processx |
| `regenerate_reports` | `confirm_action` | `do_report_regen(source)` → `cops_job_add("report", control_id=source)` + processx |
| `retire_node` | `retire_confirm` | `cops_job_add("asset","RETIRE", control_id=input$retire_confirm$source)` |
| `node_restore_request` | `node_restore_confirm` | `cops_job_add("snapshot",… control_id=source)` |
| `issues_clear_btn` | `issues_clear_confirm` | `start_issues_job("clear", control_id=source)` bg fleet SEL |
| `inv_batch_*` (profile batch) | `inv_batch_confirm` | `cops_job_submit("profile.batch")` + `cops_observe_job` → source emit |

### C. Confirm-staged → synchronous dispatch (CONF→SYNC)

The staging control is held across the overlay; CONFIRM runs a synchronous
mutation and `cops:flush-ack` frees it.  CANCEL/dismiss restores it
client-side (`spec.confirmSent` unset).

`add_rack_confirm`, `remove_rack_confirm`, `rack_pdu_reset_confirm`,
`inv_save_confirm`, `inv_del_confirm`, `inv_clear_confirm`,
`cfg_remove_confirm`, `cfg_color_reset_confirm`, `cfg_edit_save`,
`rule_delete_confirm`, `custom_rule_delete_confirm`,
`bmc_cred_rm_confirm`, `bmc_cred_unbind_confirm`,
`auth_user_{ban,remove,revoke,invite,send_ca}_confirm`,
`perm_{grant,clear}_confirm`, `invite_{create,revoke}_confirm`,
`jobs_clear_confirm`, `job_record_delete_confirm`,
`notify_retry_confirm`, `notify_template_test_confirm`,
`sec_lockout_confirm`, `userdir_{,adjust,reset,send}_confirm`,
`workload_confirm`, `upd_confirm` (server-side idempotent attach),
`cops_pending_apply_confirm` (draft apply → per-page save),
`tm_return`, `job_cancel`/`job_retry`/`install_retry`,
`inv_apply`/`inv_import`/`profile_set` via `confirm_action`.

### D. Synchronous direct actions (SYNC)

Busy covers the entire request; freed by `cops:flush-ack`.

`activity_load`, `vms_load`, `vms_refresh`, `api_health_refresh`,
`node_history_refresh`, `activity_audit_refresh`, `admin_audit_refresh`,
`auth_audit_refresh`, `auth_user_refresh`, `notify_delivery_refresh`,
`custom_rule_refresh`, `cops_backup_refresh`, `cops_backup_create`,
`cops_backup_verify__<id>` (dynamic), `cops_enroll_request`,
`cops_login_btn`, `cops_cas_login_btn`, `cops_reset_request`,
`cops_password_change_submit`, `auth_user_{add,ban,invite,remove,revoke,send_ca,caps_apply}` (staging),
`invite_{create,revoke}` (staging), `perm_{grant,clear}` (staging),
`cfg_{cluster,color,tm,ipmi,notify,edit}_save`, `cfg_color_reset`,
`cfg_notify_{test,process,weekly}`, `cfg_inv_csv_{preview,apply}`,
`inv_bmc_save`, `inv_bulk_save`, `inv_save` (staging), `edit_ru_save`,
`retired_form_save`, `oob_bmc_{open,assign_save}`,
`sol_{open_window,open_ssh,disconnect}`, `oob_sol_deactivate`,
`oob_vnc_console`, `bmc_cred_{profile,bind}_save`, `bmc_cred_rm__<id>` (dynamic),
`custom_rule_{save,delete,toggle,test,test_email}`,
`rule_{save,delete,toggle,trigger,import_save,preview_current}`,
`sec_{save_apply,reset}`, `sec_lockout_confirm`, `admin_inv_profile_stage`,
`cops_pending_apply_confirm`, `notify_template_test`,
`agent_ui`: `refresh_fleet`, `pre_register`, `upd_check`, `upd_go`,
`rollout_pause_toggle` (namespaced, sync service calls),
`user_ui`: `userdir_*` staged namespaced controls,
`setup_{token_submit,next,inv_preview,finish}`,
`job_engine_{cancel,retry}` / `job_install_retry` (staging; confirm dispatch sync),
`jobs_clear_terminal`, `job_record_delete` (staging; confirm dispatch sync),
`rack_pdu_save`, `cfg_cfg_reset_{section,metric}_*` (dynamic).

### E. Delegated `data-cops-input` (read/navigation → SYNC)

`node_click`, `rack_commission`, `rack_pdu_slot_click`, `jobs_row`,
`bmc_cred_view` — all open drawers/modals/selections.  One pending entry
per input id; freed by `cops:flush-ack`.

### F. Deliberately NOT busy (SKIP)

Modal openers: `edit_ru`, `retired_edit_from_drawer`, `bmc_cred_add`,
`bmc_cred_edit__<id>`, `bmc_cred_cancel`, `bmc_cred_bind_more`,
`custom_rule_{create,edit}`, `rule_{create,import,edit}`,
`cfg_inv_{add,bulk,import_show,csv_import_show}`,
`retired_{add_legacy,edit_selected}`, `cfg_add_cluster`, `cfg_edit_ipmi`,
`cfg_edit_<name>`, `cfg_tm_edit`, `rack_add_btn`, `rack_pdu_edit`,
`userdir_go_reset`.
Navigation/display: `cops_back_to_login*`, `cops_password_change_cancel`,
`setup_back`, `mode_<mode>` rack-view tabs, `cops_topo_callout_close`.
Pagination: `rack_prev`/`rack_next`, `notify_delivery_prev`/`next`.

## Verification evidence

| Check | Result |
|---|---|
| `node --check` action-busy.js / confirm-modal.js / admin-pending.js / rack-interactions.js | PASS |
| `Rscript parse` sweep — all touched R files | PASS |
| `tests/test-busy-state.R` (session-mock contract) | `busy-state contract tests: OK` |
| `tests/test-jobs-engine.R` | `jobs engine tests: OK` |
| `tests/test-optimistic-merge.R` | `optimistic merge tests: OK` |
| Consumer wiring audit — every `cops_action_button` id traced to JOB / CONF / SYNC class; async-without-correlation gaps found & fixed: `agent_update_node`, `oob_power_stat`, `issues_refresh_btn`, `issues_clear_btn`, `setup_admin_create` | PASS (static) |
| Browser fixture / Playwright click-path verification | NOT RUN — verification incomplete |
| Full-app regression suite | NOT RUN |

## Residual risks / known limitations

1. **Re-rendered control re-arms visually.** If Shiny re-renders a
   container while its control is pending, the fresh element is not
   marked (the pending entry lives on the id).  A click is absorbed by
   `mark()` but the input re-dispatches; the journaled
   `idempotency_key` refuses the duplicate server-side and re-claims the
   control.  Cosmetic gap; the journal stays authoritative.
2. **Confirm `source` attribution is "most recent pending".**  If an
   unrelated control is pending when a confirm overlay opens,
   `claimPending` binds the wrong control — it is then held until that
   job ends or the overlay is cancelled.  Conservative hold, never a
   premature release.
3. **Cross-session duplicate.** A second session clicking the same
   action gets `busy`/"already running" and stays disabled until reload
   (its channel never sees the terminal message).  Honest but sticky;
   power/maint mitigate via drawer re-render + `busy_nodes` snapshot
   propagation.
4. **Lost terminal ⇒ permanently disabled control.**  By design —
   reload clears it; the UI never silently re-arms a possibly dispatched
   mutation.
5. **`data-cops-input` entries key on the input id**, not the element —
   all rows sharing `node_click` mark/unmark together (consistent with
   server correlation by input id).
6. Long synchronous calls (e.g. `cops_backup_create`, 600 s timeout)
   hold busy for the entire request — intended; the unconfirmed net
   never fires mid-request because the flush has not returned.
7. **Crashed background helpers with no terminal artifact** keep their
   control disabled (e.g. a `cops-monitoring-status` child that dies
   without writing its RDS — the pre-existing "Scan in progress" state
   already stuck the same way).  Honest, sticky; reload clears.
8. `agent_update_node` busy can span many minutes (agent update jobs are
   long) — intended under the contract; the tracked job's terminal
   transition is the only release.
