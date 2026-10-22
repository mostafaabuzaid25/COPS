#!/usr/bin/env Rscript

# Active Inventory row-editor tests — canonical profile/rack controls,
# rack-name validation, save-preview diff, optimistic-concurrency
# conflict contract inside cops_inventory_mutate(), row-level audit and
# the bounded-tail history reader.
#
# Fixture paths only — temp CSV + temp registry + temp audit log; never
# production state.

repo <- getwd()
tmp <- tempfile("cops-inv-edit-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_AUDIT_LOG = file.path(tmp, "audit.log"),
           COPS_BASE = repo)

csv <- file.path(tmp, "racks.csv")
writeLines(c(
  "hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
  "off001,KH01,10,1,cpu,10.0.0.10,root,open",
  "off002,KH01,12,2,storage,,,",
  "live001,KH02,20,1,cpu,10.0.0.20,root,open"), csv)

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

COPS_RACKS_PATH <- csv

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_true <- function(x, message) expect(isTRUE(x), message)
expect_false <- function(x, message) expect(!isTRUE(x), message)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected))
    stop(message, ": got ", deparse(actual), ", expected ",
         deparse(expected), call. = FALSE)
}

# =============================================================================
# 1. Canonical profile choices — registry keys + registry labels, no auto,
#    no aliases, no noncanonical tokens.
# =============================================================================
choices <- cops_inventory_profile_choices()
expect_true(is.character(choices) && length(choices) == length(COPS_PROFILE_KEYS),
            "profile choices cover exactly the canonical keys")
expect_equal(unname(choices), COPS_PROFILE_KEYS,
             "profile choice VALUES are the canonical keys in registry order")
labels <- cops_profile_label_map()
expect_equal(names(choices), unname(labels[COPS_PROFILE_KEYS]),
             "profile choice labels come from cops_profile_label_map()")
expect_false("auto" %in% choices, "'auto' policy is never a stored profile choice")
for (alias in c("compute", "login", "headnode", "switch", "rack-pdu",
                "vm_guest", "infrastructure"))
  expect_false(alias %in% choices,
               paste("alias", alias, "never appears as a profile choice"))
expect_true(all(c("gpu", "cpu", "storage", "network", "pdu") %in% choices),
            "operator-facing profiles all selectable")

# =============================================================================
# 2. Rack names + choices — existing racks plus the explicit sentinel.
# =============================================================================
frame <- cops_inventory_csv_read(csv)
expect_equal(cops_inventory_rack_names(frame), c("KH01", "KH02"),
             "rack names are sorted unique non-empty cells")
rch <- cops_inventory_rack_choices(cops_inventory_rack_names(frame))
expect_equal(unname(rch), c("KH01", "KH02", "__new__"),
             "rack choices = racks + __new__ sentinel last")
expect_true(!is.na(names(rch)[3]) && nzchar(names(rch)[3]),
            "sentinel carries a display label")
expect_equal(cops_inventory_rack_names(NULL), character(0),
             "missing frame -> no rack names")

# =============================================================================
# 3. New-rack validation — normalization + every rejection path.
# =============================================================================
expect_equal(cops_inventory_rack_name_check(" kh 02 ")$name, "KH02",
             "new-rack names normalize: trim + strip spaces + uppercase")
expect_true(cops_inventory_rack_name_check("KH99")$ok, "fresh rack ok")
expect_false(cops_inventory_rack_name_check("")$ok, "blank rejected")
expect_false(cops_inventory_rack_name_check("   ")$ok, "whitespace rejected")
expect_false(cops_inventory_rack_name_check("A,B")$ok, "comma rejected")
expect_false(cops_inventory_rack_name_check('A"B')$ok, "quote rejected")
expect_false(cops_inventory_rack_name_check("A\nB")$ok,
             "control character rejected")
expect_false(cops_inventory_rack_name_check("#R1")$ok,
             "leading # rejected (comment line on reread)")
expect_false(cops_inventory_rack_name_check(
  paste(rep("X", 65), collapse = ""))$ok, "overlong rejected")
expect_false(cops_inventory_rack_name_check("__new__")$ok,
             "sentinel literal rejected")
expect_false(cops_inventory_rack_name_check(
  "kh01", existing = c("KH01", "KH02"))$ok,
  "case-insensitive duplicate rejected")
