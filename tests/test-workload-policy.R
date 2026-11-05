#!/usr/bin/env Rscript
# tests/test-workload-policy.R — login-node workload policy engine:
# config, classification, evaluator state machine, notifications,
# masking, retention.  Temp DBs + injected fetch_fn only — no fleet,
# no production state.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "workload_policy.R"))) repo <- getwd()

tmp <- tempfile("cops-wl-"); dir.create(tmp)
Sys.setenv(COPS_LIB_DIR = tmp,
           COPS_CACHE_DIR = file.path(tmp, "cache"),
           COPS_WORKLOAD_DB = file.path(tmp, "workload.sqlite"),
           COPS_WORKLOAD_POLICIES_CONFIG = file.path(tmp, "workload_policies.yml"),
           COPS_NOTIFICATIONS_CONFIG = file.path(tmp, "notifications.yml"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_ENV = "development",
           COPS_CONFIG_DIR = file.path(tmp, "config"))

for (f in c("utils.R", "site.R", "profile_registry.R",
            "notification_config.R", "notification_events.R",
            "notification_store.R", "notification_rules.R",
            "notification_time.R",
            "notification_templates.R", "notification_delivery.R",
            "pagination.R", "workload_store.R", "workload_policy.R",
            "services/workload_service.R"))
  source(file.path(repo, "R", f))
invisible(cops_site())  # materialize COPS_SITE against the temp env

# Isolate every recipient group from site configuration. Workload rules can
# address administrators and operators/security, so replacing only admins
# accidentally retains a second site recipient and changes outbox counts.
invisible(cops_notify_config_refresh())
ncfg <- get("COPS_NOTIFICATION_CFG", envir = .GlobalEnv)
for (name in names(ncfg$groups)) {
  ncfg$groups[[name]]$enabled <- FALSE
  ncfg$groups[[name]]$recipients <- list()
}
ncfg$groups$administrators$enabled <- TRUE
ncfg$groups$administrators$recipients <- list("ops@test.local")
assign("COPS_NOTIFICATION_CFG", ncfg, envir = .GlobalEnv)

expect <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)
expect_equal <- function(a, b, msg)
  if (!identical(a, b))
    stop(msg, ": got ", deparse(a), ", expected ", deparse(b), call. = FALSE)

