# =============================================================================
# color_scheme.R — centralized color palette registry and theme engine
# =============================================================================
#
# This is the single authoritative source for the Slurm state, health state,
# node type, and continuous metric palettes.  All UI rendering goes through
# the helpers here so that the Settings -> Color Scheme page and the rack /
# node / topology views stay in sync.

library(colorspace)
library(viridisLite)
library(scico)

# --- Categorical defaults (kept as named character vectors) ------------------

COPS_SLURM_DEFAULTS <- c(
  IDLE = "#2FB344",
  MIXED = "#12B8A6",
  "MIXED-" = "#748FFC",
  PLANNED = "#748FFC",
  ALLOCATED = "#4DABF7",
  DRAIN = "#FFD43B",
  DRAINING = "#FF922B",
  DRAINED = "#8D6E63",
  DOWN = "#F03E3E",
  FAIL = "#B91C1C",
  FAILING = "#F06595",
  RESERVED = "#9C36B5",
  COMPLETING = "#22D3EE",
  UNKNOWN = "#7C8796",
  "NOT COLLECTED" = "#AAB4C2"
)

COPS_HEALTH_DEFAULTS <- c(
  HEALTHY = "#2FB344", WARNING = "#F5A300", CRITICAL = "#F03E3E",
  OFF = "#121923",
  "AGENT UNAVAILABLE" = "#9C36B5", "HARDWARE UNAVAILABLE" = "#4DABF7",
  "GPU DRIVER ERROR" = "#F06595", "HARDWARE ALERT" = "#B91C1C",
  UNKNOWN = "#6F7D90"
)

# Profile defaults live in R/profile_registry.R (COPS_PROFILE_DEFAULTS —
# canonical keys only).  `profile` is the single asset classification; the
# colour section is `profiles`, with `node_types` / legacy `colors$hardware`
# accepted on read only (see .agents/skills/cops-theme-persistence).

# --- Configuration key aliases -----------------------------------------------

# Canonical section names.  `profiles` replaced `node_types`; both read
# through COPS_COLOR_PROFILE_READ_KEYS below and always WRITE `profiles`.
COPS_COLOR_SECTIONS <- c("slurm", "health", "profiles")

#' Read-compat key order for the profiles section: canonical first, then
#' the interim `color_scheme$node_types`, then the legacy flat
#' `colors$hardware` map (handled by the caller, not this list).
COPS_COLOR_PROFILE_READ_KEYS <- c("profiles", "node_types")

COPS_METRIC_MODES <- c("cpu", "gpu", "temperature", "power")

# --- Theme choices -----------------------------------------------------------

COPS_CATEGORICAL_THEME_CHOICES <- c(
  "COPS Default"    = "cops_default",
  "Semantic Dark"   = "semantic_dark",
  "Dark 3"          = "dark3",
  "Harmonic"        = "harmonic",
  "Dynamic"         = "dynamic",
  "Vivid"           = "vivid",
  "Muted"           = "muted",
  "Colorblind Safe" = "colorblind_safe",
  "High Contrast"   = "high_contrast",
  "Custom"          = "custom"
)

COPS_METRIC_THEME_CHOICES <- list(
  cpu = c(
    "Viridis"    = "viridis",
    "Cividis"    = "cividis",
    "Mako-like"  = "mako_like",
    "Batlow"     = "batlow",
    "Lajolla"    = "lajolla",
    "RAG"        = "rag",
    "Green-Red"  = "green_red",
    "YlOrRd"     = "ylorrd",
    "Grayscale"  = "grayscale",
    "Custom"     = "custom"
  ),
  gpu = c(
    "Plasma"    = "plasma",
    "Viridis"   = "viridis",
    "Inferno"   = "inferno",
    "Magma"     = "magma",
    "Batlow"    = "batlow",
    "RAG"       = "rag",
    "Green-Red" = "green_red",
    "YlOrRd"    = "ylorrd",
    "Custom"    = "custom"
  ),
  temperature = c(
    "Green-Red" = "green_red",
    "Lajolla"   = "lajolla",
    "Inferno"   = "inferno",
    "Heat"      = "heat",
    "Batlow"    = "batlow",
    "Tokyo"     = "tokyo",
    "Custom"    = "custom"
  ),
  power = c(
    "Green-Red"       = "green_red",
    "Batlow"          = "batlow",
    "Viridis"         = "viridis",
    "Plasma"          = "plasma",
    "Lajolla"         = "lajolla",
    "Sequential Blue" = "sequential_blue",
    "Custom"          = "custom"
  )
)