expect_true(cops_inventory_rack_name_check(
  "kh03", existing = c("KH01", "KH02"))$ok, "distinct rack ok")
# Resolver: select value wins; sentinel requires a valid new name.
expect_equal(cops_inventory_rack_resolve("KH01", "", c("KH01"))$rack, "KH01",
             "existing rack resolves verbatim")
expect_equal(cops_inventory_rack_resolve(
  "__new__", "kh05", c("KH01"))$rack, "KH05",
  "sentinel resolves through validation")
expect_false(cops_inventory_rack_resolve("__new__", "", c("KH01"))$ok,
             "sentinel without a name rejected")
expect_false(cops_inventory_rack_resolve("", "", c("KH01"))$ok,
             "empty select rejected")

# =============================================================================
# 4. Edit diff — only changed fields, "field: old -> new".
# =============================================================================
old_row <- list(hostname = "off001", rack = "KH01", ru = "10",
                height = "1", profile = "cpu", bmc_ip = "10.0.0.10",
                bmc_user = "root", bmc_check = "open")
new_row <- list(hostname = "off001", rack = "KH02", ru = "10",
                height = "1", profile = "gpu", bmc_ip = "10.0.0.10",
                bmc_user = "admin", bmc_check = "open")
diffs <- cops_inventory_edit_diff(old_row, new_row)
expect_equal(length(diffs), 3L, "diff reports exactly the changed fields")
expect_equal(vapply(diffs, `[[`, "", "field"),
             c("rack", "profile", "bmc_user"),
             "diff field order follows the file-column order")
det <- cops_inventory_diff_details(diffs)
expect_equal(names(det), c("rack", "profile", "bmc_user"),
             "details names are the field names")
expect_true(grepl("KH01", det$rack) && grepl("KH02", det$rack),
            "details values carry old and new")
expect_equal(cops_inventory_edit_diff(old_row, old_row), list(),
             "identical rows produce an empty diff")
expect_equal(cops_inventory_diff_reason(diffs),
             "rack: KH01->KH02; profile: cpu->gpu; bmc_user: root->admin",
             "compact audit reason format")
expect_equal(cops_inventory_diff_reason(list()), "",
             "empty diff -> empty reason")
add_det <- cops_inventory_add_details(new_row)
expect_true(all(c("hostname", "rack", "ru", "profile") %in% names(add_det)),
            "add details summarize the new row's set fields")

# =============================================================================
# 5. Snapshot / conflict contract (pure level).
# =============================================================================
live_keys <- "10.0.0.20"
snap <- cops_inventory_edit_snapshot(old_row, live_bound = FALSE,
                                     revision = "rev1",
                                     live_keys = live_keys)
expect_equal(snap$hostname, "off001", "snapshot keeps the lookup hostname")
expect_false(snap$live_bound, "snapshot records offline status")
expect_equal(snap$revision, "rev1", "snapshot carries the revision token")
expect_equal(snap$fields$rack, "KH01", "snapshot fields are the open values")

chk <- cops_inventory_snapshot_check(frame, snap, live_keys)
expect_true(chk$ok, "matching snapshot passes")
expect_equal(chk$row$hostname, "off001", "check returns the canonical row")

stale_row <- old_row; stale_row$ru <- "99"
stale <- cops_inventory_edit_snapshot(stale_row, live_bound = FALSE,
                                      live_keys = live_keys)
chk <- cops_inventory_snapshot_check(frame, stale, live_keys)
expect_false(chk$ok, "stale field snapshot refused")
expect_true(startsWith(chk$error, "CONFLICT: row changed since opened"),
            paste("changed-row conflict prefix, got:", chk$error))

gone <- cops_inventory_edit_snapshot(
  list(hostname = "ghost", bmc_ip = ""), FALSE, live_keys = live_keys)
chk <- cops_inventory_snapshot_check(frame, gone, live_keys)
expect_false(chk$ok, "removed row refused")
expect_true(startsWith(chk$error, "CONFLICT:"), "conflict prefix on removal")

# Offline-at-open row whose BMC key is now claimed by a live agent.
became <- cops_inventory_edit_snapshot(
  list(hostname = "live001", bmc_ip = "10.0.0.20"), FALSE,
  live_keys = character(0))
