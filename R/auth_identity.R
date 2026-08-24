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

KSL_VALID_USERNAME_RE <- "^[A-Za-z_][A-Za-z0-9_.-]{0,63}$"

#' Validate a Linux-style username. Returns cleaned username or NULL.
ksl_validate_username <- function(username) {
  if (is.null(username) || !is.character(username) || length(username) != 1) return(NULL)
  u <- trimws(username)
  if (!nzchar(u)) return(NULL)
  u <- tolower(u)
  if (!grepl(KSL_VALID_USERNAME_RE, u)) return(NULL)
  if (nchar(u) > 64) return(NULL)
  u
}

#' Normalise username for storage/lookup: lower case, trimmed.
ksl_normalise_username <- function(username) {
  v <- ksl_validate_username(username)
  if (is.null(v)) return(NULL)
  v
}

ksl_getent_path <- function() Sys.getenv("COPS_GETENT_PATH", "/usr/bin/getent")
ksl_id_path      <- function() Sys.getenv("COPS_ID_PATH", "/usr/bin/id")

#' Run a READ-ONLY system command and capture stdout/stderr.
#' Returns a list: exit status and output.
ksl_safe_process_run <- function(cmd, args = character(0), timeout = 5, stdin = NULL) {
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
<<<<<<< HEAD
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
=======
  tryCatch({
    res <- processx::run(cmd, args, timeout = timeout, error_on_status = FALSE,
                         cleanup_tree = TRUE,
                         stdin = if (!is.null(stdin)) stdin else "")
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
    list(status = res$status, stdout = res$stdout, stderr = res$stderr)
  }, error = function(e) {
    list(status = 1, stdout = "", stderr = conditionMessage(e))
  })
}

#' Check whether a Linux user exists using getent passwd.
ksl_server_user_exists <- function(username) {
  u <- ksl_validate_username(username)
  if (is.null(u)) return(FALSE)
  res <- ksl_safe_process_run(ksl_getent_path(), c("passwd", u), timeout = 5)
  isTRUE(res$status == 0) && nzchar(res$stdout)
}

#' Retrieve Linux passwd entry fields.
#' Returns list with username, uid, gid, gecos, home, shell or NULL.
ksl_get_server_identity <- function(username) {
  u <- ksl_validate_username(username)
  if (is.null(u)) return(NULL)
  res <- ksl_safe_process_run(ksl_getent_path(), c("passwd", u), timeout = 5)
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
ksl_get_server_groups <- function(username, refresh = FALSE) {
  u <- ksl_validate_username(username)
  if (is.null(u)) return(character(0))
  res <- ksl_safe_process_run(ksl_id_path(), c("-nG", u), timeout = 5)
  if (res$status != 0 || !nzchar(res$stdout)) return(character(0))
  g <- unlist(strsplit(trimws(res$stdout), "[[:space:]]+"))
  g <- g[nzchar(g)]
  unique(tolower(g))
}
