#!/usr/bin/env Rscript
# Pure frontend renderer regression. Does not source/run the Shiny server.
# Optional argument: source tree to test (for the immutable before baseline).
args <- commandArgs(trailingOnly = TRUE)
test_repo <- normalizePath(getwd(), mustWork = TRUE)
source_repo <- if (length(args)) normalizePath(args[[1L]], mustWork = TRUE) else test_repo
scratch <- tempfile("cops-mcp-renderers-")
dir.create(scratch)
Sys.setenv(COPS_DEV_INSTANCE = "1", COPS_APP_DIR = source_repo,
           COPS_CONFIG_DIR = file.path(scratch, "config"),
           COPS_SITE_CONFIG = file.path(scratch, "site.yml"),
           COPS_AUTH_DB = file.path(scratch, "auth.sqlite"),
           COPS_AUTH_RUNTIME_DB = file.path(scratch, "runtime.sqlite"),
           COPS_AGENT_REGISTRY = file.path(scratch, "registry.sqlite"),
           COPS_AUDIT_LOG = file.path(scratch, "audit.log"),
           # racks_file is a writable site path — pin it into the scratch
           # workspace so the fixture guard passes even when source_repo is
           # the protected production tree (site.yml there pins
           # /opt/COPS/config/racks.csv).
           COPS_RACKS = file.path(scratch, "racks.csv"),
           # Same guard coverage for the remaining writable site-path keys —
           # unpinned, their defaults resolve under /var|/etc production roots.
           COPS_AUTH_MODE_FILE = file.path(scratch, "auth-mode.json"),
           COPS_COLLECTION_FILE = file.path(scratch, "collection/merged/all.json"),
           COPS_LOG_DIR = file.path(scratch, "log"),
           COPS_COLLECTION_DIR = file.path(scratch, "collection"),
           COPS_CACHE_DIR = file.path(scratch, "cache"),
           COPS_LIB_DIR = file.path(scratch, "lib"))
suppressPackageStartupMessages(library(shiny))
COPS_CLUSTERS_CFG <- list()
for (file in c("utils.R", "site.R", "startup_guard.R", "profile_registry.R",
               "display_labels.R", "color_scheme.R", "ui_components.R",
               "inventory.R", "api_client.R", "services/freeipmi_service.R",
               "topology_detail.R", "topology.R",
               "rack_pdu.R", "rack_config.R", "rack_ui.R", "admin_sections.R")) {
  source(file.path(source_repo, "R", file))
  if (identical(file, "startup_guard.R")) cops_fixture_guard()
}
results <- list()
check <- function(name, ok, detail = "") {
  results[[length(results) + 1L]] <<- list(name = name, ok = isTRUE(ok), detail = detail)
  cat(if (isTRUE(ok)) "PASS " else "FAIL ", name,
      if (nzchar(detail)) paste0(" — ", detail) else "", "\n", sep = "")
}

# Extract only the real output's renderUI expression from the parsed server.
# This prevents a copied implementation from masking a missing lexical input.
find_preview <- function(expr) {
  assignments <- Filter(function(part) is.call(part) &&
    identical(part[[1L]], as.name("<-")) && identical(part[[2L]], as.name("server")),
    as.list(expr))
  stopifnot(length(assignments) == 1L)
  server_body <- assignments[[1L]][[3L]][[3L]]
  outputs <- Filter(function(part) is.call(part) &&
    identical(part[[1L]], as.name("<-")) &&
    identical(paste(deparse(part[[2L]]), collapse = ""), "output$admin_contrast_preview"),
    as.list(server_body)[-1L])
  stopifnot(length(outputs) == 1L,
            identical(outputs[[1L]][[3L]][[1L]], as.name("renderUI")))
  outputs[[1L]][[3L]][[2L]]
}
body <- find_preview(parse(file.path(source_repo, "R", "app_server.R")))
check("real admin_contrast_preview render body located", !is.null(body))
sections <- c("slurm", "health", "profiles")
defaults <- list(slurm = COPS_SLURM_DEFAULTS, health = COPS_HEALTH_DEFAULTS,
                 profiles = COPS_PROFILE_DEFAULTS)
palettes <- lapply(seq_along(sections), function(i) {
  section <- sections[[i]]
  values <- sprintf("#%06X", as.integer((seq_along(defaults[[section]]) * 179123 + i * 1103221) %% 16777215))
  stats::setNames(as.list(values), names(defaults[[section]]))
})
names(palettes) <- sections
scope <- new.env(parent = .GlobalEnv)
scope$session_capability_cached <- function(cap) identical(cap, "*")
scope$config_reload <- function() invisible(NULL)
scope$cfg_color_preview_trigger <- function() invisible(NULL)
scope$cfg_color_state <- lapply(palettes, function(values) list(theme = "custom", colors = values))
preview <- tryCatch(eval(body, scope), error = function(error) {
  check("contrast renderer evaluates with all three configured palettes", FALSE, conditionMessage(error))
  NULL
})
if (!is.null(preview)) check("contrast renderer evaluates with all three configured palettes", TRUE)
expected_palettes <- lapply(sections, function(section) {
  palette <- cops_categorical_palette(section, "custom", palettes[[section]])
  list(section = section, chips = lapply(names(palette), function(key) {
    label <- if (identical(section, "profiles")) cops_profile_label(key) else cops_display_label(key)
    list(key = key, label = label, color = unname(palette[[key]]))
  }))
})

