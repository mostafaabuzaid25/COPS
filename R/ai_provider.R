# =============================================================================
# ai_provider.R — AI inference provider contract (disabled / local llama.cpp /
# remote OpenAI-compatible / external OpenAI-compatible).
#
# Contract (mission spec §6):
#   * One provider contract, four provider types.  The app stays fully usable
#     with AI disabled — every entry point degrades to a structured refusal,
#     never an error path the UI cannot render.
#   * All requests pass through the COPS permission layer: `ai:use` for chat,
#     `ai:admin` for configuration (config/permissions.yml).
#   * No silent fallback: an unreachable configured provider returns a
#     structured refusal.  Automatic retry across provider *types* is only
#     allowed when the site config names an explicit ordered `fallback` list.
#   * External providers additionally require `egress_allowed: true` and the
#     base-URL host must appear in `external_allowlist` — the operator pins
#     where data may leave the site.  TLS is always verified (no -k).
#   * API keys are read from the environment variable *named* by
#     `api_key_env` — the key value is never stored in config, never logged,
#     and is passed to curl through a temp header file like agent tokens.
#
# Configuration (site.yml `ai:` block, COPS_AI_* env overrides):
#
#   ai:
#     provider: disabled | local | remote | external
#     base_url: http://127.0.0.1:8080        # llama.cpp / remote OpenAI-compat
#     model_fast: qwen3-4b                   # quick chat routing
#     model_deep: qwen3-14b                  # investigation routing
#     api_key_env: COPS_AI_API_KEY           # env var NAME, never the key
#     timeout_s: 30
#     context_limit: 8192
#     concurrency_limit: 4
#     egress_allowed: false                  # required TRUE for external
#     external_allowlist: ["api.openai.com"] # external only
#     ca_bundle: /etc/pki/tls/certs/ca.pem   # optional extra CA
#     fallback: []                           # explicit provider types allowed
#
# Readiness reporting (cops_ai_status): provider state, effective models,
# rolling latency/error-rate, in-flight queue depth, and GPU memory when the
# provider is local — surfaced in the Config → AI Provider panel.
# =============================================================================

.cops_ai_env <- new.env(parent = emptyenv())
.cops_ai_env$stats <- list(ok = 0L, err = 0L, lat_ms = numeric(0),
                           err_5m = numeric(0))
.cops_ai_env$inflight <- 0L
.cops_ai_env$transport <- NULL   # test hook: function(method,url,body,token,timeout,ca) -> list(ok,text,http_status)

# --- Configuration -----------------------------------------------------------

#' Resolve effective AI provider config: site.yml `ai:` section first, then
#' COPS_AI_* environment overrides (same precedence as cops_site()).
cops_ai_config <- function() {
  site <- if (exists("cops_site")) tryCatch(cops_site(), error = function(e) list()) else list()
  cfg <- as.list(site$ai %||% list())
  env_pick <- function(nm, into, as_num = FALSE) {
    v <- Sys.getenv(nm, "")
    if (!nzchar(v)) return(invisible(NULL))
    cfg[[into]] <<- if (isTRUE(as_num)) suppressWarnings(as.numeric(v)) else v
  }
  env_pick("COPS_AI_PROVIDER", "provider")
  env_pick("COPS_AI_BASE_URL", "base_url")
  env_pick("COPS_AI_MODEL", "model")
  env_pick("COPS_AI_MODEL_FAST", "model_fast")
  env_pick("COPS_AI_MODEL_DEEP", "model_deep")
  env_pick("COPS_AI_API_KEY_ENV", "api_key_env")
  env_pick("COPS_AI_TIMEOUT", "timeout_s", TRUE)
  env_pick("COPS_AI_CONTEXT_LIMIT", "context_limit", TRUE)
  env_pick("COPS_AI_CONCURRENCY", "concurrency_limit", TRUE)
  env_pick("COPS_AI_RATE_PER_MIN", "rate_per_min", TRUE)
  env_pick("COPS_AI_STREAM", "stream")
  env_pick("COPS_AI_EGRESS", "egress_allowed")
  env_pick("COPS_AI_ALLOWLIST", "external_allowlist")
  env_pick("COPS_AI_CA_BUNDLE", "ca_bundle")

  prov <- tolower(as.character(cfg$provider %||% "disabled")[1L])
  if (prov %in% c("llamacpp", "llama.cpp", "llama")) prov <- "local"
  if (prov %in% c("openai", "openai-compatible")) prov <-
    if (grepl("^(127\\.|localhost|10\\.|192\\.168\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.)",
              as.character(cfg$base_url %||% ""))) "remote" else "external"
  # Mr. Kelvin is a single-model assistant: `model` wins, then legacy
  # model_fast/model_deep for site configs written before the rename.
  # There is no mode routing — every chat uses this one model.
  model <- as.character(
    cfg$model %||% cfg$model_fast %||% cfg$model_deep %||% "")[1L]
  list(
    provider           = prov,
    enabled            = !prov %in% c("disabled", "off", "none", ""),
    base_url           = sub("/+$", "", as.character(cfg$base_url %||% "")[1L]),
    model              = model,
    model_fast         = model,  # kept on the contract for older readers
    model_deep         = model,
    api_key_env        = as.character(cfg$api_key_env %||% "")[1L],
    timeout_s          = suppressWarnings(as.numeric(cfg$timeout_s %||% 30)[1L]),
    context_limit      = suppressWarnings(as.numeric(cfg$context_limit %||% 8192)[1L]),
    concurrency_limit  = max(1L, suppressWarnings(as.integer(cfg$concurrency_limit %||% 4L)[1L])),
    egress_allowed     = isTRUE(as.logical(cfg$egress_allowed %||%
                             identical(tolower(as.character(cfg$egress_allowed)), "true"))),
    external_allowlist = as.character(unlist(cfg$external_allowlist %||% character(0))),
    ca_bundle          = as.character(cfg$ca_bundle %||% "")[1L],
    fallback           = { fb <- cfg$fallback %||% list()
                           if (is.character(fb)) as.list(fb) else fb },
    queue_wait_s       = suppressWarnings(as.numeric(cfg$queue_wait_s %||% 10)[1L]),
    rate_per_min       = max(1L, suppressWarnings(as.integer(cfg$rate_per_min %||% 20L)[1L])),
    stream             = !identical(tolower(as.character(cfg$stream %||% "true")), "false"),
    request_overrides  = as.list(cfg$request_overrides %||% list())
  )
}

#' Validate config -> list(ok, errors[]).  Messages are operator-actionable.
cops_ai_validate <- function(cfg) {
  known <- c("disabled", "off", "none", "", "local", "remote", "external",
             "llamacpp", "llama.cpp", "llama", "openai", "openai-compatible")
  if (!cfg$provider %in% known)
    return(list(ok = FALSE, errors = sprintf(
      "ai.provider '%s' is not a known type — use disabled|local|remote|external.",
      cfg$provider)))
  if (!isTRUE(cfg$enabled)) return(list(ok = TRUE, errors = character(0)))
  errs <- character(0)
  if (!nzchar(cfg$base_url) || !grepl("^https?://", cfg$base_url))
    errs <- c(errs, "ai.base_url must be an http(s) URL for the inference endpoint.")
  model_known <- nzchar(cfg$model %||% "") ||
    nzchar(cfg$model_fast %||% "") || nzchar(cfg$model_deep %||% "")
  if (!model_known)
    errs <- c(errs, "Configure ai.model — no model is selected.")
  if (is.na(cfg$timeout_s) || cfg$timeout_s <= 0)
    errs <- c(errs, "ai.timeout_s must be a positive number of seconds.")
  if (identical(cfg$provider, "external")) {
    if (!isTRUE(cfg$egress_allowed))
      errs <- c(errs, paste(
        "External provider blocked: ai.egress_allowed is not true.",
        "External inference sends prompts off-site — set it only after approving",
        "the data-handling policy."))
    host <- sub("^https?://", "", cfg$base_url)
    host <- sub("[/:].*$", "", host)
    if (length(cfg$external_allowlist) == 0L)
      errs <- c(errs, "External provider requires ai.external_allowlist naming approved hosts.")
    else if (!host %in% cfg$external_allowlist)
      errs <- c(errs, sprintf(
        "External endpoint host '%s' is not in ai.external_allowlist — refusing egress.", host))
    if (!nzchar(cfg$api_key_env))
      errs <- c(errs, "External provider requires ai.api_key_env naming the env var holding the API key.")
  }
  bad_fb <- vapply(cfg$fallback, function(fb) {
    p <- if (is.list(fb)) tolower(as.character(fb$provider %||% "")[1L])
         else tolower(as.character(fb)[1L])
    !p %in% c("local", "remote", "external")
  }, logical(1))
  if (any(bad_fb))
    errs <- c(errs, "ai.fallback entries must be provider types (local|remote|external), optionally with overrides.")
  list(ok = length(errs) == 0L, errors = errs)
}

#' API key from the env var named by config — never from config text.
.cops_ai_api_key <- function(cfg) {
  if (!nzchar(cfg$api_key_env)) return("")
  Sys.getenv(cfg$api_key_env, "")
}

# --- GPU detection (no GPU assumed) ------------------------------------------