# --- Defaults and recommended starting points --------------------------------

cops_default_color_scheme <- function() {
  list(
    slurm = list(theme = "cops_default", colors = as.list(COPS_SLURM_DEFAULTS)),
    health = list(theme = "semantic_dark",
                  colors = as.list(cops_categorical_palette("health", "semantic_dark", NULL))),
    profiles = list(theme = "dark3",
                    colors = as.list(cops_profile_palette("dark3", NULL))),
    metrics = list(
      cpu         = list(theme = "green_red", colors = list()),
      gpu         = list(theme = "green_red", colors = list()),
      temperature = list(theme = "green_red", colors = list()),
      power       = list(theme = "green_red", colors = list())
    )
  )
}

# --- Section defaults --------------------------------------------------------

cops_section_defaults <- function(section) {
  # `node_types` is the retired section key — reads map to `profiles`.
  if (identical(section, "node_types")) section <- "profiles"
  switch(section,
         slurm    = COPS_SLURM_DEFAULTS,
         health   = COPS_HEALTH_DEFAULTS,
         profiles = COPS_PROFILE_DEFAULTS,
             stop("Unknown color section: ", section))
}

# --- Semantic mapping for categorical (Slurm / Health) -----------------------
#
# Each named state is placed in a semantic family.  The theme engine assigns
# a colour to each family, then expands the family colour to every state in
# that family.

COPS_SEMANTIC_HUES <- c(
  green  = 130,
  blue   = 240,
  cyan   = 185,
  yellow = 70,
  orange = 35,
  red    = 10,
  purple = 300,
  gray   = 0
)

COPS_SLURM_SEMANTIC <- list(
  green  = c("IDLE"),
  blue   = c("MIXED", "ALLOCATED"),
  cyan   = c("COMPLETING"),
  yellow = c("DRAIN", "DRAINING", "DRAINED", "PLANNED", "MIXED-"),
  orange = character(0),
  red    = c("DOWN", "FAIL", "FAILING"),
  purple = c("RESERVED"),
  gray   = c("UNKNOWN", "NOT COLLECTED")
)

COPS_HEALTH_SEMANTIC <- list(
  green  = c("HEALTHY"),
  blue   = c("HARDWARE UNAVAILABLE"),
  cyan   = character(0),
  yellow = c("WARNING"),
  orange = character(0),
  red    = c("CRITICAL", "HARDWARE ALERT"),
  purple = c("AGENT UNAVAILABLE", "GPU DRIVER ERROR"),
  gray   = c("UNKNOWN", "OFF")
)

# --- Theme HCL parameters ----------------------------------------------------
#
# For each categorical theme (except the fixed ones) we specify how the
# semantic-family HCL colours are built.  `h` is taken from COPS_SEMANTIC_HUES.
# `c` and `l` can be scalars or named vectors per family.

COPS_CATEGORICAL_THEME_PARAMS <- list(
  semantic_dark = list(
    c = 55,
    l = 40
  ),
  dark3 = list(
    c = 65,
    l = 55
  ),
  harmonic = list(
    c = 65,
    l = 70
  ),
  dynamic = list(
    c = 80,
    l = 60
  ),
  vivid = list(
    c = 90,
    l = 60
  ),
  muted = list(
    c = 45,
    l = 55
  ),
  colorblind_safe = list(
    h = c(green = 140, blue = 240, cyan = 185, yellow = 75,
          orange = 45, red = 25, purple = 285, gray = 0),
    c = c(green = 65, blue = 75, cyan = 60, yellow = 80,
          orange = 80, red = 70, purple = 70, gray = 0),
    l = c(green = 70, blue = 50, cyan = 75, yellow = 85,
          orange = 60, red = 35, purple = 45, gray = 55)
  ),
  high_contrast = list(
    c = c(green = 95, blue = 95, cyan = 95, yellow = 95,
          orange = 95, red = 95, purple = 95, gray = 0),
    l = c(green = 80, blue = 35, cyan = 80, yellow = 90,
          orange = 80, red = 80, purple = 45, gray = 60)
  )
)