# Render every shipped categorical preset through the actual output body.
# Include mid-gray values where the canonical rack helper alone falls below AA.
contrast_cases <- lapply(setdiff(unname(COPS_CATEGORICAL_THEME_CHOICES), "custom"),
                         function(theme) list(name = theme, theme = theme, colors = palettes))
gray_colors <- c("#808080", "#777777", "#F03E3E", "#FFD43B", "#22D3EE", "#000000", "#FFFFFF")
gray_palettes <- lapply(defaults, function(values)
  stats::setNames(as.list(rep(gray_colors, length.out = length(values))), names(values)))
contrast_cases <- c(contrast_cases,
  list(list(name = "custom-source", theme = "custom", colors = palettes),
       list(name = "custom-aa-boundaries", theme = "custom", colors = gray_palettes)))
contrast_cases <- lapply(contrast_cases, function(case) {
  scope$cfg_color_state <- lapply(case$colors, function(values)
    list(theme = case$theme, colors = values))
  rendered <- eval(body, scope)
  expected <- lapply(sections, function(section) {
    palette <- cops_categorical_palette(section, case$theme, case$colors[[section]])
    list(section = section, chips = lapply(names(palette), function(key) {
      label <- if (identical(section, "profiles")) cops_profile_label(key) else cops_display_label(key)
      list(key = key, label = label, color = unname(palette[[key]]))
    }))
  })
  list(name = case$name, html = as.character(rendered), palettes = expected)
})
check("all shipped presets and representative custom palettes use the actual renderer",
      length(contrast_cases) == length(COPS_CATEGORICAL_THEME_CHOICES) + 1L)

# Legacy/custom files may contain malformed colors. A contrast calculation
# must never collapse the entire existing preview or rewrite that stored value.
invalid_palettes <- palettes
for (section in sections) invalid_palettes[[section]][[1L]] <- "not-a-color"
scope$cfg_color_state <- lapply(invalid_palettes, function(values)
  list(theme = "custom", colors = values))
invalid_preview <- tryCatch(as.character(eval(body, scope)), error = function(error) "")
check("malformed custom colors preserve the complete preview without renderer errors",
      nzchar(invalid_preview) &&
      lengths(regmatches(invalid_preview, gregexpr('BACKGROUND:NOT-A-COLOR;', toupper(invalid_preview),
                                                    fixed = TRUE))) == 6L &&
      all(vapply(expected_palettes, function(palette)
        all(vapply(palette$chips, function(chip) grepl(chip$label, invalid_preview, fixed = TRUE),
                   logical(1))), logical(1))))

# Generate a real layout from a bounded synthetic inventory. All subsequent
# expected components/labels/tooltips come from that layout, never copied SVG.
node <- list(hardware = list(manufacturer = "Dell", model = "PowerEdge R740",
                            serial = "fixture-topology-serial"),
             os = list(cpu_pct = list(value = 37.5, status = "ok", unit = "%")))
layout <- cops_build_layout(node)
svg <- cops_server_svg(layout)
svg_html <- as.character(svg)
check("topology SVG retains generated viewBox and fluid width",
      grepl(sprintf('viewBox="0 0 %s %s"', layout$W, layout$H), svg_html, fixed = TRUE) &&
      grepl('width="100%"', svg_html, fixed = TRUE))
check("topology SVG uses CSS auto height, not an invalid SVG length",
      !grepl('height="auto"', svg_html, fixed = TRUE) &&
      grepl('style="height:auto;min-width:', svg_html, fixed = TRUE))
non_title_components <- sum(vapply(layout$components,
  function(component) !identical(component$type, "title"), logical(1)))
check("interactive topology components retain metadata and gain keyboard semantics",
      lengths(regmatches(svg_html, gregexpr('role="button"', svg_html, fixed = TRUE))) == non_title_components &&
      lengths(regmatches(svg_html, gregexpr('tabindex="0"', svg_html, fixed = TRUE))) == non_title_components &&
      lengths(regmatches(svg_html, gregexpr('aria-label="', svg_html, fixed = TRUE))) == non_title_components)
static_svg <- if ("interactive" %in% names(formals(cops_server_svg))) {
  as.character(cops_server_svg(layout, interactive = FALSE))
} else as.character(cops_server_svg(layout))
check("read-only topology stays static without inert focusable component buttons",
      !grepl('role="button"', static_svg, fixed = TRUE) &&
      !grepl('tabindex="0"', static_svg, fixed = TRUE) &&
      grepl(sprintf('viewBox="0 0 %s %s"', layout$W, layout$H), static_svg, fixed = TRUE))
