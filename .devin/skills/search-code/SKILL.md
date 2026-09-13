---
name: search-code
trigger: search / rewrite code
description: Search and rewrite R source code in COPS. Use when finding patterns, call sites, or doing structural find-and-replace.
---

# Search code (COPS)

## Primary tools

Use the built-in grep/glob tools first — they cover ~95% of needs:

- `grep` (ripgrep): `pattern`, `path`, `glob_pattern` (e.g. `R/*.R`),
  `output_mode` content/files/count, `context_lines`, `case_insensitive`.
- `find_file_by_name` for path globs.
- `code_search` subagent for broad "where is X handled" questions.

```text
pattern: cops_agent_update_job_state\(   glob: R/**/*.R
```

COPS conventions that help searching:

- All exported functions are `cops_*` — searching the exact name finds
  every call site.
- Service/UI/route triplets share a stem: `agent_update` lives in
  `R/services/agent_update_service.R`, `R/api/routes_agent_updates.R`,
  and `R/agent_ui.R` — grep the stem to see the whole vertical.
- `bin/*` scripts have their own `source()` lists — grep them when a
  function must work headlessly.

## Structural search (optional)

`{astgrepr}` works when installed (`install.packages("astgrepr")`) —
AST queries for things regex can't express cleanly:

```r
library(astgrepr)
root <- tree_new(file = "R/agent_ui.R") |> tree_root()

# µNAME captures nodes; only functions with exactly 2 params
matches <- node_find_all(root,
  ast_rule(id = "two_arg", pattern = "µNAME <- function(µA, µB) µBODY"))
node_text_all(matches)
```

Metavariables: `µVAR` one node, `µµµ` zero-or-more; `~~VAR~~` in
replacements. Relational: `inside`, `has`, `precedes`, `follows`;
boolean: `all`, `any`, `not`.

```r
ast_rule(pattern = "df$µCOL")                              # any column access
ast_rule(pattern = "print(µA)",
         inside  = ast_rule(kind = "for_statement"))        # print in loop
ast_rule(any = list(ast_rule(pattern = "any(is.na(µµµ))"),
                    ast_rule(pattern = "any(duplicated(µµµ))")))
```

## Find and replace

```r
root  <- tree_root(tree_new(file = "R/my_file.R"))
fixes <- root |>
  node_find_all(ast_rule(id = "any_na", pattern = "any(is.na(µVAR))")) |>
  node_replace_all(any_na = "anyNA(~~VAR~~)")
writeLines(tree_rewrite(root, fixes), con = "R/my_file.R")
```

Prefer the `edit` tool for targeted changes; use astgrepr only for
repo-wide structural rewrites.
