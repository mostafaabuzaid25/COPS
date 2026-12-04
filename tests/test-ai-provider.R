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
             model = "m-fast", model_fast = "m-fast", model_deep = "m-deep",
             stream = FALSE, rate_per_min = 100L,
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

r <- cops_ai_chat(msgs, cfg = mk(model = "", model_fast = "", model_deep = ""))
check("missing model fails validation",
      !r$ok && r$refusal == "misconfigured")

# Single-model contract: mode argument is accepted for back-compat but
# ignored — every request uses cfg$model.
r <- cops_ai_chat(msgs, mode = "deep", cfg = mk())
check("mode is ignored — single model always",
      isTRUE(r$ok) && jsonlite::fromJSON(calls[[length(calls)]]$body)$model == "m-fast")
calls <- list()  # transport stub consumed — clear before egress assertions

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

# Happy path + single-model routing + stats
reset_stats()
r <- cops_ai_chat(msgs, mode = "fast", cfg = mk())
check("remote happy path returns content",
      isTRUE(r$ok) && r$content == "pong" && r$model == "m-fast")
body <- jsonlite::fromJSON(calls[[1]]$body)
check("single model used regardless of mode", body$model == "m-fast")
r <- cops_ai_chat(msgs, mode = "deep", cfg = mk())
check("legacy deep mode still resolves the one model",
      jsonlite::fromJSON(calls[[2]]$body)$model == "m-fast")
check("stats record ok count", .cops_ai_env$stats$ok == 2L)

# Back-compat: sites with only model_fast/model_deep still resolve.
cfg_bc <- mk(); cfg_bc$model <- NULL
r <- cops_ai_chat(msgs, cfg = cfg_bc)
check("legacy model_fast still honored when model unset",
      isTRUE(r$ok) && r$model == "m-fast")

# Rate limit — sliding window refusal.
reset_stats()
r1 <- cops_ai_chat(msgs, cfg = mk(rate_per_min = 1L),
                   session = list(authenticated = TRUE, user = "rl", token = ""))
r2 <- cops_ai_chat(msgs, cfg = mk(rate_per_min = 1L),
                   session = list(authenticated = TRUE, user = "rl", token = ""))
check("second request inside the minute is rate_limited",
      isTRUE(r1$ok) && !r2$ok && r2$refusal == "rate_limited")
r3 <- cops_ai_chat(msgs, cfg = mk(rate_per_min = 1L),
                   session = list(authenticated = TRUE, user = "other", token = ""))
check("rate limit is per-user", isTRUE(r3$ok))

# Shiny passes reactives, not strings — the user key must dereference.
check("reactive session$user dereferences for rate-limit/audit",
      identical(.cops_ai_session_user(list(user = function() "shiny-user")), "shiny-user") &&
        identical(.cops_ai_session_user(list(user = "plain")), "plain") &&
        identical(.cops_ai_session_user(NULL), "anon"))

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

# request_overrides merge + reasoning fallback
reset_stats()
.cops_ai_env$transport <- function(method, url, body, token, timeout, ca) {
  calls[[length(calls) + 1L]] <<- list(body = body)
  list(ok = TRUE, http_status = 200L, text =
    '{"choices":[{"message":{"content":"","reasoning":"reasoned-answer"}}]}')
}
r <- cops_ai_chat(msgs, cfg = mk(request_overrides = list(think = FALSE)))
b <- jsonlite::fromJSON(calls[[1]]$body)
check("request_overrides merge into body + reasoning fallback",
      isTRUE(r$ok) && isFALSE(b$think) && r$content == "reasoned-answer")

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

# Fleet-context grounding
fx_nodes <- list(
  aiscli01 = list(hostname = "aiscli01", rack = "KH05", ru = "10",
                  profile = "compute", power = "on",
                  ssh_status = "reachable", collected_at = "2026-10-30T10:00:00Z",
                  slurm = list(state = "idle", state_flags = "", reason = ""),
                  os = list(cpu_pct = 3.1, memory_pct = 22, ncpu = 40,
                            load_1 = 0.4, load_5 = 0.3, load_15 = 0.2),
                  sel = NULL, jobs = list()),
  aiscli02 = list(hostname = "aiscli02", rack = "KH05", ru = "11",
                  profile = "compute", power = "off",
                  ssh_status = "unreachable", has_gpu = FALSE,
                  slurm = list(state = "down", reason = "hw fail"),
                  jobs = list(list(), list())))
