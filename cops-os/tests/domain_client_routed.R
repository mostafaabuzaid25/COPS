#!/usr/bin/env Rscript
# Routed-helper fixture: exercises the same cops_inventory_*_routed dispatch
# the application callsites use. Explicit synthetic inputs only.
args <- commandArgs(trailingOnly = TRUE)
if (length(args) != 3L)
  stop("usage: domain_client_routed.R SITE_CONFIG SESSION_FILE REQUEST_JSON")
for (path in args) if (!file.exists(path)) stop("explicit existing input files required")
Sys.setenv(COPS_SITE_CONFIG = normalizePath(args[1L]))
script <- sub("^--file=", "", grep("^--file=", commandArgs(FALSE), value = TRUE)[1L])
repo <- normalizePath(file.path(dirname(script), "..", ".."))
for (f in c("utils.R", "site.R", "data_service_client.R"))
  source(file.path(repo, "R", f))
session <- trimws(paste(readLines(args[2L], warn = FALSE), collapse = ""))
request <- jsonlite::fromJSON(args[3L], simplifyVector = FALSE)
if (!is.list(request) || !setequal(names(request), c("verb", "args")) ||
    !request$verb %in% c("read", "save", "remove", "dirty", "sync",
                       "maintenance", "daemon"))
  stop("request requires verb read/save/remove/dirty/sync/maintenance/daemon and args only")
answer <- switch(request$verb,
  read = {
    row <- tryCatch(cops_inventory_row_routed(request$args$hostname, session),
                    error = function(e) NULL)
    list(ok = !is.null(row), data = row)
  },
  save = cops_inventory_mutate_routed(request$args$path, request$args$args, session),
  remove = cops_inventory_mutate_routed(request$args$path,
    c(request$args$args, list(remove = TRUE)), session),
  dirty = {
    cops_inventory_live_dirty_routed()
    list(ok = TRUE)
  },
  sync = {
    changed <- cops_inventory_live_sync_routed(NULL, session,
                                               force = isTRUE(request$args$force))
    list(ok = TRUE, data = list(changed = isTRUE(changed)))
  },
  maintenance = {
    cops_inventory_maintenance_routed()
    list(ok = TRUE)
  },
  daemon = cops_data_daemon_request(request$args$operation,
                                    request$args$args))
cat(as.character(jsonlite::toJSON(answer, auto_unbox = TRUE, null = "null")), "\n")
quit(status = if (isTRUE(answer$ok)) 0L else 2L)