chk <- cops_inventory_snapshot_check(frame, became, live_keys)
expect_false(chk$ok, "row that gained a live claim is a conflict")
expect_true(grepl("became live-bound", chk$error, fixed = TRUE),
            paste("live-bound takeover message, got:", chk$error))

# Live-at-open row that lost its live claim.
was <- cops_inventory_edit_snapshot(
  list(hostname = "live001", bmc_ip = "10.0.0.20"), TRUE,
  live_keys = live_keys)
chk <- cops_inventory_snapshot_check(frame, was, live_keys = character(0))
expect_false(chk$ok, "row that lost its live claim is a conflict")

# Live-bound snapshot: only operator fields participate — live-owned
# hostname/profile changes under the modal are NOT conflicts.
live_snap <- cops_inventory_edit_snapshot(
  list(hostname = "live001", rack = "KH02", ru = "20", height = "1",
       profile = "cpu", bmc_ip = "10.0.0.20",
       bmc_user = "root", bmc_check = "open"),
  TRUE, live_keys = live_keys)
moved <- frame
moved$hostname[moved$hostname == "live001"] <- "live001-renamed"
chk <- cops_inventory_snapshot_check(moved, live_snap, live_keys)
expect_true(chk$ok, "live hostname move re-found by BMC key, not a conflict")
expect_equal(chk$row$hostname, "live001-renamed",
             "canonical current hostname returned")

# =============================================================================
# 6. Conflict detection INSIDE the mutate lock — the real write path.
# =============================================================================
con <- cops_registry_db(); cops_registry_init(con)
# The live-bound row binds a real live asset — registered BEFORE the
# seed so the funnel's BMC bind claims it (no infra twin).
cops_registry_upsert_asset(list(
  asset_id = "as-live001", agent_id = "agent-live001",
  os_hostname = "live001", canonical_hostname = "live001",
  agent_bmc_ip = "10.0.0.20", profile = "cpu", status = "healthy",
  last_seen = cops_registry_now()), con)
# v15: the funnel reads the registry frame, not the file — load the
# fixture rows into assets+placements first (create_infra seeds
# agent-less rows exactly like an import).
seed <- cops_inventory_mutate(csv, function(f) cops_inventory_csv_read(csv),
                              actor = "test", op = "test_seed",
                              create_infra = TRUE)
stopifnot(isTRUE(seed$ok))
live_keys_now <- cops_inventory_live_keys()
expect_true("10.0.0.20" %in% live_keys_now, "fixture live key registered")

# Stale snapshot -> mutate error propagates out as ok=FALSE + CONFLICT.
stale_snap_row <- old_row; stale_snap_row$ru <- "1"
stale_snap <- cops_inventory_edit_snapshot(
  stale_snap_row, FALSE, live_keys = live_keys_now)
res <- cops_inventory_mutate(csv, function(inventory) {
  chk <- cops_inventory_snapshot_check(inventory, stale_snap,
                                       live_keys_now)
  if (!isTRUE(chk$ok)) stop(chk$error)
  inventory
}, actor = "test", op = "inventory_row_save")
expect_false(res$ok, "stale snapshot write refused")
expect_true(startsWith(res$error, "CONFLICT: row changed since opened"),
            paste("conflict surfaced through mutate, got:", res$error))
rows <- cops_inventory_csv_read(csv)
expect_equal(rows$ru[rows$hostname == "off001"], "10",
             "conflict leaves the canonical state untouched")

# Add-path duplicate — case-insensitive, inside the lock.
res <- cops_inventory_mutate(csv, function(inventory) {
  if (cops_inventory_hostname_taken(inventory, "OFF001"))
    stop("CONFLICT: hostname already exists")
  rbind(inventory, data.frame(hostname = "OFF001", rack = "KH01",
        ru = "30", height = "1", profile = "cpu", bmc_ip = "",
        bmc_user = "", bmc_check = "", stringsAsFactors = FALSE))
}, actor = "test", op = "inventory_row_save")
expect_false(res$ok, "duplicate hostname refused")
expect_equal(res$error, "CONFLICT: hostname already exists",
             "duplicate-hostname conflict message")
expect_equal(sum(tolower(rows$hostname) == "off001"), 1L,
             "no duplicate row written")