components <- lapply(seq_along(layout$components), function(i) {
  component <- layout$components[[i]]
  list(id = as.character(i), type = component$type,
       index = as.character(cops_or_num(component$idx, 0)),
       label = cops_or_empty(component$label, ""),
       tooltip = if (identical(component$type, "title")) NULL else as.character(component$tooltip))
})
# Render the six real authentication screens without executing any auth handler.
# Only the static cache fingerprint is stubbed; username validation is actual
# production code and no account lookup, password action or session is invoked.
auth_scope <- new.env(parent = .GlobalEnv)
auth_scope$cops_asset_version <- function(path) "renderer-fixture"
sys.source(file.path(source_repo, "R", "auth_identity.R"), envir = auth_scope)
sys.source(file.path(source_repo, "R", "auth_ui.R"), envir = auth_scope)
auth_screens <- list(
  unavailable = auth_scope$cops_auth_unavailable_ui(),
  cas = auth_scope$cops_login_ui("root", "cas"),
  local = auth_scope$cops_login_ui("root", "local"),
  first_time = auth_scope$cops_first_time_password_ui(),
  reset = auth_scope$cops_reset_ui(),
  password_change = auth_scope$cops_password_change_ui("fixture-user")
)
auth_screens <- lapply(names(auth_screens), function(name) {
  list(name = name, html = as.character(auth_screens[[name]]))
})
check("all six real authentication UI helpers render", length(auth_screens) == 6L)
check("authentication canvases use theme CSS without an inline white override",
      all(vapply(auth_screens, function(screen) {
        !grepl('class="cops-login-overlay" style="background:#ffffff;"',
               screen$html, fixed = TRUE)
      }, logical(1))))
# Compatibility renderer input is deliberately a noncanonical import file.
# It never invents a rack/bay in the actual registry-backed app fixture.
compat_path <- file.path(scratch, "noncanonical-pdu-compatibility.csv")
writeLines(c("hostname,rack,ru,height,profile,bmc_ip,bmc_user,bmc_check",
             "pdu-kh03-a,KH03,1.1,0,pdu,,,",
             "pdu-kh03-b,KH03,,0,pdu,,,"), compat_path)
compat_layout <- cops_load_local_racks(compat_path)
compat_data <- cops_merge_local_racks(list(nodes = list()), compat_layout)
compat_rack <- compat_data$racks$KH03
check("noncanonical unknown-bay compatibility retains explicit warning state",
      identical(compat_rack$pdu_bay_required, "pdu-kh03-b"))
check("noncanonical unknown PDU claims no rail while verified sibling retains bay",
      identical(compat_rack$pdu_slots[[1L]]$device, "pdu-kh03-a") &&
      !any(vapply(compat_rack$pdu_slots, function(slot)
        identical(slot$device, "pdu-kh03-b"), logical(1))))
compat_html <- as.character(cops_render_rack(compat_rack, list(), "overview",
                                            agent_states = list()))
expected <- list(palettes = expected_palettes, contrast_cases = contrast_cases,
                 svg = list(width = layout$W, height = layout$H, components = components),
                 auth = auth_screens,
                 pdu_compat = list(html = compat_html, unknown = "pdu-kh03-b",
                                   verified = "pdu-kh03-a", units = 42L),
                 bootstrap = system.file("www/shared/bootstrap/css/bootstrap.min.css", package = "shiny"))
html_path <- file.path(scratch, "renderers.html")
expected_path <- file.path(scratch, "expected.json")
writeLines(paste0('<!doctype html><html><head><meta charset="utf-8"></head><body>',
                  if (!is.null(preview)) as.character(preview) else '<div id="preview-error">Render failed</div>',
                  '<section id="generated-topology">', svg_html, '</section></body></html>'), html_path)
writeLines(as.character(jsonlite::toJSON(expected, auto_unbox = TRUE, null = "null")), expected_path)
phase <- if (identical(source_repo, test_repo)) "after" else "baseline"
out <- file.path(test_repo, "tests", "ui", "results", "mission-control-pro-theme",
                 paste0("renderers-", phase))
dir.create(out, recursive = TRUE, showWarnings = FALSE)
status <- system2("node", c(shQuote(file.path(test_repo, "tests", "ui", "mission-control-renderers.js")),
                            shQuote(html_path), shQuote(expected_path), shQuote(out), shQuote(source_repo)))
check("real-browser renderer integration", identical(status, 0L))
writeLines(as.character(jsonlite::toJSON(results, auto_unbox = TRUE, pretty = TRUE)),
           file.path(out, "r-results.json"))
unlink(scratch, recursive = TRUE)
passed <- sum(vapply(results, function(result) result$ok, logical(1)))
cat(sprintf("Mission Control R renderer regression: %d/%d passed\n", passed, length(results)))
if (passed != length(results)) quit(status = 1L)