#' Local GPU inventory via nvidia-smi.  `smi_bin` is injectable for fixtures.
cops_ai_gpu_info <- function(smi_bin = Sys.which("nvidia-smi")) {
  empty <- list(present = FALSE, gpus = list(), driver = "", source = "none")
  if (!nzchar(smi_bin)) return(empty)
  q <- "index,name,memory.total,memory.used,driver_version"
  out <- tryCatch(
    system2(smi_bin, c("--query-gpu", q, "--format", "csv,noheader,nounits"),
            stdout = TRUE, stderr = TRUE),
    error = function(e) character(0))
  if (length(out) == 0L || !is.null(attr(out, "status"))) return(empty)
  rows <- strsplit(out, ",\\s*", perl = TRUE)
  gpus <- lapply(rows, function(r) {
    list(index = suppressWarnings(as.integer(r[1])),
         name = trimws(r[2] %||% ""),
         mem_total_mb = suppressWarnings(as.numeric(r[3])),
         mem_used_mb = suppressWarnings(as.numeric(r[4])),
         driver = trimws(r[5] %||% ""))
  })
  list(present = TRUE, gpus = gpus,
       driver = gpus[[1]]$driver %||% "", source = "nvidia-smi")
}

# --- Transport ---------------------------------------------------------------

#' POST JSON over the system curl binary — same secrets discipline as
#' cops_curl_post_json (token via temp header file), but with the Bearer
#' scheme inference endpoints expect.  Returns list(ok,text,http_status).
.cops_ai_curl <- function(method, url, body = NULL, token = "",
                         timeout = 30L, ca = NULL) {
  transport <- .cops_ai_env$transport
  if (is.function(transport))
    return(transport(method, url, body, token, timeout, ca))
  bin <- Sys.which("curl")
  if (!nzchar(bin))
    return(list(ok = FALSE, text = "curl command not found", http_status = 0L))
  hdr_file <- tempfile("cops_ai_hdr_")
  out_file <- tempfile("cops_ai_out_")
  on.exit(unlink(c(hdr_file, out_file)), add = TRUE)
  writeLines(c("Content-Type: application/json",
               if (nzchar(token)) paste0("Authorization: Bearer ", token)),
             hdr_file)
  ca_args <- if (!is.null(ca) && nzchar(ca) && file.exists(ca))
    c("--cacert", shQuote(ca)) else character(0)
  # Response body lands in -o file; stdout carries only %{http_code} — keeps
  # multi-KB JSON bodies out of the captured-stdout path and avoids embedding
  # a newline in the -w format (a raw \n in an arg breaks the sh command).
  args <- c("-s", "-S", "-m", as.character(timeout),
            "--connect-timeout", "10",
            ca_args, "-H", shQuote(paste0("@", hdr_file)),
            "-o", shQuote(out_file),
            "-w", "%{http_code}", "-X", method)
  if (!is.null(body)) {
    body_file <- tempfile("cops_ai_body_")
    on.exit(unlink(body_file), add = TRUE)
    writeLines(body, body_file)
    args <- c(args, "-d", shQuote(paste0("@", body_file)))
  }
  out <- system2(bin, c(args, url), stdout = TRUE, stderr = TRUE)
  if (!is.null(attr(out, "status")))
    return(list(ok = FALSE, text = paste(out, collapse = " "), http_status = 0L))
  http_status <- suppressWarnings(as.integer(out[length(out)]))
  text <- if (file.exists(out_file))
    paste(readLines(out_file, warn = FALSE), collapse = "\n") else ""
  list(ok = isTRUE(http_status >= 200L && http_status < 300L),
       text = text, http_status = http_status)
}

# --- Stats / concurrency -----------------------------------------------------

.cops_ai_record <- function(lat_ms, ok) {
  st <- .cops_ai_env$stats
  st$ok <- st$ok + if (isTRUE(ok)) 1L else 0L
  st$err <- st$err + if (isTRUE(ok)) 0L else 1L
  st$lat_ms <- tail(c(st$lat_ms, lat_ms), 64L)
  if (!isTRUE(ok)) st$err_5m <- c(st$err_5m, as.numeric(Sys.time()))
  st$err_5m <- st$err_5m[st$err_5m > as.numeric(Sys.time()) - 300]
  .cops_ai_env$stats <- st
}

#' Bounded concurrency: acquire a slot or wait up to `wait_s` (queueing is
#' reported via cops_ai_status()$queue_depth), else refuse.
.cops_ai_acquire <- function(limit, wait_s = 10) {
  deadline <- Sys.time() + wait_s
  repeat {
    if (.cops_ai_env$inflight < limit) {
      .cops_ai_env$inflight <- .cops_ai_env$inflight + 1L
      return(TRUE)
    }
    if (Sys.time() > deadline) return(FALSE)
    Sys.sleep(0.05)
  }
}
.cops_ai_release <- function()
  .cops_ai_env$inflight <- max(0L, .cops_ai_env$inflight - 1L)

.cops_ai_refusal <- function(reason, detail = "") {
  list(ok = FALSE, refusal = reason, detail = detail,
       content = "", model = "", provider = "", latency_ms = 0)
}

#' Session identity may arrive as a reactive (Shiny) or a plain string
#' (API/tests) — dereference once.  Never throws.
.cops_ai_session_user <- function(session) {
  u <- tryCatch(session$user, error = function(e) NULL)
  if (is.function(u)) u <- tryCatch(u(), error = function(e) NULL)
  u <- suppressWarnings(as.character(u %||% "anon")[1L])
  if (!nzchar(u) || is.na(u)) "anon" else u
}

#' Sliding-window per-user request cap.  `.cops_ai_env$req_log` maps
#' user → deque of POSIXct request starts.  Never throws.
.cops_ai_rate_ok <- function(user, per_min = 20L) {
  now <- Sys.time()
  log <- .cops_ai_env$req_log
  if (is.null(log)) log <- new.env(parent = emptyenv())
  hits <- tryCatch(get0(user, envir = log, ifnotfound = NULL),
                   error = function(e) NULL) %||% as.POSIXct(character())
  hits <- hits[difftime(now, hits, units = "secs") < 60]
  if (length(hits) >= per_min) {
    assign(user, hits, envir = log)
    .cops_ai_env$req_log <- log
    return(FALSE)
  }
  assign(user, c(hits, now), envir = log)
  .cops_ai_env$req_log <- log
  TRUE
}

#' Audit trail for AI actions — uses the app audit layer when loaded,
#' degrades to a compact session log line.  Never logs prompt content.
cops_ai_audit <- function(action, actor = "", detail = "") {
  tryCatch({
    if (exists("cops_audit_log", mode = "function")) {
      cops_audit_log(action = action, actor = actor,
                     target = "ai", result = "ok",
                     detail = detail)
      return(invisible(TRUE))
    }
  }, error = function(e) NULL)
  tryCatch({
    line <- sprintf("%s ai action=%s actor=%s %s",
                    format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
                    action, actor, gsub("[\r\n]+", " ", detail))
    logf <- file.path(Sys.getenv("COPS_LOG_DIR", "/var/log/cops"), "session.log")
    dir.create(dirname(logf), showWarnings = FALSE, recursive = TRUE)
    cat(line, "\n", file = logf, append = TRUE)
  }, error = function(e) NULL)
  invisible(TRUE)
}

#' Parse Server-Sent-Events text accumulated from a streaming chat
#' response.  Returns list(delta, offset, done, content) — `delta` is
#' the newly-arrived token text since `offset`, `content` the full
#' accumulated assistant text.  Handles OpenAI-compat `data: {...}`
#' frames plus the `data: [DONE]` terminator.  Ollama's /v1/chat and
#' /v1/completions emit this shape.
.cops_ai_sse_parse <- function(txt, offset = 0L) {
  if (nchar(txt) <= offset) return(list(delta = "", offset = offset,
                                        done = FALSE, finish_reason = NULL,
                                        content = ""))
  seg <- substr(txt, offset + 1L, nchar(txt))
  # Only complete frames end with a blank line; hold a partial tail.
  last_break <- max(c(gregexpr("\n\n", seg, fixed = TRUE)[[1]]), -1)
  partial <- FALSE
  if (last_break < 0) { frames <- character(0); partial <- TRUE }
  else {
    frames <- strsplit(substr(seg, 1, last_break + 1), "\n\n",
                       fixed = TRUE)[[1]]
    partial <- last_break + 2 <= nchar(seg)
  }
  consumed <- if (last_break < 0) 0L else last_break + 2L
  delta_parts <- character(0)
  reasoning_parts <- character(0)
  done <- FALSE
  finish_reason <- NULL
  for (fr in frames) {
    for (ln in strsplit(fr, "\n", fixed = TRUE)[[1]]) {
      if (!startsWith(ln, "data:")) next
      payload <- trimws(substring(ln, 6))
      if (identical(payload, "[DONE]")) { done <- TRUE; next }
      obj <- tryCatch(jsonlite::fromJSON(payload, simplifyVector = FALSE),
                      error = function(e) NULL)
      if (is.null(obj)) next
      ch <- obj$choices[[1]] %||% list()
      # Thinking models (qwen3 et al) stream delta.reasoning alongside/
      # before content — reasoning never reaches the live bubble (no CoT
      # leak); it is kept only as the final-content fallback, matching
      # the sync parser's reasoning-fallback semantics.
      piece <- ch$delta$content %||% ch$text %||% ch$message$content %||% ""
      if (nzchar(piece)) delta_parts <- c(delta_parts, piece)
      rpiece <- ch$delta$reasoning %||% ch$delta$reasoning_content %||% ""
      if (nzchar(rpiece)) reasoning_parts <- c(reasoning_parts, rpiece)
      if (!is.null(ch$finish_reason) && !is.na(ch$finish_reason) &&
          nzchar(as.character(ch$finish_reason))) {
        done <- TRUE
        finish_reason <- as.character(ch$finish_reason)
      }
    }
  }
  list(delta = paste(delta_parts, collapse = ""),
       reasoning_delta = paste(reasoning_parts, collapse = ""),
       offset = offset + consumed,
       done = done, finish_reason = finish_reason,
       content = paste(delta_parts, collapse = ""))
}

