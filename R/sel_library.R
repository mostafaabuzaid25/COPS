# sel_library.R — IPMI SEL event interpretation library.
#
# Provides a local, offline knowledge base for IPMI System Event Log entries.
# No external APIs are used; all explanations are embedded in this file.

# Local knowledge base: ordered from most specific to most general.
# Each entry is a named list with pattern matching rules and an explanation.
cops_sel_knowledge <- list(
  # Thermal / fan events
  list(sensor = "Fan",            match = "^Fan .* (ok|non-critical|critical)",            severity = "Warning", explanation = "A cooling fan is reporting a non-ok status. Verify fan speed, inspect for obstructions, and check BMC thermal margin."),
  list(sensor = "Temp",           match = ".*upper critical going high",                  severity = "Critical", explanation = "A temperature sensor crossed its upper critical threshold. Verify airflow, clean heatsinks, and consider reducing workload."),
  list(sensor = "Temp",           match = ".*upper non-critical going high",              severity = "Warning", explanation = "A temperature sensor is above its warning threshold. Inspect airflow and inlet temperature."),
  list(sensor = "Temp",           match = ".*lower non-critical going low",               severity = "Warning", explanation = "A temperature sensor is below its warning threshold. Rare for CPUs; may indicate a failed sensor."),
  list(sensor = "Temp",           match = ".*",                                          severity = "Informational", explanation = "Temperature sensor reading. Monitor trends and thermal margin."),
  list(sensor = "Inlet Temp",     match = ".*",                                          severity = "Informational", explanation = "Inlet ambient temperature reading. Monitor trends and datacenter cooling."),
  list(sensor = "CPU\\d+ Temp",    match = ".*",                                          severity = "Informational", explanation = "CPU package or core temperature reading. Monitor against sustained load."),
  list(sensor = ".*Pwr.*",        match = ".*",                                          severity = "Informational", explanation = "Power supply or power reading. Verify redundancy and load balancing."),

  # Power/PSU events
  list(sensor = "Power Supply",   match = "(lost input power|power supply failure|presence|redundancy lost)", severity = "Critical", explanation = "A power supply event was detected. Verify AC input, PSU health, and redundancy configuration."),
  list(sensor = "Power Unit",     match = "redundancy lost",                             severity = "Critical", explanation = "Power redundancy has been lost. Replace or re-seat the failed PSU immediately."),
  list(sensor = "Power Unit",     match = "redundancy regained",                         severity = "Informational", explanation = "Power redundancy has been restored."),

  # Memory
  list(sensor = "Memory",         match = "(uncorrectable|correctable| ECC )",           severity = "Critical", explanation = "Memory ECC or failure event. Run a memory test and replace DIMMs if errors persist."),
  list(sensor = "Memory",         match = ".*",                                          severity = "Warning", explanation = "Memory-related event. Review DIMM logs and physical installation."),

  # Storage / drive events
  list(sensor = ".*Drive.*",      match = "(predictive failure|fault|critical)",         severity = "Critical", explanation = "A storage drive reported a predictive failure or fault. Back up data and replace the drive."),
  list(sensor = ".*Drive.*",      match = ".*",                                          severity = "Warning", explanation = "Drive-related event. Inspect RAID and SMART logs."),

  # System events
  list(sensor = "System Event",   match = "(OEM|watchdog)",                             severity = "Warning", explanation = "A vendor-specific or watchdog system event occurred. Review OEM documentation."),
  list(sensor = "System Event",   match = ".*",                                          severity = "Informational", explanation = "General system event. Review additional BMC logs for context."),
  list(sensor = "Event Logging Disabled SEL", match = "Log area reset/cleared",           severity = "Informational", explanation = "The SEL log area was reset or cleared. This is expected after an SEL clear operation."),
  list(sensor = ".*",             match = "Log area reset/cleared",                       severity = "Informational", explanation = "The SEL log area was reset or cleared. This is expected after an SEL clear operation."),

  # State/Asserted fallback
  list(sensor = "(.*)",           match = "Asserted",                                    severity = "Warning", explanation = "A sensor asserted an event. Inspect the named sensor and related hardware."),
  list(sensor = "(.*)",           match = "Deasserted",                                  severity = "Informational", explanation = "A previously asserted sensor event has cleared."),

  # Catch-all
  list(sensor = "(.*)",           match = "(.*)",                                        severity = "Informational", explanation = "No detailed interpretation available. Compare the sensor and description with vendor IPMI documentation.")
)

#' Look up an SEL event and return a structured interpretation.
#'
#' Returns a named list with:
#'   sensor, description, state, severity, explanation, action
cops_sel_lookup <- function(sensor, description, state) {
  if (is.null(sensor)) sensor <- ""
  if (is.null(description)) description <- ""
  if (is.null(state)) state <- ""

  sensor <- as.character(sensor)
  description <- as.character(description)
  state <- as.character(state)

  text <- paste(sensor, description, state, collapse = " ")

  for (rule in cops_sel_knowledge) {
    if (grepl(rule$sensor, sensor, perl = TRUE, ignore.case = TRUE) &&
        grepl(rule$match, text, perl = TRUE, ignore.case = TRUE)) {
      return(list(
        sensor = sensor,
        description = description,
        state = state,
        severity = rule$severity,
        explanation = rule$explanation,
        action = rule$explanation
      ))
    }
  }

  # Fallback should never happen because of catch-all, but keep safe.
  list(
    sensor = sensor,
    description = description,
    state = state,
    severity = "Informational",
    explanation = "No detailed interpretation available.",
    action = "Compare the sensor and description with vendor IPMI documentation."
  )
}

#' Determine SEL severity from sensor, description, and state.
cops_sel_severity <- function(sensor, description, state) {
  cops_sel_lookup(sensor, description, state)$severity
}

#' Apply the SEL library to a list of raw SEL events.
#'
#' Each event is a list/row with record_id, timestamp, sensor, description, state.
#' Returns the events with added `severity` and `explanation` fields.
cops_sel_enrich <- function(events) {
  if (is.data.frame(events)) {
    events$severity <- NA_character_
    events$explanation <- NA_character_
    for (i in seq_len(nrow(events))) {
      info <- cops_sel_lookup(events$sensor[i], events$description[i], events$state[i])
      events$severity[i] <- info$severity
      events$explanation[i] <- info$explanation
    }
    return(events)
  }

  lapply(events, function(e) {
    info <- cops_sel_lookup(e$sensor, e$description, e$state)
    e$severity <- info$severity
    e$explanation <- info$explanation
    e
  })
}
