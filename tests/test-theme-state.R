# Theme / colour state engine tests
# Run with: Rscript --vanilla tests/test-theme-state.R

suppressPackageStartupMessages({
  source("R/utils.R")
  source("R/profile_registry.R")
  source("R/api_client.R")
  source("R/color_scheme.R")
})

fail <- function(msg) stop(msg, call. = FALSE)

# --- Test 0: every continuous metric defaults to Green-Red -------------------
metric_defaults <- cops_default_color_scheme()$metrics
if (!all(vapply(metric_defaults, function(x) identical(x$theme, "green_red"), logical(1))))
  fail("Not every metric defaults to the Green-Red theme")
for (mode in COPS_METRIC_MODES) {
  if (!("green_red" %in% unname(COPS_METRIC_THEME_CHOICES[[mode]])))
    fail(paste("Green-Red is unavailable for metric", mode))
}
if (cops_bar_color(0) != "#0B5D1E" || cops_bar_color(1) != "#C62828")
  fail("Global progress scale must run from dark green to red")
gradient_style <- cops_progress_fill_style(0.5)
if (!grepl("#0B5D1E", gradient_style, fixed = TRUE) ||
    !grepl("#C62828", gradient_style, fixed = TRUE) ||
    !grepl("background-size:200.00%", gradient_style, fixed = TRUE))
  fail("Progress fills must preserve the global dark-green-to-red gradient scale")

# --- Test 1: profiles theme dispatch returns a palette, not defaults ---------
defaults <- COPS_PROFILE_DEFAULTS
harmonic <- cops_categorical_palette("profiles", "harmonic", NULL)
if (length(harmonic) != length(defaults))
  fail("Harmonic profile palette has wrong number of states")
if (all(harmonic == defaults))
  fail("Harmonic profile palette is identical to defaults (theme not applied)")
# The retired `node_types` section key still dispatches (read-compat).
if (any(cops_categorical_palette("node_types", "harmonic", NULL) != harmonic))
  fail("node_types compat dispatch diverged from profiles")
# `auto` is policy — never a colour row.
if ("auto" %in% names(harmonic))
  fail("auto must never appear as a profile colour row")

# --- Test 2: switching from Custom to Harmonic replaces all colours -----------
custom <- list(
  gpu = "#FF0000",
  cpu = "#00FF00",
  smp = "#00FF00",
  headnode = "#0000FF",
  storage = "#0000FF",
  rds = "#0000FF",
  infrastructure = "#0000FF",
  network = "#0000FF",
  switch = "#0000FF",
  pdu = "#0000FF",
  custom = "#0000FF",
  unknown = "#0000FF"
)
# Start with a custom palette then recompute it with the Harmonic theme.
# The saved custom colours must NOT leak through to the Harmonic result.
harmonic_from_custom <- cops_categorical_palette("profiles", "harmonic", custom)
if (any(harmonic_from_custom != harmonic))
  fail("Saved custom colours leaked into a Harmonic request")

# --- Test 3: custom theme preserves edits ------------------------------------
reloaded <- cops_categorical_palette("profiles", "custom", custom)
if (reloaded[["gpu"]] != "#FF0000" || reloaded[["cpu"]] != "#00FF00")
  fail("Custom theme did not preserve the edited colours")

# --- Test 4: load_color_scheme detects custom vs exact preset ----------------
cfg <- list(color_scheme = list(
  profiles = list(theme = "harmonic", colors = as.list(harmonic))
))
loaded <- cops_load_color_scheme(cfg)
if (loaded$profiles$theme != "harmonic")
  fail("Exact Harmonic palette was incorrectly reclassified as custom")

cfg2 <- list(color_scheme = list(
  profiles = list(theme = "harmonic", colors = custom)
))
loaded2 <- cops_load_color_scheme(cfg2)
if (loaded2$profiles$theme != "custom")
  fail("Non-Harmonic colours were not reclassified as custom")

cfg3 <- list(color_scheme = list(
  profiles = list(theme = "custom", colors = custom)
))
loaded3 <- cops_load_color_scheme(cfg3)
if (loaded3$profiles$theme != "custom")
  fail("Explicit custom section was not preserved")

# --- Test 4b: preset comparison is normalized, not byte-exact ----------------
# Same palette written with an alias key (rds -> storage), lower-case hex
# and a different list order must still read as the preset — never custom.
shuffled <- as.list(harmonic[rev(names(harmonic))])
names(shuffled)[names(shuffled) == "storage"] <- "rds"
shuffled$gpu <- tolower(shuffled$gpu)
cfg4 <- list(color_scheme = list(
  profiles = list(theme = "harmonic", colors = shuffled)))
loaded4 <- cops_load_color_scheme(cfg4)
if (loaded4$profiles$theme != "harmonic")
  fail("Alias/order/case-normalized palette reclassified as custom")

# --- Test 4c: legacy section keys migrate to profiles ------------------------
cfg5 <- list(color_scheme = list(
  node_types = list(theme = "harmonic", colors = as.list(harmonic))))
loaded5 <- cops_load_color_scheme(cfg5)
if (loaded5$profiles$theme != "harmonic" || !is.null(loaded5$node_types))
  fail("color_scheme$node_types must migrate to profiles")
# Deepest legacy: colors$hardware flat named palette.
cfg6 <- list(colors = list(hardware = as.list(harmonic)))
loaded6 <- cops_load_color_scheme(cfg6)
if (loaded6$profiles$theme != "custom" ||
    loaded6$profiles$colors$gpu != harmonic[["gpu"]])
  fail("colors$hardware legacy palette must migrate to profiles")
# profiles wins over node_types when both exist.
cfg7 <- list(color_scheme = list(
  profiles   = list(theme = "harmonic", colors = as.list(harmonic)),
  node_types = list(theme = "custom",   colors = custom)))
loaded7 <- cops_load_color_scheme(cfg7)
if (loaded7$profiles$theme != "harmonic")
  fail("profiles must take priority over node_types")

# --- Test 5: slurm/health still use semantic theme engine --------------------
slurm_dark3 <- cops_categorical_palette("slurm", "dark3", NULL)
if (all(slurm_dark3 == COPS_SLURM_DEFAULTS))
  fail("Dark 3 slurm theme is identical to defaults")
health_dark3 <- cops_categorical_palette("health", "dark3", NULL)
if (all(health_dark3 == COPS_HEALTH_DEFAULTS))
  fail("Dark 3 health theme is identical to defaults")

cat("theme-state engine tests: OK\n")