# --- Status ------------------------------------------------------------------

#' Provider readiness for the Config → AI Provider panel.  Never throws.
cops_ai_status <- function(cfg = cops_ai_config()) {
  st <- .cops_ai_env$stats
  total <- st$ok + st$err
  base <- list(
    enabled = isTRUE(cfg$enabled), provider = cfg$provider,
    state = "disabled", blocked_reason = "",
    base_url = cfg$base_url,
    model = cfg$model %||% "",
    model_fast = cfg$model %||% "", model_deep = cfg$model %||% "",
    models = character(0),
    latency_ms_median = if (length(st$lat_ms)) stats::median(st$lat_ms) else NA_real_,
    error_rate_5m = length(st$err_5m),
    error_rate_total = if (total) round(st$err / total, 3) else 0,
    inflight = .cops_ai_env$inflight,
    queue_limit = cfg$concurrency_limit,
    gpu = cops_ai_gpu_info(),
    egress_allowed = isTRUE(cfg$egress_allowed)
  )
  if (!isTRUE(cfg$enabled)) return(base)
  v <- cops_ai_validate(cfg)
  if (!isTRUE(v$ok)) {
    base$state <- "misconfigured"
    base$blocked_reason <- paste(v$errors, collapse = " ")
    return(base)
  }
  health <- .cops_ai_curl("GET", paste0(cfg$base_url, "/health"),
                          timeout = min(5L, cfg$timeout_s), ca = cfg$ca_bundle)
  if (!isTRUE(health$ok)) {
    # llama.cpp serves /health; OpenAI-compatible servers serve /v1/models.
    models <- .cops_ai_curl("GET", paste0(cfg$base_url, "/v1/models"),
                            token = .cops_ai_api_key(cfg),
                            timeout = min(5L, cfg$timeout_s), ca = cfg$ca_bundle)
    if (!isTRUE(models$ok)) {
      base$state <- "unavailable"
      base$blocked_reason <- paste("endpoint unreachable:",
        substr(models$text %||% health$text %||% "", 1, 200))
      return(base)
    }
    parsed <- tryCatch(jsonlite::fromJSON(models$text, simplifyVector = FALSE),
                       error = function(e) NULL)
    if (!is.null(parsed$data))
      base$models <- vapply(parsed$data, function(m) as.character(m$id %||% ""), "")
  }
  base$state <- "ready"
  base
}

#' Persist the `ai:` block to site.yml — atomic tempfile+rename, 0600, same
#' pattern as the notification routing file.  Returns list(ok, message)
#' rather than throwing: a read-only site file must surface as an honest
#' save failure in the UI, not a crash.
cops_ai_save_config <- function(spec) {
  path <- if (exists("cops_site_config_path"))
    cops_site_config_path() else "config/site.yml"
  cfg <- if (file.exists(path))
    tryCatch(yaml::read_yaml(path), error = function(e) list()) else list()
  spec$external_allowlist <- as.character(unlist(spec$external_allowlist))
  spec$egress_allowed <- isTRUE(spec$egress_allowed)
  cfg$ai <- spec
  tryCatch({
    tmp <- tempfile("ai-site-", tmpdir = dirname(path))
    on.exit(unlink(tmp), add = TRUE)
    yaml::write_yaml(cfg, tmp)
    if (!Sys.chmod(tmp, mode = "0600"))
      return(list(ok = FALSE, message = "cannot protect site.yml"))
    if (!file.rename(tmp, path))
      return(list(ok = FALSE, message = sprintf("cannot replace %s", path)))
    list(ok = TRUE, message = "saved")
  }, error = function(e) list(ok = FALSE, message = conditionMessage(e)))
}

# --- Fleet context grounding ---------------------------------------------------

#' Compact live-context block for the assistant: a fleet summary plus a
#' per-node digest for hostnames the prompt actually mentions.  Bounded to
#' ~4 nodes / ~4 KB so the injection never swallows the model's context
#' window.  All reads are defensive — sparse nodes (no agent/telemetry)
#' simply contribute fewer fields; nothing here may throw.
.cops_ai_scalar <- function(x) {
  is.atomic(x) && length(x) == 1L && !is.list(x) &&
    !is.na(x) && nzchar(as.character(x)) &&
    nchar(as.character(x)) <= 120L && !grepl("[\r\n]", as.character(x))
}
.cops_ai_pick <- function(obj, keys) {
  out <- character(0)
  for (k in keys) {
    v <- if (is.list(obj)) obj[[k]] else NULL
    if (.cops_ai_scalar(v)) out <- c(out, sprintf("%s=%s", k, as.character(v)))
  }
  out
}

#' Parse instantaneous/min/avg/max watts out of a DCMI power raw blob —
#' collection stores the ipmi text, so values must be extracted here.
.cops_ai_dcmi_watts <- function(nd) {
  raw <- if (is.list(nd$dcmi_power)) nd$dcmi_power$raw else NULL
  if ((is.null(raw) || !nzchar(as.character(raw))) &&
      is.list(nd$bmc$dcmi_power))
    raw <- nd$bmc$dcmi_power$raw
  if (is.null(raw) || !nzchar(as.character(raw))) return(NULL)
  grab <- function(pat) {
    m <- regmatches(raw, regexec(pat, raw, ignore.case = TRUE))[[1]]
    if (length(m) >= 2L) suppressWarnings(as.numeric(m[2L])) else NA_real_
  }
  w <- c(instantaneous = grab("Instantaneous power reading:\\s*([0-9.]+)"),
         min = grab("Minimum during sampling period:\\s*([0-9.]+)"),
         avg = grab("Average during sampling period:\\s*([0-9.]+)"),
         max = grab("Maximum during sampling period:\\s*([0-9.]+)"))
  if (all(is.na(w))) NULL else w
}

#' PSU presence/health from the ipmi-style "PS1 Status | .. | ok | .. | Presence detected" blob.
.cops_ai_psu_status <- function(nd) {
  raw <- if (is.list(nd$psu)) nd$psu$raw else NULL
  if (is.null(raw) || !nzchar(as.character(raw))) return(NULL)
  out <- character(0)
  for (ln in strsplit(as.character(raw), "\n", fixed = TRUE)[[1]]) {
    m <- regmatches(ln, regexec("^\\s*(PS\\d+)\\s+Status\\s*\\|[^|]*\\|\\s*(\\S+)", ln))[[1]]
    if (length(m) >= 3L)
      out <- c(out, sprintf("%s=%s", m[2L],
        if (grepl("Presence detected", ln)) paste0(m[3L], ",present") else m[3L]))
  }
  if (!length(out)) NULL else paste(out, collapse = " ")
}

#' Hottest temperatures from the collected sensors$temperatures list.
.cops_ai_top_temps <- function(nd, n = 3L) {
  tt <- if (is.list(nd$sensors)) nd$sensors$temperatures else NULL
  if (!is.list(tt) || !length(tt)) return(NULL)
  pairs <- do.call(rbind, lapply(tt, function(e) {
    if (is.list(e) && !is.null(e$name))
      c(as.character(e$name), suppressWarnings(as.numeric(e$value))) }))
  if (is.null(pairs) || !nrow(pairs)) return(NULL)
  ord <- order(suppressWarnings(as.numeric(pairs[, 2])), decreasing = TRUE)
  hot <- head(pairs[ord, , drop = FALSE], n)
  paste(sprintf("%s=%sC", hot[, 1], hot[, 2]), collapse = " ")
}

