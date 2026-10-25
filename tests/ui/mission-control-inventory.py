#!/usr/bin/env python3
"""Record the lexical frontend contract; not a claim of runtime reachability."""
import collections
import hashlib
import gzip
import io
import json
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "docs/mission-control-pro-source-inventory.json"
files = sorted(set([ROOT / "app.R"] + list((ROOT / "R").rglob("*.R")) +
                   list((ROOT / "www").glob("*.js")) + list((ROOT / "www").glob("*.css"))))
patterns = {
    "input_reference": r"\binput\$([\w.]+)",
    "output_reference": r"\boutput\$([\w.]+)",
    "input_declaration": r"\b(?:actionButton|cops_action_button|textInput|textAreaInput|selectInput|selectizeInput|numericInput|sliderInput|checkboxInput|checkboxGroupInput|radioButtons|fileInput|passwordInput|dateInput|dateRangeInput)\s*\(\s*(?:inputId\s*=\s*)?(?:ns\(\s*)?[\"']([^\"']+)",
    "output_declaration": r"\b(?:uiOutput|htmlOutput|textOutput|verbatimTextOutput|plotOutput|plotlyOutput|DTOutput|dataTableOutput|tableOutput|downloadButton|downloadLink)\s*\(\s*(?:outputId\s*=\s*)?(?:ns\(\s*)?[\"']([^\"']+)",
    "tab_label": r"\btabPanel\s*\(\s*[\"']([^\"']+)",
    "api_route": r"[\"']((?:/?api/v1/)[^\"'\s]*)",
    "permission": r"(?:session_capability_cached|cops_can|cops_has_permission|cops_guard_capability|permission\s*=)\s*\(?\s*[\"']([^\"']+)",
    "service_reference": r"\b(cops_svc_[\w]+)\s*\(",
    "dom_id": r"\bid\s*=\s*[\"']([^\"']+)",
    "delegated_input": r"data-cops-input[^\n]{0,12}?[\"']([\w.-]+)[\"']",
    "export_handler": r"\b(?:downloadHandler|cops_[\w]*(?:export|pdf|download)[\w]*)\s*\(",
    "field_reference": r"\$([A-Za-z][\w.]*)",
    "literal": r"[\"']([^\"'\n]{1,180})[\"']",
}
records = []
sources = []
for file in files:
    raw = file.read_bytes()
    text = raw.decode("utf-8", errors="replace")
    name = str(file.relative_to(ROOT))
    sources.append({"file": name, "sha256": hashlib.sha256(raw).hexdigest(), "lines": len(text.splitlines())})
    for kind, pattern in patterns.items():
        for match in re.finditer(pattern, text):
            value = match.group(1) if match.lastindex else match.group(0).strip()
            line = text.count("\n", 0, match.start()) + 1
            records.append({"kind": kind, "file": name, "line": line, "value": value})
capability_text = (ROOT / "R/capability_registry.R").read_text()
capabilities = []
for block in re.split(r"\blist\(id\s*=", capability_text)[1:]:
    entry = {}
    first = re.match(r'\s*"([^\"]+)"', block)
    if first:
        entry["id"] = first.group(1)
    for key in ["permission", "ui_surface", "control", "browser_test"]:
        match = re.search(key + r'\s*=\s*"([^\"]+)"', block.split("list(id")[0])
        if match:
            entry[key] = match.group(1)
    entry["user_facing"] = bool(re.search(r"user_facing\s*=\s*TRUE", block[:160]))
    capabilities.append(entry)
payload = {"schema": 1, "basis": "phase-0 source snapshot; lexical occurrences include conditional, internal, test-gated and compatibility references", "runtime_claim": "Only browser result artifacts establish rendered reachability. This index does not prove exhaustive runtime information or action parity.", "sources": sources, "counts": dict(collections.Counter(r["kind"] for r in records)), "capabilities": capabilities, "records": records}
archive = ROOT / "tests/ui/results/mission-control-baseline/source-inventory-full.json.gz"
archive.parent.mkdir(parents=True, exist_ok=True)
buffer = io.BytesIO()
with gzip.GzipFile(fileobj=buffer, mode="wb", mtime=0) as zipped:
    zipped.write(json.dumps(payload, separators=(",", ":")).encode())
archive.write_bytes(buffer.getvalue())
# Keep the reviewable index focused; the compressed evidence retains every
# original literal and occurrence, including exact text, units and tooltips.
grouped = {}
for record in records:
    if record["kind"] == "literal":
        continue
    key = (record["kind"], record["file"], record["value"])
    grouped.setdefault(key, []).append(record["line"])
payload["records"] = [dict(kind=kind, file=file, value=value, lines=sorted(set(lines)))
                      for (kind, file, value), lines in grouped.items()]
payload["full_lexical_archive"] = str(archive.relative_to(ROOT))
OUT.write_text(json.dumps(payload, separators=(",", ":")) + "\n")
print(json.dumps({"artifact": str(OUT), "source_files": len(sources), "counts": payload["counts"], "capabilities": len(capabilities)}))
