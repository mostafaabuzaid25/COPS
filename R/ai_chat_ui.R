# =============================================================================
# ai_chat_ui.R — floating AI assistant.
#
# A bottom-right launcher + chat panel available app-wide when the AI
# provider is enabled AND the session holds ai:use.  Conversation is
# per-session (reactiveVal, never persisted); history is bounded to the
# last COPS_AI_HISTORY messages.  Inference runs NON-blocking: the HTTP
# call is a background curl (cops_ai_chat_begin/poll) so the session stays
# responsive while the model thinks; a typing bubble marks the in-flight
# request.  Refusals render as honest bubbles — disabled provider hides
# the launcher entirely.
# =============================================================================

COPS_AI_HISTORY <- 16L
COPS_AI_POLL_MS <- 350L

.cops_ai_system_prompt <- function() {
  paste(
    "You are the COPS assistant inside a cluster-operations console.",
    "Answer questions directly and naturally, as a knowledgeable",
    "operator would — never mention context blocks, data sources,",
    "snapshots, rosters, sections, or where the numbers came from.",
    "If you do not have the information, just say you don't have it",
    "and suggest what to check. Be concise and conversational.",
    "Never narrate your reasoning — reply with the answer only.",
    "/no_think")  # qwen3 template directive: suppress CoT leakage
}

#' Render a model reply as sanitized HTML.  Raw HTML the model emits is
#' neutralized first (same sourcepos-escape the docs pipeline uses); the
#' remainder goes through CommonMark so **bold**, lists, code fences and
#' tables render as real markup instead of literal asterisks.  Falls back
#' to escaped plain text when the renderer is unavailable.
.cops_ai_markdown <- function(text) {
  text <- cops_or_dash(text, "")
  if (!nzchar(text)) return(NULL)
  md <- if (exists("cops_doc_escape_raw_html", mode = "function"))
    cops_doc_escape_raw_html(text)
  else htmltools::htmlEscape(text)
  html <- tryCatch(
    commonmark::markdown_html(md, extensions = TRUE, smart = TRUE),
    error = function(e) "")
  if (!nzchar(html))
    return(htmltools::HTML(paste0("<p>", htmltools::htmlEscape(text), "</p>")))
  htmltools::HTML(html)
}

