# =============================================================================
# R/pagination.R — cursor (keyset) pagination framework
# =============================================================================
#
# Cursor contract (spec): a cursor carries VALUES ONLY — never SQL, column
# names, or WHERE fragments.  The wire form is base64url(JSON) + "." +
# HMAC-SHA256 hex.  Tampered or malformed cursors fail closed: the request
# errors with invalid_cursor rather than silently returning page 1 or
# trusting attacker-chosen ordering.
#
# Deterministic ordering: every paginated query orders by the requested
# sort expression(s) plus a unique tiebreaker (asset_id / rowid) as the
# final entry, so adjacent pages never duplicate or skip rows under
# stable data.
#
# NULL semantics: nullable sort columns are flagged via `null_sentinels`.
# ORDER BY emits `expr <dir> NULLS LAST` (SQLite >= 3.30) so NULLs sort
# last under BOTH directions on the RAW column value — a COALESCE sentinel
# cannot do that ('\uFFFF' sorts first under DESC).  The keyset WHERE is
# null-aware to match: a non-NULL cursor position on a nullable column
# admits `<col> <op> ? OR <col> IS NULL`, and a NULL cursor position
# constrains remaining columns with `<col> IS NULL`.  The sentinel below
# is a CURSOR-ONLY marker for a NULL row value — it is never compared in
# SQL.

#' Page-size clamp — default 50, hard max 250 (spec Part 4).
COPS_PAGE_DEFAULT <- 50L
COPS_PAGE_MAX <- 250L

cops_page_limit <- function(x) {
  n <- suppressWarnings(as.integer(x %||% COPS_PAGE_DEFAULT)[1L])
  if (is.na(n) || n < 1L) return(COPS_PAGE_DEFAULT)
  min(n, COPS_PAGE_MAX)
}

# Cursor marker for a NULL sort value — the wire form only, never SQL.
COPS_NULL_SENTINEL <- "￿"

#' HMAC key for cursor signing — a site secret, never the session token.
.cops_cursor_key_cache <- new.env(parent = emptyenv())
cops_cursor_key <- function() {
  k <- Sys.getenv("COPS_CURSOR_KEY", "")
  if (nzchar(k)) return(k)
  f <- tryCatch(cops_site()$api_token_file %||% "", error = function(e) "")
  if (nzchar(f) && file.exists(f))
    return(trimws(paste(readLines(f, warn = FALSE), collapse = "")))
  # Last resort: a per-process random key — cursors are ephemera, so
  # restart invalidation is cheap and beats a derivable fallback.
  if (is.null(.cops_cursor_key_cache$k))
    .cops_cursor_key_cache$k <- paste0(
      as.character(openssl::rand_bytes(32)), collapse = "")
  .cops_cursor_key_cache$k
}

cops_b64url_encode <- function(txt) {
  b <- jsonlite::base64_enc(charToRaw(txt))
  # base64_enc wraps at 76 columns — a cursor with several key fields
  # embeds newlines that base64_dec rejects on the way back in.
  b <- gsub("[\r\n]", "", b)
  gsub("=+$", "", chartr("+/", "-_", b))
}
cops_b64url_decode <- function(txt) {
  txt <- chartr("-_", "+/", txt)
  pad <- (4L - nchar(txt) %% 4L) %% 4L
  if (pad) txt <- paste0(txt, strrep("=", pad))
  rawToChar(jsonlite::base64_dec(txt))
}

#' Encode cursor values -> "b64.sig".  values is a named list of scalars.
cops_cursor_encode <- function(values) {
  body <- cops_b64url_encode(
    as.character(jsonlite::toJSON(values, auto_unbox = TRUE)))
  sig <- unclass(as.character(
    openssl::sha256(charToRaw(body), key = charToRaw(cops_cursor_key()))))
  paste0(body, ".", sig)
}

