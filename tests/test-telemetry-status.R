#!/usr/bin/env Rscript
# Telemetry status contract: agent utilization beats IPMI SDR, missing
# readings stay honest (null/warming_up/error/stale — never a fabricated 0).

repo <- getwd()
tmp <- tempfile("cops-telemetry-test-")
dir.create(tmp, recursive = TRUE)
Sys.setenv(COPS_COLLECTION_DIR = file.path(tmp, "collection"),
           COPS_RACKS = file.path(tmp, "racks.csv"),
           COPS_AGENT_REGISTRY = file.path(tmp, "agent-registry.sqlite"),
           COPS_BASE = repo)

suppressPackageStartupMessages(library(shiny))
source(file.path(repo, "R", "site.R"))
source(file.path(repo, "R", "utils.R"))
source(file.path(repo, "R", "api_client.R"))
source(file.path(repo, "R", "ssh.R"))
source(file.path(repo, "R", "profile_registry.R"))
source(file.path(repo, "R", "color_scheme.R"))
source(file.path(repo, "R", "ui_components.R"))
source(file.path(repo, "R", "collect.R"))
source(file.path(repo, "R", "node_ui.R"))

dir.create(COPS_SSH_DIR, recursive = TRUE, showWarnings = FALSE)
dir.create(COPS_IPMI_DIR, recursive = TRUE, showWarnings = FALSE)

expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) stop(message, ": got ", deparse(actual),
                                         ", expected ", deparse(expected), call. = FALSE)
}

NOW <- "2026-10-22T12:00:00Z"

sdr_cpu <- paste(
  "CPU Usage        | 55 percent        | ok",
  "MEM Usage        | 61 percent        | ok",
  "Temp             | 42 degrees C      | ok",
  sep = "\n")

mk_merged <- function(utilization = NULL, sdr_raw = "",
                      ssh_state = "collected", ipmi_state = "collected") {
  list(
    power = "on",
    bmc = list(), os = list(), hardware = list(),
    sensors = list(temperatures = list()),
    sdr = list(raw = sdr_raw),
    utilization = utilization,
    modes = list(),
    sources = list(
      ipmi = list(state = ipmi_state, collected_at = NOW),
      ssh = list(state = ssh_state, collected_at = NOW),
      slurm = list(state = "missing")
    )
  )
}

derive <- function(merged, ssh_current = TRUE, ipmi_current = TRUE) {
  cops_derive_node_metrics(merged, slurm = list(),
                           ipmi_current = ipmi_current,
                           ssh_current = ssh_current,
                           slurm_current = FALSE)
}

agent_block <- function(cpu = NULL, mem = NULL, status = "ok", warmup = FALSE) {
  list(cpu_utilization_pct = cpu,
       memory_used_pct = mem,
       sampled_at = NOW,
       warmup = warmup,
       cpu_status = status)
}

# --- 1. Agent utilization wins over IPMI SDR --------------------------------

m <- derive(mk_merged(
  utilization = agent_block(cpu = 42.5, mem = 33.0),
  sdr_raw = sdr_cpu))
expect_equal(m$os$cpu_pct$value, 42.5,
             "agent /proc/stat delta must win over the SDR reading")
expect_equal(m$os$cpu_pct$status, "ok", "agent cpu status ok")
expect_equal(m$os$cpu_pct$source, "agent", "agent cpu source tagged agent")
expect_equal(m$os$memory_pct$value, 33.0,
             "agent memory_used_pct must win over SDR MEM Usage")
expect_equal(m$os$memory_pct$source, "agent", "agent memory source tagged agent")
expect_equal(m$modes$cpu$source, "agent",
             "modes$cpu credits the agent when it supplies the reading")
expect_equal(m$modes$cpu$status, "ok", "modes$cpu ok with agent reading")
expect(grepl("42.5", m$modes$cpu$label, fixed = TRUE),
       "modes$cpu label carries the agent percentage")

# --- 2. SDR fallback when the agent block is absent -------------------------

m <- derive(mk_merged(utilization = NULL, sdr_raw = sdr_cpu))
expect_equal(m$os$cpu_pct$value, 55,
             "SDR CPU Usage remains the fallback when no agent block exists")
expect_equal(m$os$memory_pct$value, 61,
             "SDR MEM Usage remains the fallback when no agent block exists")