# Live-bound edit — operator placement written, canonical identity
# preserved inside the lock even if the staged row carried stale copies.
live_row <- as.list(frame[frame$hostname == "live001", , drop = FALSE][1L, ])
live_snap <- cops_inventory_edit_snapshot(live_row, TRUE,
                                          live_keys = live_keys_now)
new_row <- list(hostname = "live001", rack = "KH09", ru = "33",
                height = "2", profile = "gpu",   # staged junk — must not stick
                bmc_ip = "10.0.0.20", bmc_user = "admin",
                bmc_check = "closed")
res <- cops_inventory_mutate(csv, function(inventory) {
  chk <- cops_inventory_snapshot_check(inventory, live_snap,
                                       live_keys_now)
  if (!isTRUE(chk$ok)) stop(chk$error)
  if (isTRUE(live_snap$live_bound)) {
    new_row$hostname <- cops_or_dash(chk$row$hostname, "live001")
    new_row$profile  <- cops_or_dash(chk$row$profile, "generic")
    new_row$bmc_ip   <- cops_or_dash(chk$row$bmc_ip, "")
  }
  inventory <- inventory[-chk$index, , drop = FALSE]
  rbind(inventory, as.data.frame(new_row[COPS_INVENTORY_FILE_COLUMNS],
                                 stringsAsFactors = FALSE))
}, actor = "test", op = "inventory_row_save")
expect_true(res$ok, "live-bound operator-field save succeeds")
# v15: placement truth is the registry; the export carries only the
# 5-column contract.  Operator credential fields live on the asset.
rows <- cops_inventory_csv_read(csv)
r <- rows[rows$hostname == "live001", ]
expect_equal(nrow(r), 1L, "live row still singular")
expect_equal(r$rack, "KH09", "operator placement written")
expect_equal(r$ru, "33", "operator RU written")
a_live <- cops_registry_get_asset("as-live001", con)
expect_equal(cops_or_dash(a_live$bmc_user, ""), "admin",
             "operator credential field written to the asset")
expect_equal(cops_or_dash(a_live$bmc_check, ""), "closed",
             "operator bmc_check written to the asset")
expect_equal(cops_or_dash(a_live$profile, ""), "cpu",
             "live profile re-asserted — staged form value discarded")

# =============================================================================
# 7. cops_audit_recent — bounded tail, prefix + target filters, missing log.
# =============================================================================
audit_file <- file.path(tmp, "audit.log")
unlink(audit_file)
expect_equal(nrow(cops_audit_recent("inventory_", "off001",
                                    path = audit_file)), 0L,
             "missing log -> empty history frame")
entries <- c(
  '{"timestamp":"2026-01-01T00:00:01+0000","actor":"alice","action":"login","target":"ui","reason":"","result":"ok"}',
  '{"timestamp":"2026-01-01T00:00:02+0000","actor":"bob","action":"inventory_row_save","target":"off001","reason":"added","result":"ok"}',
  '{"timestamp":"2026-01-01T00:00:03+0000","actor":"carol","action":"inventory_row_save","target":"off002","reason":"added","result":"ok"}',
  '{"timestamp":"2026-01-01T00:00:04+0000","actor":"bob","action":"inventory_row_save","target":"off001","reason":"rack: KH01->KH02","result":"ok"}',
  '{"timestamp":"2026-01-01T00:00:05+0000","actor":"bob","action":"inventory_row_delete","target":"off001","reason":"removed","result":"ok"}',
  'not-json-garbage-line')
writeLines(entries, audit_file)
h <- cops_audit_recent(action_prefix = "inventory_", target = "off001",
                       n = 10, path = audit_file)
expect_equal(nrow(h), 3L, "history filters prefix + exact target")
expect_equal(h$action[1], "inventory_row_delete",
             "history is newest-first")
expect_equal(h$reason[3], "added", "oldest kept entry last")
expect_equal(h$actor[1], "bob", "actor surfaced")
h2 <- cops_audit_recent(action_prefix = "inventory_", target = "off001",
                        n = 2, path = audit_file)
expect_equal(nrow(h2), 2L, "n bound respected")
expect_equal(cops_audit_recent(action_prefix = "inventory_",
                               target = "off002", n = 10,
                               path = audit_file)$reason[1], "added",
             "other targets isolated")
