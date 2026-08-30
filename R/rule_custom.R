# R/rule_custom.R — Custom script rules (Bash/Python) with interval scheduling
#
# Custom rules run user-supplied scripts on a repeating interval. Output is
# captured and stored as either a CSV-formatted table or a plain-text log.

# ---------------------------------------------------------------------------
# Data access
# ---------------------------------------------------------------------------

cops_custom_rule_id_new <- function() {
  paste0("CUSTOM", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-",
         paste(sample(c(0:9, letters), 6, TRUE), collapse = ""))
}

cops_custom_rule_interval_seconds <- function(rule) {
  months <- as.integer(rule$interval_months %||% 0)
  days   <- as.integer(rule$interval_days %||% 0)
  hours  <- as.integer(rule$interval_hours %||% 0)
  mins   <- as.integer(rule$interval_minutes %||% 0)
  secs   <- as.integer(rule$interval_seconds %||% 0)
  if (any(is.na(c(months, days, hours, mins, secs)))) return(0L)
  as.integer(secs + mins * 60L + hours * 3600L + days * 86400L + months * 30L * 86400L)
}

cops_custom_rules_list <- function(con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  DBI::dbGetQuery(con,
    "SELECT * FROM custom_rules WHERE deleted_at IS NULL ORDER BY name")
}

cops_custom_rule_get <- function(rule_id, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  row <- DBI::dbGetQuery(con,
    "SELECT * FROM custom_rules WHERE rule_id = ? AND deleted_at IS NULL",
    params = list(rule_id))
  if (nrow(row) == 0) return(NULL)
  as.list(row[1, , drop = FALSE])
}

cops_custom_rule_validate <- function(rule) {
  rule <- as.list(rule)
  name <- trimws(cops_or_dash(rule$name, ""))
  if (!nzchar(name)) return("Rule name is required.")
  if (!nzchar(cops_or_dash(rule$script_type, ""))) return("Script type is required.")
  if (!rule$script_type %in% c("bash", "python")) return("Script type must be bash or python.")
  if (!nzchar(cops_or_dash(rule$script_text, ""))) return("Script text is required.")
  if (!nzchar(cops_or_dash(rule$output_type, ""))) return("Output type is required.")
  if (!rule$output_type %in% c("csv", "txt")) return("Output type must be CSV or text log.")
  iv <- cops_custom_rule_interval_seconds(rule)
  if (iv < 1L) return("Interval must be at least 1 second.")
  TRUE
}

cops_custom_rule_save <- function(rule, con = NULL, actor = "system") {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  v <- cops_custom_rule_validate(rule)
  if (!isTRUE(v)) stop(v)

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  if (is.null(rule$rule_id) || !nzchar(rule$rule_id)) {
    rule$rule_id <- cops_custom_rule_id_new()
    rule$created_at <- now
    rule$created_by <- actor
  } else {
    existing <- cops_custom_rule_get(rule$rule_id, con)
    if (is.null(existing)) stop("Custom rule not found: ", rule$rule_id)
  }
  rule$updated_at <- now
  rule$updated_by <- actor

  # Preserve/reset scheduling state when the interval changed.
  if (is.null(rule$last_run)) rule$last_run <- NA_character_
  if (is.null(rule$last_status)) rule$last_status <- NA_character_
  if (is.null(rule$last_output)) rule$last_output <- NA_character_
  if (is.null(rule$next_run) || !nzchar(cops_or_dash(rule$next_run, ""))) {
    rule$next_run <- if (isTRUE(as.integer(rule$enabled) == 1)) now else NA_character_
  }

  DBI::dbExecute(con,
    "INSERT OR REPLACE INTO custom_rules (
      rule_id, name, description, enabled, script_type, script_text, output_type,
      interval_months, interval_days, interval_hours, interval_minutes, interval_seconds,
      dry_run, last_run, last_status, last_output, next_run,
      created_at, created_by, updated_at, updated_by, deleted_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
    params = list(
      rule$rule_id, rule$name, rule$description,
      as.integer(rule$enabled %||% 1),
      rule$script_type, rule$script_text, rule$output_type,
      as.integer(rule$interval_months %||% 0),
      as.integer(rule$interval_days %||% 0),
      as.integer(rule$interval_hours %||% 0),
      as.integer(rule$interval_minutes %||% 0),
      as.integer(rule$interval_seconds %||% 0),
      as.integer(rule$dry_run %||% 0),
      cops_or_dash(rule$last_run, NA_character_),
      cops_or_dash(rule$last_status, NA_character_),
      cops_or_dash(rule$last_output, NA_character_),
      cops_or_dash(rule$next_run, NA_character_),
      cops_or_dash(rule$created_at, NA_character_),
      cops_or_dash(rule$created_by, NA_character_),
      cops_or_dash(rule$updated_at, NA_character_),
      cops_or_dash(rule$updated_by, NA_character_),
      cops_or_dash(rule$deleted_at, NA_character_)
    )
  )
  cops_custom_rule_get(rule$rule_id, con)
}

