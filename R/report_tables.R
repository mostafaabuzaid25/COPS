

ksl_table_lifecycle_summary <- function(nodes_dt, caption = NULL) {
  if (nrow(nodes_dt) == 0) return(div(class = "ksl-report-empty", "No lifecycle data."))
  d <- as.data.frame(table(nodes_dt$retirement_class), stringsAsFactors = FALSE)
  names(d) <- c("Class", "Nodes")
  d <- d[order(-d$Nodes), ]
  .ksl_make_table(reactable(d, sortable = TRUE, pagination = FALSE), caption)
}

ksl_table_lifecycle_nodes <- function(nodes_dt, caption = NULL) {
  if (nrow(nodes_dt) == 0) return(div(class = "ksl-report-empty", "No nodes."))
  cols <- c("hostname", "cluster", "rack", "type", "cpu_model", "gpu_models",
            "evaluation_score", "retirement_class", "retirement_confidence",
            "primary_review_category", "compute_per_watt")
  cols <- cols[cols %in% names(nodes_dt)]
  d <- as.data.frame(nodes_dt[, ..cols])
  tbl <- reactable(d, searchable = TRUE, filterable = TRUE, sortable = TRUE,
            pagination = TRUE, defaultPageSize = 5,
            columns = list(
              evaluation_score = colDef(name = "Score", minWidth = 80),
              retirement_class = colDef(name = "Class", minWidth = 120),
              retirement_confidence = colDef(name = "Confidence", minWidth = 90),
              primary_review_category = colDef(name = "Primary Review", minWidth = 140)
            ),
            defaultColDef = colDef(align = "left", style = .ksl_wrap_text))
  .ksl_make_table(tbl, caption)
}
