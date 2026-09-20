#!/usr/bin/env Rscript
# tests/test-pagination.R — cursor pagination contract + query plans.
# Fixture data only — never touches production racks.csv/registry.

repo <- normalizePath(file.path(dirname(commandArgs(TRUE)[1]) %||% "tests",
                                ".."), mustWork = FALSE)
if (!file.exists(file.path(repo, "R", "pagination.R")))
  repo <- getwd()

tmp <- tempfile("cops-page-"); dir.create(tmp)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_CACHE_DIR = tmp)

source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "identity", "identity_registry.R"))
source(file.path(repo, "R", "pagination.R"))
source(file.path(repo, "R", "read_models.R"))

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}

con <- cops_registry_db(); cops_registry_init(con)

# --- fixture: 137 assets, some with NULL bmc_ip/duplicate hostnames ----
for (i in seq_len(137L)) {
  cops_registry_upsert_asset(list(
    asset_id = sprintf("asset-%04d", i),
    agent_id = sprintf("agent-%04d", i),
    canonical_hostname = sprintf("node%03d", i %% 60L),  # dup names exist
    os_hostname = sprintf("node%03d", i %% 60L),
    inventory_state = if (i %% 5L == 0L) "unracked" else "racked",
    identity_state = if (i %% 37L == 0L) "conflict" else "clear",
    profile = c("cpu", "gpu", "storage")[i %% 3L + 1L],
    last_seen = format(Sys.time() - i, "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC"),
    status = "healthy"), con)
}

page_of <- function(cursor = NULL, limit = NULL, where = "", params = list()) {
  cops_paginate(con, "asset_id, canonical_hostname, _k1",
    from = "(SELECT asset_id, canonical_hostname, inventory_state,
             COALESCE(canonical_hostname, os_hostname, asset_id) AS _k1
            FROM assets)", where = where, params = params,
    sort_exprs = c("_k1", "asset_id"), dirs = c("asc", "asc"),
    cursor_fields = c("_k1", "asset_id"),
    cursor = cursor, limit = limit, null_sentinels = c(FALSE, FALSE))
}

# --- first/middle/final page — full sweep must cover 137 rows once -----
seen <- character(0); cursor <- NULL; pages <- 0L
repeat {
  p <- page_of(cursor = cursor, limit = 50L)
  seen <- c(seen, p$rows$asset_id)
  pages <- pages + 1L
  if (!p$has_more) break
  cursor <- p$next_cursor
  expect(pages < 20L, "pagination must terminate")
}
expect_equal(length(seen), 137L, "sweep covers every row")
expect_equal(length(unique(seen)), 137L, "no duplicates across pages")
expect(pages == 3L, "137 rows at limit 50 -> 3 pages")

# --- ordering: hostname then asset_id strictly non-decreasing ----------
all_rows <- DBI::dbGetQuery(con,
  "SELECT asset_id, COALESCE(canonical_hostname, os_hostname, asset_id) k
     FROM assets ORDER BY k, asset_id")
expect_equal(seen, all_rows$asset_id, "keyset order matches ORDER BY")

# --- limit clamp: >250 -> 250, garbage -> 50 -----------------------------
expect_equal(cops_page_limit(5000), 250L, "max limit enforced")
expect_equal(cops_page_limit("junk"), 50L, "bad limit -> default")
expect_equal(cops_page_limit(-3), 50L, "negative -> default")

# --- invalid + tampered cursors fail closed -----------------------------
bad <- tryCatch(page_of(cursor = "not-a-cursor"),
                error = function(e) e)
expect(inherits(bad, "cops_invalid_cursor"), "malformed cursor rejected")
good <- page_of(limit = 10L)
tampered <- sub(".$", ifelse(substr(good$next_cursor,
                                  nchar(good$next_cursor),
                                  nchar(good$next_cursor)) == "a",
                            "b", "a"), good$next_cursor)
bad2 <- tryCatch(page_of(cursor = tampered),
                 error = function(e) e)
expect(inherits(bad2, "cops_invalid_cursor"),
       "tampered cursor signature rejected")

# --- filtered pagination + concurrent insert ---------------------------
w <- cops_assets_where(list(inventory_state = "unracked"))
p1 <- cops_paginate(con, "asset_id",
  from = "(SELECT asset_id, inventory_state,
            COALESCE(canonical_hostname, os_hostname, asset_id) AS _k1
           FROM assets)",
  where = w$clause, params = w$params,
  sort_exprs = c("_k1", "asset_id"), dirs = c("asc", "asc"),
  cursor_fields = c("_k1", "asset_id"), limit = 10L,
  null_sentinels = c(FALSE, FALSE))
unracked_n <- DBI::dbGetQuery(con,
  "SELECT COUNT(*) n FROM assets WHERE inventory_state='unracked'")$n[1]
expect_equal(nrow(p1$rows), min(10L, unracked_n), "filtered first page")

# Insert a row that sorts before the cursor mid-sweep: keyset cursors are
# stable — the new row simply doesn't appear in this in-flight sweep.
cops_registry_upsert_asset(list(
  asset_id = "asset-0000-new", canonical_hostname = "aaa-new",
  inventory_state = "racked", status = "healthy"), con)
p_next <- page_of(cursor = p1$next_cursor, limit = 50L,
                  where = w$clause, params = w$params)