cops_custom_rule_delete <- function(rule_id, con = NULL, actor = "system") {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  DBI::dbExecute(con,
    "UPDATE custom_rules SET deleted_at = ?, updated_at = ?, updated_by = ? WHERE rule_id = ?",
    params = list(now, now, actor, rule_id))
  invisible(TRUE)
}

# ---------------------------------------------------------------------------
# Execution
# ---------------------------------------------------------------------------

cops_custom_rule_shebang <- function(script_type) {
  switch(script_type,
    bash   = "#!/bin/bash\n",
    python = "#!/usr/bin/env python3\n",
    "#!/bin/sh\n")
}

cops_custom_rule_run <- function(rule, dry_run = NULL, test_mode = FALSE, con = NULL) {
  rule <- as.list(rule)
  if (is.null(dry_run)) dry_run <- isTRUE(as.integer(rule$dry_run) == 1)
  now <- Sys.time()
  started <- format(now, "%Y-%m-%dT%H:%M:%S%z")

  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  if (!dry_run && !test_mode) {
    # Record a "RUNNING" status and advance next_run immediately so a
    # concurrent worker cannot start the same rule again.
    next_run <- format(now + cops_custom_rule_interval_seconds(rule), "%Y-%m-%dT%H:%M:%S%z")
    DBI::dbExecute(con,
      "UPDATE custom_rules SET last_run = ?, last_status = 'RUNNING', next_run = ? WHERE rule_id = ?",
      params = list(started, next_run, rule$rule_id))
  }

  script_type <- cops_or_dash(rule$script_type, "bash")
  script_text <- cops_or_dash(rule$script_text, "")
  output_type <- cops_or_dash(rule$output_type, "txt")

  dir <- file.path(tempdir(), "cops-custom-rules")
  if (!dir.exists(dir)) dir.create(dir, recursive = TRUE, mode = "0700")
  ext <- if (script_type == "python") ".py" else ".sh"
  tmp <- tempfile(pattern = "cops-custom-", tmpdir = dir, fileext = ext)
  on.exit(unlink(tmp), add = TRUE)

  full_text <- if (grepl("^#!", trimws(script_text))) {
    script_text
  } else {
    paste0(cops_custom_rule_shebang(script_type), script_text)
  }
  writeLines(full_text, tmp, useBytes = TRUE)
  Sys.chmod(tmp, mode = "0700")

  res <- tryCatch(
    as.list(processx::run(tmp, character(0), timeout = 120, echo = FALSE, error_on_status = FALSE)),
    error = function(e) list(status = 1, stdout = "", stderr = conditionMessage(e))
  )

  elapsed <- as.numeric(difftime(Sys.time(), now, units = "secs"))
  result <- list(
    rule_id = rule$rule_id,
    started_at = started,
    finished_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
    elapsed_s = elapsed,
    exit_code = res$status,
    stdout = res$stdout,
    stderr = res$stderr,
    output_type = output_type,
    dry_run = dry_run,
    status = if (res$status == 0) "OK" else "ERROR",
    parse_error = ""
  )

  if (res$status == 0 && output_type == "csv") {
    parsed <- tryCatch(
      suppressWarnings(read.csv(text = res$stdout, stringsAsFactors = FALSE, check.names = FALSE)),
      error = function(e) NULL)
    if (is.null(parsed) || !is.data.frame(parsed) || ncol(parsed) == 0) {
      result$parse_error <- "Output could not be parsed as CSV."
      result$status <- "PARSE_ERROR"
    } else {
      result$data <- parsed
    }
  }

  # Build a concise stored text representation.
  max_output <- 1048576L
  out <- result$stdout
  if (nchar(out) > max_output) out <- paste0(substr(out, 1L, max_output), "\n... [output truncated]")
  if (nzchar(result$stderr)) out <- paste0(out, "\n--- STDERR ---\n", result$stderr)
  if (nzchar(result$parse_error)) out <- paste0(out, "\n--- PARSE ERROR ---\n", result$parse_error)
  if (nchar(out) > max_output) out <- paste0(substr(out, 1L, max_output), "\n... [output truncated]")
  result$output_text <- out

  if (!test_mode && !dry_run) {
    next_run <- format(now + cops_custom_rule_interval_seconds(rule), "%Y-%m-%dT%H:%M:%S%z")
    DBI::dbExecute(con,
      "UPDATE custom_rules
       SET last_run = ?, last_status = ?, last_output = ?, next_run = ?
       WHERE rule_id = ?",
      params = list(result$finished_at, result$status, out, next_run, rule$rule_id))
  } else if (!test_mode) {
    # Dry-run scheduled execution records output and advances next_run, but the
    # status is clearly marked so it cannot be mistaken for a live result.
    next_run <- format(now + cops_custom_rule_interval_seconds(rule), "%Y-%m-%dT%H:%M:%S%z")
    DBI::dbExecute(con,
      "UPDATE custom_rules
       SET last_run = ?, last_status = ?, last_output = ?, next_run = ?
       WHERE rule_id = ?",
      params = list(result$finished_at, paste0("DRY_RUN_", result$status), out, next_run, rule$rule_id))
  }

  result
}

