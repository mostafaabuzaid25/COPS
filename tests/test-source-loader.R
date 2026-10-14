# tests/test-source-loader.R — compiled-source loader contract.
#
# cops_source()/cops_rbc_entry() in R/source_loader.R replace plain source()
# so R's JIT never recompiles ~140 modules inside live sessions.  These
# tests pin the parts that must never regress:
#   * evaluation environment semantics match source() (local=TRUE/FALSE)
#   * the bytecode cache is actually used (warm path)
#   * content changes invalidate stale bytecode (mtime-preserving deploys)
#   * an unwritable cache falls back to sys.source() instead of failing
#
# Run:  Rscript --vanilla tests/test-source-loader.R

for (f in c("R/site.R", "R/source_loader.R")) source(f)

ok <- TRUE
check <- function(cond, msg) { if (!isTRUE(cond)) { ok <<- FALSE; cat("FAIL:", msg, "\n") } }

reset_site <- function() {
  if (exists("COPS_SITE", envir = .GlobalEnv)) rm("COPS_SITE", envir = .GlobalEnv)
}

work <- tempfile("src-loader-")
dir.create(work, recursive = TRUE)
Sys.setenv(COPS_CACHE_DIR = file.path(work, "cache"))
reset_site()

dir.create(file.path(work, "cache"), recursive = TRUE, showWarnings = FALSE)

mod <- file.path(work, "mod.R")
writeLines(c("loader_test_value <- 41L",
             "loader_test_fn <- function(x) x + loader_test_value"), mod)

# --- 1. local=FALSE lands in .GlobalEnv -------------------------------------
for (nm in c("loader_test_value", "loader_test_fn"))
  if (exists(nm, envir = .GlobalEnv)) rm(list = nm, envir = .GlobalEnv)
cops_source(mod)
check(exists("loader_test_value", envir = .GlobalEnv),
      "local=FALSE defines in .GlobalEnv")
check(is.function(loader_test_fn) && loader_test_fn(1) == 42,
      "loaded function works")

# --- 2. bytecode cache entry produced and reused ----------------------------
rbc <- cops_rbc_entry(mod)
check(is.character(rbc) && file.exists(rbc), "rbc cache entry written")
check(grepl("\\.rbc$", rbc), "entry has .rbc suffix")
rbc2 <- cops_rbc_entry(mod)
check(identical(rbc, rbc2), "warm cache returns same entry without recompile")

# --- 3. content change invalidates ------------------------------------------
Sys.sleep(0.05)
writeLines(c("loader_test_value <- 99L",
             "loader_test_fn <- function(x) x + loader_test_value"), mod)
cops_source(mod)
check(loader_test_fn(0) == 99, "edited file recompiles (no stale bytecode)")

# --- 4. local=TRUE lands in the caller's frame -------------------------------
probe <- new.env()
res <- with(probe, { cops_source(mod, local = TRUE); loader_test_fn(0) })
check(res == 99, "local=TRUE defines in caller's frame")

# --- 5. unwritable cache falls back to sys.source ---------------------------
# Running as root makes chmod-based unwritability meaningless — point the
# cache dir at an existing regular FILE so dir.create() fails instead.
blocker <- file.path(work, "cache-blocker")
writeLines("not a dir", blocker)
Sys.setenv(COPS_CACHE_DIR = blocker)
reset_site()
if (exists("loader_test_value", envir = .GlobalEnv))
  rm(list = "loader_test_value", envir = .GlobalEnv)
cops_source(mod)
check(exists("loader_test_value", envir = .GlobalEnv) && loader_test_value == 99,
      "unwritable cache falls back to sys.source")

if (!ok) stop("source-loader tests FAILED")
cat("source-loader tests: OK\n")