fx_data <- list(nodes = fx_nodes,
                meta = list(generated_at = "2026-10-30T10:05:00Z"))
ctx <- cops_ai_context("give me status aiscli01", fx_data)
check("context includes fleet summary + matched node digest",
      grepl("nodes=2", ctx) && grepl("NODE aiscli01:", ctx) &&
        grepl("rack=KH05", ctx) && grepl("state=idle", ctx) &&
        !grepl("NODE aiscli02:", ctx))
check("context counts power states",
      grepl("on=1,off=1", ctx) || grepl("off=1,on=1", ctx))
ctx2 <- cops_ai_context("how many nodes total?", fx_data)
check("no hostname mention -> fleet summary only",
      grepl("nodes=2", ctx2) && !grepl("NODE aiscli", ctx2))
check("empty/missing snapshot -> empty context",
      cops_ai_context("status aiscli01", list()) == "" &&
        cops_ai_context("status aiscli01", NULL) == "")
ctx3 <- cops_ai_context("aiscli02 jobs?", fx_data)
check("second node digest + job count",
      grepl("NODE aiscli02:", ctx3) && grepl("jobs_on_node: 2", ctx3) &&
        grepl("reason=hw fail", ctx3))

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

# SSE incremental parsing — streaming deltas, [DONE] terminator, partial
# tail held until the frame completes.
sse <- paste0(
  'data: {"choices":[{"delta":{"content":"Hel"}}]}\n\n',
  'data: {"choices":[{"delta":{"content":"lo"}}]}\n\n',
  'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n',
  'data: [DONE]\n\n')
p1 <- .cops_ai_sse_parse(sse, 0L)
check("SSE parse extracts all deltas", p1$delta == "Hello" && isTRUE(p1$done))

# Thinking-model frames: delta.reasoning is suppressed from the live
# stream but retained as a separate fallback channel.
sse_r <- paste0(
  'data: {"choices":[{"delta":{"content":"","reasoning":"hmm"}}]}\n\n',
  'data: {"choices":[{"delta":{"content":"answer"}}]}\n\n',
  'data: [DONE]\n\n')
pr <- .cops_ai_sse_parse(sse_r, 0L)
check("reasoning deltas never enter the content stream",
      pr$delta == "answer" && pr$reasoning_delta == "hmm")
partial <- 'data: {"choices":[{"delta":{"content":"A"}}]}\n\ndata: {"cho'
p2 <- .cops_ai_sse_parse(partial, 0L)
check("SSE holds partial frame", p2$delta == "A" && !p2$done &&
        p2$offset < nchar(partial))

# Cancel releases the concurrency slot + audits.
reset_stats()
begun <- list(pending = TRUE, handle = list(
  files = list(proc = NULL, hdr = tempfile(), out = tempfile(),
               code = tempfile(), err = tempfile()),
  acquired = TRUE, model = "m-fast", session = list(user = "u")))
.cops_ai_env$inflight <- 1L
cops_ai_chat_cancel(begun)
check("cancel releases slot", .cops_ai_env$inflight == 0L)
check("cancel on non-pending is a no-op", !isTRUE(cops_ai_chat_cancel(list(pending = FALSE))))

# Streamed-text rescue: an SSE body the finish parser cannot read still
# resolves ok when deltas accumulated — reasoning stays out of the live
# bubble, the answer is CoT-sanitized, and latency is not zeroed.
reset_stats()
out_f <- tempfile(); code_f <- tempfile()
writeLines(c('data: {"choices":[{"delta":{"content":"Hi"}}]}', '',
             'data: [DONE]'), out_f)
