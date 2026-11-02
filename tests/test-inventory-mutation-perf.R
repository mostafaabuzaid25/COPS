#!/usr/bin/env Rscript

# Inventory mutation latency benchmark — the reported rack-edit latency
# was a release-blocking defect: every single-row save rebuilt the
# whole DB frame, rebound every row, rebuilt the full projection and
# re-validated a staged file.  This test seeds synthetic estates at
# 500 / 2,000 / 10,000 assets and proves the targeted fast path
# (cops_inventory_mutate_asset) meets the save-latency budget while the
# frame-path baseline is reported for comparison.
#
# Budget (mission §7): median <= 300 ms and p95 <= 1 s at 2,000 assets.
# Fixture paths only — tempfile CSV + tempfile registry.

repo <- getwd()
tmp <- tempfile("cops-inv-perf-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
writeLines("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
           csv)

source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "auth.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "rack_config.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "inventory_validator.R"))
source(file.path(repo, "R", "inventory_csv.R"))
source(file.path(repo, "R", "inventory_live_sync.R"))
source(file.path(repo, "R", "inventory_edit.R"))
source(file.path(repo, "R", "asset_lifecycle.R"))

COPS_RACKS_PATH <- csv

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

con <- cops_registry_db(); cops_registry_init(con)
ts <- cops_registry_now()

seed <- function(n) {
  # Wipe prior fixture state (asset ids are per-size deterministic).
  for (t in c("rack_placements", "inventory_rows", "csv_sync_events",
              "asset_history", "assets"))
    tryCatch(DBI::dbExecute(con, sprintf("DELETE FROM %s", t)),
             error = function(e) NULL)
  tryCatch(DBI::dbExecute(con, "DELETE FROM racks"),
           error = function(e) NULL)
  DBI::dbWithTransaction(con, {
    DBI::dbExecute(con, paste0(
      "INSERT INTO assets (asset_id, canonical_hostname, inventory_name, ",
      "os_hostname, agent_bmc_ip, bmc_ip, bmc_ip_assigned, bmc_user, ",
      "bmc_check, profile, cluster, asset_kind, lifecycle_state, ",
      "agent_id, status, created_at, updated_at) ",
      "SELECT printf('asset-%06d', x), printf('node%05d', x), ",
      "printf('node%05d', x), printf('node%05d', x), ",
      "printf('10.0.%d.%d', (x/256)%256, x%256), ",
      "printf('10.0.%d.%d', (x/256)%256, x%256), ",
      "printf('10.0.%d.%d', (x/256)%256, x%256), ",
      "'root', 'open', CASE x%5 WHEN 0 THEN 'gpu' ELSE 'cpu' END, ",
      "'c1', 'server', 'commissioned', printf('agent-%06d', x), ",
      "'healthy', ?, ? ",
      "FROM (WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 ",
      "FROM c WHERE x < ?) SELECT x FROM c)"),
      list(ts, ts, n))
    DBI::dbExecute(con, paste0(
      "INSERT INTO rack_placements (asset_id, rack, ru, height, ",
      "placed_at, updated_at) ",
      "SELECT printf('asset-%06d', x), printf('KH%02d', (x%20)+1), ",
      "((x/20)%42)+1, 1, ?, ? ",
      "FROM (WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 ",
      "FROM c WHERE x < ?) SELECT x FROM c)"),
      list(ts, ts, n))
    DBI::dbExecute(con, paste0(
      "INSERT INTO racks (rack, height, created_at, updated_at) ",
      "SELECT printf('KH%02d', x), 42, ?, ? ",
      "FROM (WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 ",
      "FROM c WHERE x < 21) SELECT x FROM c)"),
      list(ts, ts))
  })
  cops_inventory_rows_refresh(con = con, force = TRUE)
  invisible(n)
}

times <- function(label, fn, reps) {
  v <- numeric(reps)
  for (i in seq_len(reps)) {
    t <- system.time(fn(i))[["elapsed"]]
    v[i] <- t * 1000
  }
  v <- sort(v)
  list(median = v[ceiling(reps / 2)],
       p95 = v[ceiling(reps * 0.95)],
       max = v[reps])
}

# Each rep moves node00001 to a fresh RU inside a dedicated rack — a
# real placement delta so the outbox + export path runs every rep.
ru_for <- function(i) as.character(30 + i)