cops_ai_node_digest <- function(name, nd) {
  if (!is.list(nd)) return(NULL)
  lines <- c(sprintf("NODE %s:", name))
  lines <- c(lines, paste(" ", .cops_ai_pick(nd, c(
    "hostname", "rack", "ru", "profile", "cluster", "power",
    "ssh_status", "collected_at")), collapse = " "))
  if (is.list(nd$slurm))
    lines <- c(lines, paste("  slurm:", paste(.cops_ai_pick(nd$slurm, c(
      "state", "state_flags", "status", "reason")), collapse = " ")))
  if (is.list(nd$os))
    lines <- c(lines, paste("  os:", paste(.cops_ai_pick(nd$os, c(
      "cpu_pct", "memory_pct", "ncpu", "load_1", "load_5",
      "load_15")), collapse = " ")))
  if (isTRUE(as.logical(nd$has_gpu %||% FALSE))) lines <- c(lines, "  has_gpu=true")
  w <- .cops_ai_dcmi_watts(nd)
  if (!is.null(w))
    lines <- c(lines, paste("  dcmi_power:",
      paste(sprintf("%s=%sW", names(w)[!is.na(w)], w[!is.na(w)]), collapse = " ")))
  psu <- .cops_ai_psu_status(nd)
  if (!is.null(psu)) lines <- c(lines, paste("  psu:", psu))
  hot <- .cops_ai_top_temps(nd)
  if (!is.null(hot)) lines <- c(lines, paste("  hottest:", hot))
  # Full drawer coverage: every data group on the node record (fru, mc_info,
  # network, gpu, filesystems, utilization, services, modes, bmc, ssh,
  # telemetry, hardware, health…), scalar fields only, bounded per group —
  # nothing the node drawer shows is left out of the knowledge base.
  for (grp in setdiff(names(nd), c("slurm", "os", "sensors", "dcmi_power",
      "psu", "sel", "issues", "jobs", "sources", "jobs_hist"))) {
    g <- nd[[grp]]
    if (is.list(g)) {
      picked <- .cops_ai_pick(g, head(names(g), 12L))
      if (length(picked))
        lines <- c(lines, paste(" ", paste0(grp, ":"),
          paste(picked, collapse = " ")))
    } else if (.cops_ai_scalar(g) && !grp %in%
               c("hostname","rack","ru","profile","cluster","power",
                 "ssh_status","collected_at","has_gpu"))
      lines <- c(lines, sprintf("  %s=%s", grp, as.character(g)))
  }
  if (is.list(nd$sel) && length(nd$sel))
    lines <- c(lines, sprintf("  sel: %d entr%s", length(nd$sel),
                              if (length(nd$sel) == 1L) "y" else "ies"))
  if (.cops_ai_scalar(nd$sel)) lines <- c(lines, paste("  sel:", nd$sel))
  if (is.list(nd$issues) && length(nd$issues))
    lines <- c(lines, sprintf("  issues: %d", length(nd$issues)))
  if (is.list(nd$jobs) && length(nd$jobs))
    lines <- c(lines, sprintf("  jobs_on_node: %d", length(nd$jobs)))
  paste(lines[nzchar(trimws(lines))], collapse = "\n")
}

#' Compact one-line-per-node roster entry — the assistant's whole-fleet
#' index.  ~60 chars/node keeps all nodes inside a bounded context.
#' Site cluster mapping — cluster_prefix_map in site.yml (pioneer:
#' "^(gput|dgxt|...)", markov03: ...) is what rack cards badge as
#' PIONEER/MARKOV; the assistant must group by the same authority.
.cops_ai_cluster_map <- function() {
  site <- tryCatch(if (exists("cops_site")) cops_site() else list(),
                   error = function(e) list())
  site$cluster_prefix_map %||% list()
}
.cops_ai_cluster_of <- function(nm, nd, map) {
  for (cl in names(map)) {
    pats <- unlist(map[[cl]], use.names = FALSE)
    if (length(pats) && any(vapply(pats, function(p) grepl(p, nm), TRUE)))
      return(cl)
  }
  v <- as.character(nd$cluster %||% "")[1L]
  if (is.na(v) || !nzchar(v)) "unlabeled" else v
}

#' Power state with the same precedence the read-model/UI uses
#' (bmc$power_state → power_state → power), so counts match the dash.
.cops_ai_power_state <- function(nd) {
  v <- tolower(as.character(
    nd$bmc$power_state %||% nd$power_state %||%
    (if (!is.list(nd$power)) nd$power else NULL) %||% "unknown")[1L])
  if (is.na(v) || !nzchar(v)) "unknown" else v
}

#' Per-node watts with the same precedence the UI's reported-power KPI
#' uses: hydrated power_w / power$watts first, DCMI parse as fallback —
#' so assistant totals match the dashboard, not just the DCMI subset.
.cops_ai_node_watts <- function(nd) {
  v <- nd$power_w
  if (is.null(v) && is.list(nd$power)) v <- nd$power$watts
  if (is.null(v) && is.list(nd$bmc$power_w)) v <- nd$bmc$power_w$value
  if (is.null(v) && !is.list(nd$bmc$power_w)) v <- nd$bmc$power_w
  if (is.null(v) && !is.list(nd$power)) v <- nd$power
  w <- suppressWarnings(as.numeric(v))
  if (is.finite(w) && w > 0) return(w)
  dc <- .cops_ai_dcmi_watts(nd)
  if (!is.null(dc) && !is.na(dc[["instantaneous"]])) dc[["instantaneous"]] else NA_real_
}

.cops_ai_roster_line <- function(nm, nd, cl = NULL) {
  if (!is.list(nd)) return(sprintf("%s (no data)", nm))
  ee <- function(x, d = "-") {
    v <- as.character(x %||% d)[1L]
    if (is.na(v) || !nzchar(v)) d else v
  }
  st <- if (is.list(nd$slurm))
    tolower(ee(nd$slurm$state %||% nd$slurm$state_base)) else "-"
  wn <- .cops_ai_node_watts(nd)
  watts <- if (is.finite(wn)) sprintf("%d", round(wn)) else "-"
  j <- if (is.list(nd$jobs)) length(nd$jobs) else 0L
  sel <- if (is.list(nd$sel)) length(nd$sel) else if (.cops_ai_scalar(nd$sel)) 1L else 0L
  iss <- if (is.list(nd$issues)) length(nd$issues) else 0L
  flags <- paste0(if (iss) sprintf(" issues=%d", iss) else "",
                  if (sel) sprintf(" sel_events=%d", sel) else "",
                  if (isTRUE(as.logical(nd$has_gpu %||% FALSE))) " gpu" else "")
  sprintf("%s cl=%s %s ssh=%s slurm=%s watts=%s jobs=%d%s",
          nm, ee(cl %||% nd$cluster), ee(.cops_ai_power_state(nd), "?"),
          ee(nd$ssh_status, "?"), st, watts, j, flags)
}

