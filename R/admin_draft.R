# R/admin_draft.R — Administration Center Phase B: shared draft/diff/apply
# interaction model for settings pages.
#
# One per-session draft registry lives in session$userData$cops_drafts.
# Client controls opt in via data-cops-draft="<page>:<field>" or a wrapping
# [data-cops-draft-scope="<page>"] container (www/admin-pending.js stages on
# change instead of submitting).  Nothing is applied until the pending bar's
# Apply opens the review modal and the operator confirms — the confirm then
# routes through the page's EXISTING save path (registered apply input id or
# a registered handler); no backend semantics live here.
#
# Draft entry shape (per page env, keyed by field):
#   list(field = <input id/field>, page = <page key>, value = <new value>,
#        input_id = <Shiny input id to revert/trigger>, current = <old value
#        captured at first stage>, staged_at = <ISO ts>, source = <provenance>)

# --- Registry ---------------------------------------------------------------

#' Per-session (or standalone) draft registry.  With a Shiny session the env
#' lives on session$userData; session=NULL returns a private registry —
#' which is also what the unit tests use.
cops_draft_registry <- function(session = NULL) {
  if (is.null(session)) {
    if (is.null(.cops_draft_test_registry$env))
      .cops_draft_test_registry$env <- new.env(parent = emptyenv())
    return(.cops_draft_test_registry$env)
  }
  if (is.null(session$userData$cops_drafts)) {
    session$userData$cops_drafts <- new.env(parent = emptyenv())
  }
  session$userData$cops_drafts
}
.cops_draft_test_registry <- new.env(parent = emptyenv())

#' Registered apply paths per page: env page -> list(input = <input id>) or
#' list(handler = <function(values, session)>).
cops_draft_apply_registry <- function(session = NULL) {
  if (is.null(session)) {
    if (is.null(.cops_draft_test_registry$apply))
      .cops_draft_test_registry$apply <- new.env(parent = emptyenv())
    return(.cops_draft_test_registry$apply)
  }
  if (is.null(session$userData$cops_draft_apply)) {
    session$userData$cops_draft_apply <- new.env(parent = emptyenv())
  }
  session$userData$cops_draft_apply
}

#' Register how a page applies its staged drafts.  `input` names the
#' page's existing save button/input — the confirm handler asks the client
#' to activate it (live inputs already hold the staged values, so the
#' existing observer runs verbatim).  `handler` is an R function used when
#' no DOM trigger exists (e.g. a save button inside a Shiny modal that the
#' review modal replaced) — it receives the staged field->value map.
cops_draft_register_apply <- function(session = NULL, page, input = NULL,
                                      handler = NULL, source = NULL) {
  reg <- cops_draft_apply_registry(session)
  reg[[page]] <- list(input = input, handler = handler, source = source)
  invisible(reg[[page]])
}

.cops_draft_page_env <- function(session, page, create = TRUE) {
  reg <- cops_draft_registry(session)
  env <- reg[[page]]
  if (is.null(env) && create) {
    env <- new.env(parent = emptyenv())
    reg[[page]] <- env
  }
  env
}

