---
name: create-issue
trigger: create GitHub issues
description: Creates GitHub issues for the repository. Use when asked to create, file, or open an issue, or when tracking planned work.
compatibility: Requires the `gh` CLI and an authenticated GitHub session.
---

# Create a GitHub issue

If `gh` is not authenticated, stop and ask the user to authenticate.

```bash
gh issue create --title "feat: my change" --body "$(cat <<'EOF'
## Problem
<what's wrong / what's needed>

## Proposal
<approach>

## Acceptance criteria
- [ ] ...
EOF
)"
```

## Title conventions

- `feat:` new capability · `fix:` bug · `refactor:` · `docs:` · `chore:`
- Backtick-quote identifiers: `fix: stale label in cops_agent_status_label()`

## Body guidance

- Lead with the problem and observable symptom, not the solution.
- Include reproduction: node names, job ids, log lines, versions.
- Cite files with paths (`R/agent_store.R`), not vague descriptions.
- Fleet/infra items: note the blast radius and the migration path.