#' Deterministic per-profile hue in [0, 360).  A djb2-style hash of the
#' canonical key keeps each profile's colour stable across palette themes
#' AND across registry additions/removals — generated palettes are
#' name-anchored, so a stored preset never degrades to "custom" because a
#' new profile shifted positional indices.  Names that hash to the same
#' hue share a colour (same behaviour as the default palette, where all
#' server-kind profiles share one colour).
.cops_profile_hue <- function(key) {
  h <- 5381
  for (b in as.integer(utf8ToInt(key))) h <- (h * 33 + b) %% 360
  h
}

#' Collision-resolve raw hash hues: the djb2 mod-360 hash lands unrelated
#' profiles on near-identical hues (gpu/cpu/smp all rendered as one green,
#' controller/rack_pdu/storage as one rose).  Hues resolve in registry
#' order; a hue inside `min_sep` of any already-taken hue steps by the
#' golden angle until free.  Deterministic across calls and stable under
#' registry additions — earlier keys keep their hues.
.cops_hue_spread <- function(hashes, min_sep = 15) {
  taken <- numeric(0)
  vapply(hashes, function(h) {
    guard <- 0L
    while (length(taken) && guard < 360L &&
           any(abs(((h - taken) + 180) %% 360 - 180) < min_sep)) {
      h <- (h + 137.508) %% 360
      guard <- guard + 1L
    }
    taken <<- c(taken, h)
    h
  }, numeric(1))
}

# --- Build a semantic family palette -----------------------------------------

cops_semantic_family_palette <- function(theme) {
  if (identical(theme, "cops_default")) return(NULL)  # use fixed defaults
  if (identical(theme, "custom"))       return(NULL)

  params <- COPS_CATEGORICAL_THEME_PARAMS[[theme]]
  if (is.null(params)) {
    warning("Unknown categorical theme '", theme, "'; using cops_default")
    return(NULL)
  }

  families <- names(COPS_SEMANTIC_HUES)
  h <- if (!is.null(params$h)) params$h else COPS_SEMANTIC_HUES
  if (length(h) == 1) h <- setNames(rep(h, length(families)), families)
  h <- h[families]

  c <- params$c
  if (length(c) == 1) c <- setNames(rep(c, length(families)), families)
  c <- c[families]
  if (any(is.na(c))) c[is.na(c)] <- 0
  # Gray family must be achromatic so it reads as neutral / unknown.
  c["gray"] <- 0

  l <- params$l
  if (length(l) == 1) l <- setNames(rep(l, length(families)), families)
  l <- l[families]
  if (any(is.na(l))) l[is.na(l)] <- 50

  # Build via colorspace polarLUV -> hex.  Some families are achromatic (gray).
  valid <- c > 0 & l > 0
  cols <- character(length(families))
  if (any(!valid)) {
    gray_val <- round(l[!valid] / 100 * 255)
    gray_val <- pmin(255, pmax(0, gray_val))
    cols[!valid] <- sprintf("#%02X%02X%02X", gray_val, gray_val, gray_val)
  }
  if (any(valid)) {
    cols[valid] <- hex(as(polarLUV(L = l[valid], C = c[valid], H = h[valid]),
                            "sRGB"), fixup = TRUE)
  }
  setNames(cols, families)
}

# --- Expand family palette to a full section color map -----------------------

cops_categorical_palette <- function(section, theme, current = NULL) {
  defaults <- cops_section_defaults(section)
  # Profiles have their own palette engine (per-name HCL hues) and must not
  # be routed through the semantic family expansion meant for Slurm/Health.
  if (section %in% c("profiles", "node_types")) {
    return(cops_profile_palette(theme, current))
  }
  if (identical(theme, "cops_default")) return(defaults)
  if (identical(theme, "custom")) {
    if (!is.null(current) && length(current) > 0) {
      # ensure all states are present
      res <- defaults
      for (nm in names(current)) res[[nm]] <- current[[nm]]
      return(res)
    }
    return(defaults)
  }

  mapping <- if (identical(section, "slurm")) COPS_SLURM_SEMANTIC else COPS_HEALTH_SEMANTIC
  family_cols <- cops_semantic_family_palette(theme)
  if (is.null(family_cols)) return(defaults)

  res <- defaults
  for (family in names(mapping)) {
    col <- family_cols[[family]]
    for (state in mapping[[family]]) {
      if (state %in% names(res)) res[[state]] <- col
    }
  }
  res
}

# --- Profile palette ----------------------------------------------------------

