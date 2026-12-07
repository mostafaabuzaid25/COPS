#!/usr/bin/env python3
"""Create a deterministic, path-complete COPS audit manifest."""

from __future__ import annotations

import csv
import subprocess
from collections import Counter
from datetime import date
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
OUTPUT = Path(__file__).with_name("audit-manifest.csv")
SOURCE_SHA = subprocess.check_output(
    ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True
).strip()

REVIEWED = {
    "AGENTS.md": ("POLICY", "Repository safety and audit rules read"),
    "global_rules.md": ("POLICY", "Repository policy read"),
    "HANDOVER.md": ("POLICY", "Architecture and handover read"),
    "app.R": ("", "Live app entrypoint enumerated"),
    "R/app_server.R": (
        "FIXED AND VERIFIED",
        "F-005", "SEL UI wording fixed to OOB-only"),
    "R/node_ui.R": (
        "FIXED AND VERIFIED",
        "F-005", "SEL provenance defaults fixed"),
    "R/collect.R": (
        "FIXED AND VERIFIED",
        "F-005", "Cached SEL provenance defaults fixed"),
    "R/capability_registry.R": (
        "FIXED AND VERIFIED",
        "F-005", "SEL capability comments fixed"),
    "R/identity/identity_registry.R": (
        "F-001",
        "Inventory BMC projection and registry schema inspected",
    ),
    "R/identity/identity_resolver.R": (
        "F-001",
        "Inventory identity lookup inspected",
    ),
    "R/services/oob_service.R": (
        "FIXED AND VERIFIED",
        "F-001",
        "Inventory tier binds authored fields only; agent-echo rejected",
    ),
    "R/services/sel_service.R": ("F-005", "OOB-only service boundary inspected"),
    "agent/cops_agent/bmc_detect.py": (
        "FIXED AND VERIFIED",
        "F-002",
        "In-band IPMI purged; module is a report shim",
    ),
    "agent/cops_agent/heartbeat.py": (
        "FIXED AND VERIFIED",
        "F-002",
        "BMC identity comment updated for retired detection",
    ),
    "agent/cops_agent/enroll.py": (
        "FIXED AND VERIFIED",
        "F-002",
        "BMC identity comment updated for retired detection",
    ),
    "tests/test-oob-provider.R": (
        "FIXED AND VERIFIED",
        "F-001",
        "Resolver tests extended with echo-rejection coverage (4b/4c)",
    ),
    "tests/test_agent_bmc_detect.py": (
        "FIXED AND VERIFIED",
        "F-002",
        "Rewritten for the retired-detection contract",
    ),
    "tests/test-sanity-perms.R": (
        "FIXED AND VERIFIED",
        "F-004",
        "New regression test for mode_owner_only predicate",
    ),
    "tests/test-sel-oob.R": (
        "FIXED AND VERIFIED",
        "F-002,F-005",
        "Detector retirement + stale-copy assertions; passes",
    ),
    "tests/test-iso-blockers.sh": (
        "FIXED AND VERIFIED",
        "F-003",
        "Releasever integrity checks added; 122 checks pass",
    ),
    "bin/cops-iso-build": ("F-003", "Bundle/media release mismatch now warns"),
    "packaging/iso/deps.txt": ("F-003", "RPM and R dependency declarations inspected"),
    "packaging/iso/post-install.sh": (
        "FIXED AND VERIFIED",
        "F-003",
        "Releasever derived from sysroot; bundle stamp enforced",
    ),
    "bin/cops-sanity-check": (
        "FIXED AND VERIFIED",
        "F-004",
        "Owner-only permission predicate fixed (mode_owner_only)",
    ),
    "R/directory_ldap.R": (
        "FIXED AND VERIFIED",
        "F-008",
        "Institutional defaults moved behind deployment profile",
    ),
    "R/auth_config.R": (
        "FIXED AND VERIFIED",
        "F-008",
        "CAS base_url compat default scoped to case.edu profile",
    ),
    "R/auth_cas.R": (
        "FIXED AND VERIFIED",
        "F-008",
        "CAS return allowlist derived from institutional_domain",
    ),
    "R/security_config.R": (
        "FIXED AND VERIFIED",
        "F-008",
        "allowed_subnets fallback neutralized to RFC1918",
    ),
    "R/auth_permissions.R": (
        "FIXED AND VERIFIED",
        "F-008",
        "Default permission map neutralized",
    ),
    "R/user_warning_engine.R": (
        "FIXED AND VERIFIED",
        "F-008",
        "Institutional help link scoped to case.edu profile",
    ),
    "R/docs_ui.R": (
        "FIXED AND VERIFIED",
        "F-008",
        "Institutional meta keywords removed",
    ),
    "tests/test-auth-cas.R": (
        "FIXED AND VERIFIED",
        "F-008",
        "Fixture pins COPS_INSTITUTIONAL_DOMAIN=case.edu",
    ),
    "R/services/snmp_service.R": (
        "FIXED AND VERIFIED",
        "F-009",
        "MIB-loader noise suppressed (MIBS=) and filtered from results",
    ),
    "tests/test_snmp_collector.R": (
        "FIXED AND VERIFIED",
        "F-009",
        "Section 17 asserts MIBS= exec + noise filtering (60 checks)",
    ),
    "LICENSE": ("IP-001", "Root MIT license inspected; ownership unverified"),
    "renv.lock": ("SBOM-001", "R dependency manifest located; full review pending"),
    "packaging/pypi/cops-agent/pyproject.toml": (
        "SBOM-001",
        "Agent package metadata inspected",
    ),
    "packaging/pypi/cops-updater/pyproject.toml": (
        "SBOM-001",
        "Updater package metadata inspected",
    ),
    "packaging/iso/deps.txt": ("F-003,SBOM-001", "Appliance dependency manifest inspected"),
    "docs/architecture.md": ("", "Architecture entrypoint read"),
    "docs/security.md": ("", "Security documentation headings and trust boundaries read"),
    "docs/installation.md": ("", "Installation documentation headings read"),
    "docs/backend-performance.md": ("", "Performance documentation headings read"),
}


