#!/usr/bin/env Rscript

source("R/utils.R")
source("R/report_public.R")

fail <- function(message) stop(message, call. = FALSE)
assert <- function(value, message) if (!isTRUE(value)) fail(message)

root <- tempfile("cops-public-report-test-")
private <- file.path(root, "private-reports")
public <- file.path(root, "public-reports")
dir.create(private, recursive = TRUE, mode = "0700")
on.exit(unlink(root, recursive = TRUE, force = TRUE), add = TRUE)

write_html <- function(path, marker) {
  writeLines(c("<!DOCTYPE html>", "<html><body>", marker,
               paste(rep("x", 1200L), collapse = ""), "</body></html>"), path)
}
write_pdf <- function(path, marker) {
  bytes <- c(charToRaw(paste0("%PDF-1.7\n", marker, "\n")), as.raw(0L),
             charToRaw(paste(rep("0", 1200L), collapse = "")))
  writeBin(bytes, path)
}

manifest <- cops_public_report_manifest(private)
write_html(manifest$source[manifest$filename == "COPS_Data_Center_Report_Latest.html"], "dc-v1")
write_pdf(manifest$source[manifest$filename == "COPS_Data_Center_Report_Latest.pdf"], "dc-pdf-v1")
write_html(manifest$source[manifest$filename == "COPS_Network_Report_Latest.html"], "net-v1")
write_pdf(manifest$source[manifest$filename == "COPS_Network_Report_Latest.pdf"], "net-pdf-v1")
saveRDS(list(secret = "must-not-be-public"), file.path(private, "report-model.rds"))
writeLines("partial render", file.path(private, "cops-staging.html"))

# A prior unexpected object (including a nested directory) is removed before
# this root can be handed to addResourcePath().
dir.create(public, recursive = TRUE)
writeLines("secret", file.path(public, "leaked-snapshot.json"))
dir.create(file.path(public, "nested"))
writeLines("secret", file.path(public, "nested", "secret.rds"))
outside_secret <- file.path(root, "outside-secret.txt")
writeLines("secret", outside_secret)
invisible(file.symlink(outside_secret, file.path(public, "rogue-link")))
invisible(file.symlink(file.path(root, "missing.pdf"),
                       file.path(public, "COPS_Network_Report_Latest.pdf")))

built <- cops_reports_build_public_site(public, private)
assert(identical(normalizePath(built), normalizePath(public)),
       "builder did not return the dedicated public directory")
public_names <- sort(list.files(public, all.files = TRUE, no.. = TRUE))
assert(identical(public_names, sort(manifest$filename)),
       "public directory contains something outside the exact allowlist")
assert(!file.exists(file.path(public, "leaked-snapshot.json")),
       "unexpected public file survived the allowlist cleanup")
for (filename in manifest$filename) {
  assert(cops_public_report_valid(file.path(public, filename), filename),
         paste("published artifact is invalid:", filename))
}

# Atomic republishing updates a stable public filename while leaving unrelated
# private working files inaccessible.
dc_source <- manifest$source[manifest$filename == "COPS_Data_Center_Report_Latest.html"]
write_html(dc_source, "dc-v2")
target <- cops_public_report_publish(dc_source, public, private)
assert(grepl("dc-v2", paste(readLines(target, warn = FALSE), collapse = "\n"), fixed = TRUE),
       "republishing did not update the public artifact")
assert(!file.exists(file.path(public, "report-model.rds")),
       "private RDS input was exposed")

# The API rejects path traversal, arbitrary files, overlapping roots, symlinked
# sources, and malformed artifacts.
assert(inherits(try(cops_public_report_path("../secret.rds", public, private), silent = TRUE),
                "try-error"), "path traversal was accepted")
assert(inherits(try(cops_public_report_root(private, private), silent = TRUE),
                "try-error"), "private/public root overlap was accepted")

outside_public <- file.path(root, "outside-public")
dir.create(outside_public)
outside_marker <- file.path(outside_public, "must-survive.txt")
writeLines("do not delete", outside_marker)
linked_public <- file.path(root, "linked-public")
if (isTRUE(file.symlink(outside_public, linked_public))) {
  assert(inherits(try(cops_reports_build_public_site(linked_public, private),
                      silent = TRUE), "try-error"),
         "symlinked public report root was accepted")
  assert(file.exists(outside_marker),
         "report-root validation modified the symlink target")
}
bad <- file.path(private, "COPS_Network_Report_Latest.pdf")
writeLines("not a pdf", bad)
assert(!cops_public_report_valid(bad, basename(bad)), "malformed PDF was accepted")

outside <- file.path(root, "outside.html")
write_html(outside, "outside")
link <- file.path(private, "COPS_Network_Report_Latest.html")
unlink(link)
symlink_ok <- file.symlink(outside, link)
if (isTRUE(symlink_ok)) {
  assert(!cops_public_report_is_canonical_source(link, private),
         "symlinked source outside the report root was accepted")
  assert(inherits(try(cops_public_report_publish(link, public, private), silent = TRUE),
                  "try-error"), "symlinked source was published")
}

# Custom/temp render paths used by authenticated downloads do not become public.
custom <- file.path(root, "COPS_Data_Center_Report_Latest.html")
write_html(custom, "custom")
assert(identical(cops_public_report_publish_if_canonical(custom, public, private), FALSE),
       "non-canonical render entered the public site")

cat("public report boundary tests: OK\n")