expect_equal(m$modes$cpu$source, "ipmi_sdr",
             "modes$cpu credits ipmi_sdr when SDR supplies the reading")

# --- 3. Missing agent block + no SDR -> not_collected, never 0 --------------

m <- derive(mk_merged(utilization = NULL, sdr_raw = ""))
expect(is.null(m$os$cpu_pct$value), "missing cpu stays NULL, not 0")
expect_equal(m$os$cpu_pct$status, "not_collected",
             "missing cpu is honestly not_collected")
expect(!identical(m$os$cpu_pct$value, 0), "no fabricated zero")
expect_equal(m$os$memory_pct$status, "not_collected",
             "missing memory is honestly not_collected")

# --- 4. Warmup propagates ----------------------------------------------------

m <- derive(mk_merged(
  utilization = agent_block(status = "warming_up", warmup = TRUE)))
expect_equal(m$os$cpu_pct$status, "warming_up",
             "first-sample window propagates as warming_up, not 0")
expect(is.null(m$os$cpu_pct$value), "warmup carries no value")
expect_equal(m$os$cpu_pct$source, "agent", "warmup envelope tagged agent")
expect_equal(m$modes$cpu$status, "warming_up",
             "modes$cpu reports warming_up")

# --- 5. Agent error propagates; SDR still wins when present -----------------

m <- derive(mk_merged(utilization = agent_block(status = "error")))
expect_equal(m$os$cpu_pct$status, "error",
             "collector failure surfaces as error, not 0")
expect(is.null(m$os$cpu_pct$value), "error carries no value")

m <- derive(mk_merged(utilization = agent_block(status = "error"),
                      sdr_raw = sdr_cpu))
expect_equal(m$os$cpu_pct$value, 55,
             "SDR wins when the agent block only reports an error")

# --- 6. Stale OS record: finite agent reading ages into stale ---------------

m <- derive(mk_merged(utilization = agent_block(cpu = 42.5, mem = 33.0),
                      ssh_state = "stale", sdr_raw = sdr_cpu),
            ssh_current = FALSE)
expect_equal(m$os$cpu_pct$value, 55,
             "current SDR beats a stale agent reading")
m <- derive(mk_merged(utilization = agent_block(cpu = 42.5),
                      ssh_state = "stale"),
            ssh_current = FALSE)
expect_equal(m$os$cpu_pct$status, "stale",
             "finite agent reading on a stale record reports stale, not ok")
expect(is.null(m$os$cpu_pct$value), "stale envelope does not re-pretend ok")

# --- 7. Raw payload -> ssh record propagation --------------------------------

raw_payload <- list(
  hostname = "node-a",
  collected_at = NOW,
  profile = "cpu",
  ipmi = list(bmc_ip = "local", credential_profile = "open",
              power = "on", power_status = 0L,
              power_stdout_b64 = jsonlite::base64_enc(charToRaw("Chassis Power is on")),
              power_stderr_b64 = "",
              sdr_status = 0L,
              sdr_stdout_b64 = jsonlite::base64_enc(charToRaw(sdr_cpu)),
              sdr_stderr_b64 = "",
              sensors_status = 0L, sensors_stdout_b64 = "", sensors_stderr_b64 = "",
              fru_status = 0L, fru_stdout_b64 = "", fru_stderr_b64 = "",
              sel_status = 0L, sel_stdout_b64 = "", sel_stderr_b64 = "",
              mc_info_status = 0L, mc_info_stdout_b64 = "", mc_info_stderr_b64 = "",
              dcmi_power_status = 0L, dcmi_power_stdout_b64 = "",
              dcmi_power_stderr_b64 = "",
              psu_status = 0L, psu_stdout_b64 = "", psu_stderr_b64 = ""),
  ssh = list(status = 1L, stdout_b64 = "",
             stderr_b64 = jsonlite::base64_enc(charToRaw("boom")),
             fallback = FALSE, skipped = FALSE,
             ssh_status = "not_attempted", target = "node-a"),
  utilization = agent_block(cpu = 12.5, mem = 20.0),
  cpu_status = "ok")
