#!/usr/bin/env Rscript

source("R/site.R")
source("R/utils.R")
source("R/cache.R")
source("R/auth_permissions.R")

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

slot <- function(device, cluster, ru) list(
  ru = ru, kind = "server", device = device, is_server = TRUE,
  is_origin = TRUE, height = 1L, cluster = cluster, node_class = "cpu")

fixture <- list(
  generated_at = "2026-08-31T12:00:00Z",
  meta = list(generated_at = "2026-08-31T12:00:00Z", node_count = 3L,
              secret_future_field = "must not cross scope"),
  nodes = list(
    p01 = list(hostname = "p01", ssh_host = "p01t", cluster = "Pioneer", secret = "p",
               bmc_ip = "192.0.2.10", bmc_user = "admin",
               bmc = list(status = "ok", bmc_ip = "192.0.2.10",
                          sensors = list(power = 500)),
               sensors = list(power = 500), hardware = list(serial = "SERIAL-P01"),
               jobs = list(list(job_id = "123", user = "alice")),
               slurm = list(state = "IDLE", active_jobs = 1L,
                            users = "alice", cpu_allocated = 4L)),
    p02 = list(hostname = "p02", cluster = "pioneer", secret = "p2"),
    m01 = list(hostname = "m01", cluster = "markov3", secret = "m",
               bmc_ip = "192.0.2.20", bmc_user = "admin",
               bmc = list(status = "ok", bmc_ip = "192.0.2.20",
                          sensors = list(power = 600)),
               sensors = list(power = 600), hardware = list(serial = "SERIAL-M01"),
               jobs = list(list(job_id = "999", user = "mallory")),
               slurm = list(state = "ALLOCATED", active_jobs = 1L,
                            users = "mallory", cpu_allocated = 8L))),
  racks = list(
    KH01 = list(rack = "KH01", slots = list(slot("p01", "pioneer", 1L),
                                              slot("m01", "markov3", 2L)),
                pdu_slots = list(list(label = "PDU-A")), power_w = 999,
                server_count = 2L),
    KH02 = list(rack = "KH02", slots = list(slot("m01", "markov3", 1L)))),
  not_placed = c("p02", "m01"),
  issues = list("global issue containing another cluster"),
  unexpected = list(secret = "future top-level data"))

global <- cops_filter_snapshot_for_capabilities(fixture, c("nodes:view"))
expect(identical(names(global$nodes), names(fixture$nodes)),
       "global node capability preserves the fleet scope")
expect(is.null(global$nodes$p01$jobs) && is.null(global$nodes$p01$slurm$users),
       "nodes:view does not disclose job identities")
expect(is.null(global$nodes$p01$bmc_ip) && is.null(global$nodes$p01$bmc$bmc_ip),
       "nodes:view does not disclose BMC inventory addresses")
expect(is.null(global$nodes$p01$sensors) &&
       is.null(global$nodes$p01$bmc$sensors) && is.null(global$nodes$p01$hardware),
       "nodes:view does not disclose sensor or hardware detail")

composed <- cops_filter_snapshot_for_capabilities(
  fixture, c("nodes:view", "jobs:view", "sensors:view", "inventory:view"))
expect(identical(composed, fixture),
       "composed global read capabilities preserve the complete snapshot")

pioneer <- cops_filter_snapshot_for_capabilities(fixture, c("cluster:pioneer:view"))
expect(identical(sort(names(pioneer$nodes)), c("p01", "p02")),
       "cluster capability includes only matching nodes")
expect(identical(pioneer$nodes$p01$jobs[[1L]]$user, "alice") &&
       identical(pioneer$nodes$p01$bmc_ip, "192.0.2.10"),
       "cluster capability retains complete details within its authorized scope")
expect(identical(names(pioneer$racks), "KH01"), "racks without permitted nodes are removed")
expect(is.null(pioneer$racks$KH01$slots[[2]]$device),
       "unauthorized rack slots are redacted")
expect(length(pioneer$racks$KH01$pdu_slots) == 0L && is.null(pioneer$racks$KH01$power_w),
       "shared facilities details are removed from cluster scope")
expect(identical(pioneer$not_placed, "p02"), "not_placed node list is cluster scoped")
expect(length(pioneer$issues) == 0L && is.null(pioneer$unexpected) &&
       is.null(pioneer$meta$secret_future_field),
       "global and future fields fail closed")

mixed <- cops_filter_snapshot_for_capabilities(
  fixture, c("nodes:view", "cluster:pioneer:view"))
expect(identical(names(mixed$nodes), names(fixture$nodes)),
       "mixed global and cluster grants preserve the global node scope")
expect(identical(mixed$nodes$p01$jobs[[1L]]$user, "alice") &&
       identical(mixed$nodes$p01$bmc_ip, "192.0.2.10") &&
       !is.null(mixed$nodes$p01$sensors),
       "mixed grants retain rich detail inside the authorized cluster")
expect(is.null(mixed$nodes$m01$jobs) && is.null(mixed$nodes$m01$slurm$users) &&
       is.null(mixed$nodes$m01$bmc_ip) && is.null(mixed$nodes$m01$bmc$bmc_ip) &&
       is.null(mixed$nodes$m01$sensors) && is.null(mixed$nodes$m01$hardware),
       "a cluster grant cannot unredact other globally visible clusters")

operator <- cops_filter_snapshot_for_capabilities(fixture, c("cluster:markov3:operate"))
expect(identical(names(operator$nodes), "m01"), "operate capability implies scoped view")

admin_only <- cops_filter_snapshot_for_capabilities(fixture, c("notifications:manage"))
expect(length(admin_only$nodes) == 0L && length(admin_only$racks) == 0L,
       "non-data administrators receive no operational snapshot")

app <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE)), collapse = "\n")
expect(grepl("cops_filter_snapshot_for_capabilities(data, session_capabilities())", app,
             fixed = TRUE), "Shiny view boundary applies capability scope")

cat("capability scope tests: OK\n")