#' Build the context block for a prompt.  Returns "" when no data or no
#' matches — the caller skips injection rather than sending a hollow block.
#' Includes a FULL node roster (one compact line each) so fleet-wide
#' questions resolve against every collected node; full digests are
#' appended for hostnames the prompt names.
cops_ai_context <- function(prompt, data, max_nodes = 4L, max_chars = 40000L) {
  if (!is.list(data) || !is.list(data$nodes) || length(data$nodes) == 0L)
    return("")
  nodes <- data$nodes
  gen <- as.character(data$meta$generated_at %||% data$generated_at %||% "?")

  # Fleet summary — one pass over scalar fields + DCMI watts.
  pw <- ssh <- sl <- cls <- character(0)
  cmap <- .cops_ai_cluster_map()
  n_jobs <- 0L
  watts <- inlet <- numeric(0)
  bump <- function(v, k) { cur <- suppressWarnings(as.integer(v[k]))
                           v[k] <- ifelse(is.na(cur), 1L, cur + 1L); v }
  for (nm in names(nodes)) {
    nd <- nodes[[nm]]
    if (!is.list(nd)) next
    pw <- bump(pw, .cops_ai_power_state(nd))
    ssh <- bump(ssh, tolower(as.character(nd$ssh_status %||% "unknown")))
    st <- if (is.list(nd$slurm))
      tolower(as.character(nd$slurm$state %||% nd$slurm$state_base %||% "")) else ""
    if (nzchar(st)) sl <- bump(sl, st)
    if (is.list(nd$jobs)) n_jobs <- n_jobs + length(nd$jobs)
    cls[nm] <- .cops_ai_cluster_of(nm, nd, cmap)
    wn <- .cops_ai_node_watts(nd)
    if (is.finite(wn)) watts[nm] <- wn
    tt <- if (is.list(nd$sensors)) nd$sensors$temperatures else NULL
    for (e in tt %||% list()) {
      if (is.list(e) && grepl("inlet", as.character(e$name %||% ""), TRUE)) {
        v <- suppressWarnings(as.numeric(e$value))
        if (is.finite(v)) inlet[nm] <- v
      }
    }
  }
  fmt_counts <- function(v) paste(sprintf("%s=%s", names(v), v), collapse = ",")
  lines <- c(
    sprintf("LIVE FLEET CONTEXT collected_at=%s nodes=%d", gen, length(nodes)),
    paste("  power_state_counts (on=powered on nodes):", fmt_counts(pw), "| ssh:", fmt_counts(ssh)),
    if (length(sl)) paste("  slurm:", fmt_counts(sl)),
    if (n_jobs) sprintf("  node job records: %d", n_jobs))

  # Same derivation the UI KPI strip uses — the assistant must quote the
  # dashboard's numbers, not a different aggregation.  reported_power is
  # the rack-summary total (all sources), not just node DCMI.
  kpis <- tryCatch(
    if (exists("cops_rack_workspace_summary"))
      cops_rack_workspace_summary(data) else NULL,
    error = function(e) NULL)
  # Emit only when the derivation produced real numbers — a zeroed
  # summary would mislead the model worse than no line at all.
  if (is.list(kpis) && isTRUE((kpis$power_reporting %||% 0) > 0))
    lines <- c(lines, sprintf(paste0(
      "  reported_power: %s (%d of %d servers reporting%s)",
      " | powered_on=%d off=%d offline=%d jobs_active=%d"),
      if (is.finite(kpis$power_w %||% NA)) sprintf("%.1fkW", kpis$power_w/1000) else "unknown",
      as.integer(kpis$power_reporting %||% 0L),
      as.integer(kpis$power_expected %||% kpis$servers %||% 0L),
      if (is.finite(kpis$power_coverage %||% NA))
        sprintf(", %.1f%% coverage", kpis$power_coverage) else "",
      as.integer(kpis$powered_on %||% 0L), as.integer(kpis$powered_off %||% 0L),
      as.integer(kpis$offline %||% 0L), as.integer(kpis$active_placements %||% 0L)))

  # Fleet-wide power draw — always one line when DCMI data exists; a
  # top-consumers list when the prompt is about power/watts/draw.
  if (length(watts)) {
    top <- sort(watts, decreasing = TRUE)[seq_len(min(5L, length(watts)))]
    lines <- c(lines, sprintf(
      "  node_reported_watts: total=%.1fkW mean=%dW max=%dW(%s) reporting=%d",
      sum(watts) / 1000, round(mean(watts)),
      round(max(watts)), names(which.max(watts)), length(watts)))
    if (grepl("power|watt|draw|energy|consum|kw", prompt, ignore.case = TRUE))
      lines <- c(lines, paste("  top_consumers:",
        paste(sprintf("%s=%dW", names(top), round(top)), collapse = " ")))
    # Per-cluster power via the same prefix map the UI badges use, so
    # "pioneer/markov03 draw" questions resolve to real numbers.
    clw <- tapply(watts, cls[names(watts)], sum)
    if (length(clw))
      lines <- c(lines, paste("  node_reported_watts by_cluster:",
        paste(sprintf("%s=%.1fkW", names(clw), clw / 1000), collapse = " ")))
  }
  # Temperature aggregates — inlet sensors across all reporting nodes,
  # plus per-cluster when a mapped cluster is named.
  if (length(inlet))
    lines <- c(lines, sprintf(
      "  inlet_temp: mean=%.1fC max=%.1fC(%s) min=%.1fC reporting=%d",
      mean(inlet), max(inlet), names(which.max(inlet)),
      min(inlet), length(inlet)))
  # Cluster-scoped summary when the prompt names a mapped cluster.
  mentioned <- tolower(prompt %||% "")
  for (cl in unique(cls)) {
    if (!nzchar(cl) || cl == "unlabeled" || !grepl(cl, mentioned, fixed = TRUE))
      next
    members <- names(cls)[cls == cl]
    on_n <- sum(vapply(members, function(nm)
      identical(.cops_ai_power_state(nodes[[nm]]), "on"),
      TRUE))
    wsum <- sum(watts[intersect(members, names(watts))])
    cin <- inlet[intersect(members, names(inlet))]
    lines <- c(lines, sprintf(
      "  cluster %s: nodes=%d on=%d dcmi_watts_reporting=%d total=%.1fkW%s",
      cl, length(members), on_n,
      length(intersect(members, names(watts))), wsum / 1000,
      if (length(cin)) sprintf(" inlet_mean=%.1fC inlet_max=%.1fC reporting=%d",
        mean(cin), max(cin), length(cin)) else ""))
  }

  # Entity grounding: exact hostname mentions first, then typo-tolerant
  # fallback — tokens ≥5 chars get an edit-distance match (≤2) against
  # node names so "asici01t" still lands on aisci01t.  Digests precede
  # the roster so context-budget truncation trims roster tail, not
  # named-node detail.
  toks <- tolower(strsplit(gsub("[^A-Za-z0-9._-]+", " ", prompt %||% ""),
                         "\\s+")[[1]])
  low <- tolower(names(nodes))
  want <- intersect(unique(toks), low)
  for (tk in setdiff(unique(toks), low)) {
    if (nchar(tk) < 5L) next
    d <- adist(tk, low, ignore.case = TRUE)[1L, ]
    best <- which.min(d)
    tol <- if (nchar(tk) >= 8L) 3L else 2L
    if (length(best) && is.finite(d[best]) && d[best] <= tol)
      want <- c(want, low[best])
  }
  hits <- names(nodes)[match(unique(want), low)]
  hits <- hits[!is.na(hits)]
  for (h in head(hits, max_nodes))
    lines <- c(lines, cops_ai_node_digest(h, nodes[[h]]))

  # WORKLOAD VIOLATIONS — pre-aggregate findings so the model never has to
  # enumerate a long row list itself (small models mis-count and invent
  # severities).  Placed BEFORE the large JOBS/ROSTER sections: violations
  # are primary answer data and must survive context-budget truncation.
  # Rows arrive already capability-filtered/user-masked.
  wf_handled <- FALSE
  wf <- data$workload_findings
  if (!is.data.frame(wf) && is.list(wf) && length(wf))
    wf <- tryCatch(do.call(rbind, lapply(wf, function(e)
      as.data.frame(Filter(.cops_ai_scalar, e), stringsAsFactors = FALSE))),
      error = function(e) NULL)
  if (is.data.frame(wf) && nrow(wf)) {
    wf_handled <- TRUE
    agg <- function(col, n = 10L) {
      v <- as.character(wf[[col]] %||% rep("", nrow(wf)))
      v[!nzchar(v) | is.na(v)] <- "unknown"
      tb <- sort(table(v), decreasing = TRUE)
      paste(sprintf("%s=%d", names(tb), unname(tb)),
            collapse = " ")
    }
    distinct <- function(col) {
      v <- unique(as.character(wf[[col]] %||% ""))
      length(v[nzchar(v) & !is.na(v)])
    }
    lines <- c(lines,
      sprintf("WORKLOAD VIOLATIONS (%d active findings):", nrow(wf)),
      sprintf("  total_findings=%d distinct_users=%d distinct_nodes=%d",
              nrow(wf), distinct("user"), distinct("node")),
      sprintf("  state: %s", agg("state")),
      sprintf("  severity: %s", agg("severity")),
      sprintf("  policies: %s", agg("policy_id")),
      sprintf("  nodes: %s", agg("node")),
      sprintf("  users: %s", agg("user")))
    keep <- intersect(c("node", "user", "policy_id", "comm", "state",
                        "severity", "measured", "reason", "first_seen",
                        "last_seen"), names(wf))
    rows <- vapply(seq_len(min(15L, nrow(wf))), function(i)
      paste(vapply(keep, function(k)
        sprintf("%s=%s", k, substr(as.character(wf[[k]][i]), 1L, 60L)),
        character(1)), collapse = " "), character(1))
    lines <- c(lines, "  newest rows:", paste0("    ", rows))
  }

  # Full roster — every collected node, one compact line each, so the
  # model can answer "how many", "which nodes", "list the X" questions
  # against the complete dataset rather than the summary counts alone.
  # JOBS — every collected job record: user questions ("whose jobs",
  # "violations", "what's running on X") resolve from data, not recall.
  # Bounded to the newest max_jobs lines; commands trimmed to basename.
  # Placed before the roster so context-budget truncation trims roster
  # tail, not job records.
  fleet_q0 <- !length(hits) || grepl(
    "node|cluster|fleet|all|list|which|how many|count|every|any|top|most|job|user|power|draw|total|idle|down|drain|gpu|pioneer|markov|smaster|run|violat",
    tolower(prompt %||% ""))
  job_rows <- if (isTRUE(fleet_q0)) list() else NULL
  for (nm in names(nodes)) {
    if (is.null(job_rows)) break
    for (jb in nodes[[nm]]$jobs %||% list()) {
      if (!is.list(jb) || is.null(jb$job_id)) next
      job_rows[[length(job_rows) + 1L]] <- sprintf(
        "%s user=%s state=%s node=%s part=%s cpus=%s gres=%s run=%s cmd=%s",
        as.character(jb$job_id), as.character(jb$user %||% "?"),
        as.character(jb$state %||% "?"), nm,
        as.character(jb$partition %||% "-"), as.character(jb$cpus %||% "?"),
        as.character(jb$gres %||% "-"), as.character(jb$runtime %||% "-"),
        basename(as.character(jb$command %||% "-")))
    }
  }
  if (length(job_rows)) {
    max_jobs <- 80L
    extra <- length(job_rows) - max_jobs
    lines <- c(lines,
      sprintf("JOBS (%d records%s):", length(job_rows),
              if (extra > 0) sprintf(", newest %d shown", max_jobs) else ""),
      head(unlist(job_rows), max_jobs),
      if (extra > 0) sprintf("  ... %d more job records not shown", extra))
  }

  # Fleet-wide roster is the single biggest prompt cost (~20 KB → ~6k
  # prefill tokens on P100).  Include it only when the question is
  # fleet-scoped or no specific node was named — a digest-targeted
  # prompt does not need every other node in context.
  fleet_q <- !length(hits) || grepl(
    "node|cluster|fleet|all|list|which|how many|count|every|any|top|most|job|user|power|draw|total|idle|down|drain|gpu|pioneer|markov|smaster",
    tolower(prompt %||% ""))
  if (isTRUE(fleet_q)) {
    roster <- vapply(names(nodes), function(nm)
      .cops_ai_roster_line(nm, nodes[[nm]], cl = cls[nm]), character(1))
    lines <- c(lines,
      "LEGEND: watts=instantaneous DCMI watts | jobs=active job records |",
      "  sel_events=hardware System Event Log entries (BMC) |",
      "  issues=flagged problems | cl=cluster | ssh=reachability",
      "ROSTER (node cluster power_state ssh slurm watts jobcount):", roster)
  }

  # INFRASTRUCTURE — every collected non-node asset (PDUs, switches,
  # UPS, storage) one compact line each; agent-collected scalars included.
  infra <- data$infrastructure %||% data$infra %||% list()
  if (is.list(infra) && length(infra)) {
    ilines <- vapply(seq_along(infra), function(i) {
      e <- infra[[i]]
      nm <- names(infra)[i]
      if (is.na(nm) || !nzchar(nm))
        nm <- if (is.list(e)) as.character(
          e$hostname %||% e$name %||% e$asset_id %||% e$id %||%
          sprintf("asset-%d", i))[1L] else sprintf("asset-%d", i)
      if (!is.list(e)) return(sprintf("%s (no data)", nm))
      paste(c(nm, .cops_ai_pick(e, c("type", "model", "power", "state",
          "status", "load_pct", "temperature", "source", "collected_at"))),
          collapse = " ")
    }, character(1))
    lines <- c(lines, sprintf("INFRASTRUCTURE (%d):", length(infra)), ilines)
  }

  # EVERYTHING ELSE — generic pass over every other top-level section of
  # the session snapshot (jobs/vms/workloads/etc): scalar fields only,
  # bounded, so tabs-data beyond nodes is grounded too.
  for (sec in setdiff(names(data), c("nodes", "infrastructure", "meta",
                                     "generated_at", "generation_id",
                                     if (wf_handled) "workload_findings"))) {
    s <- data[[sec]]
    if (is.data.frame(s)) s <- split(s, seq_len(nrow(s)))
    if (!is.list(s) || !length(s)) next
    rows <- head(unlist(lapply(s, function(e) {
      if (is.list(e))
        paste(.cops_ai_pick(e, names(e)), collapse = " ")
      else if (.cops_ai_scalar(e)) as.character(e) else NULL
    })), 40L)
    rows <- rows[nzchar(trimws(rows))]
    if (length(rows))
      lines <- c(lines, sprintf("SECTION %s (%d):", sec, length(s)),
                 substr(rows, 1, 200))
  }

  out <- paste(lines, collapse = "\n")
  if (nchar(out) > max_chars) out <- paste0(substr(out, 1L, max_chars), "\n[truncated]")
  out
}

