(function () {
  "use strict";

  function normalized(value) {
    return String(value || "").trim().toLowerCase();
  }

  window.copsIssueFilterTable = function () {
    var table = document.getElementById("cops-issues-table");
    if (!table) return;
    var queryInput = document.getElementById("cops_issues_search");
    var severityInput = document.getElementById("cops_issues_severity");
    var query = normalized(queryInput && queryInput.value);
    var severity = normalized(severityInput && severityInput.value);
    var rows = table.querySelectorAll("tbody tr.cops-hardware-row");
    var visible = 0;

    Array.prototype.forEach.call(rows, function (row) {
      var matchesSeverity = !severity || normalized(row.dataset.severity) === severity;
      var matchesQuery = !query || normalized(row.dataset.search).indexOf(query) !== -1;
      var show = matchesSeverity && matchesQuery;
      row.hidden = !show;
      if (show) visible += 1;
    });

    var counter = document.getElementById("cops_issues_visible_count");
    if (counter) counter.textContent = visible.toLocaleString() + " visible";
    var empty = document.getElementById("cops_issues_filter_empty");
    if (empty) empty.hidden = visible !== 0;
  };

  window.copsIssueResetFilters = function () {
    var queryInput = document.getElementById("cops_issues_search");
    var severityInput = document.getElementById("cops_issues_severity");
    if (queryInput) queryInput.value = "";
    if (severityInput) severityInput.value = "";
    window.copsIssueFilterTable();
    if (queryInput) queryInput.focus();
  };
})();
