# R/notification_cron.R — simple cron-like scheduler

COPS_CRON_DEFAULTS <- list()
COPS_CRON_JOBS <- COPS_CRON_DEFAULTS

CRON_COMMANDS <- c(
  "cops-notify process" = "bin/cops-notify process",
  "cops-notify status" = "bin/cops-notify status",
  "cops-weekly-report --send" = "bin/cops-weekly-report --send"
)

cops_cron_jobs_path <- function() file.path(getwd(), "config", "cron-jobs.yml")

cops_load_cron_jobs <- function() {
  path <- cops_cron_jobs_path()
  if (file.exists(path)) {
    tryCatch({
      y <- yaml::read_yaml(path)
      if (is.list(y) && length(y) > 0) {
        COPS_CRON_JOBS <<- y
      } else {
        COPS_CRON_JOBS <<- COPS_CRON_DEFAULTS
      }
    }, error = function(e) {
      message("[COPS][cron] failed to load cron-jobs.yml: ", conditionMessage(e))
    })
  } else {
    COPS_CRON_JOBS <<- COPS_CRON_DEFAULTS
  }
  COPS_CRON_JOBS
}

cops_save_cron_jobs <- function(jobs) {
  path <- cops_cron_jobs_path()
  tryCatch({
    dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
    tmp <- tempfile(pattern = paste0(".", basename(path), "."), tmpdir = dirname(path))
    on.exit(unlink(tmp), add = TRUE)
    yaml::write_yaml(jobs, tmp)
    if (!file.rename(tmp, path)) stop("cannot atomically replace cron job file")
    COPS_CRON_JOBS <<- jobs
    TRUE
  }, error = function(e) {
    message("[COPS][cron] failed to save cron-jobs.yml: ", conditionMessage(e))
    FALSE
  })
}

cops_cron_field <- function(pattern, minimum, maximum) {
  if (is.null(pattern) || length(pattern) != 1L || is.na(pattern)) return(NULL)
  text <- trimws(as.character(pattern))
  if (identical(text, "*")) return("*")
  if (!grepl("^[0-9]+$", text)) return(NULL)
  value <- suppressWarnings(as.integer(text))
  if (is.na(value) || value < minimum || value > maximum) NULL else as.character(value)
}

cops_cron_match <- function(value, pattern, minimum, maximum) {
  parsed <- cops_cron_field(pattern, minimum, maximum)
  if (is.null(parsed)) return(FALSE)
  identical(parsed, "*") || as.integer(value) == as.integer(parsed)
}

cops_cron_validate_job <- function(job, name = "") {
  if (nzchar(name) && !grepl("^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$", name)) {
    return(list(ok = FALSE, message = "Job name must use 1-64 letters, numbers, dot, underscore, or dash"))
  }
  if (is.null(cops_cron_command_argv(job$command))) {
    return(list(ok = FALSE, message = "Command is not in the approved COPS allowlist"))
  }
  minute <- cops_cron_field(job$schedule$minute, 0L, 59L)
  hour <- cops_cron_field(job$schedule$hour, 0L, 23L)
  dow <- cops_cron_field(job$schedule$dow, 0L, 6L)
  if (any(vapply(list(minute, hour, dow), is.null, logical(1)))) {
    return(list(ok = FALSE, message = "Schedule must use minute 0-59, hour 0-23, and day 0-6 (or *)"))
  }
  if (identical(trimws(job$command), CRON_COMMANDS[["cops-weekly-report --send"]]) &&
      (identical(minute, "*") || identical(hour, "*") || identical(dow, "*"))) {
    return(list(ok = FALSE, message = "Weekly report mail requires one explicit minute, hour, and day"))
  }
  list(ok = TRUE, message = "", schedule = list(minute = minute, hour = hour, dow = dow))
}

cops_cron_due <- function(job, now = Sys.time()) {
  if (!isTRUE(job$enabled)) return(FALSE)
  validation <- cops_cron_validate_job(job)
  if (!isTRUE(validation$ok)) return(FALSE)
  lt <- as.POSIXlt(now)
  cops_cron_match(lt$min, validation$schedule$minute, 0L, 59L) &&
    cops_cron_match(lt$hour, validation$schedule$hour, 0L, 23L) &&
    cops_cron_match(lt$wday, validation$schedule$dow, 0L, 6L)
}

cops_cron_command_argv <- function(command) {
  value <- trimws(cops_or_dash(command, ""))
  if (!value %in% unname(CRON_COMMANDS)) return(NULL)
  parts <- strsplit(value, "[[:space:]]+", perl = TRUE)[[1]]
  if (!length(parts)) NULL else parts
}

