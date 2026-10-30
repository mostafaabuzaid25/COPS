#!/usr/bin/env Rscript
# test-ai-provider.R — AI provider contract fixtures: disabled mode, config
# validation, egress gate, allowlist, secrets handling, no-silent-fallback,
# permission boundary, GPU detection, concurrency, stats.

`%||%` <- function(a, b) if (is.null(a) || length(a) == 0L) b else a
source("R/ai_provider.R")

pass <- 0L; fail <- 0L
check <- function(name, expr) {
  ok <- isTRUE(tryCatch(expr, error = function(e) FALSE))
  if (ok) { pass <<- pass + 1L; cat(" ok -", name, "\n") }
  else    { fail <<- fail + 1L; cat("FAIL -", name, "\n") }
}
base <- list(provider = "remote", enabled = TRUE,
             base_url = "http://127.0.0.1:8080",
             model_fast = "m-fast", model_deep = "m-deep",
             api_key_env = "", timeout_s = 5, context_limit = 4096,
             concurrency_limit = 2L, egress_allowed = FALSE,
             external_allowlist = character(0), ca_bundle = "",
             fallback = character(0))
mk <- function(...) modifyList(base, list(...))

# Stub transport — records calls, returns canned OpenAI-shaped responses.
calls <- list()
.cops_ai_env$transport <- function(method, url, body, token, timeout, ca) {
  calls[[length(calls) + 1L]] <<- list(method = method, url = url,
                                      body = body, token = token)
  if (grepl("FAIL", url)) return(list(ok = FALSE, text = "boom", http_status = 503L))
  if (grepl("/v1/models", url))
    return(list(ok = TRUE, http_status = 200L,
                text = '{"data":[{"id":"m-fast"},{"id":"m-deep"}]}'))
  list(ok = TRUE, http_status = 200L, text =
    '{"choices":[{"message":{"content":"pong"}}],"usage":{"total_tokens":7}}')
}
reset_stats <- function() {
  .cops_ai_env$stats <- list(ok = 0L, err = 0L, lat_ms = numeric(0), err_5m = numeric(0))
  .cops_ai_env$inflight <- 0L; calls <<- list()
}
msgs <- list(list(role = "user", content = "ping"))

cat("== AI provider contract ==\n")
reset_stats()
r <- cops_ai_chat(msgs, cfg = mk(provider = "disabled", enabled = FALSE))
check("disabled provider refuses with ai_disabled",
      !r$ok && r$refusal == "ai_disabled" && length(calls) == 0L)

r <- cops_ai_chat(msgs, cfg = mk(provider = "bogus"))
check("unknown provider type is a validation refusal",
      !r$ok && r$refusal == "misconfigured")

r <- cops_ai_chat(msgs, cfg = mk(base_url = ""))
check("missing base_url fails validation",
      !r$ok && r$refusal == "misconfigured")

r <- cops_ai_chat(msgs, cfg = mk(model_fast = "", model_deep = ""))
check("missing models fails validation",
      !r$ok && r$refusal == "misconfigured")

# Egress gate
ext <- mk(provider = "external", base_url = "https://api.openai.com",
          api_key_env = "COPS_TEST_AI_KEY")
r <- cops_ai_chat(msgs, cfg = ext)
check("external without egress_allowed is refused before transport",
      !r$ok && r$refusal == "egress_blocked" && length(calls) == 0L)

r <- cops_ai_chat(msgs, cfg = mk(provider = "external",
                                 base_url = "https://evil.example.com",
                                 egress_allowed = TRUE,
                                 external_allowlist = c("api.openai.com"),
                                 api_key_env = "COPS_TEST_AI_KEY"))
check("external host outside allowlist is refused",
      !r$ok && r$refusal == "egress_blocked" && length(calls) == 0L)

Sys.setenv(COPS_TEST_AI_KEY = "sk-test-123")
r <- cops_ai_chat(msgs, cfg = mk(provider = "external",
                                 base_url = "https://api.openai.com",
                                 egress_allowed = TRUE,
                                 external_allowlist = c("api.openai.com"),
                                 api_key_env = "COPS_TEST_AI_KEY"))
check("approved external request carries Bearer token from env",
      isTRUE(r$ok) && calls[[1]]$token == "sk-test-123")
Sys.unsetenv("COPS_TEST_AI_KEY")

# Happy path + model routing + stats
reset_stats()
r <- cops_ai_chat(msgs, mode = "fast", cfg = mk())
check("remote happy path returns content",
      isTRUE(r$ok) && r$content == "pong" && r$model == "m-fast")
body <- jsonlite::fromJSON(calls[[1]]$body)
check("fast mode routes to model_fast", body$model == "m-fast")
r <- cops_ai_chat(msgs, mode = "deep", cfg = mk())
check("deep mode routes to model_deep",
      jsonlite::fromJSON(calls[[2]]$body)$model == "m-deep")
check("stats record ok count", .cops_ai_env$stats$ok == 2L)

# No silent fallback
reset_stats()
r <- cops_ai_chat(msgs, cfg = mk(base_url = "http://127.0.0.1:9/FAIL"))
check("provider failure returns provider_error, no retry",
      !r$ok && r$refusal == "provider_error" && length(calls) == 1L)
