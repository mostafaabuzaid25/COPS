#!/usr/bin/env python3
"""Index the actual browser evidence; no screenshots or data are invented."""
import html
import json
import pathlib
import re
import struct

root = pathlib.Path(__file__).resolve().parent / "results"
phases = ["baseline", "after", "network-baseline", "network-after",
          "auth-baseline", "auth-after", "login-after", "admin-switch",
          "network-vms", "admin-async", "admin-resources", "roles",
          "pdu-persistence", "pdu-compatibility", "templates-after"]
sources = {phase: (root / ("mission-control-" + phase),
                   ("*/*/*.png", "*/*.png")) for phase in phases}
sources.update({
    "roles": (root / "mission-control-roles", ("*.png",)),
    "pdu-persistence": (root / "mission-control-pdu-persistence",
                        ("*-after-edit.png",)),
    "pdu-compatibility": (root / "mission-control-pro-theme" / "renderers-after",
                          ("pdu-compat-*.png",)),
    "templates-after": (root / "mission-control-templates" / "after",
                         ("light-*.png", "dark-*.png")),
})


def appearance(image, directory):
    # Theme names come from explicit capture metadata in paths, never pixels
    # or an assumption that the first folder (e.g. "after") names a theme.
    parents = image.relative_to(directory).parts[:-1]
    themes = {part for part in parents if part in ("light", "dark")}
    themes.update(re.findall(r"(?:^|[-_])(light|dark)(?=[-_.]|$)", image.name))
    return next(iter(themes)) if len(themes) == 1 else None


def dimensions(image):
    with image.open("rb") as stream:
        header = stream.read(24)
    if len(header) != 24 or header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
        raise ValueError("Invalid PNG header: " + str(image))
    return struct.unpack(">II", header[16:24])


records = []
excluded = []
for phase in phases:
    directory, patterns = sources[phase]
    images = set()
    for pattern in patterns:
        images.update(directory.glob(pattern))
    for image in sorted(images):
        # Earlier main Login shots were the splash; the first candidate
        # focused Login exposed the subsequently repaired white overlay.
        # Keep those diagnostics on disk, but show final real forms here.
        if image.stem == "Login" and phase in ("baseline", "after", "network-after"):
            continue
        theme = appearance(image, directory)
        if theme is None:
            excluded.append(dict(path=str(image.relative_to(root)),
                                 reason="No unambiguous explicit light/dark capture label"))
            continue
        width, height = dimensions(image)
        record = dict(phase=phase, theme=theme, width=width, height=height,
                      surface=image.stem, path=str(image.relative_to(root)))
        parts = image.relative_to(directory).parts[:-1]
        viewport_width = next((int(part) for part in parts if part.isdigit()), None)
        if viewport_width is None:
            match = re.search(r"(?:^|-)(\d{3,4})(?=-|\.)", image.name)
            viewport_width = int(match.group(1)) if match else None
        if viewport_width is not None:
            record["viewportWidth"] = viewport_width
        if phase == "roles":
            match = re.match(r"(root|operator|viewer)-", image.name)
            if match:
                record["role"] = match.group(1)
        records.append(record)

blocks = []
for phase in phases:
    current = [record for record in records if record["phase"] == phase]
    if not current:
        continue
    blocks.append("<h2>" + html.escape(phase) + "</h2><div class=grid>")
    for record in current:
        label = "{} · {}×{}px image · {}".format(record["theme"], record["width"],
                                               record["height"], record["surface"])
        url = html.escape(record["path"], quote=True)
        caption = html.escape(label)
        blocks.append("<figure><a href='{}'><img loading='lazy' src='{}' alt='{}'></a>"
                      "<figcaption>{}</figcaption></figure>".format(url, url, caption, caption))
    blocks.append("</div>")

page = """<!doctype html><meta charset=utf-8>
<title>COPS Mission Control browser evidence</title>
<style>body{font:14px system-ui;background:#f3f7fb;color:#172638;margin:24px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:16px}
figure{margin:0;padding:8px;background:white;border:1px solid #d9e3ef;border-radius:8px}
img{width:100%;height:210px;object-fit:contain}figcaption{padding-top:8px}</style>
<h1>COPS Mission Control browser evidence</h1>
<p>Actual isolated fixture captures. Click an image for full resolution.
Baseline, candidate and focused role, PDU, Collection, Templates and network
checks are separately labeled. Width and height are read from each original PNG.
Read the parity ledger for failed and unverified cases;
a screenshot alone does not establish action semantics.</p>
""" + "".join(blocks)
(root / "mission-control-pro-gallery.html").write_text(page + "\n")
(root / "mission-control-pro-screenshot-index.json").write_text(json.dumps(records, indent=2) + "\n")
counts = {phase: sum(record["phase"] == phase for record in records) for phase in phases}
(root / "mission-control-pro-gallery-summary.json").write_text(
    json.dumps(dict(total=len(records), phases=counts, excluded=excluded), indent=2) + "\n")
print("gallery screenshot files:", len(records))
print("gallery phases:", json.dumps(counts, sort_keys=True))
if excluded:
    print("gallery unclassified diagnostics excluded:", json.dumps(excluded))