cops_cron_run <- function(now = Sys.time(), dry_run = FALSE) {
  if (length(COPS_CRON_JOBS) == 0) return(list())
  results <- list()
  for (nm in names(COPS_CRON_JOBS)) {
    job <- COPS_CRON_JOBS[[nm]]
    if (!cops_cron_due(job, now)) next
    last <- job$last_run %||% ""
    current <- format(now, "%Y-%m-%dT%H:%M")
    if (last == current) next

    if (isTRUE(dry_run)) {
      results[[nm]] <- list(ran = FALSE, dry_run = TRUE, at = current)
    } else {
      cmd <- cops_cron_command_argv(job$command)
      if (length(cmd) == 0 || !file.exists(cmd[1])) {
        res <- list(status = 126, stdout = "", stderr = "command is not approved or not available")
      } else {
        res <- tryCatch(
          as.list(processx::run(cmd[1], cmd[-1], timeout = 120, echo = FALSE, error_on_status = FALSE)),
          error = function(e) list(status = 1, stdout = "", stderr = conditionMessage(e))
        )
      }
      job$last_run <- current
      job$last_status <- res$status
      COPS_CRON_JOBS[[nm]] <<- job
      results[[nm]] <- res
    }
  }
  if (!dry_run && length(results) > 0) cops_save_cron_jobs(COPS_CRON_JOBS)
  results
}

cops_cron_config_ui <- function() {
  jobs <- COPS_CRON_JOBS
  job_rows <- lapply(names(jobs), function(nm) {
    j <- jobs[[nm]]
    enabled <- isTRUE(j$enabled)
    cmd <- j$command %||% ""
    min <- j$schedule$minute %||% "*"
    hr <- j$schedule$hour %||% "*"
    dow <- j$schedule$dow %||% "*"
    last <- j$last_run %||% "—"
    div(class = paste("cops-cron-job", if (enabled) "is-enabled" else "is-disabled"),
      div(class = "cops-cron-job-state",
        span(class = "cops-cron-job-dot"),
        div(strong(nm), tags$small(if (enabled) "Enabled" else "Disabled"))
      ),
      div(class = "cops-cron-job-command", span("Command"), code(cmd)),
      div(class = "cops-cron-job-schedule",
        span("Schedule"), strong(paste0("min ", min, " · hour ", hr, " · day ", dow))),
      div(class = "cops-cron-job-last", span("Last run"), strong(last))
    )
  })

  enabled_count <- sum(vapply(jobs, function(job) isTRUE(job$enabled), logical(1)))
  last_runs <- vapply(jobs, function(job) cops_or_dash(job$last_run, ""), "")
  ran_count <- sum(nzchar(last_runs))

  cops_config_workspace(
    "Scheduled Jobs",
    "Manage the approved COPS maintenance commands evaluated each minute using server-local time.",
    icon_name = "calendar-alt",
    eyebrow = "Automation scheduler",
    badges = tagList(
      cops_config_badge(paste(length(jobs), "configured"), "tasks", "info"),
      cops_config_badge(paste(enabled_count, "enabled"), "play-circle", "good"),
      cops_config_badge("Approved commands only", "shield-alt", "neutral")
    ),
    class = "cops-config-cron",
    div(class = "cops-config-kpi-strip",
      cops_ds_kpi("Configured jobs", length(jobs), "Saved schedules", "info"),
      cops_ds_kpi("Enabled", enabled_count, "Eligible to run", if (enabled_count > 0) "good" else "neutral"),
      cops_ds_kpi("Executed", ran_count, "Jobs with run history", "neutral")
    ),
    div(class = "cops-config-summary-grid cops-cron-editor-grid",
      cops_config_panel("Add scheduled job",
        subtitle = "Create a schedule for an allow-listed COPS command.",
        icon_name = "plus-circle",
        div(class = "cops-config-form-grid",
          textInput("cfg_cron_name", "Job name", placeholder = "e.g. process-outbox"),
          selectInput("cfg_cron_command", "Command", choices = CRON_COMMANDS),
          div(class = "cops-cron-schedule-fields",
            textInput("cfg_cron_minute", "Minute", value = "*"),
            textInput("cfg_cron_hour", "Hour", value = "*"),
            textInput("cfg_cron_dow", "Day", value = "*")),
          p(class = "cops-config-field-help", "Use * for every interval. Day uses 0 for Sunday through 6 for Saturday."),
          actionButton("cfg_cron_add", "Add Cron Job", icon = icon("plus"),
                       class = "btn btn-sm btn-primary")
        )),
      cops_config_panel("Remove scheduled job",
        subtitle = "Delete a saved schedule without running its command.",
        icon_name = "trash-alt",
        if (length(jobs) > 0) tagList(
          selectInput("cfg_cron_delete_name", "Select job", choices = names(jobs)),
          actionButton("cfg_cron_delete", "Delete Job", icon = icon("trash"),
                       class = "btn btn-sm btn-danger")
        ) else div(class = "cops-config-empty-inline", icon("calendar-times"), "No jobs are available to remove.")
      )
    ),
    cops_config_panel("Configured schedules",
      subtitle = "Current command, interval, state, and last-run evidence.",
      icon_name = "stream",
      if (length(job_rows) > 0) div(class = "cops-cron-job-list", job_rows) else
        div(class = "cops-asset-empty", div(class = "cops-asset-empty-icon", icon("calendar")),
            strong("No scheduled jobs"), p("Add an approved command schedule above."))
    )
  )
}