#' Generate the full profile colour map for a categorical theme.
#'
#' `cops_default` returns the registry defaults.  `custom` merges `current`
#' (normalized to canonical names) over the defaults.  Every other theme
#' assigns each canonical profile a colour from its name-anchored hue under
#' the theme's chroma/luminance params — deterministic per profile name, so
#' a stored preset byte-for-byte regenerates after save/reload even when the
#' profile registry grew.
cops_profile_palette <- function(theme, current = NULL) {
  defaults <- COPS_PROFILE_DEFAULTS
  if (identical(theme, "cops_default")) return(defaults)
  if (identical(theme, "custom")) {
    res <- defaults
    if (!is.null(current) && length(current) > 0) {
      current <- cops_profile_colors_normalize(current)
      for (nm in names(current)) res[[nm]] <- current[[nm]]
    }
    return(res)
  }

  params <- COPS_CATEGORICAL_THEME_PARAMS[[theme]]
  if (is.null(params)) {
    # Unknown theme key — behave like cops_default so a stale config never
    # renders black; the loader reclassifies it (custom vs default) by
    # comparing the stored palette.
    return(defaults)
  }
  keys <- names(defaults)
  # Achromatic profiles stay neutral under every theme — device-kind
  # infrastructure (ups/oob/environmental/cooling) reads as gray
  # regardless of palette mood.
  neutral <- vapply(keys, function(k) {
    identical(COPS_PROFILES[[k]]$kind, "device")
  }, logical(1))
  # Themes with a curated hue wheel (colorblind_safe, high_contrast) pick
  # from it by name hash; plain themes hash the name directly to a hue,
  # collision-resolved so every chromatic profile stays distinguishable.
  curated <- params$h
  hashes <- vapply(keys, .cops_profile_hue, numeric(1))
  hues <- if (!is.null(curated)) {
    wheel <- unname(curated)
    wheel[(hashes %% length(wheel)) + 1L]
  } else {
    out <- numeric(length(keys))
    out[!neutral] <- .cops_hue_spread(hashes[!neutral])
    out
  }
  c <- params$c; l <- params$l
  if (length(c) > 1) c <- mean(c, na.rm = TRUE)
  if (length(l) > 1) l <- mean(l, na.rm = TRUE)
  c <- if (is.na(c)) 60 else c
  l <- if (is.na(l)) 60 else l
  hues[neutral] <- 0
  cc <- rep(c, length(keys)); ll <- rep(l, length(keys))
  # Neutral profiles stay achromatic but step lightness — four identical
  # grays in the Asset types legend were indistinguishable.
  cc[neutral] <- 0
  ll[neutral] <- 40 + seq(0, by = 12, length.out = sum(neutral))
  cols <- tryCatch(
    hex(as(polarLUV(L = ll, C = cc, H = hues), "sRGB"), fixup = TRUE),
    error = function(e) defaults)
  if (length(cols) != length(keys)) cols <- defaults
  res <- defaults
  for (i in seq_along(keys)) res[[i]] <- cols[i]
  res
}

#' @deprecated Use cops_profile_palette().
cops_node_type_palette <- function(theme, current = NULL) {
  cops_profile_palette(theme, current)
}

#' Normalize a stored colour map's KEYS to canonical profiles — legacy
#' aliases fold onto their canonical key (a stored `compute` colour becomes
#' `cpu`), non-profile keys (auto/custom/unknown) drop, and values are
#' upper-cased hex.  Used on every read so comparisons and writes are
#' always canonical-shaped.
cops_profile_colors_normalize <- function(colors) {
  if (is.null(colors) || !length(colors)) return(list())
  out <- list()
  for (nm in names(colors)) {
    key <- cops_profile_normalize(nm)
    if (!nzchar(key) || identical(key, "auto") ||
        !(key %in% names(COPS_PROFILE_DEFAULTS))) next
    v <- toupper(trimws(as.character(colors[[nm]])[1] %||% ""))
    if (!nzchar(v)) next
    # Canonical key wins over an alias of the same profile.
    if (is.null(out[[key]]) || identical(nm, key)) out[[key]] <- v
  }
  out
}

# --- Metric palettes ---------------------------------------------------------

