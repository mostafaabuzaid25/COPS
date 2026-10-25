# Reports

> [← Back to README](../README.md)

COPS publishes two self-contained assessment products from the latest completed
merged snapshot. Reports summarize large registers into operating evidence;
they do not replace the row-level data in Racks, Clusters, Hardware Issues, or
Network Topology.

![Report center](infographics/report-center.svg)

## Report Center

Open **Config → Reports** (Administration Center → *Operations & Recovery →
Reports*; in the legacy Config tabset, the **Reports** tab). Each product card
shows readiness, generated time, and file size, with controls to:

- open the current HTML report;
- download the HTML report repeatedly;
- open the current PDF report;
- download the PDF report repeatedly.

Select **Regenerate Reports** to build both products from the latest completed
snapshot. Publication uses staging files and atomic replacement so users do not
receive a partially written report. Regeneration does not depend on keeping the
browser request open.

## Data Center Technical Assessment

The Data Center report includes:

- fleet, rack, hardware-type, and cluster totals;
- reachability, scheduler, health, capacity, thermal, power, memory, CPU, GPU,
  storage, and age distributions when supported;
- summarized intervals or distributions instead of unbounded raw tables;
- data-quality and evidence-coverage observations;
- conservative lifecycle and server-retirement screening;
- descriptive findings and explicit limitations.

Lifecycle classifications are screening signals. Validate every candidate
against longitudinal utilization, workload criticality, warranty/support,
energy, parts availability, migration cost, and owner approval before making a
retirement decision.

## Network Infrastructure Report

The Network report includes:

- domain and subnet overview;
- address-family, occupancy, and interface-state summaries;
- route and default-gateway evidence;
- BMC reachability and out-of-band coverage;
- prioritized network findings;
- bounded examples for large evidence registers.

Use **Network Topology** for the complete subnet, host, interface, route, and
finding tables. The report intentionally summarizes long tables to keep HTML
and PDF output readable.

## Data freshness and interpretation

The report generation time is not the age of every source. Review source
timestamps and freshness indicators in the report. A completed merge can still
contain stale or unavailable IPMI, SSH, or Slurm records.

Interpret values according to their evidence label:

| Label | Meaning |
|---|---|
| Live | Directly observed in the applicable source record |
| Derived | Calculated from one or more collected values |
| Inferred | Classified from indirect evidence |
| Stale | Older than the source freshness policy |
| Unavailable | Unsupported, missing, or not collected |

## Storage and publication

`COPS_REPORTS_DIR` must be writable by the report worker and readable by the
Shiny process. Stable published names are:

```text
COPS_Data_Center_Report_Latest.html
COPS_Data_Center_Report_Latest.pdf
COPS_Network_Report_Latest.html
COPS_Network_Report_Latest.pdf
```

Generated reports can contain infrastructure-sensitive data. Keep them outside
the repository, apply appropriate permissions and retention, and review them
before sharing.

## Troubleshooting

| Symptom | First checks |
|---|---|
| Report remains pending | Full collection status, reports directory permissions, report worker journal |
| HTML opens but PDF fails | Pandoc and PDF renderer availability, fonts, report journal |
| Download fails repeatedly | Published file existence/readability, frontend route, browser network log |
| Values appear incomplete | Source freshness, collector state, merged snapshot coverage |
| Lifecycle result looks aggressive | Evidence coverage, thresholds, workload and business context |

Run the report tests after implementation changes:

```bash
Rscript --vanilla tests/test-report.R
Rscript --vanilla tests/test-network-report.R
```

## Related documentation

- [User Guide](user-guide.md)
- [Feature Reference](feature-reference.md)
- [Data Flow](data-flow.md)
- [Collectors](collectors.md)
- [Network Topology](network-topology.md)
- [Configuration](configuration.md)
