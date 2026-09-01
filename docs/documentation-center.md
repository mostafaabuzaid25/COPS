# Documentation Center

> [← Back to README](../README.md)

The in-application Documentation Center is the current, offline knowledge base
for COPS. It renders the same reviewed Markdown files published with the source
repository, so operators do not need a separate documentation server.

The shareable public site is available at `/documentation/` on the COPS HTTPS
host. It requires no COPS account and contains only the curated documentation
catalog. Individual guides have stable `?doc=<guide-id>` links. Operational
dashboards, configuration, reports, and runtime data remain behind normal COPS
authentication and authorization.

## Choose a starting point

| Goal | Start with |
|---|---|
| Understand what COPS is and why it was created | [About COPS](about-cops.md) |
| Learn the interface and normal workflows | [User Guide](user-guide.md) |
| Confirm whether a capability exists | [Feature Reference](feature-reference.md) |
| Resolve an operational symptom | [Troubleshooting](troubleshooting.md) |
| Deploy or reconfigure COPS | [Installation](installation.md) and [Configuration](configuration.md) |
| Review trust boundaries and access | [Security](security.md) and [Authentication](auth.md) |
| Understand data provenance | [Collectors](collectors.md) and [Data Flow](data-flow.md) |
| Generate or interpret an assessment | [Reports](reports.md) |

## Use the in-application reader

Open the main **Documentation** tab. The workspace provides:

- quick-start cards for the documentation map, User Guide, and Feature
  Reference;
- categorized navigation for operations, infrastructure, administration,
  engineering, and project material;
- local title, description, audience, keyword, and path search;
- an inline reader with document metadata and an **On this page** outline;
- working links between cataloged Markdown documents;
- responsive diagrams and horizontally scrollable tables;
- Markdown download and print controls.

Select **Public link** to open the unauthenticated site. Its **Copy link**
control preserves the selected guide in the URL.

Search filters the library without changing the open document. Select a result
to replace the reader content. Light and dark modes use the same application
theme tokens as the rest of COPS.

## Documentation scope

The library deliberately separates operational guides from implementation
history. The Documentation tab exposes current public material. Historical
review notes and regeneration sources can remain in the repository without
appearing as operating instructions.

The application reads documentation files only. It does not edit Markdown,
execute examples, or expose arbitrary repository paths through the browser.
Only the published infographic directory is registered as a static asset.

## Evidence language

COPS distinguishes evidence quality throughout the UI and documentation:

- **Live** — directly observed in the current source record.
- **Derived** — calculated from collected evidence.
- **Inferred** — classified from indirect evidence and labeled accordingly.
- **Stale** — valid source data older than its freshness policy.
- **Unavailable** — unsupported, missing, or not collected.

Do not turn a derived or inferred report signal into a hardware retirement,
power, or network-change decision without validating the underlying evidence.

## Markdown standards

Repository documentation must remain valid CommonMark with GitHub-style tables,
strikethrough, autolinks, and task lists. Every maintained document should:

1. contain exactly one level-one heading;
2. use ordered heading levels without jumping over a level;
3. place blank lines around headings, lists, tables, block quotes, and fenced
   code blocks;
4. close every fenced code block and label its language when practical;
5. use repository-relative links and meaningful image alternative text;
6. avoid live credentials, personal data, private keys, deployment databases,
   and generated operational reports;
7. describe current behavior as current and keep historical behavior in the
   Changelog.

Run the documentation integrity test before publishing:

```bash
Rscript --vanilla tests/test-docs.R
```

The test renders every Markdown file, validates local links, verifies heading
structure and fences, and checks published SVG envelopes and accessible titles.

## Related documentation

- [User Guide](user-guide.md)
- [Feature Reference](feature-reference.md)
- [Development](development.md)
- [Public Release Checklist](public-release-checklist.md)
- [Changelog](../CHANGELOG.md)
