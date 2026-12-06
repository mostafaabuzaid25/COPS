#!/usr/bin/env Rscript
# Actual rack renderer contrast regression; all state/config paths are private.
repo <- normalizePath(getwd(), mustWork = TRUE)
work <- tempfile("cops-rack-foreground-"); dir.create(work)
Sys.setenv(COPS_DEV_INSTANCE = "1", COPS_APP_DIR = repo,
  COPS_CONFIG_DIR = file.path(work, "config"), COPS_SITE_CONFIG = file.path(work, "site.yml"),
  COPS_AUTH_DB = file.path(work, "auth.sqlite"), COPS_AUTH_RUNTIME_DB = file.path(work, "runtime.sqlite"),
  COPS_AGENT_REGISTRY = file.path(work, "registry.sqlite"), COPS_AUDIT_LOG = file.path(work, "audit.log"),
  COPS_RACKS = file.path(work, "racks.csv"), COPS_LIB_DIR = file.path(work, "lib"),
  COPS_AUTH_MODE_FILE = file.path(work, "auth-mode.json"),
  COPS_COLLECTION_FILE = file.path(work, "collection/merged/all.json"),
  COPS_LOG_DIR = file.path(work, "log"),
  COPS_COLLECTION_DIR = file.path(work, "collection"), COPS_CACHE_DIR = file.path(work, "cache"))
suppressPackageStartupMessages(library(shiny))
COPS_CLUSTERS_CFG <- list()
for (name in c("utils.R","site.R","startup_guard.R","profile_registry.R","display_labels.R",
               "color_scheme.R","ui_components.R","inventory.R","api_client.R",
               "rack_pdu.R","rack_config.R","rack_ui.R","admin_sections.R")) {
  source(file.path("R", name))
  if (identical(name,"startup_guard.R")) cops_fixture_guard()
}
checks <- list()
check <- function(name, ok, detail = "") {
  checks[[length(checks)+1L]] <<- list(name=name,ok=isTRUE(ok),detail=detail)
  cat(if(isTRUE(ok)) "PASS " else "FAIL ", name, if(nzchar(detail)) paste0(" — ",detail) else "", "\n",sep="")
}
colors <- c("#F03E3E","#777777","#808080","#FFD43B","#000000","#FFFFFF")
for (theme in setdiff(unname(COPS_CATEGORICAL_THEME_CHOICES),"custom"))
  for (section in c("slurm","health","profiles"))
    colors <- c(colors, unname(unlist(cops_categorical_palette(section,theme,NULL))))
colors <- unique(toupper(colors))
check("all shipped categorical palettes are exercised", length(colors)>50L)
ratios <- vapply(colors,function(bg) cops_admin_contrast_ratio(cops_slot_text_color(bg),bg),numeric(1))
check("every real palette foreground reaches AA", all(is.finite(ratios)&ratios>=4.5),
      paste(colors[ratios<4.5],collapse=","))
check("known red and mid-gray boundaries have readable actual foregrounds",
      all(vapply(c("#F03E3E","#777777","#808080"),function(bg)
        cops_admin_contrast_ratio(cops_slot_text_color(bg),bg)>=4.5,logical(1))))
check("malformed colors retain the existing safe fallback", identical(cops_slot_text_color("not-a-color"),"#fff"))
old_slurm <- COPS_SLURM_COLOURS; old_profiles <- COPS_PROFILE_COLOURS
cases <- lapply(seq_along(colors), function(i) {
  bg <- colors[[i]]
  COPS_SLURM_COLOURS[["DOWN"]] <<- bg
  COPS_PROFILE_COLOURS[["cpu"]] <<- bg
  hostname <- sprintf("contrast-source-%03d",i)
  node <- list(node=hostname,hostname=hostname,profile="cpu",
    bmc=list(power_state="on",status="ok"),
    slurm=list(state="DOWN",status="collected",active_jobs=0L),
    modes=list(slurm=list(status="ok",label="DOWN",source="slurm")))
  slot <- list(device=hostname,kind="server",is_origin=TRUE,is_server=TRUE,
               height=2L,ru=42L,node_class="cpu")
  list(name=hostname,color=bg,height=2L*COPS_UNIT_PX,
       html=as.character(cops_render_slot(slot,stats::setNames(list(node),hostname),"slurm","QA")))
})
COPS_SLURM_COLOURS <- old_slurm; COPS_PROFILE_COLOURS <- old_profiles
check("actual multi-RU slots retain physical height and delegated identity",
      all(vapply(cases,function(case) grepl(sprintf("height:%dpx",case$height),case$html,fixed=TRUE) &&
        grepl('data-cops-input="node_click"',case$html,fixed=TRUE) &&
        grepl(case$name,case$html,fixed=TRUE),logical(1))))
out <- file.path(repo,"tests/ui/results/mission-control-rack-contrast")
dir.create(out,recursive=TRUE,showWarnings=FALSE)
input <- file.path(work,"cases.json")
writeLines(as.character(jsonlite::toJSON(cases,auto_unbox=TRUE)),input)
status <- system2("node",c(shQuote(file.path(repo,"tests/ui/rack-foreground-contrast.js")),shQuote(input),shQuote(out)))
check("actual rendered slot CSS in both appearances and widths",identical(status,0L))
writeLines(as.character(jsonlite::toJSON(checks,auto_unbox=TRUE,pretty=TRUE)),file.path(out,"r-results.json"))
unlink(work,recursive=TRUE)
cat(sprintf("Rack foreground R regression: %d/%d passed\n",sum(vapply(checks,function(x)x$ok,logical(1))),length(checks)))
if(!all(vapply(checks,function(x)x$ok,logical(1))))quit(status=1L)
