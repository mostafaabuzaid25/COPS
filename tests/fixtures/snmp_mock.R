# tests/fixtures/snmp_mock.R — test-only SNMP exec double.
#
# Production code has NO environment-controlled mock path: the production
# boundary cops_snmp_exec() always shells out to Net-SNMP.  Tests inject a
# deterministic double explicitly through the `exec_fn` parameter:
#
#   cops_snmp_exec(asset, "get", oids, cred = cred,
#                  exec_fn = cops_test_snmp_exec(mock_dir))
#
# `dir` contains canned-output files named by operation:
#   get.txt, getnext.txt, bulkwalk.txt
# Each line is `OID VALUE` (the same `snmp* -Oqn` output shape the real
# parser consumes).  A first line of `FAIL` forces an error result; a
# missing file returns a mock_missing failure.

cops_test_snmp_exec <- function(dir) {
  force(dir)
  function(cmd) {
    op <- if (grepl("snmpbulkwalk", cmd)) "bulkwalk"
          else if (grepl("snmpgetnext", cmd)) "getnext"
          else if (grepl("snmpget", cmd)) "get"
          else "unknown"
    f <- file.path(dir, paste0(op, ".txt"))
    if (!file.exists(f)) {
      return(list(ok = FALSE, stdout = "", stderr = "mock_missing"))
    }
    lines <- readLines(f, warn = FALSE)
    if (length(lines) && identical(lines[1], "FAIL")) {
      return(list(ok = FALSE, stdout = "", stderr = "mock_failure"))
    }
    list(ok = TRUE, stdout = paste(lines, collapse = "\n"), stderr = "")
  }
}
