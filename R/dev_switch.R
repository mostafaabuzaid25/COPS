# dev_switch.R — In-app development / debug mode switch.
#
# Adds a "Dev" sub-tab under Config that lets an authorized user toggle
# developer information without restarting the production instance.

#' UI for the Config > Dev tab.
ksl_dev_switch_ui <- function() {
  ksl_section(
    title = "Development Mode",
    div(class = "ksl-muted",
        "Toggle this to expose debug information for this browser session. ",
        "It does not change the server process; the separate dev instance on ",
        "port 3839 remains unchanged."),
    br(),
    checkboxInput("dev_mode", "Enable developer / debug mode", value = FALSE),
    br(),
    uiOutput("dev_mode_details")
  )
}

#' Build the dev-mode details panel.
ksl_dev_mode_details <- function() {
  env <- Sys.getenv("KSL_ENV", "production")
  snap <- "/etc/ksl-hpc-ops/collection/merged/all.json"
  snap_mtime <- if (file.exists(snap)) format(file.info(snap)$mtime, "%Y-%m-%dT%H:%M:%S%z") else "n/a"

  tagList(
    ksl_kv("Environment", env),
    ksl_kv("COPS version", COPS_VERSION),
    ksl_kv("Snapshot mtime", snap_mtime),
    ksl_kv("Working directory", getwd()),
    ksl_kv("R version", paste(R.version$major, R.version$minor, sep = ".")),
    hr(),
    p(strong("Local dev instance:")),
    a("http://127.0.0.1:3839/", href = "http://127.0.0.1:3839/", target = "_blank"),
    br(),
    tags$small(class = "ksl-muted",
               "Open this from the hpcmgmt1 console, or forward port 3839 locally.")
  )
}
