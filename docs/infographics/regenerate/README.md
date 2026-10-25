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
- hardware telemetry: agent `GET /api/v1/hardware/*` → OS-native + local
  out-of-band FreeIPMI collection on the management host;
- chassis power mutation: agent `POST /api/v1/hardware/power` — allowlisted,
  runs locally on the node; no management-side BMC transport exists;
- SSH: interactive/bootstrap/custom-rule/explicit-legacy use only;
- switches/PDUs/UPSs: SNMP provider is future work, not a current collector.

## Validation

After changing figures, run the documentation tests and verify image references:

```bash
Rscript --vanilla tests/test-docs.R
Rscript --vanilla tests/test-docs-ui.R
Rscript --vanilla tests/test-docs-security.R
Rscript --vanilla tests/test-public-docs.R
```

The repository should contain no `.mmd` files after the change.
