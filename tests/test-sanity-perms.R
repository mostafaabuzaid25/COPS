#!/usr/bin/env Rscript

# Permission-check regression for bin/cops-sanity-check: the owner-only
# predicate must require the group AND other octal digits to be zero.
# The old leading-'6' prefix accepted group/other-readable files
# (0644/0660) and rejected owner-only 0400.

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

src_path <- file.path(getwd(), "bin", "cops-sanity-check")
expect(file.exists(src_path), "bin/cops-sanity-check exists")
src <- readLines(src_path, warn = FALSE)

expect(!any(grepl('grepl\\("\\^6"', src)),
       "no leading-6 permission prefix check remains")
expect(sum(grepl("mode_owner_only\\(", src)) >= 3L,
       "mode_owner_only helper used at every credential-file check")

# Extract the helper by parse (no line-number coupling) and exercise it.
exprs <- parse(src_path)
hit <- Filter(function(e)
  identical(e[[1L]], quote(`<-`)) &&
    identical(as.character(e[[2L]]), "mode_owner_only"), exprs)
expect(length(hit) == 1L, "mode_owner_only is defined exactly once")
env <- new.env()
eval(hit[[1L]], envir = env)
mode_owner_only <- get("mode_owner_only", envir = env)

expect(isTRUE(mode_owner_only("600 cops cops")), "0600 is owner-only")
expect(isTRUE(mode_owner_only("400 cops cops")), "0400 is owner-only")
expect(identical(mode_owner_only("644 cops cops"), FALSE),
       "0644 group/other-readable is rejected (the old ^6 prefix passed it)")
expect(identical(mode_owner_only("660 cops cops"), FALSE),
       "0660 group-readable is rejected")
expect(identical(mode_owner_only("640 cops cops"), FALSE),
       "0640 group-readable is rejected")
expect(identical(mode_owner_only("620 cops cops"), FALSE),
       "0620 group-readable is rejected")
expect(is.na(mode_owner_only(NA)), "NA perms -> NA")
expect(is.na(mode_owner_only("")), "empty perms -> NA")

cat("sanity permission checks: OK\n")
