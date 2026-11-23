# COPS security model (threat model)

Source: built from the repository's own security model (`SECURITY.md` → `docs/security.md`, plus `docs/auth.md`, `docs/privilege-separation.md`) and the code/deploy config in `mostafaabuzaid25/COPS`. Infrastructure is taken from the in-repo `deploy/nginx`, `deploy/systemd`, `packaging/`, `cops-os/` (no separate infrastructure repository).

Status: user-reviewed (2026-11-10). User answers: **all assets are critical**, **all attacker profiles are in scope** (rule nothing out), **nothing is out of scope**, tags: Component only. Consequence for reranking: findings keep the scanner's severity unless a documented design decision below directly covers them.

## System overview and trust boundaries

COPS is a privileged HPC/GPU datacenter operations platform (R Shiny UI + Python management API + Python node agents) that can power-cycle nodes over IPMI, open SOL/VNC/SSH consoles, drain Slurm nodes, push agent updates and run admin-authored remote scripts.

Boundaries (from `docs/security.md` § Trust boundaries and `deploy/`):

1. **Browser → public HTTPS frontend (nginx, `deploy/nginx/cops-ssl.conf`)** — the only public browser-facing HTTP boundary (the agent edge, boundary 4, is also publicly exposed on `:3836`). Terminates TLS, overwrites `X-Forwarded-*` and injects `X-COPS-Proxy-Secret`, denies source/config paths, proxies to the Shiny reverse tunnel on `127.0.0.1:8388` and websockify on `127.0.0.1:6080` (`/kvm/`).
2. **Frontend host → management host** — sshd reverse tunnel (`cops-hpc-ops-tunnel.service`) initiated by the management host; Shiny/console/API bind loopback.
3. **Shiny → management API (`bin/cops-api`, loopback `127.0.0.1:8000`)** — service token (`COPS_API_TOKEN`) plus per-user identity via `X-COPS-Session` or HMAC `X-COPS-Actor-Assertion`.
4. **Nodes → agent edge (`bin/cops-api` second listener `:3836`, nginx stream passthrough `deploy/nginx/cops-agent-edge.conf`)** — publicly exposed on the frontend (`:3836` stream passthrough). TLS with *optional* client certificates: bootstrap and enrollment can use TLS without one, while enrolled-agent heartbeats require mTLS (`certificate_required`). A plaintext bootstrap lane on the same listener is limited to installer/CA fetch and `POST /api/v1/bootstrap/begin` (`COPS_AGENT_EDGE_ALLOW_HTTP=0` disables it).
5. **Management → node updater (`agent/cops_updater`)** — mTLS, management-CA client cert (`CN=cops-mgmt`) required for privileged update operations.
6. **Management → BMCs** — FreeIPMI over IPMI 2.0 LAN with credentials from root-only `/etc/cops-hpc/bmc_creds.json`; SNMP reads to PDUs.
7. **Management → external services** — CWRU CAS (server-side ticket validation), SMTP outbox, optional AI provider (disabled when unset in `cops_ai_config()`; the committed `config/site.yml` selects `remote` Ollama on the private network; `external` only with `ai.egress_allowed` + allowlist).

## Components

| Name | Covers | Notes |
|---|---|---|
| **Web App** | `app.R`, `global.R`, `R/*_ui.R`, `R/app_server.R`, `R/http_api.R` (in-process `/api/v1`), `R/ai_*` (Mr. Kelvin), `R/docs_public.R`, `R/report*`, `www/` | Shiny UI, browser-facing REST, public `/documentation/`, AI assistant |
| **Authentication** | `R/auth*.R`, `R/auth/`, `R/user_*`, `R/security_config.R`, `R/https_security.R`, `bin/cops-authctl`, `R/setup_wizard.R`, `R/setup_state.R` | CAS, local root recovery, sessions, capabilities, access states, setup wizard |
| **Management API** | `bin/cops-api` (loopback listener), `R/api/`, `R/services/` (non-OOB), `R/api_client.R`, `R/data_service_client.R` | Token + actor-assertion authenticated service API |
| **Agent Edge** | `bin/cops-api` agent-edge listener, enrollment/bootstrap/heartbeat routes, `cops-agent.sh`, `R/agent_store.R`, `R/identity/`, `bin/cops-repo-publish`, `packaging/agent-repo`, `packaging/pypi` | Node enrollment, CA issuance, heartbeat binding, package index |
| **Node Agent** | `agent/cops_agent/`, `agent/cops_updater/`, `bin/cops-agent`, `bin/cops-updater` | Runs as root on every compute node; updater installs packages |
| **OOB & Console** | `R/services/oob_service.R`, `oob_collect_service.R` (scheduled read-only BMC telemetry sweep with bound credentials), `freeipmi_service.R`, `bmc_*`, `sel_service.R`, `console_service.R`, `R/zz_console.R`, `R/power_safety.R`, `R/bmc_creds_ui.R`, `bin/cops-oob-collect`, `bin/cops-sel-*`, `bin/cops-console-attach`, `www/sol_terminal.js` | Power, SEL, SOL/VNC/BMC-web consoles, BMC credentials |
| **Workers & Automation** | `R/jobs/`, `R/job_store.R`, `R/notification_*`, `R/rule_*` (incl. custom rules), `bin/cops-jobs-worker`, `bin/cops-notify`, `bin/cops-collect*`, `bin/cops-snmp-*`, `bin/cops-workload-poll`, other `bin/` daemons | Job engine, notification outbox, custom-rule fan-out (pdsh), collectors |
| **Deployment** | `deploy/nginx`, `deploy/systemd`, `packaging/iso`, `cops-os/`, `bin/cops-first-install`, `bin/cops-setup*`, `bin/cops-iso-*` | Reverse proxy, units, appliance ISO, first install |