#' Stage a draft value.  `current` is the pre-edit value — only the FIRST
#' stage for a field records it (revert needs the original, not the last
#' staged value).  If `value` equals `current` the field is unstaged
#' instead: editing back to the saved value must not count as a change.
cops_draft_stage <- function(session = NULL, page, field, value,
                             input_id = NULL, current = NULL,
                             source = NULL) {
  env <- .cops_draft_page_env(session, page)
  existing <- env[[field]]
  if (is.null(existing)) {
    if (!is.null(current) && identical(as.character(current),
                                       as.character(value))) {
      return(invisible(NULL))          # no-op edit back to saved value
    }
    env[[field]] <- list(
      field = field, page = page, value = value,
      input_id = input_id %||% field,
      current = current,
      source = source %||% "unknown",
      staged_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
  } else {
    if (!is.null(existing$current) &&
        identical(as.character(existing$current), as.character(value))) {
      rm(list = field, envir = env)     # edited back — drop the draft
      return(invisible(NULL))
    }
    existing$value <- value
    existing$staged_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
    env[[field]] <- existing
  }
  invisible(env[[field]])
}

cops_draft_unstage <- function(session = NULL, page, field) {
  env <- .cops_draft_page_env(session, page, create = FALSE)
  if (!is.null(env) && exists(field, envir = env)) rm(list = field, envir = env)
  invisible(NULL)
}

#' Flat named list of staged entries (optionally one page).  Names are
#' "<page>:<field>" so cross-page diffs stay unambiguous.
cops_draft_pending <- function(session = NULL, page = NULL) {
  reg <- cops_draft_registry(session)
  pages <- if (is.null(page)) ls(reg, all.names = TRUE) else page
  out <- list()
  for (p in pages) {
    env <- reg[[p]]
    if (is.null(env)) next
    for (f in ls(env, all.names = TRUE)) {
      out[[paste0(p, ":", f)]] <- env[[f]]
    }
  }
  out
}

cops_draft_count <- function(session = NULL, page = NULL) {
  length(cops_draft_pending(session, page))
}

cops_draft_clear <- function(session = NULL, page = NULL) {
  reg <- cops_draft_registry(session)
  pages <- if (is.null(page)) ls(reg, all.names = TRUE) else page
  for (p in pages) if (exists(p, envir = reg)) rm(list = p, envir = reg)
  invisible(NULL)
}

#' Object-style front door (spec): cops_draft_state(session, key) returns a
#' small closure table a page can hold and use.
cops_draft_state <- function(session = NULL, key) {
  force(session); force(key)
  list(
    page = key,
    stage = function(field, value, input_id = NULL, current = NULL,
                     source = NULL)
      cops_draft_stage(session, key, field, value, input_id, current, source),
    unstage = function(field) cops_draft_unstage(session, key, field),
    pending = function() cops_draft_pending(session, key),
    clear = function() cops_draft_clear(session, key),
    count = function() cops_draft_count(session, key))
}

# --- Diff summary ------------------------------------------------------------

#' Human-readable diff rows for the review modal: field label (display
#' registry + humanizer fallback), current -> new, provenance marker.
#' Returns a data.frame; values render as short single-line strings.
cops_draft_summary <- function(drafts, label_fn = cops_display_label) {
  if (is.null(drafts) || !length(drafts)) {
    return(data.frame(field = character(0), label = character(0),
                      current = character(0), new = character(0),
                      source = character(0), stringsAsFactors = FALSE))
  }
  fmt <- function(v) {
    if (is.null(v)) return("(unset)")
    v <- paste(as.character(v), collapse = ", ")
    if (!nzchar(v)) "(empty)"
    else if (nchar(v) > 80L) paste0(substr(v, 1L, 77L), "…")
    else v
  }
  rows <- lapply(drafts, function(d) {
    field <- as.character(d$field %||% "")
    # Draft fields are usually the control's input id — strip the page's
    # input-namespace prefix so the display label reads as a setting name
    # ("sec_internal_proxy_port" -> "internal_proxy_port" -> "Internal proxy
    # port"), not as a DOM id.
    label_key <- gsub("^(cfg_notify_|cfg_tm_|cfg_|sec_|admin_)", "", field)
    if (!nzchar(label_key)) label_key <- field
    label <- tryCatch(label_fn(label_key), error = function(e) field)
    # Notification feed/group fields carry the feed key in the middle —
    # "rule_hardware_alerts_preset" reads better as "Hardware alerts · Preset".
    m <- regmatches(label_key,
                    regexec("^(rule|group)_([a-z_]+?)_(preset|enabled|recipients|repeat_days|repeat_hours|repeat_minutes)$",
                            label_key))[[1L]]
    if (length(m) == 4L) {
      label <- paste(tryCatch(label_fn(m[3L]), error = function(e) m[3L]),
                     "·",
                     tryCatch(label_fn(m[4L]), error = function(e) m[4L]))
    } else if (grepl("^rule_[a-z_]+$", label_key)) {
      feed <- sub("^rule_", "", label_key)
      label <- paste(tryCatch(label_fn(feed), error = function(e) feed),
                     "·", "Enabled")
    }
    data.frame(
      field = field,
      label = label,
      current = fmt(d$current),
      new = fmt(d$value),
      source = as.character(d$source %||% "unknown"),
      page = as.character(d$page %||% ""),
      stringsAsFactors = FALSE)
  })
  do.call(rbind, rows)
}

#' tagList table for the review modal — one row per staged change.
cops_draft_review_table <- function(drafts, label_fn = cops_display_label) {
  df <- cops_draft_summary(drafts, label_fn)
  if (!nrow(df)) {
    return(div(class = "cops-muted", "No staged changes."))
  }
  tags$table(class = "cops-table cops-draft-diff",
    tags$thead(tags$tr(
      tags$th("Setting"), tags$th("Current"), tags$th("New"),
      tags$th("Source"))),
    tags$tbody(lapply(seq_len(nrow(df)), function(i) {
      tags$tr(
        tags$td(df$label[i],
                if (nzchar(df$page[i]))
                  tags$small(class = "cops-muted",
                             paste0(" · ", df$page[i]))),
        tags$td(class = "cops-draft-diff-old", df$current[i]),
        tags$td(class = "cops-draft-diff-new", df$new[i]),
        tags$td(tags$small(class = "cops-muted", df$source[i])))
    })))
}

# --- Value provenance ---------------------------------------------------------

#' Where a config value comes from.  site.yml-backed keys resolve through
#' cops_site() precedence: env > site.yml > defaults.  Keys that are only
#' derived (paths computed under config_dir etc.) report "generated";
#' anything else reports "unknown" honestly.
cops_value_source <- function(key) {
  key <- as.character(key %||% "")
  if (!nzchar(key)) return("unknown")
  env_names <- tryCatch(names(cops_site_env()), error = function(e) character(0))
  if (key %in% env_names) return("environment override")
  yml_keys <- tryCatch({
    path <- cops_site_config_path()
    if (!file.exists(path)) character(0) else {
      y <- yaml::read_yaml(path)
      if (is.list(y)) names(y) else character(0)
    }
  }, error = function(e) character(0))
  if (key %in% yml_keys) return("settings file")
  if (key %in% names(COPS_SITE_DEFAULTS)) return("default")
  # Derived site paths exist in the resolved site but in no input layer —
  # they are generated from other keys.
  site_names <- tryCatch(names(cops_site()), error = function(e) character(0))
  if (key %in% site_names) return("generated")
  "unknown"
}

# --- Server wiring ------------------------------------------------------------

#' Register the Phase-B draft observers once per session.  Called from the
#' server body; every observer is a no-op when no drafts are staged.
#'
#' Flow:
#'   input$cops_draft_stage        -> stage + sync client counter
#'   input$cops_pending_apply      -> review modal (diff + scope + confirm)
#'   input$cops_pending_apply_confirm -> dispatch each page's registered
#'                                     apply path, then clear
#'   input$cops_pending_discard    -> clear + tell client to revert controls
cops_admin_draft_server <- function(input, output, session,
                                    can_apply = function() TRUE,
                                    actor = function() "operator") {

  .sync_pending <- function() {
    session$sendCustomMessage("cops:pending-sync",
                            list(count = cops_draft_count(session)))
  }

  observeEvent(input$cops_draft_stage, {
    p <- input$cops_draft_stage
    req(p$page, p$field)
    src <- as.character(p$source %||% "")
    if (!nzchar(src) || identical(src, "unknown")) {
      # Prefer the page's declared source of truth over a blind "unknown";
      # fall back to site.yml provenance when the field names a site key.
      ap <- cops_draft_apply_registry(session)[[as.character(p$page)]]
      if (!is.null(ap) && nzchar(ap$source %||% "")) {
        src <- ap$source
      } else {
        key <- gsub("^(cfg_notify_|cfg_tm_|cfg_|sec_|admin_)", "",
                  as.character(p$field))
        src <- tryCatch(cops_value_source(key), error = function(e) "unknown")
      }
    }
    cops_draft_stage(session,
      page = as.character(p$page),
      field = as.character(p$field),
      value = p$value,
      input_id = as.character(p$id %||% p$field),
      current = p$orig,
      source = src)
    .sync_pending()
  }, ignoreInit = TRUE)

  # Apply -> review modal.  The modal is presentation only; the confirm
  # below re-enters the page's existing save path.
  observeEvent(input$cops_pending_apply, {
    drafts <- cops_draft_pending(session)
    if (!length(drafts)) {
      showNotification("No staged changes to apply.", type = "message",
                       duration = 3)
      .sync_pending()
      return()
    }
    pages <- unique(vapply(drafts, function(d) as.character(d$page %||% ""),
                           character(1)))
    scope <- vapply(pages, function(p) {
      sec <- tryCatch(cops_admin_section(p), error = function(e) NULL)
      if (!is.null(sec) && nzchar(sec$label %||% "")) sec$label
      else cops_display_label(p)
    }, character(1))
    showModal(modalDialog(
      title = "Review staged changes",
      size = "l", easyClose = FALSE,
      tagList(
        p(class = "cops-muted",
          sprintf("These staged edits apply to: %s. ",
                  paste(scope, collapse = ", ")),
          "Nothing is written until you confirm."),
        cops_draft_review_table(drafts)),
      footer = tagList(
        modalButton("Keep editing"),
        cops_action_button("cops_pending_apply_confirm", "Apply changes",
                     class = "btn btn-primary"))))
  }, ignoreInit = TRUE)

  observeEvent(input$cops_pending_apply_confirm, {
    removeModal()
    if (!isTRUE(can_apply())) return()
    drafts <- cops_draft_pending(session)
    if (!length(drafts)) { .sync_pending(); return() }
    reg <- cops_draft_apply_registry(session)
    pages <- unique(vapply(drafts, function(d) as.character(d$page %||% ""),
                           character(1)))
    dom_triggers <- character(0)
    for (p in pages) {
      ap <- reg[[p]]
      vals <- list()
      for (d in drafts) {
        if (identical(as.character(d$page %||% ""), p)) {
          vals[[as.character(d$input_id %||% d$field)]] <- d$value
        }
      }
      if (!is.null(ap) && is.function(ap$handler)) {
        # Modal-bound save paths (e.g. Time Machine) — the review modal
        # replaced the edit modal, so no DOM trigger exists; call the
        # page's registered save logic with the staged map.
        tryCatch(ap$handler(vals, session),
                 error = function(e) showNotification(
                   paste("Apply failed:", conditionMessage(e)),
                   type = "error", duration = 7))
      } else if (!is.null(ap) && nzchar(ap$input %||% "")) {
        dom_triggers <- c(dom_triggers, as.character(ap$input))
      } else {
        showNotification(sprintf(
          "Staged changes for '%s' have no registered save path yet.",
          p), type = "warning", duration = 6)
      }
    }
    if (length(dom_triggers)) {
      # The client activates the page's EXISTING save control — the same
      # observer, the same validation, the same backend path.
      session$sendCustomMessage("cops:pending-apply",
                              list(triggers = as.list(dom_triggers)))
    }
    cops_draft_clear(session)
    .sync_pending()
  }, ignoreInit = TRUE)

  observeEvent(input$cops_pending_discard, {
    drafts <- cops_draft_pending(session)
    revert <- list()
    for (d in drafts) {
      id <- as.character(d$input_id %||% d$field)
      if (nzchar(id)) revert[[id]] <- d$current
    }
    cops_draft_clear(session)
    session$sendCustomMessage("cops:pending-discard", list(values = revert))
    .sync_pending()
  }, ignoreInit = TRUE)

  invisible(TRUE)
}
