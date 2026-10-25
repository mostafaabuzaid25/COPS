#!/usr/bin/env Rscript
# tests/test-routes-bmc-sel-actor.R — regression: cops_api_sel_read must
# forward the authenticated actor and the use_cache flag to
# cops_svc_sel_read.  A prior revision dropped `actor`, making cache-miss
# SEL reads fail OOB permission checks.  Stub capture only — no real SEL,
# no DB, no network.

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

repo <- getwd()
source(file.path(repo, "R", "utils.R"))

captured <- new.env()
cops_svc_sel_read <- function(node, use_cache = FALSE, actor = NULL) {
  captured$node <- node
  captured$use_cache <- use_cache
  captured$actor <- actor
  list(ok = TRUE, data = list(entries = list()))
}
cops_is_permitted <- function(actor, permission) TRUE
COPS_PERMISSIONS <- list(sel.read = "sel:read")
cops_validate_node <- function(node) node
cops_error <- function(code, message) list(ok = FALSE, error = list(code = code, message = message))

source(file.path(repo, "R", "api", "routes_bmc.R"))

res <- cops_api_sel_read(list(node = "node340", use_cache = TRUE),
                         actor = "operator@fixture")
expect(isTRUE(res$ok), "sel_read route returns service result")
expect(identical(captured$node, "node340"), "node forwarded")
expect(isTRUE(captured$use_cache), "use_cache=TRUE forwarded")
expect(identical(captured$actor, "operator@fixture"),
       "authenticated actor forwarded to service")

captured$actor <- NULL
res <- cops_api_sel_read(list(node = "node340"),
                         actor = "admin@fixture")
expect(identical(captured$actor, "admin@fixture"),
       "actor forwarded without use_cache param")
expect(!isTRUE(captured$use_cache), "use_cache defaults FALSE")

cat("SEL route actor regression: OK\n")