t0 <- as.POSIXct("2025-01-06 12:00:00", tz = "UTC")
fmt <- function(t) format(t, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

mk_cfg <- function(...) {
  cfg <- COPS_WORKLOAD_POLICY_DEFAULTS
  mods <- list(...)
  for (nm in names(mods)) cfg[[nm]] <- mods[[nm]]
  cops_workload_policies_normalize(cfg)
}

fleet <- data.frame(
  asset_id = c("a-login1", "a-login2", "a-cpu1"),
  os_hostname = c("login01", "login02", "comp001"),
  profile = c("cluster-login", "login", "cluster-cpu-compute"),
  stringsAsFactors = FALSE)
fleet1 <- fleet[fleet$os_hostname == "login01", , drop = FALSE]

mk_procs <- function(...) {
  rows <- list(...)
  do.call(rbind, lapply(rows, function(r) as.data.frame(r,
    stringsAsFactors = FALSE)))
}
proc <- function(user = "bob", uid = 1001L, pid = 4242L, ppid = 1L,
                 comm = "bigcpu", cpu_pct = 200, rss_bytes = 1e9,
                 elapsed_s = 1200)
  list(user = user, uid = uid, pid = pid, ppid = ppid, comm = comm,
       cpu_pct = cpu_pct, rss_bytes = rss_bytes, elapsed_s = elapsed_s)

ua_users <- function(users = list(list(user = "bob", uid = 1001,
                                       processes = 3, cpu_pct = 250,
                                       rss_bytes = 3e9, sessions = 2)))
  list(active_users = length(users), session_count = 2L, users = users)

mk_fetch <- function(procs, users = ua_users(), fail = FALSE) {
  force(procs); force(users); force(fail)
  function(asset, path) {
    if (fail) return(list(error_code = "backend_unreachable"))
    if (grepl("user-activity", path)) return(users)
    if (grepl("processes", path)) return(list(processes = procs))
    list()
  }
}

wdb <- function() { con <- cops_workload_db(); cops_workload_init_db(con); con }
ndb <- function() { con <- cops_notify_db(); cops_notify_init_db(con); con }

# --- config defaults + validation -----------------------------------------
d <- cops_workload_policies()
expect(isTRUE(d$ok), paste("default config invalid:",
                           paste(d$errors, collapse = ";")))
expect_equal(d$cfg$poll_interval_s, 120L, "default poll interval")

bad <- mk_cfg()
bad$poll_interval_s <- "soon"
v <- cops_workload_policies_validate(bad)
expect(!v$ok && any(grepl("poll_interval_s", v$errors)),
       "bad poll interval type must be rejected")
bad2 <- mk_cfg(); bad2$poll_interval_s <- 10
v <- cops_workload_policies_validate(bad2)
expect(!v$ok, "poll interval below 30 must be rejected")
bad3 <- mk_cfg(); bad3$policies[[1]]$threshold <- -5
v <- cops_workload_policies_validate(bad3)
expect(!v$ok && any(grepl("nonnegative", v$errors)),
       "negative threshold must be rejected")
bad4 <- mk_cfg(); bad4$ai_signatures[[1]]$confidence <- "mega"
v <- cops_workload_policies_validate(bad4)
expect(!v$ok, "invalid AI confidence must be rejected")

# --- merged-snapshot node normalize: os/hardware {value,status,unit} ---------
rec <- list(
  os = list(
    load_1 = list(value = 0.67, status = "ok"),
    ncpu = list(value = 12, status = "ok"),
    memory_pct = list(value = 0, status = "ok"),
    memory_total_mb = list(value = 128029, status = "ok"),
    memory_available_mb = list(value = 64000, status = "ok")),
  hardware = list(cpu_cores = 12, memory_mb = 128029),
  gpu = NULL)
sn <- cops_workload_snapshot_normalize(rec)
expect_equal(sn$load1, 0.67, "load_1 must unwrap the {value} telemetry object")
expect_equal(sn$ncpu, 12L, "ncpu must unwrap the {value} telemetry object")
expect_equal(sn$memory_used_pct, (1 - 64000 / 128029) * 100,
             "broken memory_pct=0 must derive from total/available counters")
sn2 <- cops_workload_snapshot_normalize(list(
  os = list(memory_pct = list(value = 41.5),
            memory_total_mb = list(value = 128029)),
  hardware = list(cpu_cores = 32)))
expect_equal(sn2$memory_used_pct, 41.5,
             "a real memory_pct must pass through unchanged")
expect_equal(sn2$ncpu, 32L, "hardware cpu_cores is the ncpu fallback")
expect(is.null(cops_workload_snapshot_normalize(NULL)),
       "missing node record must return NULL")

# profile normalization: "login" -> "cluster-login"
norm <- mk_cfg(scope = list(protected_profiles = list("login"),
                            protected_nodes = list(),
                            excluded_nodes = list()))
expect("cluster-login" %in% norm$scope$protected_profiles,
       "profile alias login must normalize to cluster-login")

# --- scope resolution ------------------------------------------------------
sc <- cops_workload_scope(mk_cfg(), fleet)
expect_equal(sort(sc$hostname), c("login01", "login02"),
             "scope must include the two login-profile assets")
sc2 <- cops_workload_scope(mk_cfg(scope = list(
  protected_profiles = list("cluster-login"),
  protected_nodes = list("comp001"), excluded_nodes = list("login02"))),
  fleet)
expect_equal(sort(sc2$hostname), c("comp001", "login01"),
             "protected_nodes additive, excluded_nodes subtractive")

# Duplicate fleet rows resolving to one host must collapse — a tied pair
# writes split samples under one node key and MAX() joins return both.
dup_fleet <- rbind(fleet,
  data.frame(asset_id = "a-login1-dup", os_hostname = "login01",
             profile = "cluster-login", stringsAsFactors = FALSE),
  data.frame(asset_id = "a-idonly", os_hostname = "",
             profile = "cluster-login", stringsAsFactors = FALSE))
scd <- cops_workload_scope(mk_cfg(), dup_fleet)
expect_equal(scd$hostname, c("login01", "login02", "a-idonly"),
             "scope keeps one row per resolved host; asset_id is the last fallback")
expect_equal(scd$asset_id[scd$hostname == "login01"], "a-login1",
             "first fleet row wins on a resolved-hostname tie")

# Tied latest samples (same node+collected_at, pre-dedupe data) collapse
# to one row per node — newest sample_id wins, output node-sorted.
tie <- data.frame(
  sample_id = c(11L, 9L, 10L, 5L),
  node = c("hpc6", "hpc8", "hpc6", "hpc5"),
  collected_at = c("2025-01-06T12:00:00Z", "2025-01-06T12:00:00Z",
                   "2025-01-06T12:00:00Z", "2025-01-06T12:00:00Z"),
  stringsAsFactors = FALSE)
dd <- cops_workload_latest_dedupe(tie)
expect_equal(dd$node, c("hpc5", "hpc6", "hpc8"),
             "dedupe must emit one node-sorted row per host")
expect_equal(dd$sample_id[dd$node == "hpc6"], 11L,
             "newest sample_id wins a collected_at tie")
expect_equal(nrow(cops_workload_latest_dedupe(tie[1:2, ])), 2L,
             "distinct nodes pass through untouched")

# --- scoped latest ----------------------------------------------------------
# Chips/KPIs must reflect the CURRENT scope, not sample history: ghost
# nodes that left the fleet/scope are dropped, and protected nodes with
# no sample surface as ok=0/no_sample rather than disappearing.
expect_equal(cops_workload_scope_hosts(mk_cfg(), fleet),
             c("login01", "login02"),
             "scope hosts resolve through the fleet")
expect_equal(cops_workload_scope_hosts(mk_cfg(), fleet[0, ]),
             character(0),
             "resolved-but-empty fleet means empty scope, not pass-through")
expect_null <- function(x, msg) if (!is.null(x)) stop(msg, call. = FALSE)
expect_null(cops_workload_scope_hosts(mk_cfg()),
            "no fleet resolver must degrade to NULL pass-through")
con_l <- cops_workload_db(); cops_workload_init_db(con_l)
DBI::dbExecute(con_l, paste0(
  "INSERT INTO workload_samples (node, collected_at, ok, error_code) ",
  "VALUES ('ghost00', ?, 1, '')"), params = list(fmt(t0)))
sl <- cops_workload_scoped_latest(con = con_l, cfg = mk_cfg(),
                                  fleet = fleet)
expect(!"ghost00" %in% sl$node,
       "out-of-scope sample history must not surface as a monitored node")
expect(identical(sort(sl$node), c("login01", "login02")),
       "scope hosts must remain, synthesized when never sampled")
ns_row <- sl[sl$error_code == "no_sample", , drop = FALSE]
expect(nrow(ns_row) >= 1L && all(ns_row$ok == 0L) &&
         all(is.na(ns_row$sample_id)) && "collected_at" %in% names(sl),
       "no_sample rows must be ok=0 with the canonical samples shape")
DBI::dbDisconnect(con_l)

# --- classification --------------------------------------------------------
cls_cfg <- mk_cfg()
procs <- mk_procs(
  proc(user = "root", uid = 0L, pid = 10L, comm = "systemd", cpu_pct = 400),
  proc(user = "bob", uid = 1001L, pid = 11L, comm = "sshd", cpu_pct = 300),
  proc(user = "bob", uid = 1001L, pid = 12L, ppid = 90L, comm = "slurmtask",
     cpu_pct = 400),
  proc(user = "slurm", uid = 400L, pid = 90L, ppid = 1L, comm = "slurmstepd",
     cpu_pct = 1),
  proc(user = "bob", uid = 1001L, pid = 13L, comm = "ollama", cpu_pct = 400),
  proc(user = "bob", uid = 1001L, pid = 14L, comm = "python3", cpu_pct = 400),
  proc(user = "bob", uid = 1001L, pid = 15L, comm = "hpcapp", cpu_pct = 500),
  proc(user = "bob", uid = 1001L, pid = 17L, comm = "node", cpu_pct = 400),
  proc(user = "bob", uid = 1001L, pid = 18L, comm = "claude", cpu_pct = 50),
  proc(user = "bob", uid = 1001L, pid = 16L, comm = "idlething", cpu_pct = 1,
     rss_bytes = 1e6))
cls <- cops_workload_classify(procs, cls_cfg)
bycomm <- setNames(cls$classification, procs$comm)
expect_equal(unname(bycomm["systemd"]), "system", "root uid exempt")
expect_equal(unname(bycomm["sshd"]), "interactive", "sshd allowlisted")
expect_equal(unname(bycomm["slurmtask"]), "slurm_step",
             "slurmstepd child must classify as slurm_step")
expect_equal(unname(bycomm["ollama"]), "ai_candidate", "ollama AI signature")
expect_equal(unname(bycomm["python3"]), "compute",
             "generic python3 runtime is NOT AI evidence")
expect_equal(unname(bycomm["node"]), "compute",
             "generic node runtime is NOT AI evidence")
expect_equal(unname(bycomm["claude"]), "ai_candidate",
             "claude AI-agent signature")
expect_equal(unname(bycomm["hpcapp"]), "compute", "ordinary compute")
expect_equal(unname(bycomm["idlething"]), "unknown", "idle process")
conf <- setNames(cls$confidence, procs$comm)
expect_equal(unname(conf["ollama"]), "high", "ollama high confidence")
expect_equal(unname(conf["claude"]), "medium", "claude medium confidence")

# workload labels — signature names reach findings/notices, not just
# the bare enum.  compute splits by measured trait; non-violation
# classes get honest plain names.
wk <- setNames(cls$workload, procs$comm)
expect_equal(unname(wk["ollama"]), "Ollama inference server",
             "signature label must be the workload class")
expect_equal(unname(wk["claude"]), "Claude Code agent",
             "agent signature label")
expect_equal(unname(wk["python3"]), "CPU-bound process",
             "high-cpu generic runtime")
expect_equal(unname(wk["idlething"]), "Unclassified process",
             "idle procs are honestly unclassified")
expect_equal(unname(wk["slurmtask"]), "Slurm job step",
             "slurm-step class label")
expect_equal(unname(wk["systemd"]), "System process", "system label")
expect_equal(unname(wk["sshd"]), "Interactive session", "interactive label")
mem_heavy <- cops_workload_classify(mk_procs(
  proc(user = "bob", uid = 1001L, pid = 20L, comm = "bigmem",
       cpu_pct = 5, rss_bytes = 5e9)), cls_cfg)
expect_equal(mem_heavy$workload[1], "Memory-heavy process",
             "rss-only trigger labels as memory-heavy")

# slurm_step requires parent-chain evidence in the sample
procs_no_parent <- mk_procs(
  proc(user = "bob", uid = 1001L, pid = 12L, ppid = 9999L,
       comm = "slurmtask", cpu_pct = 400))
cls2 <- cops_workload_classify(procs_no_parent, cls_cfg)
expect_equal(cls2$classification[1], "compute",
             "slurm claim without parent evidence must not be slurm_step")

# --- cpu pending -> firing across samples ----------------------------------
cpu_cfg <- mk_cfg(policies = list(list(
  id = "t_cpu", type = "cpu", enabled = TRUE, severity = "HIGH",
  threshold = 100, min_duration_s = 0, trigger_persistence_s = 300,
  recovery_persistence_s = 60, cooldown_s = 3600, dry_run = FALSE,
  recipient_group = "administrators")))
f_procs <- mk_procs(proc(pid = 4242L, comm = "hpcapp", cpu_pct = 200))
for (i in 0:2) {
  res <- cops_workload_sweep(cfg = cpu_cfg, now = t0 + i * 150,
    fetch_fn = mk_fetch(f_procs), fleet = fleet1)
  expect(isTRUE(res$ok), "sweep must succeed")
}
con <- wdb()
f <- DBI::dbGetQuery(con,
  "SELECT * FROM workload_findings WHERE node = 'login01' AND pid = 4242")
expect_equal(nrow(f), 1L, "one finding expected on login01")
expect_equal(f$state[1], "firing", "finding must be firing after 3 samples")
expect(f$occurrences[1] >= 3, "occurrences should count samples")

nc <- ndb()
evs <- DBI::dbGetQuery(nc,
  "SELECT event_type, status, COUNT(*) n FROM events GROUP BY event_type, status")
open_ev <- evs[evs$event_type == "LOGIN_NODE_RESOURCE_POLICY", ]
expect_equal(nrow(open_ev), 1L, "exactly one open workload event")
expect_equal(open_ev$status[1], "OPEN", "workload event must be OPEN")
out <- DBI::dbGetQuery(nc, "SELECT COUNT(*) n FROM outbox")
expect_equal(out$n[1], 1L, "exactly one outbox row for the firing event")

# repeated samples add occurrences, no new outbox rows
cops_workload_sweep(cfg = cpu_cfg, now = t0 + 450,
                    fetch_fn = mk_fetch(f_procs), fleet = fleet1)
f <- DBI::dbGetQuery(con,
  "SELECT * FROM workload_findings WHERE node = 'login01' AND pid = 4242")
expect(f$occurrences[1] >= 4, "occurrences should keep counting")
out <- DBI::dbGetQuery(nc, "SELECT COUNT(*) n FROM outbox")
expect_equal(out$n[1], 1L, "repeat samples must not enqueue again")

# process disappears -> recovering -> resolved, one recovery event
cops_workload_sweep(cfg = cpu_cfg, now = t0 + 600,
                    fetch_fn = mk_fetch(mk_procs(proc(pid = 1L, comm = "sshd", cpu_pct = 0))),
                    fleet = fleet1)
f <- DBI::dbGetQuery(con,
  "SELECT * FROM workload_findings WHERE node = 'login01' AND pid = 4242")
expect_equal(f$state[1], "recovering", "gone process must move to recovering")
cops_workload_sweep(cfg = cpu_cfg, now = t0 + 661,
                    fetch_fn = mk_fetch(mk_procs(proc(pid = 1L, comm = "sshd", cpu_pct = 0))),
                    fleet = fleet1)
f <- DBI::dbGetQuery(con,
  "SELECT * FROM workload_findings WHERE node = 'login01' AND pid = 4242")
expect_equal(f$state[1], "resolved",
             "recovering past persistence must resolve")
rec <- DBI::dbGetQuery(nc,
  "SELECT COUNT(*) n FROM events WHERE status = 'RECOVERED'")
expect_equal(rec$n[1], 1L, "exactly one recovery event")
# Recovery summary names the human subject, not the finding id.
recrow <- DBI::dbGetQuery(nc,
  "SELECT summary FROM events WHERE status = 'RECOVERED' LIMIT 1")
expect(grepl("bob", recrow$summary[1]) && grepl("hpcapp", recrow$summary[1]),
       sprintf("recovery summary must name user+comm, got: %s",
               recrow$summary[1]))
# evidence_collected_at is the sample's collected_at, not notify time.
fev <- DBI::dbGetQuery(nc, paste0(
  "SELECT metadata FROM events WHERE event_type = 'LOGIN_NODE_RESOURCE_POLICY' ",
  "ORDER BY rowid LIMIT 1"))
md <- jsonlite::fromJSON(fev$metadata[1], simplifyVector = FALSE)
expect_equal(md$evidence_collected_at, fmt(t0 + 300),
             "evidence_collected_at must equal the firing sample's collected_at")

# --- memory policy ----------------------------------------------------------
mem_cfg <- mk_cfg(policies = list(list(
  id = "t_mem", type = "memory", enabled = TRUE, severity = "HIGH",
  threshold = 16, min_duration_s = 0, trigger_persistence_s = 0,
  recovery_persistence_s = 60, cooldown_s = 3600, dry_run = FALSE,
  recipient_group = "administrators")))
mem_procs <- mk_procs(proc(pid = 5555L, comm = "memhog",
                           rss_bytes = 20 * 2^30))
cops_workload_sweep(cfg = mem_cfg, now = t0 + 800,
                    fetch_fn = mk_fetch(mem_procs), fleet = fleet1)
con2 <- wdb()
f <- DBI::dbGetQuery(con2,
  "SELECT * FROM workload_findings WHERE policy_id = 't_mem' AND node='login01'")
expect(nrow(f) >= 1, "heavy RSS must produce a memory finding")

# --- user_cpu aggregate ------------------------------------------------------
ucfg <- mk_cfg(policies = list(list(
  id = "t_ucpu", type = "user_cpu", enabled = TRUE, severity = "WARNING",
  threshold = 400, min_duration_s = 0, trigger_persistence_s = 0,
  recovery_persistence_s = 60, cooldown_s = 3600, dry_run = FALSE,
  recipient_group = "administrators")))
ucops <- ua_users(list(list(user = "carol", uid = 1002, processes = 9,
                            cpu_pct = 450, rss_bytes = 1e9, sessions = 1)))
cops_workload_sweep(cfg = ucfg, now = t0 + 900,
                    fetch_fn = mk_fetch(mk_procs(proc(pid = 7L)), ucops),
                    fleet = fleet1)
f <- DBI::dbGetQuery(con2,
  "SELECT * FROM workload_findings WHERE policy_id = 't_ucpu' AND node='login01'")
expect(nrow(f) >= 1, "aggregate user CPU must produce a finding")

# --- AI confidence + dry_run -------------------------------------------------
# A "low" signature under min_confidence=medium must not fire; a generic
# runtime comm absent from signatures must never be a candidate at all.
ai_cfg <- mk_cfg(
  ai_signatures = c(COPS_WORKLOAD_POLICY_DEFAULTS$ai_signatures,
    list(list(comm = "weakllm", confidence = "low",
              label = "weak signature"))),
  policies = list(list(
    id = "t_ai", type = "ai_workload", enabled = TRUE, severity = "WARNING",
    threshold = 0, min_duration_s = 0, trigger_persistence_s = 0,
    recovery_persistence_s = 60, cooldown_s = 3600, dry_run = TRUE,
    recipient_group = "administrators", min_confidence = "medium")))
ai_procs <- mk_procs(
  proc(pid = 7001L, comm = "weakllm", cpu_pct = 300),
  proc(pid = 7003L, comm = "python3", cpu_pct = 300),
  proc(pid = 7002L, comm = "ollama", cpu_pct = 300))
cops_workload_sweep(cfg = ai_cfg, now = t0 + 1000,
                    fetch_fn = mk_fetch(ai_procs), fleet = fleet1)
f <- DBI::dbGetQuery(con2, paste0(
  "SELECT * FROM workload_findings WHERE policy_id = 't_ai' ",
  "AND node='login01' AND comm IN ('weakllm','python3')"))
expect_equal(nrow(f), 0L,
             "low-confidence signature + non-signature runtime must not fire")
f <- DBI::dbGetQuery(con2, paste0(
  "SELECT * FROM workload_findings WHERE policy_id = 't_ai' ",
  "AND node='login01' AND comm = 'ollama'"))
expect(nrow(f) >= 1, "ollama must produce an AI finding")
nc2 <- ndb()
ai_ev <- DBI::dbGetQuery(nc2, paste0(
  "SELECT status FROM events WHERE event_type = 'UNAUTHORIZED_WORKLOAD_SUSPECTED'"))
expect(nrow(ai_ev) >= 1 && all(ai_ev$status == "SUPPRESSED"),
       "dry_run AI event must be stored SUPPRESSED")
# no outbox rows for the dry_run event
ob <- DBI::dbGetQuery(nc2, paste0(
  "SELECT COUNT(*) n FROM outbox o JOIN events e ON o.event_id = e.event_id ",
  "WHERE e.event_type = 'UNAUTHORIZED_WORKLOAD_SUSPECTED'"))
expect_equal(ob$n[1], 0L, "dry_run must not enqueue mail")

# --- stale sample freshness gate ---------------------------------------------
stale_cfg <- mk_cfg(policies = list(list(
  id = "t_stale", type = "cpu", enabled = TRUE, severity = "HIGH",
  threshold = 100, min_duration_s = 0, trigger_persistence_s = 0,
  recovery_persistence_s = 0, cooldown_s = 3600, dry_run = FALSE,
  recipient_group = "administrators")))
stale_procs <- mk_procs(proc(pid = 8001L, comm = "hpcapp", cpu_pct = 300))
cops_workload_sweep(cfg = stale_cfg, now = t0 + 1100,
                    fetch_fn = mk_fetch(stale_procs), fleet = fleet1)
f <- DBI::dbGetQuery(con2,
  "SELECT * FROM workload_findings WHERE policy_id = 't_stale' AND node='login01'")
fstate <- f$state[1]
ev <- cops_workload_evaluate(stale_cfg, now = t0 + 1100 + 400,
                             con_w = con2, fleet = fleet1)
expect(ev$skipped_stale >= 1, "stale node must be skipped")
f <- DBI::dbGetQuery(con2,
  "SELECT * FROM workload_findings WHERE policy_id = 't_stale' AND node='login01'")
expect_equal(f$state[1], fstate, "stale data must not change finding state")

# --- unreachable agent: ok=0 sample, no finding churn -------------------------
cops_workload_sweep(cfg = stale_cfg, now = t0 + 1600,
                    fetch_fn = mk_fetch(stale_procs, fail = TRUE),
                    fleet = fleet1)
s <- DBI::dbGetQuery(con2, paste0(
  "SELECT ok, error_code FROM workload_samples WHERE node = 'login01' ",
  "ORDER BY collected_at DESC LIMIT 1"))
expect_equal(as.integer(s$ok[1]), 0L, "unreachable agent records ok=0")
expect(nzchar(s$error_code[1]), "unreachable sample must carry an error_code")

# --- ack / suppress ----------------------------------------------------------
ack_cfg <- mk_cfg(policies = list(list(
  id = "t_ack", type = "cpu", enabled = TRUE, severity = "HIGH",
  threshold = 100, min_duration_s = 0, trigger_persistence_s = 0,
  recovery_persistence_s = 0, cooldown_s = 3600, dry_run = FALSE,
  recipient_group = "administrators")))
ack_procs <- mk_procs(proc(pid = 9001L, comm = "hpcapp", cpu_pct = 300))
cops_workload_sweep(cfg = ack_cfg, now = t0 + 1700,
                    fetch_fn = mk_fetch(ack_procs), fleet = fleet1)
f <- DBI::dbGetQuery(con2,
  "SELECT * FROM workload_findings WHERE policy_id = 't_ack' AND node='login01'")
expect_equal(f$state[1], "firing", "ack fixture must fire immediately")
ok <- cops_workload_finding_ack(f$finding_id[1], "tester", "noted", con2)
expect(ok, "ack must succeed on a firing finding")
n_out <- DBI::dbGetQuery(nc2, "SELECT COUNT(*) n FROM outbox")$n[1]
cops_workload_sweep(cfg = ack_cfg, now = t0 + 1850,
                    fetch_fn = mk_fetch(ack_procs), fleet = fleet1)
f <- DBI::dbGetQuery(con2,
  "SELECT * FROM workload_findings WHERE policy_id = 't_ack' AND node='login01'")
expect_equal(f$state[1], "acknowledged",
             "acknowledged finding must stay acknowledged")
expect_equal(DBI::dbGetQuery(nc2, "SELECT COUNT(*) n FROM outbox")$n[1],
             n_out, "acknowledged finding must not re-notify")

ok <- cops_workload_finding_suppress(f$finding_id[1], "tester",
                                     Sys.time() + 3600, con2)
expect(ok, "suppress must succeed")
f <- DBI::dbGetQuery(con2,
  "SELECT * FROM workload_findings WHERE policy_id = 't_ack' AND node='login01'")
expect_equal(f$state[1], "suppressed", "suppress state must persist")
cops_workload_sweep(cfg = ack_cfg, now = t0 + 2000,
                    fetch_fn = mk_fetch(ack_procs), fleet = fleet1)
f <- DBI::dbGetQuery(con2,
  "SELECT * FROM workload_findings WHERE policy_id = 't_ack' AND node='login01'")
expect_equal(f$state[1], "suppressed",
             "suppressed finding must not re-open inside the window")
expect_equal(DBI::dbGetQuery(nc2, "SELECT COUNT(*) n FROM outbox")$n[1],
             n_out, "suppressed finding must not re-notify")

# --- flood control -----------------------------------------------------------
flood_cfg <- mk_cfg(
  notifications = list(max_events_per_cycle = 1L),
  policies = lapply(1:3, function(i) list(
    id = sprintf("t_flood_%d", i), type = "cpu", enabled = TRUE,
    severity = "HIGH", threshold = 100, min_duration_s = 0,
    trigger_persistence_s = 0, recovery_persistence_s = 0,
    cooldown_s = 3600, dry_run = FALSE,
    recipient_group = "administrators")))
flood_procs <- mk_procs(proc(pid = 30000L, comm = "hpcapp", cpu_pct = 300))
cops_workload_sweep(cfg = flood_cfg, now = t0 + 2100,
                    fetch_fn = mk_fetch(flood_procs), fleet = fleet1)
sum_ev <- DBI::dbGetQuery(nc2, paste0(
  "SELECT COUNT(*) n FROM events WHERE event_type = 'WORKLOAD_POLICY_SUMMARY'"))
expect_equal(sum_ev$n[1], 1L,
             "flood control must emit exactly one summary event")

# --- acknowledged finding disappearing must emit recovery ------------------
ack2_cfg <- mk_cfg(policies = list(list(
  id = "t_ack_gone", type = "cpu", enabled = TRUE, severity = "HIGH",
  threshold = 100, min_duration_s = 0, trigger_persistence_s = 0,
  recovery_persistence_s = 0, cooldown_s = 3600, dry_run = FALSE,
  recipient_group = "administrators")))
ack2_procs <- mk_procs(proc(pid = 9101L, comm = "hpcapp", cpu_pct = 300))
cops_workload_sweep(cfg = ack2_cfg, now = t0 + 2150,
                    fetch_fn = mk_fetch(ack2_procs), fleet = fleet1)
f <- DBI::dbGetQuery(con2,
  "SELECT * FROM workload_findings WHERE policy_id = 't_ack_gone'")
expect_equal(f$state[1], "firing", "ack-gone fixture must fire")
cops_workload_finding_ack(f$finding_id[1], "tester", "watched", con2)
cops_workload_sweep(cfg = ack2_cfg, now = t0 + 2300,
                    fetch_fn = mk_fetch(mk_procs(
                      proc(pid = 1L, comm = "sshd", cpu_pct = 0))),
                    fleet = fleet1)
f <- DBI::dbGetQuery(con2,
  "SELECT * FROM workload_findings WHERE policy_id = 't_ack_gone'")
expect_equal(f$state[1], "resolved",
             "acknowledged finding must resolve when the subject is gone")
rev <- DBI::dbGetQuery(nc2,
  "SELECT status FROM events WHERE event_id = ?",
  params = list(f$event_id[1]))
expect_equal(rev$status[1], "RECOVERED",
             "acknowledged finding that fired must emit a recovery")


# --- masked vs revealed readers ----------------------------------------------
pg <- cops_workload_users_page(con2, node = "login01", reveal_users = FALSE)
expect(nrow(pg$rows) >= 1, "users page must return rows")
expect(all(grepl("^uid:", pg$rows$user)),
       "masked reader must see uid:<n> handles")
pg2 <- cops_workload_users_page(con2, node = "login01", reveal_users = TRUE)
expect(any(pg2$rows$user %in% c("bob", "carol")),
       "revealed reader must see usernames")

# --- prune -------------------------------------------------------------------
con3 <- wdb()
DBI::dbExecute(con3, paste0(
  "INSERT INTO workload_samples (node, collected_at, ok) ",
  "VALUES ('login01', '2000-01-01T00:00:00Z', 1)"))
old_id <- DBI::dbGetQuery(con3, "SELECT last_insert_rowid() id")$id[1]
DBI::dbExecute(con3, paste0(
  "INSERT INTO workload_processes (sample_id, node, collected_at) ",
  "VALUES (?, 'login01', '2000-01-01T00:00:00Z')"), params = list(old_id))
cops_workload_prune(mk_cfg(), con3)
gone <- DBI::dbGetQuery(con3, paste0(
  "SELECT COUNT(*) n FROM workload_samples WHERE sample_id = ?"),
  params = list(old_id))$n[1]
expect_equal(gone, 0L, "prune must drop samples older than samples_days")
gone2 <- DBI::dbGetQuery(con3, paste0(
  "SELECT COUNT(*) n FROM workload_processes WHERE sample_id = ?"),
  params = list(old_id))$n[1]
expect_equal(gone2, 0L, "prune must drop the sample's process rows")

# --- real-transport unwrap regression ----------------------------------------
# cops_workload_fetch's non-fixture path consumed cops_curl_get_json's raw
# {ok,output} wrapper as the payload — a refused curl read as ok=1 and real
# samples never populated users/processes.  Stub the transport seam and pin
# the contract: payload is the unwrapped data body; ok=FALSE fails the node.
ua_body <- list(active_users = list("bob", "carol"), session_count = 3L,
                sessions = list(list(), list(), list()),
                users = list(list(user = "bob", uid = 1001, processes = 2,
                                  cpu_pct = 10, rss_bytes = 1e8)))
cops_agent_url <- function(asset, path, port = NULL)
  sprintf("https://fixture.invalid:3835%s", path)
cops_agent_url_candidates <- function(asset, path, port = NULL)
  sprintf("https://fixture.invalid:3835%s", path)
cops_agent_tls <- function(asset = NULL) list(ca = NULL, cert = NULL, key = NULL)
cops_agent_token <- function(asset = NULL) ""

cops_curl_get_json <- function(url, ...)
  list(ok = TRUE, output = if (grepl("user-activity", url)) ua_body
                           else list(processes = mk_procs(
                             proc(pid = 5L, comm = "hpcapp", cpu_pct = 300))))
fr <- cops_workload_fetch(list(asset_id = "a-login1", hostname = "login01"))
expect(isTRUE(fr$ok), "wrapped {ok,output} transport must fetch ok")
expect_equal(fr$user_activity$session_count, 3L,
             "payload must be the unwrapped data body")
expect_equal(fr$processes$processes$comm[[1]], "hpcapp",
             "processes payload must unwrap to the data body")

# Multi-address agents: the listener may not bind the first advertised
# route — the fetch must walk candidates until one answers (hpc5/hpc7
# serve :3835 on their .223 address, not the first .207 route).
cops_agent_url_candidates <- function(asset, path, port = NULL)
  c(sprintf("https://refused.invalid:3835%s", path),
    sprintf("https://alive.invalid:3835%s", path))
cops_curl_get_json <- function(url, ...) {
  if (grepl("refused", url))
    return(list(ok = FALSE, output = "curl: (7) Connection refused"))
  list(ok = TRUE, output = if (grepl("user-activity", url)) ua_body
                           else list(processes = mk_procs()))
}
fr_fb <- cops_workload_fetch(list(asset_id = "a-login1", hostname = "login01"))
expect(isTRUE(fr_fb$ok),
       "a refused first candidate must fall through to the next route")
expect_equal(fr_fb$user_activity$session_count, 3L,
             "fallback route must deliver the full payload")

cops_agent_url_candidates <- function(asset, path, port = NULL)
  sprintf("https://refused.invalid:3835%s", path)
cops_curl_get_json <- function(url, ...)
  list(ok = FALSE, output = "curl: (7) Connection refused")
fr2 <- cops_workload_fetch(list(asset_id = "a-login1", hostname = "login01"))
expect(!isTRUE(fr2$ok) && identical(fr2$error_code, "backend_unreachable"),
       "refused curl must fail the node, never report ok=1")

# recorded sample must count list-shaped active_users/sessions, not NA them
cops_curl_get_json <- function(url, ...)
  list(ok = TRUE, output = if (grepl("user-activity", url)) ua_body
                           else list(processes = mk_procs()))
con4 <- wdb()
sid <- cops_workload_record_sample("login01", TRUE, fr$user_activity,
                                   mk_procs(), con = con4)
row <- DBI::dbGetQuery(con4,
  "SELECT user_count, session_count FROM workload_samples WHERE sample_id = ?",
  params = list(sid))
expect_equal(row$user_count, 2L,
             "list-shaped active_users must record as its length")
expect_equal(row$session_count, 3L,
             "numeric session_count must pass through")
nu <- DBI::dbGetQuery(con4,
  "SELECT COUNT(*) n FROM workload_users WHERE sample_id = ?",
  params = list(sid))$n[1]
expect_equal(nu, 1L, "per-user rows must land from the unwrapped users list")

rm(cops_agent_url, cops_agent_url_candidates, cops_agent_tls,
   cops_agent_token, cops_curl_get_json)

# --- Trend hour-bucket -> UI epoch contract ----------------------------------
# workload_ui.R turns each trend row's `hour` (substr(collected_at,1,13)
# -> "YYYY-MM-DDTHH") into a POSIXct epoch before charting; the literal-Z
# format once used parsed every bucket to NA and the charts rendered
# "No samples" despite live data.  Lock the exact parse idiom the UI uses.
sid <- cops_workload_record_sample("trend-node", TRUE,
  user_activity = list(session_count = 2L, active_users = 1L),
  processes = NULL,
  snapshot_node = list(load1 = 1.5, ncpu = 8L, memory_used_pct = 42.0),
  collected_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
tr <- cops_workload_trend("trend-node", 24L)
expect(is.data.frame(tr) && nrow(tr) >= 1L,
       "trend returns hourly buckets for a sampled node")
epoch <- suppressWarnings(as.numeric(as.POSIXct(
  paste0(tr$hour, ":00:00"), format = "%Y-%m-%dT%H:%M:%S", tz = "UTC")))
expect(all(is.finite(epoch)),
       "every trend hour bucket parses to a finite epoch — never NA")
expect(is.finite(as.numeric(tr$load1[1L])) &&
       is.finite(as.numeric(tr$memory_used_pct[1L])),
       "trend aggregates carry finite load/memory values")

# --- Top violators rollup ---------------------------------------------------
# Overview ranks users by finding frequency and summed wall time
# (resolved_at|last_seen - first_seen).  Seed an isolated node so earlier
# sweep findings can't pollute the rollup.
con5 <- wdb()
mk_finding <- function(id, user, uid, first, last, resolved = NA,
                       sev = "HIGH", occ = 1L) {
  DBI::dbExecute(con5, paste0(
    "INSERT INTO workload_findings (finding_id, policy_id, policy_type, ",
    "node, user, uid, pid, comm, state, severity, first_seen, last_seen, ",
    "resolved_at, occurrences, evidence_json, fingerprint, event_id) ",
    "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)"),
    params = list(id, "t_viol", "cpu", "v-node", user, uid, 1L, "x",
                  if (is.na(resolved)) "firing" else "resolved",
                  sev, first, last, resolved, occ, "{}", id, NA))
}
mk_finding("vf1", "alice", 101L, "2026-01-01T00:00:00Z",
           "2026-01-01T02:00:00Z")              # 2h wall, firing
mk_finding("vf2", "alice", 101L, "2026-01-02T00:00:00Z",
           "2026-01-02T00:30:00Z", "2026-01-02T01:00:00Z")  # 1h resolved
mk_finding("vf3", "bob", 102L, "2026-01-01T00:00:00Z",
           "2026-01-01T10:00:00Z")              # 10h wall, 1 finding
mk_finding("vf4", NA, 103L, "2026-01-01T00:00:00Z",
           "2026-01-01T00:05:00Z")              # uid-only subject

v <- cops_workload_top_violators("v-node", reveal_users = TRUE, con = con5)
expect_equal(nrow(v), 3L, "rollup groups findings per subject")
va <- v[v$subject == "alice", ]
expect_equal(va$findings, 2L, "alice has two findings")
expect_equal(as.numeric(va$wall_s), 3 * 3600,
             "alice wall = 2h firing + 1h resolved")
vb <- v[v$subject == "bob", ]
expect_equal(as.numeric(vb$wall_s), 10 * 3600, "bob wall = 10h")
expect_equal(vb$worst_severity, "HIGH", "worst severity surfaces")
expect(v[v$uid == 103L, "subject"] == "uid:103",
       "uid-only findings group under a uid: subject")
vm <- cops_workload_top_violators("v-node", reveal_users = FALSE, con = con5)
expect(all(grepl("^uid:", vm$subject)),
       "masked rollup never leaks usernames")
expect_equal(vm$subject[vm$uid == 101L], "uid:101",
             "masked subject is uid:N like the findings table")
vf_ord <- v[order(-v$findings, -v$wall_s), ]
vw_ord <- v[order(-v$wall_s, -v$findings), ]
expect_equal(vf_ord$subject[1], "alice", "frequency ranks alice first")
expect_equal(vw_ord$subject[1], "bob", "wall time ranks bob first")

# Unfiltered scope — params=NULL on a ?-less query once silently zeroed
# the rollup (empty params list errors in RSQLite).
v_all <- cops_workload_top_violators(NULL, reveal_users = TRUE, con = con5)
expect(is.data.frame(v_all) && nrow(v_all) >= 3L,
       "unscoped rollup returns rows — no ? placeholders means params=NULL")
expect("alice" %in% v_all$subject && "bob" %in% v_all$subject,
       "unscoped rollup includes the seeded violators")

cat("workload policy tests: OK\n")
