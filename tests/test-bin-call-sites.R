#!/usr/bin/env Rscript
# tests/test-bin-call-sites.R — BUG-006/007 regression: every cops_*()
# call inside a bin/ script must resolve to a real definition — either an
# R function in R/** or a shell function in bin/*.
#
# History: commit cd7602ad retired cops_collect_sel_export and
# cops_inventory_import_file as "zero callers repo-wide", but the audit
# grepped only R sources — bin/cops-collect `sel-export` (the dispatch
# target of /api/v1/nodes/<n>/sel/export) and bin/cops-inventory-import
# both still called them.  R-text greps never see bin/ call sites, so
# this test pins the boundary in both directions.

expect <- function(ok, msg) if (!isTRUE(ok)) stop(msg, call. = FALSE)

bin_files <- list.files("bin", full.names = TRUE, no.. = TRUE)
bin_files <- bin_files[file.info(bin_files)$isdir == FALSE]

# --- collect every cops_* call site in bin/ -----------------------------------
called <- character(0)
for (f in bin_files) {
  txt <- tryCatch(readLines(f, warn = FALSE), error = function(e) NULL)
  if (is.null(txt)) next
  hits <- regmatches(txt, gregexpr("cops_[a-z0-9_]+\\s*\\(", txt))
  called <- c(called, unlist(hits))
}
called <- unique(sub("\\s*\\($", "", called))
expect(length(called) > 50L,
       "expected >50 cops_* call sites in bin/ — extraction may be broken")

# --- collect every cops_* definition (R + shell) -------------------------------
r_files <- list.files("R", pattern = "\\.R$", recursive = TRUE,
                      full.names = TRUE)
defined <- character(0)
for (f in c(r_files, bin_files)) {
  txt <- tryCatch(readLines(f, warn = FALSE), error = function(e) NULL)
  if (is.null(txt)) next
  r_hits <- regmatches(txt, gregexpr(
    "cops_[a-z0-9_]+\\s*(<-|=)\\s*function", txt))
  defined <- c(defined,
    sub("\\s*(<-|=)\\s*function$", "", unlist(r_hits)))
  # shell form: cops_name() {
  sh_hits <- regmatches(txt, gregexpr(
    "^\\s*cops_[a-z0-9_]+\\s*\\(\\)", txt))
  defined <- c(defined,
    sub("\\(\\)$", "", gsub("\\s", "", unlist(sh_hits))))
}
defined <- unique(defined)

missing <- setdiff(called, defined)
if (length(missing))
  cat("DANGLING bin/ call sites:\n  ",
      paste(sort(missing), collapse = "\n   "), "\n")
expect(!length(missing),
       paste0("bin/ calls functions defined nowhere: ",
              paste(sort(missing), collapse = ", ")))

cat(sprintf("bin call-site tests: OK (%d call sites, %d definitions)\n",
            length(called), length(defined)))
