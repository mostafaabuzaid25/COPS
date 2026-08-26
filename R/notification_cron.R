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
    yaml::write_yaml(jobs, path)
    COPS_CRON_JOBS <<- jobs
    TRUE
  }, error = function(e) {
    message("[COPS][cron] failed to save cron-jobs.yml: ", conditionMessage(e))
    FALSE
  })
}

cops_cron_match <- function(value, pattern) {
  if (is.null(pattern) || pattern == "*") return(TRUE)
  if (is.na(pattern)) return(FALSE)
  n <- suppressWarnings(as.integer(pattern))
  !is.na(n) && as.integer(value) == n
}

cops_cron_due <- function(job, now = Sys.time()) {
  if (!isTRUE(job$enabled)) return(FALSE)
  lt <- as.POSIXlt(now)
  cops_cron_match(lt$min, job$schedule$minute) &&
    cops_cron_match(lt$hour, job$schedule$hour) &&
    cops_cron_match(lt$wday, job$schedule$dow)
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
      cmd <- COPS_CRON_DEFAULTS
      if (!is.null(job$command) && nzchar(job$command)) {
        cmd <- trimws(strsplit(job$command, "\\s+")[[1]])
      }
      if (length(cmd) == 0 || !file.exists(cmd[1])) {
        res <- list(status = 127, stdout = "", stderr = "command not found")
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
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header", nm),
      div(class = "cops-ds-card-body",
        cops_ds_dl(
          cops_ds_kv("Command", cmd),
          cops_ds_kv("Schedule", paste0("min=", min, " hour=", hr, " dow=", dow)),
          cops_ds_kv("Enabled", if (enabled) "YES" else "NO"),
          cops_ds_kv("Last run", last)
        )
      )
    )
  })

  tagList(
    h4("Cron Jobs"),
    div(class = "cops-muted", "Scheduled commands run each minute from cops-cron. Times are server local."),
    br(),
    div(class = "cops-ds-flex-row",
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", "Add job"),
        div(class = "cops-ds-card-body",
          textInput("cfg_cron_name", "Job name", placeholder = "e.g. process-outbox"),
          selectInput("cfg_cron_command", "Command", choices = CRON_COMMANDS),
          textInput("cfg_cron_minute", "Minute (0-59 or *)", value = "*"),
          textInput("cfg_cron_hour", "Hour (0-23 or *)", value = "*"),
          textInput("cfg_cron_dow", "Day of week (0=Sun, 6=Sat, or *)", value = "*"),
          actionButton("cfg_cron_add", "Add Cron Job", icon = icon("plus"),
                       class = "cops-ds-btn cops-ds-btn-primary")
        )
      ),
      if (length(jobs) > 0) div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", "Remove job"),
        div(class = "cops-ds-card-body",
          selectInput("cfg_cron_delete_name", "Select job", choices = names(jobs)),
          actionButton("cfg_cron_delete", "Delete Job", icon = icon("trash"),
                       class = "cops-ds-btn cops-ds-btn-outline")
        )
      ) else NULL
    ),
    br(),
    if (length(job_rows) > 0) div(class = "cops-ds-col", job_rows) else div(class = "cops-muted", "No cron jobs configured.")
  )
}
