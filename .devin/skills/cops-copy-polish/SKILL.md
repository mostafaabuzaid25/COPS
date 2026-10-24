---
name: cops-copy-polish
description: Audit COPS frontend and mail copy for machine-format leakage — snake_case identifiers, SCREAMING column names, raw enum values, and ungrammatical strings rendered to users — and rewrite them into proper English. Use when asked to polish UI text, remove "snack"/snake-case strings from the frontend, or humanize labels across pages, tables, emails, and notifications.
---

# cops-copy-polish

User-facing text must read like English, not like the schema. Machine
tokens (`login_ai_workload`, `policy_id`, `PENDING_REVIEW`) are fine in
code, APIs, logs and audit rows — they are **defects when rendered** in
the UI, emails, or notices.

## Scan

1. **R UI files** — `R/*_ui.R`, `R/app_ui*.R`, `R/docs_ui.R`:
   ```bash
   grep -nE '"[a-z][a-z0-9]+(_[a-z0-9]+)+"' R/*_ui*.R R/app_ui*.R
   grep -nE 'paste0?\(|HTML\(|tags\$' R/workload_ui.R | grep -E '_[a-z]'
   ```
   Look for identifiers interpolated into `tags$`, `HTML()`, `sprintf`,
   table column headers, badges, pills, and `title=` tooltips.

2. **Mail templates** — `R/user_warning_templates.R`
   (`COPS_USER_WARNING_DEFAULTS` bodies/subjects) and
   `R/notification_*` template strings. Check DB-resident copies too:
   the seeded `warning_templates`/`notification_templates` tables may
   hold older copy than the code defaults.

3. **JS/JSX UI text** — `www/*.js`: `textContent`, `innerHTML`,
   alert/confirm strings, table headers built in JS.

4. **Enum/constant leakage** — values from `policy_id`, `policy_type`,
   `severity`, `status`, `kind`, `source`, `directory_source`,
   `auto_mode`, `resource_type` columns rendered raw in tables, pills,
   emails, or detail drawers.

## Classify before rewriting

- **Proper nouns / opaque IDs stay raw**: incident IDs (`INC-…`),
  job IDs, hostnames, UIDs, template IDs shown as *identifiers* in a
  technical context (audit tables, admin views) may stay monospace-raw
  by design. Do not humanize IDs whose exactness matters.
- **Labels must be human**: policy names, statuses, categories,
  severity, sources, modes → English.
- **Never change storage keys**: only the *rendered* string changes;
  the value passed to APIs/DB stays the machine token.

## Fix

- Use `cops_humanize_id(x)` (in `R/user_warning_engine.R`) for
  `snake_case`/`kebab-case` → `"Title Case"` with the acronym table
  (AI, CPU, GPU, HPC, I/O, SSH, API, UID, GID, BMC, VNC, SEL, Slurm,
  RCCI, COPS, LDAP). Extend the acronym table there — do not fork it.
- Email render data already exposes `policy_display` (humanized) —
  prefer it over `policy_name`/`policy_id` in template bodies.
- For longer UI copy, write grammatical English sentences — not
  title-cased fragments — and keep tone consistent with the existing
  ops-console voice (terse, factual, second person in notices).
- Server-side masking: if a humanized label would reveal a masked
  field (e.g. username for non-reveal viewers), keep the mask — fix
  the format, not the disclosure policy.

## Verify

- `Rscript --vanilla -e 'invisible(parse("R/<file>.R"))'` on each file.
- `Rscript --vanilla tests/test-ui-stability.R` and any suite covering
  the touched surface (e.g. `test-workload-notify-ui`,
  `test-user-warnings` for mail copy).
- Grep the rendered output — not just source — when a value flows
  through a template/render function.

## Report

List each finding as `file:line — "old" → "new"`, note which were
deferred (admin-edited DB copy, intentional raw IDs) and why.
