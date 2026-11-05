#!/usr/bin/env Rscript
# Real loopback transport fixture; no COPS database/configuration is opened.
source("R/data_service_client.R")
local({
  work <- tempfile("cops-data-client-")
  dir.create(work, mode = "0700")
  on.exit(unlink(work, recursive = TRUE), add = TRUE)
  token_file <- file.path(work, "token")
  token <- paste(rep("a", 64), collapse = "")
  writeLines(token, token_file)
  Sys.chmod(token_file, "0600")
  config <- list(data_service_url = "", data_service_token_file = token_file)
  assign("cops_site", function() config, envir = .GlobalEnv)
  on.exit(rm("cops_site", envir = .GlobalEnv), add = TRUE)
  stopifnot(!cops_data_enabled())
  bad_urls <- c("http://database.internal", "https://user:secret@database.internal", "https://host/?x=1", "https://host/#x", "https://host:0", "https://host:65536", "https://host\n")
  for (url in bad_urls) stopifnot(inherits(try(.cops_data_endpoint(url), silent = TRUE), "try-error"))
  stopifnot(identical(.cops_data_endpoint("https://database.internal/backend/"), "https://database.internal/backend"))
  stopifnot(identical(.cops_data_token(token_file), token))
  Sys.chmod(token_file, "0644")
  stopifnot(inherits(try(.cops_data_token(token_file), silent = TRUE), "try-error"))
  Sys.chmod(token_file, "0600")
  linked <- file.path(work, "token-link")
  file.symlink(token_file, linked)
  stopifnot(inherits(try(.cops_data_token(linked), silent = TRUE), "try-error"))
  script <- file.path(work, "server.py")
  portfile <- file.path(work, "listener.json")
  log <- file.path(work, "requests")
  writeLines(c(
    "import json, os, sys",
    "from http.server import HTTPServer, BaseHTTPRequestHandler",
    "class Handler(BaseHTTPRequestHandler):",
    " def log_message(self,*args): pass",
    " def do_POST(self):",
    "  payload=json.loads(self.rfile.read(int(self.headers['Content-Length'])))",
    "  with open(sys.argv[2], 'a') as out: out.write(payload['request_id']+'\\n')",
    "  mode=payload['args'].get('hostname','ok')",
    "  if mode=='drop': self.close_connection=True; return",
    "  authorized=(self.headers.get('X-COPS-Service')=='a'*64 and self.headers.get('X-COPS-Session')=='session-fixture' and self.path=='/v1/operations')",
    "  status=200 if authorized else 403",
    "  data={'hostname': 'fixture-node'} if payload['operation']=='inventory.row.read' else {'ok':True,'asset_id':'fixture-asset'}",
    "  response={'ok':authorized,'data':data if authorized else None,'error':None if authorized else {'code':'denied','message':'denied'},'request_id':payload['request_id']}",
    "  if mode=='wrong-id': response['request_id']='different'",
    "  if mode=='large': response['data']='x'*(1024*1024+1)",
    "  if mode=='redirect': status=302",
    "  body=json.dumps(response).encode()",
    "  self.send_response(status)",
    "  self.send_header('Content-Type','application/json')",
    "  self.send_header('Content-Length',str(len(body)))",
    "  if mode=='redirect': self.send_header('Location','http://127.0.0.1:1/leak')",
    "  self.end_headers()",
    "  try: self.wfile.write(body)",
    "  except (BrokenPipeError, ConnectionResetError): pass",
    "server=HTTPServer(('127.0.0.1',0),Handler)",
    "with open(sys.argv[1],'w') as out: json.dump({'port':server.server_port,'pid':os.getpid()},out)",
    "server.serve_forever()"
  ), script)
  system2("python3", c(shQuote(script), shQuote(portfile), shQuote(log)), wait = FALSE,
          stdout = file.path(work, "stdout"), stderr = file.path(work, "stderr"))
  for (attempt in seq_len(100L)) {
    if (file.exists(portfile) && file.info(portfile)$size > 0) break
    Sys.sleep(.03)
  }
  listener <- jsonlite::fromJSON(portfile)
  on.exit(tools::pskill(listener$pid), add = TRUE, after = FALSE)
  config$data_service_url <- paste0("http://127.0.0.1:", listener$port)
  stopifnot(cops_data_enabled())
  stopifnot(identical(cops_data_inventory_row("fixture-node", "session-fixture")$hostname, "fixture-node"))
  stopifnot(isTRUE(cops_data_inventory_save(list(asset_id = "fixture-asset"), "session-fixture")$ok))
  denied_save <- cops_data_inventory_save(list(asset_id = "fixture-asset"), "invalid-session")
  stopifnot(!denied_save$ok, identical(denied_save$error, "denied"), identical(denied_save$error_code, "denied"))
  denied <- cops_data_request("inventory.row.read", list(hostname = "fixture-node"), "invalid-session")
  stopifnot(!denied$ok, identical(denied$error$code, "denied"))
  for (mode in c("wrong-id", "large", "redirect")) {
    result <- cops_data_request("inventory.row.read", list(hostname = mode), "session-fixture")
    stopifnot(!result$ok, identical(result$error$code, "data_service_unavailable"))
  }
  dropped <- cops_data_inventory_save(list(hostname = "drop"), "session-fixture")
  stopifnot(!dropped$ok, identical(dropped$error_code, "data_service_unavailable"))
  sent <- length(readLines(log))
  stopifnot(sent == 8L)
  for (result in list(
      cops_data_request("arbitrary.sql", list(), "session-fixture"),
      cops_data_request("inventory.row.save", list(value = strrep("x", COPS_DATA_MAX_REQUEST_BYTES)), "session-fixture"),
      cops_data_request("inventory.row.read", list(), "session\nforged: header"))) stopifnot(!result$ok)
  for (timeout in list(0, -1, Inf, NA_real_, 61, "15", c(1, 2))) {
    config$data_service_timeout_s <- timeout
    stopifnot(!cops_data_request("inventory.row.read", list(hostname = "fixture-node"), "session-fixture")$ok)
  }
  config$data_service_timeout_s <- 15
  stopifnot(length(readLines(log)) == sent)
  # A dropped listener returns a failure; writes are not automatically retried.
  tools::pskill(listener$pid)
  Sys.sleep(.05)
  stopifnot(!cops_data_inventory_save(list(asset_id = "fixture-asset"), "session-fixture")$ok)
  cat("data service client tests: OK (real HTTP; read/save, denial, redirect, correlation, size limits, no retry/fallback)\n")
})