cops_metric_palette <- function(mode, theme, n = 9) {
  if (n < 2) n <- 2
  safe <- function(x) {
    tryCatch(as.character(x), error = function(e) rep("#6F7D90", n))
  }

  if (identical(theme, "custom")) {
    # Custom continuous palettes are not editable in the first release;
    # fall back to the current default for that mode.
    theme <- COPS_METRIC_THEME_CHOICES[[mode]][[1]]
    if (is.null(theme)) theme <- "viridis"
  }

  cols <- switch(theme,
    viridis         = safe(viridis(n)),
    cividis         = safe(cividis(n)),
    mako_like       = safe(scico(n, palette = "oslo")),
    batlow          = safe(scico(n, palette = "batlow")),
    lajolla         = safe(scico(n, palette = "lajolla")),
    grayscale       = safe(sequential_hcl(n, palette = "Grays")),
    plasma          = safe(plasma(n)),
    inferno         = safe(inferno(n)),
    magma           = safe(magma(n)),
    tokyo           = safe(scico(n, palette = "tokyo")),
    heat            = safe(sequential_hcl(n, palette = "Heat")),
    sequential_blue = safe(sequential_hcl(n, palette = "Blues 2")),
    rag             = safe(grDevices::colorRampPalette(c("#2ecc71", "#f1c40f", "#e74c3c"))(n)),
    green_red       = safe(grDevices::colorRampPalette(c("#0B5D1E", "#B77900", "#C62828"))(n)),
    ylorrd          = safe(grDevices::colorRampPalette(c("#ffffcc", "#feb24c", "#f03b20"))(n)),
    safe(viridis(n))
  )

  if (length(cols) != n) cols <- safe(viridis(n))
  cols
}

# Metric palette cache: key is "mode/theme" so re-renders are cheap.
COPS_METRIC_PALETTE_CACHE <- new.env(parent = emptyenv())

cops_metric_palette_cached <- function(mode, theme, n = 9) {
  key <- paste(mode, theme, n, sep = "/")
  if (!exists(key, envir = COPS_METRIC_PALETTE_CACHE)) {
    assign(key, cops_metric_palette(mode, theme, n), envir = COPS_METRIC_PALETTE_CACHE)
  }
  get(key, envir = COPS_METRIC_PALETTE_CACHE)
}

cops_metric_theme_current <- function(mode, cfg = COPS_CLUSTERS_CFG) {
  theme <- tryCatch(
    cfg$color_scheme$metrics[[mode]]$theme,
    error = function(e) NULL
  )
  if (!is.null(theme) && nzchar(theme)) return(theme)
  # Fall back to the DECLARED default scheme — not the first list choice.
  # First-choice palettes (viridis/plasma) map ~0% to a dark purple that
  # reads as a fault badge on idle nodes; green_red keeps idle calm.
  def <- tryCatch(cops_default_color_scheme()$metrics[[mode]]$theme,
                  error = function(e) NULL)
  if (!is.null(def) && nzchar(def)) return(def)
  COPS_METRIC_THEME_CHOICES[[mode]][[1]]
}

#' Interpolate a colour along a continuous metric palette for a given mode.
cops_metric_color <- function(mode, fraction) {
  if (!is.finite(fraction)) return("#6F7D90")
  fraction <- max(0, min(1, fraction))
  theme <- cops_metric_theme_current(mode)
  stops <- cops_metric_palette_cached(mode, theme, n = 9)
  n <- length(stops)
  # Find the surrounding stop pair and linearly interpolate in RGB.
  pos <- fraction * (n - 1)
  i <- floor(pos) + 1
  if (i >= n) return(stops[n])
  if (i < 1) return(stops[1])
  t <- pos - (i - 1)
  low <- col2rgb(stops[i])
  hi  <- col2rgb(stops[i + 1])
  rgb <- round(low + t * (hi - low))
  sprintf("#%02X%02X%02X", rgb[1,1], rgb[2,1], rgb[3,1])
}

COPS_BAR_PALETTE <- grDevices::colorRampPalette(c("#0B5D1E", "#B77900", "#C62828"))(9)
COPS_PROGRESS_GRADIENT <- "linear-gradient(90deg,#0B5D1E 0%,#B77900 58%,#C62828 100%)"

