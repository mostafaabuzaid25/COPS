---
name: github
trigger: from github
description: GitHub workflows using the `gh` CLI — viewing/creating issues and PRs, commit conventions. Use when interacting with GitHub in any way.
compatibility: Requires the `gh` CLI and an authenticated GitHub session.
---

# GitHub (COPS)

Use `gh` CLI, not web URLs: `gh issue view 123`, `gh issue list`,
`gh pr view 456`, `gh pr list`.

## Commit discipline

**Never `git commit`/`push`/`merge`/`rebase` unless the user explicitly
asks.** Leave changes in the working tree and report `git status`/diff.

`config/racks.csv` is version-controlled desired state — runtime services
never write it. Check `git status` before staging anyway; don't fold
unrelated working-tree changes into code commits.

## Commit messages

Conventional commits; backtick-quote identifiers; reference issues in the
body:

```
feat: key-gated pip index on agent edge

Replaces the RPM repo with a PEP 503 index served through :3836.

- Closes #3
```

## Pull requests

Run first: `git status`, `git diff`, `git log --oneline -5`,
`git diff main...HEAD`. Review ALL branch commits, then:

```bash
gh pr create --title "feat: ..." --body "$(cat <<'EOF'
## Summary
<bullets>

#### Test plan
<checklist of what was verified>
EOF
)"
```