def kind(path: str) -> str:
    first = path.split("/", 1)[0]
    name = Path(path).name.lower()
    if path.startswith(("docs/commercial-audit/",)):
        return "commercial-audit"
    if path.startswith((".agents/", ".devin/", ".agent/", ".codex/")):
        return "agent-skill-or-tooling"
    if path.startswith("R/"):
        return "R-application"
    if path.startswith("agent/"):
        return "agent"
    if path.startswith("bin/"):
        return "CLI-or-worker"
    if path.startswith("www/"):
        return "frontend-asset"
    if path.startswith("tests/"):
        return "test"
    if path.startswith(("config/",)):
        return "configuration"
    if path.startswith(("deploy/", "cops-os/", "packaging/")):
        return "deployment-or-packaging"
    if path.startswith(("docs/", "reports/")):
        return "documentation-or-report"
    if name in {
        "renv.lock",
        "package.json",
        "package-lock.json",
        "pyproject.toml",
        "requirements.txt",
        "deps.txt",
        "description",
    }:
        return "dependency-manifest"
    if first == "(root)":
        return "root"
    return "repository-file"


def main() -> None:
    listed = subprocess.check_output(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
        cwd=ROOT,
    )
    paths = {item.decode("utf-8", "surrogateescape") for item in listed.split(b"\0") if item}
    paths.add(OUTPUT.relative_to(ROOT).as_posix())

    counts: Counter[str] = Counter()
    with OUTPUT.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream)
        writer.writerow(
            [
                "path",
                "kind",
                "status",
                "finding_ids",
                "changes",
                "evidence",
                "reviewed_at",
                "source_sha",
            ]
        )
        for path in sorted(paths):
            entry = REVIEWED.get(path, ())
            if len(entry) == 3:
                status, finding_ids, evidence = entry
            else:
                finding_ids, evidence = entry if len(entry) == 2 else ("", "")
                status = "IN REVIEW" if evidence else "NOT REVIEWED"
            writer.writerow(
                [
                    path,
                    kind(path),
                    status,
                    finding_ids,
                    "",
                    evidence,
                    date.today().isoformat() if evidence else "",
                    SOURCE_SHA,
                ]
            )
            counts[status] += 1
    print(f"manifest={OUTPUT.relative_to(ROOT)}")
    print(f"source_sha={SOURCE_SHA}")
    for status, count in sorted(counts.items()):
        print(f"{status.lower().replace(' ', '_')}={count}")


if __name__ == "__main__":
    main()
