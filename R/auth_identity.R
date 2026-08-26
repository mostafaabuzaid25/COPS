# =============================================================================
# auth_identity.R — READ-ONLY Linux/SSSD identity lookup
# =============================================================================
#
# Uses processx to run:
#   * getent passwd USERNAME
#   * id -nG USERNAME
#
# Never modifies Linux accounts. All lookups fail closed.

library(processx)

COPS_VALID_USERNAME_RE <- "^[A-Za-z_][A-Za-z0-9_.-]{0,63}$"

#' Validate a Linux-style username. Returns cleaned username or NULL.
cops_validate_username <- function(username) {
  if (is.null(username) || !is.character(username) || length(username) != 1) return(NULL)
  u <- trimws(username)
  if (!nzchar(u)) return(NULL)
  u <- tolower(u)
  if (!grepl(COPS_VALID_USERNAME_RE, u)) return(NULL)
  if (nchar(u) > 64) return(NULL)
  u
}

#' Normalise username for storage/lookup: lower case, trimmed.
cops_normalise_username <- function(username) {
  v <- cops_validate_username(username)
  if (is.null(v)) return(NULL)
  v
}

cops_getent_path <- function() Sys.getenv("COPS_GETENT_PATH", "/usr/bin/getent")
cops_id_path      <- function() Sys.getenv("COPS_ID_PATH", "/usr/bin/id")

#' Run a READ-ONLY system command and capture stdout/stderr.
#' Returns a list: exit status and output.
cops_safe_process_run <- function(cmd, args = character(0), timeout = 5, stdin = NULL) {
  if (!is.character(cmd) || length(cmd) != 1 || !nzchar(cmd)) {
    return(list(status = 1, stdout = "", stderr = "invalid command"))
  }
  if (!file.exists(cmd) || !file.access(cmd, 1) == 0) {
    return(list(status = 1, stdout = "", stderr = "command not found or not executable"))
  }
  for (a in args) {
    if (grepl("[[:cntrl:]]", a, useBytes = TRUE) || grepl("[;&|\\`\\$\\(\\)<>]", a)) {
      return(list(status = 1, stdout = "", stderr = "invalid argument"))
    }
  }
  if (!is.null(stdin) && !is.character(stdin)) {
    return(list(status = 1, stdout = "", stderr = "invalid stdin"))
  }
  stdin_file <- NULL
  if (is.character(stdin) && nzchar(stdin)) {
    stdin_file <- tempfile("cops-stdin-")
    on.exit(unlink(stdin_file), add = TRUE)
    writeLines(stdin, stdin_file, useBytes = TRUE)
  }
  tryCatch({
    res <- processx::run(cmd, args, timeout = timeout, error_on_status = FALSE,
                         cleanup_tree = TRUE,
                         stdin = stdin_file)
    list(status = res$status, stdout = res$stdout, stderr = res$stderr)
  }, error = function(e) {
    list(status = 1, stdout = "", stderr = conditionMessage(e))
  })
}

#' Check whether a Linux user exists using getent passwd.
cops_server_user_exists <- function(username) {
  u <- cops_validate_username(username)
  if (is.null(u)) return(FALSE)
  res <- cops_safe_process_run(cops_getent_path(), c("passwd", u), timeout = 5)
  isTRUE(res$status == 0) && nzchar(res$stdout)
}

#' Retrieve Linux passwd entry fields.
#' Returns list with username, uid, gid, gecos, home, shell or NULL.
cops_get_server_identity <- function(username) {
  u <- cops_validate_username(username)
  if (is.null(u)) return(NULL)
  res <- cops_safe_process_run(cops_getent_path(), c("passwd", u), timeout = 5)
  if (res$status != 0 || !nzchar(res$stdout)) return(NULL)
  parts <- strsplit(trimws(res$stdout), ":")[[1]]
  if (length(parts) < 7) return(NULL)
  list(
    username = parts[1],
    password = "x",  # never expose real hash
    uid      = parts[3],
    gid      = parts[4],
    gecos    = parts[5],
    home     = parts[6],
    shell    = parts[7]
  )
}

#' Retrieve group names for a Linux user using id -nG.
cops_get_server_groups <- function(username, refresh = FALSE) {
  u <- cops_validate_username(username)
  if (is.null(u)) return(character(0))
  res <- cops_safe_process_run(cops_id_path(), c("-nG", u), timeout = 5)
  if (res$status != 0 || !nzchar(res$stdout)) return(character(0))
  g <- unlist(strsplit(trimws(res$stdout), "[[:space:]]+"))
  g <- g[nzchar(g)]
  unique(tolower(g))
}

#' List Linux usernames from getent passwd.
#'
#' By default returns users with UID >= COPS_MIN_USER_UID (1000) plus any
#' users explicitly matching a supplied search prefix.  This keeps the list
#' manageable while still allowing system accounts to be selected when an
#' administrator starts typing a known username.
cops_linux_users <- function(prefix = "", min_uid = as.integer(Sys.getenv("COPS_MIN_USER_UID", 0))) {
  res <- cops_safe_process_run(cops_getent_path(), "passwd", timeout = 10)
  if (res$status != 0 || !nzchar(res$stdout)) return(character(0))

  lines <- strsplit(res$stdout, "\n", fixed = FALSE)[[1]]
  users <- character(0)
  prefix <- tolower(trimws(prefix))

  for (line in lines) {
    line <- trimws(line)
    if (!nzchar(line)) next
    parts <- strsplit(line, ":", fixed = TRUE)[[1]]
    if (length(parts) < 3) next
    user <- parts[1]
    uid <- suppressWarnings(as.integer(parts[3]))
    if (is.na(uid)) next

    include <- uid >= min_uid ||
               (nzchar(prefix) && startsWith(tolower(user), prefix))
    if (include) users <- c(users, user)
  }

  sort(unique(users))
}

#' Return named choices for a Linux-user dropdown, optionally filtered.
cops_linux_user_choices <- function(prefix = "", min_uid = 0L) {
  users <- cops_linux_users(prefix, min_uid)
  if (length(users) == 0) return(setNames(character(0), character(0)))
  setNames(users, users)
}
