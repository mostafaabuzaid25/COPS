# =============================================================================
# ai_chat_ui.R — floating AI assistant.
#
# A bottom-right launcher + chat panel available app-wide when the AI
# provider is enabled AND the session holds ai:use.  Conversation is
# per-session (reactiveVal, never persisted); history is bounded to the
# last COPS_AI_HISTORY messages.  The provider call is synchronous inside
# this session (same class as existing curl paths); the send button and a
# pending bubble give the busy state.  Refusals render as honest bubbles —
# disabled provider hides the launcher entirely.
# =============================================================================

COPS_AI_HISTORY <- 16L

.cops_ai_system_prompt <- function() {
  paste(
    "You are the COPS assistant inside a cluster-operations console.",
    "Answer concisely and operationally: commands, diagnostics, and",
    "explanations for HPC administrators. If a request needs live fleet",
    "data you cannot see, say what to run instead of inventing state.")
}

#' App-wide assistant shell — FAB + panel.  Server registers `ai_assistant_*`
#' outputs once; the shell re-renders on config/capability/open changes.
cops_ai_assistant_server <- function(input, output, session,
                                     session_capability = function(cap) FALSE,
                                     session_user = NULL,
                                     session_token = NULL,
                                     context_data = NULL) {
  messages <- reactiveVal(list())
  open <- reactiveVal(FALSE)
  busy <- reactiveVal(FALSE)
  # Availability polls on a timer into a deduped reactiveVal — polling must
  # NOT invalidate the panel renderUI directly or every 30 s re-render would
  # wipe the compose textarea mid-typing.
  avail <- reactiveVal(FALSE)
  observe({
    invalidateLater(30000)
    cfg <- cops_ai_config()
    avail(isTRUE(cfg$enabled) && isTRUE(session_capability("ai:use")))
  })

  output$ai_assistant_shell <- renderUI({
    if (!isTRUE(avail())) return(NULL)
    if (!open()) {
      return(tags$button(
        id = "ai_fab", type = "button", class = "cops-ai-fab",
        title = "Open AI assistant", `aria-label` = "Open AI assistant",
        onclick = "Shiny.setInputValue('ai_fab', Math.random(), {priority:'event'})",
        shiny::icon("wand-magic-sparkles")))
    }
    cfg <- cops_ai_config()
    div(class = "cops-ai-panel", role = "dialog", `aria-label` = "AI assistant",
      div(class = "cops-ai-head",
        div(class = "cops-ai-title",
          shiny::icon("wand-magic-sparkles"), span("Assistant"),
          span(class = "cops-ai-model",
               paste0(cfg$provider, " · ",
                      if (nzchar(cfg$model_fast)) cfg$model_fast else cfg$model_deep))),
        tags$button(id = "ai_clear", type = "button",
                    class = "cops-ai-head-btn", title = "Clear conversation",
                    onclick = "Shiny.setInputValue('ai_clear', Math.random(), {priority:'event'})",
                    shiny::icon("trash")),
        tags$button(id = "ai_close", type = "button",
                    class = "cops-ai-head-btn", title = "Close",
                    onclick = "Shiny.setInputValue('ai_close', Math.random(), {priority:'event'})",
                    shiny::icon("xmark"))),
      div(class = "cops-ai-messages", id = "cops-ai-messages",
        uiOutput("ai_chat_messages")),
      div(class = "cops-ai-compose",
        selectInput("ai_chat_mode", NULL, c("fast", "deep"), width = "76px"),
        textAreaInput("ai_chat_input", NULL, rows = 2,
                      placeholder = "Ask about operations, commands, diagnostics…"),
        tags$button(id = "ai_send", type = "button",
                    class = "btn btn-primary cops-ai-send",
                    disabled = if (isTRUE(busy())) NA else NULL,
                    onclick = "Shiny.setInputValue('ai_send', Math.random(), {priority:'event'})",
                    shiny::icon("paper-plane"))))
  })

  output$ai_chat_messages <- renderUI({
    msgs <- messages()
    if (length(msgs) == 0L && !isTRUE(busy()))
      return(div(class = "cops-ai-empty",
                 "Ask the assistant — replies stay in this session and are not shared."))
    tagList(
      lapply(msgs, function(m) {
        meta <- if (!is.null(m$meta) && nzchar(m$meta))
          div(class = "cops-ai-msg-meta", m$meta)
        div(class = paste("cops-ai-msg", paste0("is-", m$kind)),
          meta, div(class = "cops-ai-msg-body", m$text))
      }),
      if (isTRUE(busy()))
        div(class = "cops-ai-msg is-assistant",
          div(class = "cops-ai-msg-body cops-ai-typing", "Thinking…"))
    )
  })

  observeEvent(input$ai_fab, open(TRUE))
  observeEvent(input$ai_close, open(FALSE))
  observeEvent(input$ai_clear, messages(list()))

  observeEvent(input$ai_send, {
    req(!isTRUE(busy()))
    prompt <- trimws(input$ai_chat_input %||% "")
    req(nzchar(prompt))
    updateTextAreaInput(session, "ai_chat_input", value = "")
    busy(TRUE)
    on.exit(busy(FALSE), add = TRUE)

    history <- tail(messages(), COPS_AI_HISTORY)
    # Live fleet grounding: summarize the collected snapshot and append a
    # digest for every hostname the prompt names.  The context is a second
    # system message — it rides along but is never stored in chat history.
    ctx <- tryCatch({
      d <- if (is.function(context_data)) context_data() else context_data
      cops_ai_context(prompt, d)
    }, error = function(e) "")
    sys <- .cops_ai_system_prompt()
    if (nzchar(ctx))
      sys <- paste0(sys, "\n\nUse the following live collected data when it",
                    " is relevant. Answer from it, do not invent values.\n", ctx)
    wire <- c(list(list(role = "system", content = sys)),
              lapply(Filter(function(m) m$kind != "refusal", history),
                     function(m) list(role = m$role, content = m$text)),
              list(list(role = "user", content = prompt)))

    # The app stores identity in the session_user/session_token
    # reactiveVals — session$user is not populated by the CAS flow, so
    # passing it would deny every request at the backend check.  The
    # capability check dereferences reactives itself; pass them through.
    res <- cops_ai_chat(wire, mode = input$ai_chat_mode %||% "fast",
                        session = list(
                          authenticated = TRUE,
                          user = session_user,
                          token = session_token))

    entry <- if (isTRUE(res$ok)) {
      meta <- sprintf("%s · %s · %d ms", res$provider, res$model, res$latency_ms)
      if (!is.null(res$fell_back_from))
        meta <- paste0(meta, sprintf(" · fell back from %s", res$fell_back_from))
      list(kind = "assistant", role = "assistant", text = res$content, meta = meta)
    } else {
      list(kind = "refusal", role = "assistant",
           text = paste0(res$refusal, " — ", res$detail), meta = "refused")
    }
    messages(c(history, list(list(kind = "user", role = "user", text = prompt)), list(entry)))
  }, ignoreInit = TRUE)
}