# ---------------------------------------------------------------------------
# Scheduling / evaluation
# ---------------------------------------------------------------------------

cops_custom_rules_due <- function(con = NULL, now = Sys.time()) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  now_str <- format(now, "%Y-%m-%dT%H:%M:%S%z")
  DBI::dbGetQuery(con,
    "SELECT * FROM custom_rules
      WHERE deleted_at IS NULL AND enabled = 1
        AND (next_run IS NULL OR next_run <= ?)
      ORDER BY next_run",
    params = list(now_str))
}

cops_custom_rules_evaluate <- function(con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  now <- Sys.time()
  due <- cops_custom_rules_due(con, now)
  results <- list()
  if (nrow(due) == 0) return(results)

  for (i in seq_len(nrow(due))) {
    rule <- as.list(due[i, , drop = FALSE])
    tryCatch({
      dry <- isTRUE(as.integer(rule$dry_run) == 1)
      results[[rule$rule_id]] <- cops_custom_rule_run(rule, dry_run = dry, con = con)
    }, error = function(e) {
      results[[rule$rule_id]] <<- list(rule_id = rule$rule_id, status = "ERROR",
                                       stderr = conditionMessage(e), finished_at = format(Sys.time()))
      DBI::dbExecute(con,
        "UPDATE custom_rules SET last_status = ?, last_output = ? WHERE rule_id = ?",
        params = list("ERROR", conditionMessage(e), rule$rule_id))
    })
  }
  results
}
