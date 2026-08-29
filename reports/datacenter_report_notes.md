# Data Center Report working notes

## Source inventory

- Primary source: the COPS merged snapshot passed to `cops_report_render()`; production currently reads `/etc/cops-hpc-ops/collection/merged/all.json`.
- Collection domains: IPMI/BMC, SSH hardware and OS inventory, Slurm state/allocation/jobs, configured rack/type/cluster metadata, and evidence-backed COPS recommendations.
- External methodology references: Red Hat Enterprise Linux lifecycle and security-update policies; U.S. Department of Energy energy-efficient data-center design guide.
- Known absent decision data: purchase/manufacture date, warranty and support entitlement, acquisition/replacement cost, energy tariff, maintenance history/cost, service criticality/dependencies, and longitudinal telemetry.

## Report structure map

1. Technical summary: answer-first fleet and evidence findings.
2. Fleet architecture: source lineage and asset-scope definition.
3. Assignment-group profile: availability observations and capacity concentration.
4. Operational cross-section: descriptive statistics, cluster distributions and exploratory inference.
5. Findings and reachability: recommendation severity, rack concentration and collection health.
6. Lifecycle assessment: transparent score, sensitivity, confidence and validation gates.
7. Data quality: coverage denominators, observed defects and remediation.
8. Definitions, methodology, limitations, recommendations and further questions.
9. Summary appendix: hardware cohorts, rack distribution intervals and lifecycle-outcome intervals; exact node registers remain in COPS Inventory.

## Visual map

- Architecture flow: data lineage and downstream analytical products.
- Horizontal bars: asset composition, findings and lifecycle outcome counts.
- Stacked bars: power observations by assignment group and findings by rack.
- Faceted bars: observed CPU, memory and GPU capacity by assignment group.
- Boxplots: cross-sectional CPU, memory and Slurm-allocation distributions.
- Heatmap: rack-level power/SSH/BMC collection observations.
- Interval plot: median, interquartile range and bootstrap median interval.
- Scatterplot: lifecycle retention score versus current scheduler allocation, with sensitivity marker.

## Metric and modeling decisions

- Server retirement eligibility is limited to CPU, GPU, SMP, HEADNODE, STORAGE and legacy RDS assets. Infrastructure remains in fleet reporting but is never a retirement candidate.
- Repeated recommendation rows are grouped by severity and category with affected-asset counts and representative action text.
- Long rack and node registers are replaced by totals, weighted rates, medians and quartile intervals; exception candidates remain visible in the main lifecycle table.
- Missing values remain `NA`; lifecycle component weights are renormalized over observed evidence.
- Scores below 45% evidence completeness are reported as `Insufficient Evidence`.
- Lifecycle confidence is capped at `Moderate` because commercial and longitudinal inputs are absent.
- Current utilization and power are described as cross-sectional. No annual energy, remaining useful life, failure probability or causal claim is produced.
- BIOS release date is retained only as a firmware-date proxy, not server age.
- OS major version is retained only as a broad currency proxy, not entitlement or vulnerability status.
- Outliers use robust median/MAD scores. Cluster comparisons use Kruskal-Wallis tests and effect sizes; selected associations use Spearman correlation. Both test families use Benjamini-Hochberg adjustment.

## Omitted or deferred metrics

- PUE and facility energy: no facility-meter denominator or time interval.
- Annual energy/cost/carbon: no longitudinal power, tariff, PUE or emissions factor.
- Failure and remaining-life estimates: no incident, repair or survival history.
- Scheduler efficiency and demand adequacy: no queue wait, pending demand, backfill or historical allocation series.
- Retirement business case: no support/warranty, maintenance, migration, dependency or replacement-cost data.

## QA checklist

- Validate extraction against at least one CPU, GPU and infrastructure record.
- Confirm server/infrastructure cohort totals sum to the managed fleet.
- Confirm no duplicate merged column suffixes and no missing value becomes a lifecycle zero.
- Check every chart has a title, sample/scope context and adjacent interpretation.
- Render a self-contained HTML file and inspect summary, analytical, lifecycle, quality and appendix sections in a browser.
- Run `tests/test-report.R`, the repository verification set and `./bin/cops-sanity-check` before deployment.