writeLines("200", code_f)
begun <- list(pending = TRUE, handle = list(
  files = list(proc = NULL, hdr = tempfile(), out = out_f,
               code = code_f, err = tempfile(),
               started = as.numeric(Sys.time()), deadline_s = 75),
  acquired = TRUE, model = "m-fast", cfg = mk(stream = TRUE),
  t0 = proc.time()[["elapsed"]] - 2, stream = TRUE,
  sse_offset = nchar(paste(readLines(out_f), collapse = "\n")) + 1L,
  acc = "Let me check the LIVE FLEET CONTEXT first.\n\nThere are 212 nodes on.",
  acc_reasoning = "", messages = list(), mode = "fast",
  session = list(user = "u", authenticated = TRUE)))
res <- cops_ai_chat_poll(begun)
check("stream rescue completes done", isTRUE(res$done))
check("stream rescue ok", isTRUE(res$result$ok))
check("stream rescue sanitizes CoT",
      !grepl("let me check", res$result$content, ignore.case = TRUE) &&
      grepl("212 nodes", res$result$content))
check("stream rescue keeps real latency", res$result$latency_ms >= 1000L)

# Timeout-cut stream: deltas accumulated reasoning only, no finish frame
# ever arrived -> refusal is model_timeout, not narration-only.  Mirrors
# the 60s-timeout refusal shape seen against a thinking model that never
# reached its content channel.
reset_stats()
out_f2 <- tempfile(); code_f2 <- tempfile()
writeLines(c('data: {"choices":[{"delta":{"reasoning":"still thinking"}}]}',
             '', 'data: {"choices":[{"delta":{"reasoning":"more"}}]}'), out_f2)
writeLines("200", code_f2)
begun <- list(pending = TRUE, handle = list(
  files = list(proc = NULL, hdr = tempfile(), out = out_f2,
               code = code_f2, err = tempfile(),
               started = as.numeric(Sys.time()), deadline_s = 75),
  acquired = TRUE, model = "m-fast", cfg = mk(stream = TRUE),
  t0 = proc.time()[["elapsed"]] - 62, stream = TRUE,
  sse_offset = nchar(paste(readLines(out_f2), collapse = "\n")) + 1L,
  acc = "", acc_reasoning = "Let me think about the fleet.",
  messages = list(), mode = "fast",
  session = list(user = "u", authenticated = TRUE)))
res <- cops_ai_chat_poll(begun)
check("timeout-cut refusal kind", identical(res$result$refusal, "model_timeout"))
check("timeout-cut names the clock", grepl("timed out", res$result$detail))

# Same reasoning-only accumulation WITH a real finish frame -> the model
# genuinely ended without an answer -> narration-only refusal survives.
out_f3 <- tempfile(); code_f3 <- tempfile()
writeLines(c('data: {"choices":[{"delta":{"reasoning":"hmm"},',
             '"finish_reason":"length"}]}', '', 'data: [DONE]'), out_f3)
writeLines("200", code_f3)
begun <- list(pending = TRUE, handle = list(
  files = list(proc = NULL, hdr = tempfile(), out = out_f3,
               code = code_f3, err = tempfile(),
               started = as.numeric(Sys.time()), deadline_s = 75),
  acquired = TRUE, model = "m-fast", cfg = mk(stream = TRUE),
  t0 = proc.time()[["elapsed"]] - 5, stream = TRUE,
  sse_offset = nchar(paste(readLines(out_f3), collapse = "\n")) + 1L,
  finish_reason = "length",
  acc = "", acc_reasoning = "Let me think about the fleet.",
  messages = list(), mode = "fast",
  session = list(user = "u", authenticated = TRUE)))
res <- cops_ai_chat_poll(begun)
check("finish-framed refusal stays unusable",
      identical(res$result$refusal, "unusable_response"))

# Status exposes the single model.
st <- cops_ai_status(mk())
check("status.model is the configured model", identical(st$model, "m-fast"))

cat(sprintf("\n%d passed, %d failed\n", pass, fail))
if (fail > 0L) quit(status = 1L)
