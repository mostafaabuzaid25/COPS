#!/usr/bin/env Rscript
# tests/test-ai-wiring.R — BUG-001 regression: the AI modules must be
# reachable through the app's real source lists.  ai_provider.R,
# ai_context.R, ai_ui.R and ai_chat_ui.R once existed in NEITHER
# COPS_R_SOURCES nor COPS_R_SOURCES_LATE, so cops_ai_assistant_server
# (app_server.R session start) and cops_ai_config_ui (admin section)
# resolved to "could not find function" at runtime.
#
# The contract: the four modules appear in a source list in dependency
# order (provider → context → ui → chat_ui) before app_server.R, and
# after sourcing them the exported entry points exist.

expect <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)

# --- load-list membership + order --------------------------------------------
app_src <- paste(readLines("app.R", warn = FALSE), collapse = "\n")
expect(grepl("COPS_R_SOURCES_LATE", app_src, fixed = TRUE),
       "app.R must define COPS_R_SOURCES_LATE")

late <- local({
  e <- new.env()
  # Evaluate only the list literal — never source app.R (starts Shiny).
  # The list ends at the closing paren following "R/app_server.R" — an
  # inner comment may contain parens, so a naive [^)]* match truncates.
  m <- regmatches(app_src,
                  regexpr("COPS_R_SOURCES_LATE <- c\\((.*?)\"R/app_server\\.R\"\\s*\\)",
                          app_src))
  expect(nzchar(m), "COPS_R_SOURCES_LATE list literal must parse")
  eval(parse(text = m), envir = e)
  e$COPS_R_SOURCES_LATE
})

need <- c("R/ai_provider.R", "R/ai_context.R", "R/ai_ui.R",
          "R/ai_chat_ui.R")
pos <- match(need, late)
expect(!any(is.na(pos)),
       paste("AI modules missing from COPS_R_SOURCES_LATE:",
             paste(need[is.na(pos)], collapse = ", ")))
expect(all(diff(pos) > 0),
       "AI modules must load in dependency order: provider→context→ui→chat_ui")
srv <- match("R/app_server.R", late)
expect(!is.na(srv) && all(pos < srv),
       "AI modules must precede app_server.R in the load list")

# --- post-load resolvability ---------------------------------------------------
# Source ONLY the four modules (plus the env they attach state to) — the
# full app load is exercised by the suite, this pins the wiring contract.
for (f in need) source(f, local = globalenv())
for (fn in c("cops_ai_server", "cops_ai_config_ui",
             "cops_ai_assistant_server"))
  expect(exists(fn, mode = "function"),
         paste0(fn, " must resolve after sourcing the AI modules"))

cat("AI wiring tests: OK\n")