#' Decode + verify a cursor.  Returns the values list, or NULL when the
#' cursor is absent; errors invalid_cursor when present-but-broken.
cops_cursor_decode <- function(cursor) {
  cursor <- as.character(cursor %||% "")[1L]
  if (!nzchar(cursor)) return(NULL)
  parts <- strsplit(cursor, ".", fixed = TRUE)[[1L]]
  if (length(parts) != 2L)
    .cops_cursor_err("malformed cursor")
  body <- parts[1L]
  want <- unclass(as.character(openssl::sha256(
    charToRaw(body), key = charToRaw(cops_cursor_key()))))
  if (!identical(want, tolower(parts[2L])))
    .cops_cursor_err("cursor signature mismatch")
  val <- tryCatch(jsonlite::fromJSON(cops_b64url_decode(body)),
                  error = function(e) NULL)
  if (!is.list(val) || !length(val))
    .cops_cursor_err("cursor payload unreadable")
  val
}

.cops_cursor_err <- function(msg) {
  stop(structure(list(message = msg),
                 class = c("cops_invalid_cursor", "error", "condition")))
}

#' Build a keyset WHERE fragment from a validated sort spec.
#'
#' sort_exprs: character vector of SQL expressions in sort order — the
#'   LAST entry must be unique (the tiebreaker).  Values-only contract:
#'   callers build these from whitelisted column names, never from client
#'   input.
#' values:    cursor values in the same order, already decoded.
#'
#' Returns list(clause, params) — clause is "" on the first page.
#' Multi-column keysets expand to
#'   (e1 > ?) OR (e1 = ? AND e2 > ?) OR (e1 = ? AND e2 = ? AND e3 > ?)
#' which keeps ordering correct across heterogeneous column types.
cops_keyset_clause <- function(sort_exprs, dirs, values,
                               null_sentinels = NULL) {
  if (is.null(values)) return(list(clause = "", params = list()))
  n <- length(sort_exprs)
  if (length(values) != n)
    .cops_cursor_err("cursor column count mismatch")
  nl <- rep(FALSE, n)
  if (length(null_sentinels))
    nl[seq_along(null_sentinels)] <- as.logical(null_sentinels)
  is_null <- vapply(seq_len(n), function(i)
    isTRUE(nl[i]) && identical(as.character(values[[i]] %||% ""),
                               COPS_NULL_SENTINEL), logical(1))
  ors <- character(0); params <- list()
  for (i in seq_len(n)) {
    # NULLs sort last under NULLS LAST — nothing is strictly "after" a
    # NULL position, so this OR term contributes only via later columns.
    if (is_null[i]) next
    eqs <- character(0)
    if (i > 1L) for (j in seq_len(i - 1L)) {
      if (is_null[j]) {
        eqs <- c(eqs, sprintf("%s IS NULL", sort_exprs[j]))
      } else {
        eqs <- c(eqs, sprintf("%s = ?", sort_exprs[j]))
        params[[length(params) + 1L]] <- values[[j]]
      }
    }
    op <- if (identical(dirs[i], "desc")) "<" else ">"
    cmp <- sprintf("%s %s ?", sort_exprs[i], op)
    if (nl[i]) cmp <- sprintf("(%s OR %s IS NULL)", cmp, sort_exprs[i])
    params[[length(params) + 1L]] <- values[[i]]
    ors <- c(ors, if (length(eqs))
      sprintf("(%s AND %s)", paste(eqs, collapse = " AND "), cmp)
      else sprintf("(%s)", cmp))
  }
  list(clause = paste(ors, collapse = " OR "), params = params)
}

#' ORDER BY fragment — nullable columns get an explicit NULLS LAST so the
#' ordering contract is identical under ASC and DESC.
cops_order_clause <- function(sort_exprs, dirs, null_sentinels = NULL) {
  nl <- rep(FALSE, length(sort_exprs))
  if (length(null_sentinels))
    nl[seq_along(null_sentinels)] <- as.logical(null_sentinels)
  paste(sprintf("%s %s%s", sort_exprs,
                ifelse(dirs == "desc", "DESC", "ASC"),
                ifelse(nl, " NULLS LAST", "")), collapse = ", ")
}