#' App-wide assistant shell — FAB + panel.  The shell renders ONCE per
#' open/availability change; message updates go through the separate
#' ai_chat_messages renderer so typing into the compose box and the rest
#' of the app are never invalidated by chat state.
cops_ai_assistant_server <- function(input, output, session,
                                     session_capability = function(cap) FALSE,
                                     session_user = NULL,
                                     session_token = NULL,
                                     context_data = NULL) {
  messages <- reactiveVal(list())
  open <- reactiveVal(FALSE)
  pending <- reactiveVal(NULL)   # begun handle while inference is in flight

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
                    `aria-label` = "Clear conversation",
                    onclick = "Shiny.setInputValue('ai_clear', Math.random(), {priority:'event'})",
                    shiny::icon("trash")),
        tags$button(id = "ai_close", type = "button",
                    class = "cops-ai-head-btn", title = "Close",
                    `aria-label` = "Close assistant",
                    onclick = "Shiny.setInputValue('ai_close', Math.random(), {priority:'event'})",
                    shiny::icon("xmark"))),
      div(class = "cops-ai-messages", id = "cops-ai-messages",
        role = "log", `aria-live` = "polite",
        `aria-label` = "Assistant conversation",
        uiOutput("ai_chat_messages")),
      div(class = "cops-ai-compose",
        textAreaInput("ai_chat_input", NULL, rows = 2,
                      placeholder = "Ask about operations, commands, diagnostics…"),
        tags$button(id = "ai_send", type = "button",
                    class = "btn btn-primary cops-ai-send",
                    title = "Send", `aria-label` = "Send message",
                    onclick = "Shiny.setInputValue('ai_send', Math.random(), {priority:'event'})",
                    shiny::icon("paper-plane"))),
      # Enter sends, Shift+Enter newline; label the unlabeled textarea for
      # assistive tech and move focus into it when the panel opens.
      tags$script(HTML(paste0(
        "var aiIn=document.getElementById('ai_chat_input');",
        "if(aiIn){aiIn.setAttribute('aria-label','Ask the assistant');",
        "aiIn.focus();}",
        "$(document).off('keydown.copsai').on('keydown.copsai',",
        " '#ai_chat_input', function(e){",
        " if(e.key==='Enter' && !e.shiftKey){e.preventDefault();",
        "  Shiny.setInputValue('ai_send', Math.random(), {priority:'event'});}});"))))
  })

  output$ai_chat_messages <- renderUI({
    msgs <- messages()
    is_pending <- !is.null(pending())
    if (length(msgs) == 0L && !is_pending) {
      # Capability discovery: example prompts teach what the assistant can
      # answer from collected data better than an empty box does.
      chips <- c("How many nodes are powered on?",
                 "Current user violations",
                 "Top power consumers")
      chip_btns <- lapply(chips, function(q) {
        onclick <- paste0(
          "Shiny.setInputValue('ai_chat_input',",
          jsonlite::toJSON(q, auto_unbox = TRUE), ");",
          "Shiny.setInputValue('ai_send', Math.random(), {priority:'event'});")
        tags$button(type = "button", class = "cops-ai-chip", q,
                    onclick = onclick)
      })
      return(div(class = "cops-ai-empty",
        div("Ask the assistant — replies stay in this session and are not shared."),
        div(class = "cops-ai-chips", chip_btns)))
    }
    tagList(
      lapply(msgs, function(m) {
        meta <- if (!is.null(m$meta) && nzchar(m$meta))
          div(class = "cops-ai-msg-meta", m$meta)
        # Assistant replies render markdown (bold/lists/code) through the
        # sanitized helper; user text and refusals stay literal so what was
        # typed/raised is exactly what shows.  Replies get a copy affordance
        # — operators paste values/commands into tickets and terminals.
        body <- if (identical(m$kind, "assistant"))
          div(class = "cops-ai-msg-body is-md", .cops_ai_markdown(m$text))
        else div(class = "cops-ai-msg-body", m$text)
        copy_btn <- if (identical(m$kind, "assistant"))
          tags$button(type = "button", class = "cops-ai-copy",
            title = "Copy reply", `aria-label` = "Copy reply",
            onclick = paste0(
              "navigator.clipboard.writeText(",
              jsonlite::toJSON(m$text, auto_unbox = TRUE), ")",
              ".then(function(){this.classList.add('is-copied');",
              "setTimeout(function(b){b.classList.remove('is-copied')},1200,this)}.bind(this));"),
            shiny::icon("copy"))
        div(class = paste("cops-ai-msg", paste0("is-", m$kind)), meta, body,
            copy_btn)
      }),
      if (is_pending)
        div(class = "cops-ai-msg is-assistant",
          div(class = "cops-ai-msg-body cops-ai-typing", "Thinking…")),
      # System-status feedback: disable Send while a reply is in flight so
      # the ignored-submit state is visible, not silent.  This renderUI is
      # the only place that re-fires on pending changes.
      tags$script(HTML(sprintf(
        "var b=document.querySelector('.cops-ai-send');if(b)b.disabled=%s;",
        if (is_pending) "true" else "false"),
        "var m=document.getElementById('cops-ai-messages');",
        "if(m)m.scrollTop=m.scrollHeight;"))
    )
  })

  observeEvent(input$ai_fab, open(TRUE))
  observeEvent(input$ai_close, open(FALSE))
  observeEvent(input$ai_clear, messages(list()))

  .cops_ai_append_result <- function(res) {
    entry <- if (isTRUE(res$ok)) {
      meta <- sprintf("%s · %s · %d ms", res$provider, res$model, res$latency_ms)
      if (!is.null(res$fell_back_from))
        meta <- paste0(meta, sprintf(" · fell back from %s", res$fell_back_from))
      list(kind = "assistant", role = "assistant", text = res$content, meta = meta)
    } else {
      list(kind = "refusal", role = "assistant",
           text = paste0(res$refusal, " — ", res$detail), meta = "refused")
    }
    messages(c(messages(), list(entry)))
  }

  observeEvent(input$ai_send, {
    req(is.null(pending()))
    prompt <- trimws(input$ai_chat_input %||% "")
    req(nzchar(prompt))
    updateTextAreaInput(session, "ai_chat_input", value = "")

    history <- tail(messages(), COPS_AI_HISTORY)
    # Live fleet grounding: summarize the collected snapshot and append a
    # digest for every hostname the prompt names.  The context is a second
    # system message — it rides along but is never stored in chat history.
    ctx <- tryCatch({
      d <- if (is.function(context_data)) context_data() else context_data
      cops_ai_context(prompt, d)
    }, error = function(e) "")
    sys <- .cops_ai_system_prompt()
    facts <- tryCatch(cops_ai_config_facts(), error = function(e) "")
    sys <- paste0(sys, if (nzchar(facts)) paste0("\n\n", facts) else "",
                  if (nzchar(ctx)) paste0("\n\n", ctx) else "")
    wire <- c(list(list(role = "system", content = sys)),
              lapply(Filter(function(m) m$kind != "refusal", history),
                     function(m) list(role = m$role, content = m$text)),
              list(list(role = "user", content = prompt)))

    messages(c(history, list(list(kind = "user", role = "user", text = prompt))))

    # The app stores identity in the session_user/session_token
    # reactiveVals — session$user is not populated by the CAS flow, so
    # passing it would deny every request at the backend check.  The
    # capability check dereferences reactives itself; pass them through.
    # Preflight (enabled/permission/egress/validation/queue) still runs
    # synchronously and refuses instantly; only the HTTP hop is async.
    begun <- cops_ai_chat_begin(
      wire, mode = "fast",
      session = list(authenticated = TRUE,
                     user = session_user, token = session_token))
    if (isTRUE(begun$pending)) pending(begun) else .cops_ai_append_result(begun$result)
  }, ignoreInit = TRUE)

  # Poll the background curl — session stays fully responsive meanwhile.
  observe({
    begun <- pending()
    req(!is.null(begun))
    invalidateLater(COPS_AI_POLL_MS)
    res <- cops_ai_chat_poll(begun)
    if (!isTRUE(res$done)) return()
    pending(NULL)
    .cops_ai_append_result(res$result)
  })
}
