#!/usr/bin/env python3
"""Generate docs/commercial-audit/sbom.json (CycloneDX 1.5).

Sources:
  - renv.lock                       -> R package components (license metadata)
  - packaging/pypi/*/pyproject.toml -> first-party Python packages
  - packaging/iso/deps.txt          -> OS/dvd/rpm/rlib goal packages
  - packaging/iso/rpms/*.rpm        -> staged bundle members (license via rpm -qp)
  - .agents/skills/archify/package-lock.json -> dev-only npm tooling
"""

from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = Path(__file__).with_name("sbom.json")


def component(name, version=None, purl=None, ctype="library",
              license_name=None, group=None, scope="required",
              props=None):
    c = {"type": ctype, "name": name}
    if version:
        c["version"] = str(version)
    if group:
        c["group"] = group
    if purl:
        c["purl"] = purl
    c["scope"] = scope
    if license_name:
        c["licenses"] = [{"license": {"name": license_name}}]
    if props:
        c["properties"] = [{"name": k, "value": v} for k, v in props.items()]
    return c


def deps_group(path: Path, group: str):
    items = []
    for line in path.read_text().splitlines():
        line = line.split("#", 1)[0].replace("\\", " ").strip()
        if not line:
            continue
        m = re.match(r"^(dvd|rpm|rlib):\s*(.*)$", line)
        if m:
            grp, rest = m.group(1), m.group(2)
            if grp == group:
                items.extend(rest.split())
            return items if grp == group else items
    return items


def rpm_license(path: Path):
    try:
        out = subprocess.check_output(
            ["rpm", "-qp", "--qf", "%{LICENSE}", str(path)],
            text=True, stderr=subprocess.DEVNULL)
        return out.strip() or None
    except Exception:
        return None


def rpm_nvra(path: Path):
    m = re.match(r"^(.+)-([0-9][^-]*)-([^-]+)\.rpm$", path.name)
    if not m:
        return path.name, None
    return m.group(1), f"{m.group(2)}-{m.group(3)}"


def main() -> None:
    components = []

    # --- R packages (renv.lock) ------------------------------------------
    lock = json.loads((ROOT / "renv.lock").read_text())
    for name, meta in sorted(lock.get("Packages", {}).items()):
        components.append(component(
            name, meta.get("Version"),
            purl=f"pkg:cran/{name}@{meta.get('Version', '')}",
            license_name=meta.get("License") or "NOASSERTION",
            props={"ecosystem": "R", "repository": meta.get("Repository", "")}))

    # --- First-party Python packages --------------------------------------
    for py in sorted((ROOT / "packaging" / "pypi").glob("*/pyproject.toml")):
        text = py.read_text()
        def field(name):
            m = re.search(rf'^{name}\s*=\s*"([^"]+)"', text, re.M)
            return m.group(1) if m else None
        name = field("name") or py.parent.name
        ver = field("version")
        components.append(component(
            name, ver,
            purl=f"pkg:pypi/{name}@{ver or ''}",
            ctype="application", license_name="MIT",
            props={"ecosystem": "python", "first_party": "true"}))

    # --- Appliance manifest groups (deps.txt) -----------------------------
    deps = ROOT / "packaging" / "iso" / "deps.txt"
    for grp in ("dvd", "rpm"):
        for pkg in deps_group(deps, grp):
            components.append(component(
                pkg, purl=f"pkg:rpm/{pkg}",
                props={"cops:dep-group": grp,
                       "license_resolution": "per-rpm or OS license review"}))

    # --- Staged RPM bundle (build input) -----------------------------------
    rpms = sorted((ROOT / "packaging" / "iso" / "rpms").glob("*.rpm"))
    for rpm in rpms:
        name, ver = rpm_nvra(rpm)
        components.append(component(
            name, ver, purl=f"pkg:rpm/{name}@{ver or ''}",
            license_name=rpm_license(rpm),
            props={"cops:dep-group": "rpm-bundle-member",
                   "file": rpm.name}))

    # --- Dev-only npm tooling ----------------------------------------------
    npm_lock = ROOT / ".agents" / "skills" / "archify" / "package-lock.json"
    if npm_lock.exists():
        pkgs = json.loads(npm_lock.read_text()).get("packages", {})
        for key, meta in pkgs.items():
            if not key or "node_modules/" not in key:
                continue
            name = key.rsplit("node_modules/", 1)[-1]
            components.append(component(
                name, meta.get("version"),
                purl=f"pkg:npm/{name}@{meta.get('version','')}",
                license_name=meta.get("license"),
                scope="excluded",
                props={"ecosystem": "npm", "dev_only": "true",
                       "note": "archify skill tooling — not shipped"}))

    doc = {
        "bomFormat": "CycloneDX",
        "specVersion": "1.5",
        "serialNumber": "urn:uuid:cops-commercial-audit-sbom",
        "version": 1,
        "metadata": {
            "component": {
                "type": "application",
                "name": "cops",
                "description": ("COPS — Cluster Operation Platform. SBOM covers "
                                "renv.lock R packages, first-party Python "
                                "packages, deps.txt goal packages, the staged "
                                "RPM bundle, and dev-only npm tooling. "
                                "OS/base-image package licenses and vendored "
                                "r-library.tar.gz contents remain under review."),
            },
        },
        "components": components,
    }
    OUT.write_text(json.dumps(doc, indent=2) + "\n")
    print(f"sbom={OUT.relative_to(ROOT)} components={len(components)}")


if __name__ == "__main__":
    main()
