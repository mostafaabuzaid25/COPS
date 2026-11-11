# Regenerating COPS Infographics

COPS documentation uses **native SVG**. Mermaid is intentionally not part of the
repository or documentation build.

## Rules

- Do not add `.mmd` files or Mermaid fenced blocks.
- Published files live one level up in `docs/infographics/`.
- Prefer small Graphviz `.dot` sources for graph-style figures or direct native
  SVG for diagrams whose layout is easier to maintain by hand.
- Keep the published SVG filename stable when replacing a figure; the internal
  Documentation Center serves this directory at `/documentation-assets/` and
  existing Markdown links will immediately resolve to the replacement asset.
- Every SVG should include a useful `<title>` and `<desc>` and use text labels in
  addition to color.
- Never include live credentials, tokens, private addresses, or user data.

## Graphviz sources

Existing `.dot` files in this directory can be rendered with Graphviz:

```bash
cd /opt/COPS/docs/infographics/regenerate
for f in *.dot; do
  dot -Tsvg "$f" -o "../${f%.dot}.svg"
done
```

Before replacing a published file, verify that its labels still match the
runtime documented in `docs/data-acquisition.md`:

- node telemetry: HTTP → node `cops-exporter`; Linux commands run locally;
- Slurm: HTTP → head-node exporter; Slurm CLI runs locally on the head;
- hardware telemetry: agent `GET /api/v1/hardware/*` → OS-native sources
  only; BMC data → management-side FreeIPMI OOB collection
  (`bin/cops-oob-collect` → bound BMC endpoints);
- chassis power mutation: OOB control plane only — `cops_oob_exec` →
  `ipmipower` over remote IPMI 2.0 LAN; the agent
  `POST /api/v1/hardware/power` endpoint is retired;
- SSH: interactive/bootstrap/custom-rule/explicit-legacy use only;
- switches/PDUs/UPSs: dedicated management-side SNMP collector
  (`bin/cops-snmp-poll` + `R/services/snmp_service.R`).

## Validation

After changing figures, run the documentation tests and verify image references:

```bash
Rscript --vanilla tests/test-docs.R
Rscript --vanilla tests/test-docs-ui.R
Rscript --vanilla tests/test-docs-security.R
Rscript --vanilla tests/test-public-docs.R
```

The repository should contain no `.mmd` files after the change.

## Documentation flowchart models

`flowcharts.json` owns the nodes, labeled relationships and document references
for the 23 native flowcharts converted from text-only images or fenced diagrams.
The standalone renderer has no browser, Graphviz or Mermaid dependency:

```bash
python3 docs/infographics/regenerate/generate_flowcharts.py
python3 docs/infographics/regenerate/generate_flowcharts.py --check
python3 tests/test_docs_flowcharts.py
```

Every model produces a light SVG and a `-dark.svg` sibling at the same published
asset path. Node text and relationship labels are preserved in accessible titles
and descriptions. Commands and data/schema examples remain code, not diagrams.

The renderer also supplies deterministic standalone paint definitions for older
exported color figures. Those figures retain their existing geometry; grid paths
have no fill, security groups have an explicit theme fill, and each SVG carries
its own theme and background. They no longer depend on the interactive viewer's
page stylesheet. The repair is idempotent and checked with `--check`.

Nested engineering guides use repository-relative `../infographics/` links;
the documentation Markdown preparation maps these to the same published static
asset route as root-level guides. Keep both image and full-size links valid.


## Reader cache refresh

`cops_doc_prepare_markdown()` versions image and full-size URLs from the content
of both theme siblings. `cops_docs_build_public_site()` fingerprints renderer
source and published SVGs as well as Markdown, so a diagram-only change rebuilds
cached public articles. Verify both boundaries after changing an asset:

```bash
Rscript --vanilla tests/test-docs-ui.R
Rscript --vanilla tests/test-docs-asset-cache.R
```