#' Green-yellow-red colour for load/temperature/power bars.
#' Fraction in [0, 1] (0 = green, 1 = red).
cops_bar_color <- function(fraction) {
  if (!is.finite(fraction)) return("#6F7D90")
  fraction <- max(0, min(1, fraction))
  n <- length(COPS_BAR_PALETTE)
  pos <- fraction * (n - 1)
  i <- floor(pos) + 1
  if (i >= n) return(COPS_BAR_PALETTE[n])
  if (i < 1) return(COPS_BAR_PALETTE[1])
  t <- pos - (i - 1)
  low <- col2rgb(COPS_BAR_PALETTE[i])
  hi  <- col2rgb(COPS_BAR_PALETTE[i + 1])
  rgb <- round(low + t * (hi - low))
  sprintf("#%02X%02X%02X", rgb[1,1], rgb[2,1], rgb[3,1])
}

#' CSS for a progress fill that preserves its position on the global scale.
#'
#' The background is enlarged inversely to the fill width. A 25% fill therefore
#' displays the first quarter of the same dark-green-to-red gradient instead of
#' compressing the entire gradient (and red) into a low-utilization sliver.
cops_progress_fill_style <- function(fraction) {
  if (!is.finite(fraction)) fraction <- 0
  fraction <- max(0, min(1, fraction))
  percent <- 100 * fraction
  background_size <- if (percent > 0) 10000 / percent else 10000
  sprintf("background-image:%s;background-size:%.2f%% 100%%;background-position:left center;",
          COPS_PROGRESS_GRADIENT, background_size)
}

#' Colour for a BMC power-state label (on / off / unknown).
#' Derives the colour from the selected Power metric palette while keeping
#' the label text readable.
cops_power_state_color <- function(pst) {
  pst <- tolower(as.character(pst)[1])
  frac <- if (pst == "on") 0.85 else if (pst == "off") 0.0 else 0.45
  col <- cops_metric_color("power", frac)
  rgb <- col2rgb(col)
  # White text is used on the slot, so keep background luminance readable.
  lum <- as.numeric(c(0.299, 0.587, 0.114) %*% rgb)
  if (pst == "on" && lum > 150) {
    rgb <- round(rgb * (150 / lum))
  } else if (pst == "off" && lum < 30) {
    rgb <- pmin(255, round(rgb * (55 / max(lum, 1))))
  } else if (pst == "unknown" && (lum < 25 || lum > 160)) {
    rgb <- pmin(255, round(rgb * (120 / max(lum, 1))))
 }
  grDevices::rgb(rgb[1], rgb[2], rgb[3], maxColorValue = 255)
}

# --- Load / save / migrate colour scheme -------------------------------------

#' Normalize a list to a named character vector.
cops_colors_as_vector <- function(x) {
  if (is.null(x) || length(x) == 0) return(NULL)
  vals <- as.character(unlist(x, use.names = FALSE))
  nms <- if (!is.null(names(x))) names(x) else as.character(seq_along(x))
  if (is.list(x)) nms <- names(x)
  setNames(vals, nms)
}