raw_path <- file.path(tmp, "node-a.json")
jsonlite::write_json(raw_payload, raw_path, auto_unbox = TRUE, null = "null")
res <- cops_process_raw_node_file(raw_path, inventory_users = list())
ssh_rec <- cops_read_ssh("node-a")
expect(!is.null(ssh_rec$utilization),
       "agent utilization block must land on the stored OS record")
expect_equal(ssh_rec$utilization$cpu_utilization_pct, 12.5,
             "stored utilization carries the agent CPU delta")
expect_equal(ssh_rec$utilization$cpu_status, "ok",
             "stored utilization carries cpu_status")

# --- 8. cops_metric_display mapping ------------------------------------------

expect_equal(cops_metric_display(NULL)$status, "null",
             "NULL entry displays null")
expect_equal(cops_metric_display(NULL)$label, "--",
             "NULL entry displays --")
d <- cops_metric_display(list(value = 25, status = "ok", unit = "percent"),
                         now = as.POSIXct("2026-10-22 12:00:00", tz = "UTC"))
expect_equal(d$status, "ok", "finite ok envelope displays ok")
expect_equal(d$value, 25, "ok display keeps the reading")
d <- cops_metric_display(list(value = NULL, status = "warming_up"),
                         now = as.POSIXct("2026-10-22 12:00:00", tz = "UTC"))
expect_equal(d$status, "warming_up", "warming_up maps to warming_up")
expect_equal(d$label, "WARMUP", "warming_up label is WARMUP")
d <- cops_metric_display(list(value = NULL, status = "error"),
                         now = as.POSIXct("2026-10-22 12:00:00", tz = "UTC"))
expect_equal(d$status, "error", "error maps to error")
expect_equal(d$label, "ERROR", "error label is ERROR")
d <- cops_metric_display(list(value = 30, status = "stale"),
                         now = as.POSIXct("2026-10-22 12:00:00", tz = "UTC"))
expect_equal(d$status, "stale", "stale maps to stale")
expect_equal(d$label, "STALE", "stale label is STALE")
d <- cops_metric_display(list(value = NULL, status = "not_collected"),
                         now = as.POSIXct("2026-10-22 12:00:00", tz = "UTC"))
expect_equal(d$status, "null", "not_collected normalizes to null")
# ok evidence older than the freshness window is stale, not current.
old <- "2026-10-22T11:00:00Z"
d <- cops_metric_display(list(value = 88, status = "ok", unit = "percent",
                              collected_at = old),
                         now = as.POSIXct("2026-10-22 12:00:00", tz = "UTC"),
                         stale_after = 120)
expect_equal(d$status, "stale", "old ok evidence displays stale")
# Fresh ok evidence stays ok.
d <- cops_metric_display(list(value = 88, status = "ok", unit = "percent",
                              sampled_at = "2026-10-22T11:59:00Z"),
                         now = as.POSIXct("2026-10-22 12:00:00", tz = "UTC"),
                         stale_after = 120)
expect_equal(d$status, "ok", "fresh ok evidence stays ok")

# --- 9. Node drawer: no fake "0%" for missing/warmup CPU --------------------

drawer_node <- function(cpu_env, mem_env) {
  list(os = list(cpu_pct = cpu_env, memory_pct = mem_env, ncpu = list(
         value = 8, status = "ok"),
         memory_total_mb = list(status = "not_collected"),
         memory_available_mb = list(status = "not_collected"),
         load_1 = list(status = "not_collected"),
         load_5 = list(status = "not_collected"),
         load_15 = list(status = "not_collected")),
       bmc = list(cpu_temp_max_c = list(status = "not_collected")),
       hardware = list(cpu_model = "Test CPU"))
}

html <- as.character(cops_cpu_diagram(
  drawer_node(list(value = NULL, status = "not_collected"),
              list(value = NULL, status = "not_collected"))))
# A fake zero would appear as a *value* (Util: 0.0% / >0.0%<); the empty
# bar's width:0.0% CSS is honest geometry, not a measurement.
expect(!grepl("Util: 0", html, fixed = TRUE) &&
       !grepl(">0.0%<", html, fixed = TRUE),
       "missing CPU must not render a fake 0% in the diagram")
expect(grepl("--", html, fixed = TRUE),
       "missing CPU renders -- in the diagram")

html <- as.character(cops_cpu_diagram(
  drawer_node(list(value = NULL, status = "warming_up", source = "agent"),
              list(value = NULL, status = "not_collected"))))