## Entry points and who can reach them

- `https://<frontend>/` (Shiny + WebSockets) — anyone who can reach the frontend; login required for everything except `/documentation/` and the login/setup pages.
- `https://<frontend>/kvm/` — websockify; console session token on `?token=`.
- `<frontend>:3836` agent edge — any host that can reach the frontend/management network; plaintext bootstrap lane is unauthenticated by design.
- Browser `/api/v1` (inside Shiny) — authenticated sessions with per-route capabilities.
- `bin/cops-api` on loopback — local processes on the management host holding `COPS_API_TOKEN`.
- Node updater/agent listeners on each compute node — management peer over mTLS.
- CLI tools in `bin/` — local operators/root on the management host.

## Assets and sensitivity (user: all critical)

- Chassis power / OOB control of the fleet (BMC credentials store, `ipmipower`) — can take down compute and management nodes (`hpcmgmt*` are explicitly protected in policy).
- Root code execution on every node (agent updater, custom-rule pdsh fan-out, enrollment CA / management CA private keys).
- Auth stores: sessions, libsodium verifiers, proxy secret, actor-assertion key, API token.
- SNMP/VNC/SSH credentials.
- Operational data: inventory, snapshots, Slurm job/user activity, reports (personal/operational info; cluster-scoped users must only see their cluster).

## Attacker profiles (user: all in scope)

1. Unauthenticated network attacker reaching the HTTPS frontend or agent edge.
2. Authenticated low-privilege user (viewer, `cluster:<name>:view/operate`) attempting escalation or cross-cluster reads.
3. Compromised compute node / enrolled agent attacking management (forged heartbeats, other assets' identities, injection via telemetry into UI/notifications).
4. Malicious content in data sources rendered in the UI (hostnames, SEL text, Slurm job names, docs) — stored XSS / command injection paths.
5. Malicious admin or custom-rule author (user: in scope).

## Existing controls (from `docs/security.md`)

Loopback binds + reverse tunnel; proxy shared secret and header overwrite; CAS with replay cache and XXE-free parser; local password only for root recovery; server-side capability checks with fresh exact decisions; snapshot slicing per cluster; fail-closed permission backend; separate enrollment vs management CAs with fingerprint pinning; reverse-cert lookup binding of heartbeats; credentials only via 0600 temp config files, never argv/env/logs; `cops_redact_secrets()`; power interlocks (drain, zero-job, evidence hash, nonce-bound confirmation, journal before dispatch); console grants bound to session with TTL; `/api/v1` body cap, content-type check, mutation rate limit; custom-rule manage/execute grants with owner revalidation; durable notification outbox with flood caps; AI egress gate.

## Documented residual / accepted risk (from `docs/security.md`: § Threat and control summary, § Target Agent and management API trust, § Power, maintenance, and console controls)

These are the repository authors' own statements and count as user-provided facts:

- Local root or host compromise of the management/frontend host is residual risk.
- A trusted custom-rule author can intentionally execute arbitrary scoped code (by design; authoring = RCE).
- The initial installer fetch over the plaintext bootstrap lane is intentionally not cryptographically authenticated; trust relies on the approved private management network, then certificate enrollment.
- Misassigned roles / compromised accounts; incorrect cluster metadata; mail compromise before a temporary password is used.
- REST skips per-request `getent` checks; an OS-level account deletion with no open browser can outlive the session row until expiry.
- VNC password file uses standard DES obfuscation (hygiene only, file mode is the control).

## Out of scope

Nothing (user answer). The residual-risk list above is the repository's documented design; only a finding that does nothing more than restate one of those intentional design decisions (e.g. the plaintext installer fetch itself, or a custom-rule author being able to run code they authored) may be lowered. Weaknesses in the controls around them (e.g. bypassing the custom-rule `execute` grant, tampering beyond the installer fetch) stay at the scanner's severity.

## Open questions

- Whether the frontend is internet-reachable or campus-only (affects likelihood for unauthenticated attackers).
