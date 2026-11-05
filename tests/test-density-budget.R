#!/usr/bin/env Rscript

# Density-budget contract — the AGENTS.md UI density law, made executable:
#   * every paged-table `columns = list(` block holds <= 9 cells
#     (merge subordinate cells rather than add)
#   * a run of > 6 cops_ds_kpi() calls in one visible chunk must sit
#     inside cops_disclosure()
#
# "Chunk" = the KPI's nearest enclosing container (cops_summary_strip,
# cops_ds_kpi_grid, div, tagList).  KPIs inside cops_disclosure are exempt
# — collapsed detail is the legal escape, not a violation.
#
# Ratchet semantics: known column violations live in KNOWN_VIOLATIONS and
# may only shrink — a NEW violation fails, and a fixed violation still
# listed fails with a reminder to remove it (the list stays honest).
# Currently empty: workload processes (11→9) and findings (10→9) were
# merged into budget — pid rides inside Process, workload inside Class,
# duration inside First Seen.

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

COL_MAX <- 9L
KPI_MAX <- 6L

KNOWN_VIOLATIONS <- list()

r_files <- c("app.R", sort(list.files("R", pattern = "\\.R$", full.names = TRUE)))
r_files <- r_files[file.exists(r_files)]

# Strip R raw-string literals (r"DELIM(...)DELIM") so JS heredocs don't
# corrupt the paren scanner; blank them to keep offsets stable.
strip_raw_strings <- function(text) {
  m <- gregexpr('r"(-*)\\(.*?\\)\\1"', text, perl = TRUE)[[1]]
  if (m[1] == -1L) return(text)
  lens <- attr(m, "match.length")
  for (i in seq_along(m))
    substr(text, m[i], m[i] + lens[i] - 1L) <-
      paste(rep(" ", lens[i]), collapse = "")
  text
}

# chars: file as a char vector (split once).  Return the index where the
# balanced block opened at `start` (must be '(') closes.
block_end <- function(chars, start) {
  n <- length(chars)
  depth <- 0L; in_str <- NULL; in_comment <- FALSE
  i <- start
  while (i <= n) {
    ch <- chars[[i]]
    if (in_comment) {
      if (ch == "\n") in_comment <- FALSE
    } else if (!is.null(in_str)) {
      if (ch == "\\") i <- i + 1L
      else if (ch == in_str) in_str <- NULL
    } else if (ch == '"' || ch == "'") {
      in_str <- ch
    } else if (ch == "#") {
      in_comment <- TRUE
    } else if (ch == "(") {
      depth <- depth + 1L
    } else if (ch == ")") {
      depth <- depth - 1L
      if (depth == 0L) return(i)
    }
    i <- i + 1L
  }
  n
}

# File-offsets of the '(' that opens a call of `name`.
call_parens <- function(text, name) {
  m <- gregexpr(paste0(name, "\\s*\\("), text, perl = TRUE)[[1]]
  if (m[1] == -1L) return(integer(0))
  as.integer(m + attr(m, "match.length") - 1L)
}

inside_ranges <- function(pos, ranges) {
  # ranges: matrix[start, end]; TRUE when pos is strictly inside any row.
  if (!length(pos) || !nrow(ranges)) return(rep(FALSE, length(pos)))
  vapply(pos, function(p) any(p > ranges[, 1] & p < ranges[, 2]), logical(1))
}

column_violations <- list()
kpi_violations <- list()

CHUNK_CALLS <- c("cops_summary_strip", "cops_ds_kpi_grid", "tagList", "div")

for (file in r_files) {
  text <- strip_raw_strings(paste(readLines(file, warn = FALSE),
                                  collapse = "\n"))
  chars <- strsplit(text, "", fixed = TRUE)[[1]]

  # --- rule 1: <= 9 cells per table row ------------------------------------
  for (pos in call_parens(text, "columns\\s*=\\s*list")) {
    block <- substr(text, pos, block_end(chars, pos))
    keys <- gregexpr("\\bkey\\s*=", block, perl = TRUE)[[1]]
    n_keys <- if (keys[1] == -1L) 0L else length(keys)
    if (n_keys > COL_MAX)
      column_violations[[length(column_violations) + 1L]] <-
        list(file = file, keys = n_keys)
  }

  # --- rule 2: > 6 KPIs in one visible chunk -------------------------------
  disc_pos <- call_parens(text, "cops_disclosure")
  disc_ranges <- if (length(disc_pos)) t(vapply(disc_pos, function(p)
    c(p, block_end(chars, p)), numeric(2))) else
    matrix(numeric(0), ncol = 2)

  # KPI calls inside a cops_disclosure are legal — drop them up front.
  kpi_pos <- call_parens(text, "cops_ds_kpi")
  kpi_pos <- kpi_pos[!inside_ranges(kpi_pos, disc_ranges)]

  # Chunk boundaries: every container call, excluding disclosures.
  bnd_starts <- sort(unique(unlist(lapply(CHUNK_CALLS, function(nm)
    call_parens(text, nm)))))
  bnd_ranges <- if (length(bnd_starts)) t(vapply(bnd_starts, function(p)
    c(p, block_end(chars, p)), numeric(2))) else
    matrix(numeric(0), ncol = 2)

  # Each KPI's chunk = the SMALLEST boundary strictly containing it.
  chunk_of <- vapply(kpi_pos, function(p) {
    hit <- which(bnd_ranges[, 1] < p & bnd_ranges[, 2] > p)
    if (!length(hit)) return(NA_integer_)
    hit[which.min(bnd_ranges[hit, 2] - bnd_ranges[hit, 1])]
  }, integer(1))

  counts <- table(chunk_of[!is.na(chunk_of)])
  if (length(counts) && max(counts) > KPI_MAX) {
    worst <- as.integer(names(counts)[which.max(counts)])
    kpi_violations[[length(kpi_violations) + 1L]] <-
      list(file = file, kpis = as.integer(max(counts)))
  }
}

# --- ratchet evaluation -----------------------------------------------------
new_violations <- Filter(function(v)
  !any(vapply(KNOWN_VIOLATIONS, function(k)
    identical(k$file, v$file) && identical(k$keys, v$keys), logical(1))),
  column_violations)

expect(!length(new_violations), sprintf(
  paste0("density budget: table(s) over the %d-cell row law:\n  %s",
         "\nMerge subordinate cells or demote with secondary=TRUE instead"),
  COL_MAX,
  paste(vapply(new_violations, function(v)
    sprintf("%s (%d cells)", v$file, v$keys), character(1)), collapse = "\n  ")))

# A fixed violation must leave the allowlist — keep the ratchet honest.
still_present <- vapply(KNOWN_VIOLATIONS, function(k)
  any(vapply(column_violations, function(v)
    identical(k$file, v$file) && identical(k$keys, v$keys), logical(1))),
  logical(1))
expect(all(still_present), sprintf(
  paste0("density budget: allowlisted violation fixed — remove it from ",
         "KNOWN_VIOLATIONS so the ratchet stays honest:\n  %s"),
  paste(vapply(KNOWN_VIOLATIONS[!still_present], function(k)
    k$label, character(1)), collapse = "\n  ")))

expect(!length(kpi_violations), sprintf(
  paste0("density budget: KPI chunk(s) over the %d-card law outside ",
         "cops_disclosure:\n  %s",
         "\nKeep primary signals in cops_summary_strip; move the rest ",
         "into cops_disclosure()."),
  KPI_MAX,
  paste(vapply(kpi_violations, function(v)
    sprintf("%s (%d cards)", v$file, v$kpis), character(1)), collapse = "\n  ")))

cat("density budget tests: OK\n")
