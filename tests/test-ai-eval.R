#!/usr/bin/env Rscript
# AI assistant eval — 100-question grounding matrix.
# For each question, verifies cops_ai_context surfaces the facts the
# answer needs (deterministic, no inference).  Set COPS_AI_LIVE=1 to also
# run bounded live inference on a sample.

suppressMessages({library(jsonlite)})
for (f in c("R/site.R", "R/racks_workspace_ui.R", "R/ai_provider.R"))
  source(f)
d <- readRDS("/etc/cops-hpc-ops/collection/merged/all.rds")
nodes <- names(d$nodes)
pick <- function(p) grep(p, nodes, value = TRUE)[1]

# (question, regex that must appear in context)
qs <- list()
for (nm in head(grep("t$", nodes, value = TRUE), 10))
  qs[[length(qs)+1]] <- c(paste("status of", nm), paste0("NODE ", nm, ":"))
qs <- c(qs, list(
  c("how many nodes powered on", "power_state_counts.*on="),
  c("how many nodes are off", "power_state_counts"),
  c("nodes powered on count", "power_state_counts"),
  c("powered on total", "power_state_counts"),
  c("how many nodes exist", "nodes=[0-9]"),
  c("fleet node count", "nodes=[0-9]"),
  c("nodes in idle state", "slurm: .*idle"),
  c("any nodes drained", "slurm: "),
  c("allocated nodes", "slurm: .*allocated"),
  c("mixed slurm nodes", "slurm: .*mixed")))
for (q in c("total power of data center","datacenter power draw",
            "fleet power usage","total watts","which node draws most power",
            "top power consumers","power draw by cluster",
            "pioneer cluster power","markov power draw","how much energy"))
  qs[[length(qs)+1]] <- c(q, "reported_power|node_reported_watts")
ju <- unique(na.omit(unlist(lapply(d$nodes, function(n)
  vapply(n$jobs %||% list(), function(j) as.character(j$user %||% ""), "")))))
for (u in head(ju[nzchar(ju)], 10))
  qs[[length(qs)+1]] <- c(paste("jobs for user", u), paste0("user=", u))
for (q in c("running jobs","how many jobs","job list","jobs on cluster",
            "whose jobs are running","jobs by partition","gpu jobs",
            "longest running jobs","job violations","active jobs"))
  qs[[length(qs)+1]] <- c(q, "JOBS|job records")
for (q in c("sel events","hardware sel errors","nodes with sel entries",
            "system event log","any hardware issues","nodes with problems",
            "nodes having issues","sel count","event log entries","faults"))
  qs[[length(qs)+1]] <- c(q, "sel_events|sel:")
for (q in c("pioneer nodes","markov03 nodes","nodes in pioneer",
            "cluster list","what clusters exist","pioneer count",
            "markov nodes","cluster membership","cluster summary","groups"))
  qs[[length(qs)+1]] <- c(q, "cl=|cluster ")
for (q in c("ssh unreachable nodes","reachable nodes","ssh status",
            "can we reach nodes","ssh errors","connectivity status",
            "unreachable count","service errors","ssh down nodes","reachability"))
  qs[[length(qs)+1]] <- c(q, "ssh:")
for (q in c("cpu load on nodes","memory usage","os info","kernel version",
            "node utilization","load average","cpu count","uptime",
            "temperature readings","hottest node"))
  qs[[length(qs)+1]] <- c(q, "hottest|os:|load|watts|j=")
for (q in c("gpu nodes","which nodes have gpus","gpu list","accelerators",
            "p100 nodes","gpu count","nvidia nodes","gpu equipped",
            "nodes with gpu","gpu inventory"))
  qs[[length(qs)+1]] <- c(q, "gpu")
ty <- function(nm) paste0(substr(nm,1,2), substr(nm,4,nchar(nm))) # drop a char
for (nm in head(nodes[nchar(nodes) >= 8], 10))
  qs[[length(qs)+1]] <- c(ty(nm), "NODE")

pass <- 0L; fails <- character(0)
for (q in qs) {
  ctx <- cops_ai_context(q[1], d)
  ok <- grepl(q[2], ctx)
  if (ok) pass <- pass + 1L else fails <- c(fails, sprintf("'%s' !~ /%s/", q[1], q[2]))
}
cat(sprintf("%d questions: %d passed, %d failed\n", length(qs), pass, length(fails)))
for (f in head(fails, 15)) cat("  FAIL", f, "\n")

if (identical(Sys.getenv("COPS_AI_LIVE"), "1")) {
  cat("\n-- live inference sample --\n")
  for (q in c("how many nodes powered on", "total power of data center",
              "sel events", "jobs for user mxh1029",
              paste("status of", nodes[1]))) {
    ctx <- cops_ai_context(q, d)
    wire <- list(
      list(role = "system", content = paste(
        "You are the COPS assistant. Answer directly and naturally,",
        "conversational, never mention data sources. /no_think\n\n",
        cops_ai_config_facts(), "\n\n", ctx)),
      list(role = "user", content = q))
    t0 <- proc.time()[["elapsed"]]
    r <- cops_ai_chat(wire, session = NULL)
    cat(sprintf("\nQ: %s\n  %ss | %s\n", q,
                round(proc.time()[["elapsed"]] - t0, 1),
                substr(r$content %||% r$detail, 1, 300)))
  }
}