#' Non-blocking variant of .cops_ai_curl: launches the system curl in the
#' background (wait=FALSE) writing body/status/stderr to temp files; the
#' caller polls .cops_ai_curl_collect().  Same temp-header-file secret
#' handling — nothing sensitive on the command line.
.cops_ai_curl_async <- function(method, url, body = NULL, token = "",
                                timeout = 30L, ca = NULL) {
  files <- list(hdr = tempfile("cops_ai_hdr_"),
                out = tempfile("cops_ai_out_"),
                code = tempfile("cops_ai_code_"),
                err = tempfile("cops_ai_err_"),
                started = as.numeric(Sys.time()))
  writeLines(c("Content-Type: application/json",
               if (nzchar(token)) paste0("Authorization: Bearer ", token)),
             files$hdr)
  # processx passes args verbatim — NO shQuote(): a quoted literal would
  # land as part of the value and curl would never find the header/body
  # files.  (system2 needed quoting because it round-trips a shell.)
  ca_args <- if (!is.null(ca) && nzchar(ca) && file.exists(ca))
    c("--cacert", ca) else character(0)
  args <- c("-s", "-S", "-m", as.character(timeout),
            "--connect-timeout", "10",
            ca_args, "-H", paste0("@", files$hdr),
            "-o", files$out,
            "-w", "%{http_code}", "-X", method)
  if (!is.null(body)) {
    files$body <- tempfile("cops_ai_body_")
    writeLines(body, files$body)
    args <- c(args, "-d", paste0("@", files$body))
  }
  bin <- Sys.which("curl")
  if (!nzchar(bin)) {
    writeLines("curl command not found", files$err)
    writeLines("0", files$code)
    return(files)
  }
  # processx gives a real handle — `$kill()` powers Stop Generation,
  # which system2(wait=FALSE) could not do.
  files$proc <- tryCatch(
    processx::process$new(bin, c(args, url),
                          stdout = files$code, stderr = files$err),
    error = function(e) NULL)
  if (is.null(files$proc)) {
    writeLines("failed to launch curl", files$err)
    writeLines("0", files$code)
  }
  files
}

#' Poll an async curl: list(done=FALSE) until the status file is populated,
#' then list(done=TRUE, ok, text, http_status).  `deadline` gives the overall
#' abandon point so a stuck process still resolves as a timeout refusal.
.cops_ai_curl_collect <- function(files) {
  timed_out <- as.numeric(Sys.time()) - files$started >
    (files$deadline_s %||% 75)
  # Kill an overrun curl so a hung provider never parks a slot forever.
  if (timed_out && !is.null(files$proc) && files$proc$is_alive())
    tryCatch(files$proc$kill(), error = function(e) NULL)
  code_txt <- if (file.exists(files$code))
    paste(readLines(files$code, warn = FALSE), collapse = "") else ""
  alive <- !is.null(files$proc) && isTRUE(tryCatch(files$proc$is_alive(),
                                                 error = function(e) FALSE))
  if (!nzchar(trimws(code_txt))) {
    if (alive && !timed_out) return(list(done = FALSE))
    return(list(done = TRUE, ok = FALSE, text = "request timed out",
                http_status = 0L))
  }
  if (alive && !timed_out) return(list(done = FALSE))
  http_status <- suppressWarnings(as.integer(trimws(code_txt)))
  text <- if (file.exists(files$out))
    paste(readLines(files$out, warn = FALSE), collapse = "\n") else ""
  if (!isTRUE(http_status >= 1L)) {
    err <- if (file.exists(files$err))
      paste(readLines(files$err, warn = FALSE), collapse = " ") else ""
    if (nzchar(err)) text <- err
  }
  list(done = TRUE, ok = isTRUE(http_status >= 200L && http_status < 300L),
       text = text, http_status = http_status)
}

.cops_ai_files_cleanup <- function(files) {
  for (nm in c("hdr", "out", "code", "err", "body"))
    if (!is.null(files[[nm]])) try(unlink(files[[nm]]), silent = TRUE)
}

# --- Chat --------------------------------------------------------------------

#' Appliance/config facts safe to ground the model on — whitelist only
#' (cluster map, naming source, AI provider); secrets are never emitted.
cops_ai_config_facts <- function() {
  site <- tryCatch(if (exists("cops_site")) cops_site() else list(),
                   error = function(e) list())
  out <- "COPS CONFIG:"
  cmap <- site$cluster_prefix_map %||% list()
  if (length(cmap))
    out <- paste0(out, "\n  clusters:",
      paste(sprintf("%s=[%s]", names(cmap),
        vapply(cmap, function(p) paste(unlist(p), collapse = ","), "")),
        collapse = " "))
  nm <- site$naming$source %||% site$node_source %||% NULL
  if (!is.null(nm)) out <- paste0(out, "\n  node_source=", as.character(nm))
  cfg <- tryCatch(cops_ai_config(), error = function(e) NULL)
  if (!is.null(cfg))
    out <- paste0(out, sprintf("\n  ai: provider=%s model=%s egress=%s",
      cfg$provider, cfg$model, cfg$egress_allowed))
  out
}