expect(grepl("WARMUP", html, fixed = TRUE),
       "warmup CPU renders WARMUP in the diagram")
expect(!grepl("Util: 0", html, fixed = TRUE) &&
       !grepl(">0.0%<", html, fixed = TRUE),
       "warmup CPU must not render a fake 0%")

html <- as.character(cops_cpu_diagram(
  drawer_node(list(value = 0, status = "ok", unit = "percent",
                   source = "agent"),
              list(value = NULL, status = "not_collected"))))
expect(grepl("Util: 0.0%", html, fixed = TRUE) &&
       grepl(">0.0%<", html, fixed = TRUE),
       "a GENUINE 0% reading still renders 0% — only fabrications are gone")

html <- as.character(cops_metric_progress(
  list(value = NULL, status = "warming_up", source = "agent"),
  max_value = 100, unit = "percent", mode = "cpu"))
expect(grepl("WARMUP", html, fixed = TRUE),
       "metric progress renders WARMUP for the warmup envelope")
expect(!grepl(">0.0%<", html, fixed = TRUE),
       "metric progress never draws a zero bar for warmup")
html <- as.character(cops_metric_progress(
  list(value = 42.5, status = "ok", unit = "percent", source = "agent"),
  max_value = 100, unit = "percent", mode = "cpu"))
expect(grepl("42.5%", html, fixed = TRUE),
       "metric progress renders the real agent percentage")

# --- 10. Dead SDR zero yields to free(1) counters ----------------------------

# 145 fleet nodes carried a real recorded memory_pct=0: Dell's iDRAC
# publishes "MEM Usage | 0 percent" while the free(1) counters collected
# beside it prove real utilization (total 2063751 / available 1927985
# -> ~6.6%).  Counter-derived OS memory outranks the chassis sensor.
hw_mem <- list(total = "2063751", free = "1927985", kind = "available")

m0 <- mk_merged(utilization = NULL,
                sdr_raw = "MEM Usage        | 0 percent         | ok")
m0$hardware$memory_mb <- hw_mem
m <- derive(m0)
expect(is.finite(m$os$memory_pct$value) && m$os$memory_pct$value > 5,
       "a dead SDR zero never beats the OS counters")
expect(abs(m$os$memory_pct$value - 6.58) < 0.5,
       "counter-derived memory_pct ~= (total-available)/total*100")
expect_equal(m$os$memory_pct$status, "ok",
             "counter-derived envelope reports ok")

# Counters outrank even a live SDR reading — they are the same
# MemAvailable formula the agent reports, on the OS's own books.
m0 <- mk_merged(utilization = NULL, sdr_raw = sdr_cpu)  # SDR says 61%
m0$hardware$memory_mb <- hw_mem
m <- derive(m0)
expect(abs(m$os$memory_pct$value - 6.58) < 0.5,
       "OS counters outrank a live SDR reading too")

# No counters and an undisputed SDR 0 — an honest zero stays a zero.
m <- derive(mk_merged(utilization = NULL,
                      sdr_raw = "MEM Usage        | 0 percent         | ok"))
expect_equal(m$os$memory_pct$value, 0,
             "a zero nothing disproves remains an honest report")

# Stale OS record: counters age out with it — a live SDR reading wins.
m0 <- mk_merged(utilization = NULL, sdr_raw = sdr_cpu, ssh_state = "stale")
m0$hardware$memory_mb <- hw_mem
m <- derive(m0, ssh_current = FALSE)
expect_equal(m$os$memory_pct$value, 61,
             "stale counters never beat a current SDR reading")

# Bounds: available > total clamps to 0; missing counters stay unavailable.
m0 <- mk_merged(utilization = NULL, sdr_raw = "")
m0$hardware$memory_mb <- list(total = "100", free = "120", kind = "available")
m <- derive(m0)
expect_equal(m$os$memory_pct$value, 0, "derived memory clamps at 0")
m0 <- mk_merged(utilization = NULL, sdr_raw = "")
m0$hardware$memory_mb <- list(total = "0", free = "0", kind = "available")
m <- derive(m0)
expect_equal(m$os$memory_pct$status, "not_collected",
             "a zero total never divides into a fake reading")

cat("telemetry status tests: OK\n")
