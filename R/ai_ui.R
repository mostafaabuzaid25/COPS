# =============================================================================
# ai_ui.R — Config → AI Provider panel.
#
# Read model: cops_ai_status() (provider state, models, latency, error rate,
# queue, GPU memory).  Writes go through cops_ai_save_config() → site.yml `ai:`
# block; secrets are never rendered — the API key field only names the env
# var holding it.  Chat test requires ai:use; saving requires ai:admin.
# =============================================================================

cops_ai_config_ui <- function() {
  cops_config_workspace(
    "AI Provider",
    paste("Local llama.cpp, internal OpenAI-compatible, or approved external",
          "inference. The application stays fully usable with AI disabled."),
    icon_name = "microchip", eyebrow = "AI inference",
    class = "cops-config-ai",
    cops_config_panel("Provider status", uiOutput("ai_status_body")),
    cops_config_panel("Settings", uiOutput("ai_settings_body")),
    cops_config_panel("Chat smoke test", uiOutput("ai_test_body")))
}

#' Server wiring for the AI Provider panel — registered once alongside the
#' other config-module servers; `session_capability` is the cached checker.
cops_ai_server <- function(input, output, session,
                           session_capability = function(cap) FALSE,
                           session_user = NULL, session_token = NULL) {

  output$ai_status_body <- renderUI({
    invalidateLater(15000)
    st <- cops_ai_status()
    badge <- function(label, icon, kind) cops_config_badge(label, icon, kind)
    tone <- switch(st$state,
      ready = "good", disabled = "neutral", unavailable = "warn",
      misconfigured = "bad", "info")
    gpu_rows <- if (isTRUE(st$gpu$present)) {
      lapply(st$gpu$gpus, function(g) {
        pct <- if (!is.na(g$mem_total_mb) && g$mem_total_mb > 0)
          sprintf("%d%%", round(100 * g$mem_used_mb / g$mem_total_mb)) else "—"
        tags$li(sprintf("GPU %s · %s · %s / %s MB (%s) · driver %s",
                        g$index, g$name, g$mem_used_mb, g$mem_total_mb,
                        pct, g$driver))
      })
    } else tags$li("No local GPU detected (nvidia-smi not present).")
    tagList(
      div(class = "cops-config-badges",
        badge(paste("State:", st$state), "circle", tone),
        badge(paste("Provider:", st$provider), "plug", "info"),
        badge(paste("Egress:", if (st$egress_allowed) "allowed" else "denied"),
              "arrow-up-right-from-square",
              if (st$egress_allowed) "warn" else "good"),
        badge(sprintf("In-flight: %d / %d", st$inflight, st$queue_limit),
              "layer-group", "info"),
        badge(sprintf("Median latency: %s ms",
                      if (is.na(st$latency_ms_median)) "—"
                      else format(round(st$latency_ms_median), big.mark = ",")),
              "stopwatch", "info"),
        badge(sprintf("Errors (5m): %d", st$error_rate_5m), "bug",
              if (st$error_rate_5m > 0) "warn" else "good")),
      if (nzchar(st$blocked_reason))
        div(class = "alert alert-warning", st$blocked_reason),
      tags$ul(class = "cops-ai-gpu-list", gpu_rows),
      if (length(st$models))
        tags$p(class = "text-muted",
               paste("Models advertised:", paste(st$models, collapse = ", "))),
      tags$p(class = "text-muted",
             paste("Endpoint:", if (nzchar(st$base_url)) st$base_url else "—",
                   "· fast model:", st$model_fast,
                   "· deep model:", st$model_deep))
    )
  })

  can_admin <- function() isTRUE(session_capability("ai:admin"))
  can_use   <- function() isTRUE(session_capability("ai:use"))

  output$ai_settings_body <- renderUI({
    cfg <- cops_ai_config()
    ro <- !can_admin()
    fld <- function(id, label, value, ...) {
      if (ro) return(tags$p(tags$strong(label), ": ", code(value)))
      textInput(id, label, value = value, ...)
    }
    tagList(
      if (ro) div(class = "alert alert-info",
                  "Read-only — the ai:admin capability is required to change provider settings."),
      if (!ro) selectInput("ai_provider_type", "Provider type",
        choices = c("disabled", "local", "remote", "external"),
        selected = cfg$provider),
      fld("ai_base_url", "Base URL", cfg$base_url,
          placeholder = "http://127.0.0.1:8080"),
      fld("ai_model_fast", "Fast model", cfg$model_fast, placeholder = "qwen3-4b"),
      fld("ai_model_deep", "Deep model", cfg$model_deep, placeholder = "qwen3-14b"),
      fld("ai_api_key_env", "API key env var", cfg$api_key_env,
          placeholder = "COPS_AI_API_KEY"),
      if (!ro) tagList(
        numericInput("ai_timeout_s", "Timeout (s)", cfg$timeout_s, min = 1, max = 600),
        numericInput("ai_concurrency", "Concurrency limit", cfg$concurrency_limit, min = 1, max = 64),
        checkboxInput("ai_egress", "Allow data egress to external providers",
                      value = cfg$egress_allowed),
        textInput("ai_allowlist", "External endpoint allowlist (comma-separated hosts)",
                  value = paste(cfg$external_allowlist, collapse = ", ")),
        actionButton("ai_save", "Save AI provider settings", class = "btn-primary")),
      tags$p(class = "text-muted",
             "API keys are read from the named environment variable — never stored in config or shown here.")
    )
  })

  observeEvent(input$ai_save, {
    req(can_admin())
    spec <- list(
      provider = input$ai_provider_type,
      base_url = input$ai_base_url,
      model_fast = input$ai_model_fast,
      model_deep = input$ai_model_deep,
      api_key_env = input$ai_api_key_env,
      timeout_s = input$ai_timeout_s,
      concurrency_limit = input$ai_concurrency,
      egress_allowed = isTRUE(input$ai_egress),
      external_allowlist = trimws(strsplit(input$ai_allowlist %||% "", ",")[[1]])
    )
    spec$external_allowlist <- spec$external_allowlist[nzchar(spec$external_allowlist)]
    res <- tryCatch(cops_ai_save_config(spec), error = function(e)
      list(ok = FALSE, message = conditionMessage(e)))
    showNotification(
      if (isTRUE(res$ok)) "AI provider settings saved."
      else paste("AI settings not saved:", res$message),
      type = if (isTRUE(res$ok)) "message" else "error")
  })

  output$ai_test_body <- renderUI({
    if (!can_use())
      return(div(class = "alert alert-info",
                 "The ai:use capability is required to send test prompts."))
    tagList(
      selectInput("ai_test_mode", "Routing", c("fast", "deep"), width = "8em"),
      textAreaInput("ai_test_prompt", "Prompt", rows = 3,
                    placeholder = "Summarize the current cluster state in two sentences."),
      actionButton("ai_test_send", "Send test prompt"),
      uiOutput("ai_test_result")
    )
  })

  observeEvent(input$ai_test_send, {
    req(can_use())
    prompt <- trimws(input$ai_test_prompt %||% "")
    req(nzchar(prompt))
    output$ai_test_result <- renderUI(div(class = "text-muted", "Sending…"))
    res <- cops_ai_chat(
      list(list(role = "user", content = prompt)),
      mode = input$ai_test_mode %||% "fast",
      session = list(authenticated = TRUE,
                     user = session_user, token = session_token))
    output$ai_test_result <- renderUI({
      if (!isTRUE(res$ok))
        return(div(class = "alert alert-danger",
                   sprintf("%s — %s", res$refusal, res$detail)))
      tagList(
        tags$p(class = "text-muted",
               sprintf("%s · %s · %d ms", res$provider, res$model, res$latency_ms)),
        tags$pre(class = "cops-ai-reply", res$content))
    })
  })
}