expect(!("asset-0000-new" %in% p_next$rows$asset_id),
       "mid-sweep insert cannot duplicate or displace rows")

# --- empty page ----------------------------------------------------------
w2 <- cops_assets_where(list(inventory_state = "nonexistent-state"))
p_empty <- cops_paginate(con, "asset_id",
  from = "(SELECT asset_id, inventory_state,
            COALESCE(canonical_hostname,'') _k1 FROM assets)",
  where = w2$clause, params = w2$params,
  sort_exprs = c("_k1", "asset_id"), dirs = c("asc", "asc"),
  cursor_fields = c("_k1", "asset_id"), limit = 50L)
expect_equal(nrow(p_empty$rows), 0L, "empty page")
expect(!p_empty$has_more, "empty page has_more=false")
expect(is.na(p_empty$next_cursor), "empty page no cursor")

# --- query plans (Part 73): filtered page uses the state index -----------
plan <- DBI::dbGetQuery(con, paste0(
  "EXPLAIN QUERY PLAN SELECT asset_id FROM assets ",
  "WHERE inventory_state = 'unracked' ORDER BY canonical_hostname"))
plan_txt <- paste(plan$detail, collapse = " | ")
expect(grepl("idx_assets_inventory_state", plan_txt),
       paste("unracked filter must use index, got:", plan_txt))

plan2 <- DBI::dbGetQuery(con,
  "EXPLAIN QUERY PLAN SELECT * FROM identity_history
    WHERE asset_id = 'x' ORDER BY changed_at DESC LIMIT 50")
expect(grepl("idx_identity_history_asset", paste(plan2$detail,
             collapse = " ")),
       "identity history per-asset uses index")

plan3 <- DBI::dbGetQuery(con,
  "EXPLAIN QUERY PLAN SELECT * FROM profile_jobs
    WHERE state = 'PROFILE_APPLYING' ORDER BY created_at DESC LIMIT 50")
expect(grepl("idx_profile_jobs_state", paste(plan3$detail,
             collapse = " ")),
       "profile_jobs state+time uses composite index")

# --- last_seen sort with NULLs last --------------------------------------
cops_registry_upsert_asset(list(
  asset_id = "asset-zzz-nullseen", canonical_hostname = "zzznull",
  last_seen = NA_character_, status = "healthy"), con)
p <- cops_paginate(con, "asset_id, _k1",
  from = "(SELECT asset_id, last_seen AS _k1 FROM assets)",
  sort_exprs = c("_k1", "asset_id"), dirs = c("desc", "desc"),
  cursor_fields = c("_k1", "asset_id"), limit = 200L,
  null_sentinels = c(TRUE, FALSE))
# Two NULL rows exist (asset-0000-new + asset-zzz-nullseen) — they must
# occupy the tail under NULLS LAST, ordered by the asset_id DESC tiebreak.
expect_equal(tail(p$rows$asset_id, 2),
             c("asset-zzz-nullseen", "asset-0000-new"),
             "NULL last_seen sorts last under DESC")
expect(all(is.na(tail(p$rows$`_k1`, 2))), "tail rows are the NULL group")

# NULLs must also sort last under ASC (framework emits NULLS LAST).
p_asc <- cops_paginate(con, "asset_id, _k1",
  from = "(SELECT asset_id, last_seen AS _k1 FROM assets)",
  sort_exprs = c("_k1", "asset_id"), dirs = c("asc", "asc"),
  cursor_fields = c("_k1", "asset_id"), limit = 200L,
  null_sentinels = c(TRUE, FALSE))
expect_equal(tail(p_asc$rows$asset_id, 2),
             c("asset-0000-new", "asset-zzz-nullseen"),
             "NULL last_seen sorts last under ASC")

# ... and a keyset continuation INSIDE the NULL tail must paginate: two
# NULL rows, page size 1 — page 2 resumes on the tiebreaker under IS NULL.
cops_registry_upsert_asset(list(
  asset_id = "asset-zzz-nullseen2", canonical_hostname = "zzznull2",
  last_seen = NA_character_, status = "healthy"), con)
tiny1 <- cops_paginate(con, "asset_id, _k1",
  from = "(SELECT asset_id, last_seen AS _k1 FROM assets
           WHERE asset_id LIKE 'asset-zzz-null%')",
  sort_exprs = c("_k1", "asset_id"), dirs = c("asc", "asc"),
  cursor_fields = c("_k1", "asset_id"), limit = 1L,
  null_sentinels = c(TRUE, FALSE))
expect(tiny1$has_more, "NULL-tail page 1 has_more")
tiny2 <- cops_paginate(con, "asset_id, _k1",
  from = "(SELECT asset_id, last_seen AS _k1 FROM assets
           WHERE asset_id LIKE 'asset-zzz-null%')",
  sort_exprs = c("_k1", "asset_id"), dirs = c("asc", "asc"),
  cursor_fields = c("_k1", "asset_id"), limit = 1L,
  cursor = tiny1$next_cursor, null_sentinels = c(TRUE, FALSE))
expect_equal(tiny2$rows$asset_id[1], "asset-zzz-nullseen2",
             "keyset continuation inside NULL tail")
expect(!tiny2$has_more, "NULL-tail page 2 terminates")

cops_registry_close(con)
cat("pagination tests: OK\n")