#' Load the full color scheme.
#'
#' Read-compat chain for the profiles section:
#' `color_scheme$profiles` -> `color_scheme$node_types` ->
#' `colors$hardware` -> defaults.  Writes always emit `profiles` (the
#' compat keys are stripped on load so downstream saves stay canonical).
#' Palette comparison normalizes key names (aliases fold to canonical
#' profiles), hex case, and list shape before comparing — a stored preset
#' never degrades to "custom" over serialization noise.
cops_load_color_scheme <- function(cfg) {
  defaults <- cops_default_color_scheme()
  if (is.null(cfg) || !is.list(cfg)) return(defaults)

  scheme <- cfg$color_scheme
  if (is.null(scheme)) scheme <- list()

  for (sec in COPS_COLOR_SECTIONS) {
    def <- defaults[[sec]]
    sec_scheme <- scheme[[sec]]
    legacy_colors <- cfg$colors[[sec]]
    if (identical(sec, "profiles")) {
      if (is.null(sec_scheme)) sec_scheme <- scheme$node_types
      legacy_colors <- cfg$colors$hardware
    }
    if (is.null(sec_scheme)) {
      sec_scheme <- list(theme = def$theme, colors = def$colors)
      # A legacy flat palette (colors$hardware / colors$<sec>) fills the
      # section when no section key exists at all — the comparison below
      # then classifies it as a preset match or custom.
      if (!is.null(legacy_colors) && length(legacy_colors) > 0)
        sec_scheme <- list(theme = "custom", colors = legacy_colors)
    }
    if (is.null(sec_scheme$theme) || !nzchar(as.character(sec_scheme$theme))) {
      sec_scheme$theme <- def$theme
    }
    if (is.null(sec_scheme$colors) || length(sec_scheme$colors) == 0) {
      sec_scheme$colors <- if (!is.null(legacy_colors) &&
                               length(legacy_colors) > 0)
        legacy_colors else def$colors
    }
    # Canonical shape: profile color keys normalize through the registry
    # (aliases fold onto their canonical profile); other sections just
    # upper-case hex values.
    if (identical(sec, "profiles")) {
      sec_scheme$colors <- cops_profile_colors_normalize(sec_scheme$colors)
    } else {
      sec_scheme$colors <- lapply(sec_scheme$colors, function(v)
        toupper(trimws(as.character(v)[1] %||% "")))
    }
    # Ensure every default state has a value.
    full <- as.list(cops_section_defaults(sec))
    for (nm in names(full)) {
      if (is.null(sec_scheme$colors[[nm]]) ||
          !nzchar(cops_or_dash(sec_scheme$colors[[nm]], ""))) {
        sec_scheme$colors[[nm]] <- full[[nm]]
      }
    }

    # Detect whether the stored colours are still the exact preset; if not,
    # mark the section as Custom.  Comparison runs over the generated
    # palette's canonical names with normalized hex — order/shape/case and
    # alias keys cannot flip a preset to custom.
    preset <- cops_categorical_palette(sec, sec_scheme$theme,
                                       sec_scheme$colors)
    preset_vec <- cops_colors_as_vector(preset)
    current_vec <- cops_colors_as_vector(sec_scheme$colors)
    if (!identical(toupper(current_vec[names(preset_vec)]),
                   toupper(preset_vec))) {
      sec_scheme$theme <- "custom"
    }
    # An unrecognized theme key can never re-emerge as a preset label —
    # its palette is preserved, reported as custom.
    if (!sec_scheme$theme %in% unname(COPS_CATEGORICAL_THEME_CHOICES)) {
      sec_scheme$theme <- "custom"
    }

    scheme[[sec]] <- sec_scheme
  }
  # The interim key is read-compat only — never carried forward.
  scheme$node_types <- NULL

  # Metric sections
  if (is.null(scheme$metrics)) scheme$metrics <- defaults$metrics
  for (mode in COPS_METRIC_MODES) {
    if (is.null(scheme$metrics[[mode]]) || !is.list(scheme$metrics[[mode]])) {
      scheme$metrics[[mode]] <- defaults$metrics[[mode]]
    }
    if (is.null(scheme$metrics[[mode]]$theme) ||
        !nzchar(as.character(scheme$metrics[[mode]]$theme))) {
      scheme$metrics[[mode]]$theme <- defaults$metrics[[mode]]$theme
    }
    if (is.null(scheme$metrics[[mode]]$colors)) {
      scheme$metrics[[mode]]$colors <- list()
    }
  }

  scheme
}

#' Merge user overrides into the default colour vector.
#' `section` accepts "profiles" plus the retired aliases "node_types" /
#' "hardware" — all resolve through the same read-compat chain and return
#' canonically-named colours.
cops_load_named_colors <- function(section, defaults, cfg = COPS_CLUSTERS_CFG) {
  if (identical(section, "hardware")) section <- "profiles"
  if (!is.null(cfg$color_scheme)) {
    for (key in if (identical(section, "profiles"))
                COPS_COLOR_PROFILE_READ_KEYS else section) {
      stored <- tryCatch(cfg$color_scheme[[key]]$colors,
                         error = function(e) NULL)
      if (!is.null(stored) && length(stored) > 0) {
        if (identical(section, "profiles"))
          stored <- cops_profile_colors_normalize(stored)
        res <- defaults
        for (nm in names(stored)) {
          v <- as.character(stored[[nm]])[1]
          if (is.character(v) && nzchar(v)) res[[nm]] <- v
        }
        return(res)
      }
    }
  }

  # Legacy fallback for configs without color_scheme.
  legacy <- if (identical(section, "profiles"))
    cfg$colors$hardware else cfg$colors[[section]]
  if (!is.null(legacy) && length(legacy) > 0) {
    if (identical(section, "profiles"))
      legacy <- cops_profile_colors_normalize(legacy)
    res <- defaults
    for (nm in names(legacy)) {
      v <- as.character(legacy[[nm]])[1]
      if (is.character(v) && nzchar(v)) res[[nm]] <- v
    }
    return(res)
  }
  defaults
}