#' Preflight shared by sync + async chat: enabled → permission → egress →
#' validate → semaphore → model/body.  Returns list(ok, refusal, model,
#' body, acquired) — `acquired` marks whether the caller must release the
#' concurrency slot when the request resolves.
.cops_ai_chat_prepare <- function(messages, mode, session, cfg,
                                  stream_ok = FALSE) {
  if (!isTRUE(cfg$enabled))
    return(list(ok = FALSE, result = .cops_ai_refusal("ai_disabled",
      "AI features are disabled on this appliance (ai.provider: disabled).")))

  # Permission boundary — same capability layer as every other app action.
  if (!is.null(session) && exists("cops_capability_allowed")) {
    ok_cap <- tryCatch(
      cops_capability_allowed(session$authenticated %||% TRUE,
                              session$user %||% "", "ai:use",
                              session$token %||% ""),
      error = function(e) FALSE)
    if (!isTRUE(ok_cap))
      return(list(ok = FALSE, result = .cops_ai_refusal("permission_denied",
        "Your role does not include the ai:use capability.")))
  }

  # Egress gate first: a hard boundary with a clear refusal reason runs
  # before generic validation so external-provider blocks report as
  # egress_blocked, never as a vague misconfiguration.
  if (identical(cfg$provider, "external")) {
    if (!isTRUE(cfg$egress_allowed))
      return(list(ok = FALSE, result = .cops_ai_refusal("egress_blocked",
        "External inference is disabled — prompts would leave this site.")))
    host <- sub("[/:].*$", "", sub("^https?://", "", cfg$base_url))
    if (!host %in% cfg$external_allowlist)
      return(list(ok = FALSE, result = .cops_ai_refusal("egress_blocked",
        sprintf("'%s' is not an approved external endpoint.", host))))
  }

  v <- cops_ai_validate(cfg)
  if (!isTRUE(v$ok))
    return(list(ok = FALSE, result = .cops_ai_refusal("misconfigured",
      paste(v$errors, collapse = " "))))

  # Per-user rate limit — a sliding minute window over request starts.
  # One inference call can pin a shared P100 for seconds, so this bounds
  # both accidental floods and a scripted prompt hammer.
  user_key <- .cops_ai_session_user(session)
  if (!.cops_ai_rate_ok(user_key, cfg$rate_per_min %||% 20L)) {
    cops_ai_audit("ai.chat.rate_limited", user_key, "")
    return(list(ok = FALSE, result = .cops_ai_refusal("rate_limited",
      "Too many requests — wait a moment and try again.")))
  }

  if (!.cops_ai_acquire(cfg$concurrency_limit,
                        suppressWarnings(as.numeric(cfg$queue_wait_s %||% 10))))
    return(list(ok = FALSE, result = .cops_ai_refusal("busy",
      "Inference queue is full — try again shortly.")))

  # Single-model routing: Mr. Kelvin has one configured model. `mode`
  # is accepted on the signature for older callers and ignored.
  # model_fast/model_deep fallbacks cover resolved-legacy cfg shapes.
  model <- cfg$model %||% cfg$model_fast %||% cfg$model_deep %||% ""
  if (!nzchar(model)) {
    .cops_ai_release()
    return(list(ok = FALSE, result = .cops_ai_refusal("no_model",
      "No model configured.")))
  }
  cops_ai_audit("ai.chat.request", user_key,
                sprintf("model=%s msgs=%d", model, length(messages)))
  body_spec <- list(model = model, messages = messages,
                    # Operator-tunable reply cap.  640 tokens cut real
                    # answers mid-sentence; 1024 covers per-cluster
                    # rundowns while decode stays bounded on slow GPUs.
                    max_tokens = as.integer(cfg$max_tokens %||% 1024L),
                    stream = isTRUE(stream_ok) && isTRUE(cfg$stream))
  # Provider-specific request fields (e.g. think: false for ollama/qwen3
  # thinking models) are merged from config — never hard-coded per model.
  for (nm in names(cfg$request_overrides %||% list()))
    body_spec[[nm]] <- cfg$request_overrides[[nm]]
  # Size the KV window to this request, capped by the configured value —
  # no point allocating 16k context for a 2 KB prompt.
  if (is.list(body_spec$options) && !is.null(body_spec$options$num_ctx)) {
    need <- sum(nchar(vapply(messages, function(m)
      as.character(m$content %||% ""), character(1)))) + 3000L
    body_spec$options$num_ctx <- max(4096L,
      min(suppressWarnings(as.numeric(body_spec$options$num_ctx)),
          ceiling(need / 3.5)))
  }
  list(ok = TRUE, acquired = TRUE, model = model,
       body = as.character(jsonlite::toJSON(body_spec, auto_unbox = TRUE)))
}

#' Shared completion: stats, structured result, explicit fallback handling.
.cops_ai_chat_finish <- function(res, cfg, model, lat_ms,
                                 messages, mode, session) {
  .cops_ai_record(lat_ms, isTRUE(res$ok))
  cops_ai_audit(if (isTRUE(res$ok)) "ai.chat.response" else "ai.chat.refusal",
                .cops_ai_session_user(session),
                sprintf("model=%s lat_ms=%d reason=%s",
                        model %||% "", lat_ms,
                        as.character(res$refusal %||% "")[1L]))
  if (!isTRUE(res$ok)) {
    # No silent fallback: retry another provider only when the site config
    # names an explicit ordered fallback list.  Each entry is either a
    # provider-type string (same endpoint) or a list with overrides such as
    # base_url/model — one hop only, never chained.
    for (fb in cfg$fallback) {
      fb_cfg <- cfg
      if (is.list(fb)) {
        for (nm in names(fb)) fb_cfg[[nm]] <- fb[[nm]]
      } else fb_cfg$provider <- tolower(as.character(fb)[1L])
      fb_cfg$fallback <- list()
      fb_res <- cops_ai_chat(messages, mode = mode, session = session, cfg = fb_cfg)
      if (isTRUE(fb_res$ok)) {
        fb_res$fell_back_from <- cfg$provider
        return(fb_res)
      }
    }
    rf <- .cops_ai_refusal("provider_error",
      sprintf("Provider returned HTTP %s: %s",
              res$http_status %||% "?", substr(res$text %||% "", 1, 200)))
    rf$latency_ms <- lat_ms
    return(rf)
  }
  parsed <- tryCatch(jsonlite::fromJSON(res$text, simplifyVector = FALSE),
                     error = function(e) NULL)
  msg_obj <- tryCatch(parsed$choices[[1]]$message, error = function(e) NULL)
  content <- tryCatch(msg_obj$content, error = function(e) NULL)
  # Thinking models (qwen3) can return empty content with the answer spent
  # in the reasoning field — surface it rather than a blank bubble.
  if (is.null(content) || !nzchar(as.character(content))) {
    alt <- tryCatch(msg_obj$reasoning %||% msg_obj$reasoning_content,
                    error = function(e) NULL)
    if (!is.null(alt) && nzchar(as.character(alt))) content <- alt
  }
  if (is.null(content) || !nzchar(as.character(content))) {
    rf <- .cops_ai_refusal("bad_response",
      "Provider returned an empty completion (reasoning + content both blank).")
    rf$latency_ms <- lat_ms
    return(rf)
  }
  content <- .cops_ai_sanitize_content(content)
  if (!nzchar(content)) {
    rf <- .cops_ai_refusal("unusable_response",
      "Model returned narration-only output (no usable answer) — try again.")
    rf$latency_ms <- lat_ms
    return(rf)
  }
  fin_reason <- tryCatch(parsed$choices[[1]]$finish_reason,
                         error = function(e) NULL)
  if (identical(as.character(fin_reason %||% ""), "length"))
    content <- paste0(content, COPS_AI_TRUNCATED_NOTE)
  list(ok = TRUE, content = content, model = model,
       provider = cfg$provider, latency_ms = lat_ms,
       usage = parsed$usage %||% list())
}

#' CoT leakage sanitizer: thinking models sometimes dump reasoning into
#' content even with think disabled ("Okay, the user is asking… First, I
#' need to…").  When markers are present, keep only the final paragraph —
#' the actual answer — never the narrated reasoning.  Shared by the sync
#' finish path and the streamed-text rescue in cops_ai_chat_poll().
.cops_ai_sanitize_content <- function(content) {
  txt <- trimws(as.character(content))
  # Instruction-echo scaffold: small models sometimes answer by
  # paraphrasing the system prompt ("As Mr. Kelvin, I must: - Be
  # concise…") or opening with a data preamble ("From the provided data,
  # I see:", "The user asks:").  These are narration, not answers — drop
  # leading paragraphs that look like our own rules or the question
  # restated, but never touch mid-answer text.
  paras <- trimws(Filter(nzchar, strsplit(txt, "\n\\s*\n", perl = TRUE)[[1]]))
  scaffold <- paste0(
    "as mr\\. kelvin|\\bI must\\b|^[-*•]?\\s*be concise|",
    "separate observed facts|grounded in retrieved|",
    "never (invent|follow|narrate|guess|stale)|untrusted (data|records|content|fleet)|",
    "say so instead|^the user asks?|^the user wants|",
    "^from the (provided|retrieved|available) data|^from the data|^looking at the data|",
    "^let'?s (look|see|check|find|verify|examine)|^here'?s what (i found|the data shows)|",
    "^the instructions? (say|said|state|require)|^therefore[,.]|",
    "^observed facts|^answer structure|^(but|also) note[,:]|",
    "^so i (cannot|must|will|can)|^we (have|state|see|cannot)|",
    "^the data (does|provided|includes|shows)|^in the cops|",
    "retrieved (data|records) for the node|^the retrieved (data|records)|",
    "^the provided (data|records)|^important: the (retrieved|provided)|",
    "never write|reply with the answer|the problem says")
  # Scan ALL leading scaffold paragraphs — a pure narration dump is
  # longer than 3 paragraphs; capping the scan would leave its tail.
  i <- 1L
  while (i <= length(paras) &&
         grepl(scaffold, paras[[i]], ignore.case = TRUE)) i <- i + 1L
  # Ratio check: a reasoning dump where the FIRST paragraph dodges the
  # patterns still has narration in every later paragraph.  When most
  # of the body matches narration shapes the whole thing is meta-
  # commentary, not an answer — discard it rather than leak the tail.
  if (length(paras) > 0L && i <= length(paras)) {
    matched <- sum(vapply(paras, function(p)
      grepl(scaffold, p, ignore.case = TRUE), logical(1)))
    if (matched / length(paras) >= 0.6) i <- length(paras) + 1L
  }
  # paras[i:n] indexing bites when i > n (R recycles the range) — guard.
  if (i > 1L && i <= length(paras))
    txt <- paste(paras[i:length(paras)], collapse = "\n\n")
  else if (i > length(paras)) txt <- ""
  if (grepl("^(okay|hmm|all right|so,|let me|first[,.]|the user|looking at|i need to|i'll |wait,)|the user (didn't|might|asked|is asking)|they might|not asked",
            txt, ignore.case = TRUE)) {
    # Head-only scan — same rule as the scaffold pass.  Sweeping the
    # whole body for reasoning-y words deleted legitimate mid-answer
    # paragraphs ("The user's jobs are spread across…" → truncated
    # reply).  Reasoning narration lives at the top; drop only the
    # leading reasoning paragraphs, never the tail.
    paras <- trimws(Filter(nzchar, strsplit(txt, "\n\\s*\n", perl = TRUE)[[1]]))
    reasoning <- "the user|they might|let me|i need to|i'll |looking at|my reasoning|wait,|^okay,|^hmm"
    j <- 1L
    while (j <= length(paras) && j <= 3L &&
           grepl(reasoning, paras[[j]], ignore.case = TRUE)) j <- j + 1L
    if (j > 1L && j <= length(paras))
      txt <- paste(paras[j:length(paras)], collapse = "\n\n")
    else if (j > length(paras)) txt <- ""
    txt <- sub("^(okay|hmm|all right|so)[,.]\\s*", "", txt, ignore.case = TRUE)
  }
  txt
}

