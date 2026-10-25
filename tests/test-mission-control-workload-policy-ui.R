#!/usr/bin/env Rscript
# Evaluate the actual policy-form choice assignments, without starting Shiny,
# reading deployment configuration or invoking a service/config writer.
args <- commandArgs(trailingOnly = TRUE)
target <- if (length(args)) args[[1L]] else "R/workload_ui.R"
source("R/utils.R")
source("R/profile_registry.R")
assignments <- list()
visit <- function(expr) {
  if (is.call(expr)) {
    if (identical(expr[[1L]], as.name("<-")) && is.symbol(expr[[2L]]) &&
        as.character(expr[[2L]]) %in% c("prof_keys", "prof_labels"))
      assignments[[as.character(expr[[2L]])]] <<- expr
    for (i in seq_along(expr)[-1L]) try(visit(expr[[i]]), silent = TRUE)
  } else if (is.expression(expr)) {
    for (i in seq_along(expr)) visit(expr[[i]])
  }
}
visit(parse(target))
stopifnot(all(c("prof_keys", "prof_labels") %in% names(assignments)))
env <- new.env(parent = globalenv())
eval(assignments$prof_keys, env)
eval(assignments$prof_labels, env)
keys <- names(COPS_PROFILES)
labels <- unname(vapply(COPS_PROFILES, function(profile) profile$label, character(1)))
checks <- c(
  "actual source preserves complete registry key order" = identical(env$prof_keys, keys),
  "submitted values are canonical profile keys" = identical(unname(env$prof_labels), keys),
  "display names are original human labels" = identical(names(env$prof_labels), labels),
  "existing cluster-login selection matches a real submitted value" =
    identical(unname(env$prof_labels[labels == COPS_PROFILES[["cluster-login"]]$label]), "cluster-login"),
  "no profile choice is lost or duplicated" =
    identical(sort(unique(unname(env$prof_labels))), sort(keys))
)
for (name in names(checks)) cat(if (checks[[name]]) "PASS " else "FAIL ", name, "\n", sep = "")
cat(sprintf("Workload policy UI choices: %d/%d\n", sum(checks), length(checks)))
if (!all(checks)) quit(status = 1L)
cat("workload policy UI choices: OK\n")