check("failure recorded in stats", .cops_ai_env$stats$err == 1L)

# Explicit configured fallback: one hop only
reset_stats()
.cops_ai_env$transport <- function(method, url, body, token, timeout, ca) {
  calls[[length(calls) + 1L]] <<- list(url = url, body = body)
  if (grepl("FAIL", url)) return(list(ok = FALSE, text = "boom", http_status = 503L))
  list(ok = TRUE, http_status = 200L, text =
    '{"choices":[{"message":{"content":"fallback-pong"}}]}')
}
r <- cops_ai_chat(msgs, cfg = mk(
  base_url = "http://127.0.0.1:9/FAIL",
  fallback = list(list(provider = "local",
                       base_url = "http://127.0.0.1:8080"))))
check("explicit fallback list retries once and reports source",
      isTRUE(r$ok) && r$content == "fallback-pong" &&
        identical(r$fell_back_from, "remote") && length(calls) == 2L)

# Permission boundary
reset_stats()
.cops_ai_env$transport <- function(method, url, body, token, timeout, ca) {
  calls[[length(calls) + 1L]] <<- list(url = url)
  list(ok = TRUE, http_status = 200L, text =
    '{"choices":[{"message":{"content":"pong"}}]}')
}
cops_capability_allowed <- function(auth, user, cap, token) FALSE
r <- cops_ai_chat(msgs, cfg = mk(), session = list(authenticated = TRUE,
                                                 user = "u", token = "t"))
check("session without ai:use is refused",
      !r$ok && r$refusal == "permission_denied" && length(calls) == 0L)
cops_capability_allowed <- function(auth, user, cap, token)
  identical(cap, "ai:use")
r <- cops_ai_chat(msgs, cfg = mk(), session = list(authenticated = TRUE,
                                                 user = "u", token = "t"))
check("session with ai:use passes", isTRUE(r$ok))
rm(cops_capability_allowed)

# Concurrency limit -> busy refusal
reset_stats()
.cops_ai_env$inflight <- 2L
r <- cops_ai_chat(msgs, cfg = mk(concurrency_limit = 2L, queue_wait_s = 0.1))
check("saturated queue refuses with busy",
      !r$ok && r$refusal == "busy")

# GPU detection: stub nvidia-smi + absent binary
reset_stats()
smi <- tempfile()
writeLines(c('#!/bin/sh',
  'echo "0, Tesla P100-PCIE-16GB, 16384, 1204, 535.54.03"'), smi)
Sys.chmod(smi, "0755")
g <- cops_ai_gpu_info(smi)
check("nvidia-smi GPU inventory parsed",
      isTRUE(g$present) && g$gpus[[1]]$mem_total_mb == 16384 &&
        grepl("P100", g$gpus[[1]]$name))
check("missing nvidia-smi -> present=FALSE",
      !isTRUE(cops_ai_gpu_info("/nonexistent/nvidia-smi")$present))

# Status surface
reset_stats()
.cops_ai_env$transport <- function(method, url, body, token, timeout, ca) {
  if (grepl("/v1/models", url))
    return(list(ok = TRUE, http_status = 200L,
                text = '{"data":[{"id":"m-fast"}]}'))
  list(ok = FALSE, text = "no health", http_status = 404L)
}
st <- cops_ai_status(mk())
check("status reports ready + advertised models",
      st$state == "ready" && "m-fast" %in% st$models)
st <- cops_ai_status(mk(provider = "disabled", enabled = FALSE))
check("status reports disabled cleanly", st$state == "disabled")
st <- cops_ai_status(mk(base_url = ""))
check("status reports misconfigured with reason",
      st$state == "misconfigured" && nzchar(st$blocked_reason))

# Env overrides in cops_ai_config()
Sys.setenv(COPS_AI_PROVIDER = "local", COPS_AI_BASE_URL = "http://127.0.0.1:8080",
           COPS_AI_MODEL_FAST = "env-fast")
cfg <- cops_ai_config()
check("COPS_AI_* env overrides resolve", cfg$provider == "local" &&
        cfg$model_fast == "env-fast" && isTRUE(cfg$enabled))
Sys.unsetenv(c("COPS_AI_PROVIDER", "COPS_AI_BASE_URL", "COPS_AI_MODEL_FAST"))

# Save config: atomic write to a fixture site.yml
tmpd <- tempfile(); dir.create(tmpd)
cops_site_config_path <- function() file.path(tmpd, "site.yml")
res <- cops_ai_save_config(list(provider = "local",
  base_url = "http://127.0.0.1:8080", model_fast = "m-fast",
  model_deep = "m-deep", api_key_env = "COPS_AI_API_KEY",
  timeout_s = 30, concurrency_limit = 4, egress_allowed = FALSE,
  external_allowlist = character(0)))
saved <- yaml::read_yaml(file.path(tmpd, "site.yml"))
check("site.yml ai: block persists atomically",
      isTRUE(res$ok) && saved$ai$provider == "local" &&
        as.character(file.info(file.path(tmpd, "site.yml"))$mode) == "600")
rm(cops_site_config_path)

cat(sprintf("\n%d passed, %d failed\n", pass, fail))
if (fail > 0L) quit(status = 1L)