#' Run a keyset-paginated query.
#'
#'   con        open DBI connection
#'   select     column list (already whitelisted by the caller)
#'   from       table/subquery fragment (trusted, server-side only)
#'   where      optional WHERE fragment (trusted) — keyset is ANDed on
#'   params     params for `where`
#'   sort_exprs character vector of ORDER BY expressions (whitelisted)
#'   dirs       "asc"/"desc" per expression
#'   cursor_fields  result-column names whose values seed the next cursor,
#'              in the same order as sort_exprs; NULL row values emit the
#'              cursor sentinel so the next page keyset sees the NULL
#'              position explicitly.
#'   cursor     opaque cursor string from the client
#'   limit      requested page size (clamped)
#'   null_sentinels  logical per sort_exprs — TRUE marks a nullable column
#'              (ORDER BY gets NULLS LAST; NULL rows emit the sentinel)
#'
#' Returns list(rows, next_cursor, has_more, limit).  LIMIT fetches
#' limit+1; the extra row only proves has_more — it is never serialized.
cops_paginate <- function(con, select, from, where = "", params = list(),
                          sort_exprs, dirs, cursor_fields = NULL,
                          cursor = NULL, limit = NULL,
                          null_sentinels = NULL) {
  # Fragment slots are trusted-but-unverified — reject statement
  # metacharacters so a future caller can't forward client strings raw.
  frag <- c(select, from, where, sort_exprs)
  if (length(frag) && any(grepl(";|--|/\\*|\\*/|`", frag, perl = TRUE)))
    stop("cops_paginate: SQL fragment contains statement metacharacters")
  limit <- cops_page_limit(limit)
  vals <- cops_cursor_decode(cursor)
  ks <- cops_keyset_clause(sort_exprs, dirs, vals, null_sentinels)
  sql_where <- where
  if (nzchar(ks$clause))
    sql_where <- if (nzchar(sql_where))
      sprintf("(%s) AND (%s)", sql_where, ks$clause) else ks$clause
  sql <- sprintf("SELECT %s FROM %s%s%s ORDER BY %s LIMIT %d",
                 select, from,
                 if (nzchar(sql_where)) " WHERE " else "", sql_where,
                 cops_order_clause(sort_exprs, dirs, null_sentinels),
                 limit + 1L)
  bind <- c(params, ks$params)
  rows <- if (length(bind)) DBI::dbGetQuery(con, sql, bind)
          else DBI::dbGetQuery(con, sql)
  has_more <- nrow(rows) > limit
  if (has_more) rows <- rows[seq_len(limit), , drop = FALSE]
  next_cursor <- NA_character_
  if (has_more && nrow(rows)) {
    fields <- cursor_fields %||% sort_exprs
    last <- as.list(rows[nrow(rows), , drop = FALSE])
    cv <- vector("list", length(fields))
    for (i in seq_along(fields)) {
      v <- last[[fields[i]]]
      # Emit the sentinel (not NULL) for NULL row values so the next
      # page's keyset sees the NULL position explicitly.
      if (length(v) == 0L || all(is.na(v))) {
        v <- if (isTRUE(null_sentinels[i])) COPS_NULL_SENTINEL else ""
      } else if (inherits(v, c("POSIXct", "POSIXt"))) {
        v <- format(v, tz = "UTC")
      }
      # Numeric sort values must round-trip as JSON numbers — a "5" string
      # bound against an INTEGER column compares by type (INTEGER < TEXT
      # always), which would silently corrupt the keyset continuation.
      cv[[i]] <- if (is.numeric(v) && !inherits(v, c("POSIXt", "Date")))
        as.numeric(v) else as.character(v %||% "")
    }
    names(cv) <- paste0("k", seq_along(cv))
    next_cursor <- cops_cursor_encode(cv)
  }
  list(rows = rows, next_cursor = next_cursor, has_more = has_more,
       limit = limit)
}