expect_equal(nrow(cops_audit_recent(action_prefix = "inventory_",
                                    target = "nomatch", n = 10,
                                    path = audit_file)), 0L,
             "no-match target -> empty")
# Bounded tail: a 200-byte window sees only the trailing entries — the
# discarded partial first line must never corrupt parsing.
hb <- cops_audit_recent(action_prefix = "", target = "", n = 50,
                        path = audit_file, tail_bytes = 200)
expect_true(nrow(hb) >= 1L && nrow(hb) < 6L,
            "bounded tail reads only the trailing window")
expect_true(all(hb$action != ""), "partial first line never parsed")

# History UI renders a table for hits and a muted empty-state otherwise.
html <- tryCatch(
  as.character(cops_inventory_history_ui("off001", path = audit_file)),
  error = function(e) NULL)
expect_true(!is.null(html) && grepl("inventory_row_delete", html,
                                    fixed = TRUE),
            "history UI renders audit rows")
html_none <- tryCatch(
  as.character(cops_inventory_history_ui("ghost", path = audit_file)),
  error = function(e) NULL)
expect_true(!is.null(html_none) && grepl("no history", html_none,
                                         fixed = TRUE),
            "history UI degrades to muted 'no history'")

# =============================================================================
# 8. Row-level audit writes — the History reader sees its own write.
# =============================================================================
cops_audit_log("inventory_row_save", target = "hist001",
               reason = "added", result = "ok", actor = "tester",
               email = FALSE)
h3 <- cops_audit_recent("inventory_", "hist001", n = 10,
                        path = audit_file)
expect_equal(nrow(h3), 1L, "row-level audit entry readable")
expect_equal(h3$reason, "added", "add reason recorded")
expect_equal(h3$actor, "tester", "actor recorded")

# =============================================================================
# 9. Stale inventory lock — a crashed writer must never wedge all saves.
# =============================================================================
# Production incident: a Sep-12 leftover racks.csv.update.lock dir made
# every cops_inventory_mutate time out with "inventory busy" for weeks —
# retire/edit all dead.  The lock now records the holder pid; a dead
# holder (or a >stale_s no-pid dir) is broken, not waited out.
lock_path <- file.path(dirname(csv), paste0(basename(csv), ".update.lock"))
dir.create(lock_path, showWarnings = FALSE)
writeLines("99999999", file.path(lock_path, "pid"))  # dead pid
l2 <- cops_inventory_lock(csv, timeout_s = 1)
expect_true(!is.null(l2), "dead-holder lock dir is broken, not timed out")
cops_inventory_unlock(l2)

dir.create(lock_path, showWarnings = FALSE)
# No pid file + fresh mtime: still waits out the timeout (never break a
# possibly-live legacy holder early), but an aged no-pid dir is stale.
expect(is.null(cops_inventory_lock(csv, timeout_s = 0.2, stale_s = 3600)),
       "fresh no-pid lock still contends, not broken")
Sys.setFileTime(lock_path, Sys.time() - 7200)
l3 <- cops_inventory_lock(csv, timeout_s = 1, stale_s = 3600)
expect_true(!is.null(l3), "aged no-pid lock dir is broken as stale")
cops_inventory_unlock(l3)

# --- commission match on the canonical file frame (no ssh_host column) -----
# Regression: a missing ssh_host column made the mask logical(0), so
# `frame[!mask, ]` dropped EVERY row and a single commission wiped racks.csv.
canon <- data.frame(hostname = c("a1", "a2", "a3"), rack = c("KH01", "KH01", ""),
                    ru = c("1", "2", ""), height = c("1", "1", ""),
                    profile = "cpu", bmc_ip = "", bmc_user = "", bmc_check = "",
                    stringsAsFactors = FALSE)
m <- cops_inventory_match(canon, "a2")
expect_equal(length(m), 3L, "match mask has one entry per row without ssh_host")
expect_equal(which(m), 2L, "match hits the hostname row only")
expect_equal(nrow(canon[!m, , drop = FALSE]), 2L, "non-matching rows are kept")
canon$hostname[3] <- NA
expect_equal(sum(cops_inventory_match(canon, "a1")), 1L, "NA hostnames never match")
expect_equal(length(cops_inventory_match(canon, "")), 3L, "blank node -> all-FALSE mask")

cat("inventory edit tests: OK\n")