for (n in c(500L, 2000L, 10000L)) {
  cat(sprintf("\n== %d assets ==\n", n))
  t_seed <- system.time(seed(n))[["elapsed"]]
  cat(sprintf("  seeded in %.1fs\n", t_seed))
  reps <- if (n >= 10000L) 9L else 15L
  # The frame baseline is quadratic — every row rebinds against every
  # asset — so a single rep is the honest comparison point (at 10k the
  # baseline is impractical to measure; the fast path IS the fix).
  # The frame baseline costs ~80 s per rep and is a comparison point, not
  # the gate — opt in with COPS_PERF_BASELINE=1; the fast-path budget
  # assertions below always run.
  slow_reps <- if (n >= 10000L || !nzchar(Sys.getenv("COPS_PERF_BASELINE")))
    0L else 1L

  # --- baseline: whole-frame funnel path ---------------------------------
  slow <- list(median = NA_real_, p95 = NA_real_, max = NA_real_)
  if (slow_reps > 0L) {
    setTimeLimit(elapsed = 300, transient = TRUE)
    slow <- tryCatch(
      times("frame path", function(i) {
        res <- cops_inventory_mutate(csv, function(inv) {
        idx <- which(inv$hostname == "node00001")
        inv <- inv[-idx, , drop = FALSE]
        rbind(inv, data.frame(
          hostname = "node00001", rack = "KHMOV",
          ru = ru_for(i), height = "1", profile = "cpu",
          bmc_ip = "10.0.0.1", bmc_user = "root", bmc_check = "open",
          stringsAsFactors = FALSE))
        }, actor = "bench", op = "inventory_row_save")
        # A failed baseline op would silently time a no-op — assert it.
        expect(isTRUE(res$ok), paste("frame write ok:", res$error))
      }, slow_reps),
      error = function(e)
        list(median = NA_real_, p95 = NA_real_, max = NA_real_))
    setTimeLimit(elapsed = Inf, transient = TRUE)
    cat(sprintf("  frame path : median %7.1f ms  p95 %7.1f ms  max %7.1f ms\n",
                slow$median, slow$p95, slow$max))
  } else {
    cat("  frame path : skipped (set COPS_PERF_BASELINE=1 to measure; ",
        "impractical at 10k)\n", sep = "")
  }

  # --- fast path: targeted single-asset write -----------------------------
  fast <- times("fast path", function(i) {
    res <- cops_inventory_mutate_asset(csv,
      hostname = "node00001",
      row = list(hostname = "node00001", rack = "KHMOV",
                 ru = ru_for(30 + i), height = "1",
                 profile = "cpu", bmc_ip = "10.0.0.1",
                 bmc_user = "root", bmc_check = "open"),
      actor = "bench", op = "inventory_row_save")
    expect(isTRUE(res$ok), paste("fast write ok:", res$error))
  }, reps)
  cat(sprintf("  fast path  : median %7.1f ms  p95 %7.1f ms  max %7.1f ms\n",
              fast$median, fast$p95, fast$max))
  if (!is.na(slow$median))
    cat(sprintf("  speedup    : %.1fx median\n",
                slow$median / max(fast$median, 0.001)))

  if (n == 2000L) {
    expect(fast$median <= 300,
           sprintf("2k median save latency %0.1f ms exceeds 300 ms budget",
                   fast$median))
    expect(fast$p95 <= 1000,
           sprintf("2k p95 save latency %0.1f ms exceeds 1 s budget",
                   fast$p95))
  }
  # Correctness spot-check at every scale: the last write is durable in
  # all three stores.
  pl <- cops_registry_query(con,
    "SELECT rack, ru FROM rack_placements WHERE asset_id = 'asset-000001'")
  expect(nrow(pl) == 1L, "placement row present at every scale")
  pj <- cops_registry_query(con,
    "SELECT rack, ru FROM inventory_rows WHERE asset_id = 'asset-000001'")
  expect(nrow(pj) == 1L && identical(pj$rack, pl$rack) &&
         identical(as.character(pj$ru), as.character(pl$ru)),
         "projection agrees with placement truth")
  pend <- cops_registry_query(con,
    "SELECT COUNT(*) n FROM csv_sync_events
      WHERE status IN ('pending','failed')")$n
  expect(pend == 0L, "outbox fully settled at every scale")
  # The third store is the file itself — a settled outbox does not prove
  # the export landed.  Read racks.csv and check the row's truth.
  rc <- read.csv(csv, stringsAsFactors = FALSE)
  row1 <- rc[rc$hostname == "node00001", , drop = FALSE]
  expect(nrow(row1) == 1L && identical(row1$KH, pl$rack) &&
         identical(as.character(row1$RU), as.character(pl$ru)),
         "exported racks.csv agrees with placement truth")
}

cat("\ninventory mutation benchmark: OK\n")