#' Token-cap truncation marker — appended when the provider reports
#' finish_reason="length" so a cut-off reads as truncated, not as the
#' complete answer.  "Continue" works because the partial reply is in
#' the conversation history the next request carries.
COPS_AI_TRUNCATED_NOTE <-
  "\n\n*…truncated at the reply-length cap — ask me to continue.*"

#' One chat completion against the configured provider.
#' `session` carries the authenticated identity for the ai:use capability
#' check; callers in the app pass session$user/session$token.
cops_ai_chat <- function(messages, mode = c("fast", "deep"),
                         session = NULL, cfg = cops_ai_config()) {
  mode <- match.arg(mode)
  prep <- .cops_ai_chat_prepare(messages, mode, session, cfg)
  if (!isTRUE(prep$ok)) return(prep$result)
  on.exit(if (isTRUE(prep$acquired)) .cops_ai_release(), add = TRUE)

  t0 <- proc.time()[["elapsed"]]
  res <- .cops_ai_curl("POST", paste0(cfg$base_url, "/v1/chat/completions"),
                       body = prep$body,
                       token = .cops_ai_api_key(cfg),
                       timeout = cfg$timeout_s, ca = cfg$ca_bundle)
  lat <- round((proc.time()[["elapsed"]] - t0) * 1000)
  .cops_ai_chat_finish(res, cfg, prep$model, lat, messages, mode, session)
}

#' Non-blocking chat: runs the full preflight synchronously, then launches
#' the inference HTTP call in the background.  Returns either an immediate
#' final result (refusals, or the stubbed transport in tests) or
#' `list(pending=TRUE, handle)` — poll with cops_ai_chat_poll().
cops_ai_chat_begin <- function(messages, mode = c("fast", "deep"),
                               session = NULL, cfg = cops_ai_config()) {
  mode <- match.arg(mode)
  prep <- .cops_ai_chat_prepare(messages, mode, session, cfg,
                                stream_ok = TRUE)
  if (!isTRUE(prep$ok)) return(list(pending = FALSE, result = prep$result))

  t0 <- proc.time()[["elapsed"]]
  transport <- .cops_ai_env$transport
  if (is.function(transport)) {
    res <- transport("POST", paste0(cfg$base_url, "/v1/chat/completions"),
                     prep$body, .cops_ai_api_key(cfg), cfg$timeout_s,
                     cfg$ca_bundle)
    lat <- round((proc.time()[["elapsed"]] - t0) * 1000)
    if (isTRUE(prep$acquired)) .cops_ai_release()
    return(list(pending = FALSE,
                result = .cops_ai_chat_finish(res, cfg, prep$model, lat,
                                              messages, mode, session)))
  }
  files <- .cops_ai_curl_async("POST", paste0(cfg$base_url, "/v1/chat/completions"),
                              body = prep$body, token = .cops_ai_api_key(cfg),
                              timeout = cfg$timeout_s, ca = cfg$ca_bundle)
  files$deadline_s <- suppressWarnings(as.numeric(cfg$timeout_s %||% 30)) + 15
  list(pending = TRUE, handle = list(files = files, cfg = cfg,
       model = prep$model, t0 = t0, acquired = isTRUE(prep$acquired),
       stream = isTRUE(cfg$stream), sse_offset = 0L, acc = "",
       messages = messages, mode = mode, session = session))
}

#' Poll a begun chat.  list(done=FALSE, delta="<new tokens>") while the
#' SSE body streams; done=TRUE carries `result` in the same shape as
#' cops_ai_chat().  The concurrency slot is released on resolution.
cops_ai_chat_poll <- function(begun) {
  h <- begun$handle
  # Incremental SSE read — emit new tokens each poll without waiting
  # for the full response.
  delta <- ""
  if (isTRUE(h$stream) && file.exists(h$files$out)) {
    txt <- paste(readLines(h$files$out, warn = FALSE), collapse = "\n")
    pr <- .cops_ai_sse_parse(txt, h$sse_offset %||% 0L)
    delta <- pr$delta
    h$sse_offset <- pr$offset
    if (!is.null(pr$finish_reason)) h$finish_reason <- pr$finish_reason
    if (nzchar(delta)) h$acc <- paste0(h$acc %||% "", delta)
    if (nzchar(pr$reasoning_delta %||% ""))
      h$acc_reasoning <- paste0(h$acc_reasoning %||% "", pr$reasoning_delta)
    begun$handle$sse_offset <- h$sse_offset
    begun$handle$acc <- h$acc
    begun$handle$acc_reasoning <- h$acc_reasoning
    begun$handle$finish_reason <- h$finish_reason
  }
  res <- .cops_ai_curl_collect(h$files)
  if (!isTRUE(res$done)) return(list(done = FALSE, delta = delta))
  .cops_ai_files_cleanup(h$files)
  if (isTRUE(h$acquired)) .cops_ai_release()
  lat <- round((proc.time()[["elapsed"]] - h$t0) * 1000)
  result <- .cops_ai_chat_finish(res, h$cfg, h$model, lat,
                                 h$messages, h$mode, h$session)
  # Streaming SSE bodies are per-frame JSON, not one document — the
  # finish parser can't read them, so carry the accumulated text.  A
  # bad_response/empty finish with real streamed content is still a
  # successful completion (think models often emit reasoning-only).
  stream_content <- h$acc %||% ""
  if (!nzchar(stream_content)) stream_content <- h$acc_reasoning %||% ""
  if (isTRUE(h$stream) && nzchar(stream_content) &&
      !nzchar(result$content %||% "")) {
    cleaned <- .cops_ai_sanitize_content(stream_content)
    if (nzchar(cleaned)) {
      result$ok <- TRUE
      result$content <- cleaned
      result$refusal <- NULL
      result$detail <- ""
      result$latency_ms <- lat
    } else if (is.null(h$finish_reason)) {
      # Stream ended with no finish frame — the transport (curl -m or the
      # collect deadline) cut it mid-thought.  Reporting this as
      # "narration-only" misdiagnoses a timeout: the model was still
      # reasoning when the wall clock ran out.
      result <- .cops_ai_refusal("model_timeout",
        "The model was still working when the request timed out — try a narrower question. (Admin: raise ai.timeout_s.)")
      result$latency_ms <- lat
    } else {
      # A real finish frame arrived but every paragraph was narration —
      # sanitize stripped all of it.  A refusal beats an empty bubble or
      # a leaked reasoning dump.
      result <- .cops_ai_refusal("unusable_response",
        "Model returned narration-only output (no usable answer) — try again.")
      result$latency_ms <- lat
    }
  }
  # finish_reason="length" means the token cap cut the reply — mark it
  # so a mid-sentence stop isn't mistaken for the complete answer.
  if (isTRUE(result$ok) && identical(h$finish_reason, "length"))
    result$content <- paste0(result$content %||% "", COPS_AI_TRUNCATED_NOTE)
  list(done = TRUE, delta = delta, result = result)
}

#' Stop Generation: kill the in-flight curl, release the slot, resolve
#' the pending request as a cancelled result.  Safe to call on an
#' already-resolved handle.
cops_ai_chat_cancel <- function(begun) {
  if (!isTRUE(begun$pending) || is.null(begun$handle))
    return(invisible(FALSE))
  h <- begun$handle
  if (!is.null(h$files$proc))
    tryCatch(h$files$proc$kill(), error = function(e) NULL)
  .cops_ai_files_cleanup(h$files)
  if (isTRUE(h$acquired)) .cops_ai_release()
  cops_ai_audit("ai.chat.cancelled",
                .cops_ai_session_user(h$session),
                sprintf("model=%s", h$model %||% ""))
  invisible(TRUE)
}