#' Save the color scheme into the cluster config.  Writes the canonical
#' `color_scheme$profiles` key only — legacy `node_types`/`colors$hardware`
#' are stripped so the new structure is the single source.
cops_save_color_scheme <- function(cfg, scheme) {
  if (is.null(cfg) || !is.list(cfg)) cfg <- list()
  if (is.list(scheme)) {
    # Canonicalize a caller-supplied scheme: profiles colors normalize and
    # the retired section key never persists.
    if (is.list(scheme$profiles)) {
      scheme$profiles$colors <- cops_profile_colors_normalize(
        scheme$profiles$colors)
      for (nm in names(COPS_PROFILE_DEFAULTS)) {
        if (is.null(scheme$profiles$colors[[nm]]))
          scheme$profiles$colors[[nm]] <- COPS_PROFILE_DEFAULTS[[nm]]
      }
    }
    scheme$node_types <- NULL
  }
  cfg$color_scheme <- scheme
  # Remove the old flat keys so the new structure is the single source.
  if (!is.null(cfg$colors)) {
    cfg$colors$slurm    <- NULL
    cfg$colors$health   <- NULL
    cfg$colors$hardware <- NULL
  }
  cfg
}

#' Refresh the runtime colour globals after a config load/save.
cops_refresh_color_globals <- function(cfg) {
  scheme <- cops_load_color_scheme(cfg)
  COPS_COLOR_SCHEME <<- scheme
  COPS_SLURM_COLOURS    <<- cops_load_named_colors("slurm", COPS_SLURM_DEFAULTS, cfg)
  COPS_HEALTH_COLOURS   <<- cops_load_named_colors("health", COPS_HEALTH_DEFAULTS, cfg)
  COPS_PROFILE_COLOURS  <<- cops_load_named_colors("profiles", COPS_PROFILE_DEFAULTS, cfg)
  COPS_TYPE_COLOURS     <<- COPS_PROFILE_COLOURS
  COPS_METRIC_THEMES    <<- scheme$metrics
  # clear the metric cache so palette changes take effect immediately
  rm(list = ls(envir = COPS_METRIC_PALETTE_CACHE), envir = COPS_METRIC_PALETTE_CACHE)
  invisible(scheme)
}

# --- Debug logging -----------------------------------------------------------
#
# Theme state changes are hard to trace because they cross Shiny reactive
# values, the colour engine, the browser DOM and JavaScript custom message
# handlers.  Set options(cops.debug.theme = TRUE) to see the flow.
cops_theme_log <- function(...) {
  if (isTRUE(getOption("cops.debug.theme"))) {
    message(paste0("[COPS][theme] ", ...))
  }
}

# --- Global runtime colour state ---------------------------------------------

COPS_COLOR_SCHEME <- cops_load_color_scheme(COPS_CLUSTERS_CFG)
COPS_SLURM_COLOURS    <- cops_load_named_colors("slurm", COPS_SLURM_DEFAULTS, COPS_CLUSTERS_CFG)
COPS_HEALTH_COLOURS   <- cops_load_named_colors("health", COPS_HEALTH_DEFAULTS, COPS_CLUSTERS_CFG)
COPS_PROFILE_COLOURS  <- cops_load_named_colors("profiles", COPS_PROFILE_DEFAULTS, COPS_CLUSTERS_CFG)
#' @deprecated Use COPS_PROFILE_COLOURS.
COPS_TYPE_COLOURS     <- COPS_PROFILE_COLOURS
COPS_METRIC_THEMES    <- COPS_COLOR_SCHEME$metrics

#' Colour for an asset profile (gpu, cpu, network, ...).  The value is
#' normalized first so legacy aliases (`compute`, `vm_guest`, `rack-pdu`)
#' resolve onto their canonical colour; unmapped profiles fall back to the
#' neutral unknown colour.  Used for rack slot borders, the rack legend and
#' PDF export.
cops_profile_color <- function(profile) {
  t <- cops_profile_normalize(profile)
  if (!nzchar(t) || identical(t, "auto") ||
      !(t %in% names(COPS_PROFILE_COLOURS))) {
    return(COPS_PROFILE_UNKNOWN_COLOR)
  }
  COPS_PROFILE_COLOURS[[t]]
}

#' @deprecated Use cops_profile_color().
cops_type_color <- function(node_type) cops_profile_color(node_type)

#' The full active profile palette (canonical names only).
cops_profile_palette_active <- function() COPS_PROFILE_COLOURS
