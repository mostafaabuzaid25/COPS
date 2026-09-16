#!/usr/bin/env python3
"""Transport-retirement regression scanner.

Fails if retired transports reappear in ACTIVE code:

    * Redfish (helper, provider, HTTP client, env vars)
    * LANplus / network IPMI (`ipmitool -H`, `-I lan`, `-I lanplus`)
    * management-side BMC fan-out helpers
    * name transforms (comp<->compt, t-prefix injection/removal)

Scans R/, bin/, agent/, www/, packaging/, config/ — but strips comments,
docstrings, and string-literal "RETIRED"/historical notes so documentation
of the retirement itself does not trip the scan.  tests/, docs/, and
handover/changelog files are excluded: they may reference retired
transports historically.

Run:  python3 tests/test_transport_retirement.py
"""

import os
import re
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

SCAN_DIRS = ("R", "bin", "agent", "www", "packaging", "config", "systemd")
SCAN_EXTS = (".R", ".r", ".py", ".js", ".sh", ".yml", ".yaml", ".json",
             ".service", ".txt", "")
EXCLUDE_DIR_PARTS = ("tests", "docs", "node_modules", "__pycache__",
                     ".git", "renv", "packrat")
EXCLUDE_FILES = ("CHANGELOG", "HANDOVER", "MIGRATION", "HISTORY")

# Patterns that must never appear in active code (case-insensitive).
# A third tuple element names extra context markers that legitimize a
# match: the LANplus/network-IPMI family is allowed ONLY inside the
# sanctioned explicit-action OOB control plane (R/services/oob_service.R
# and call sites visibly scoped by an `oob`/`out-of-band` marker within
# ±2 lines).  LANplus as a *collection* transport stays forbidden.
OOB_CONTEXT_MARKERS = ("oob", "out-of-band", "out of band")
OOB_PROVIDER_FILE = "oob_service.R"
FORBIDDEN = (
    ("RedfishInbandProvider", r"redfishinbandprovider", ()),
    ("Redfish provider/helper", r"\bredfish\b", ()),
    ("cops-bmc-redfish helper", r"cops-bmc-redfish", ()),
    ("COPS_BMC_REDFISH env", r"cops_bmc_redfish", ()),
    ("LANplus transport", r"lanplus", OOB_CONTEXT_MARKERS),
    ("network IPMI -H flag", r"ipmitool[^\n]*\s-H\s", OOB_CONTEXT_MARKERS),
    ("network IPMI -I lan*", r"-i\s+lan\b|-i\s+lanplus\b",
     OOB_CONTEXT_MARKERS),
    ("OOB SEL fan-out", r"cops-sel-oob", ()),
    ("Redfish helper fn",
     r"cops_bmc_redfish|cops_ipmi_cmd|cops_bmc_profile_reader", ()),
)

# Name transforms: inserting/removing a 't' before trailing digits, or
# comp<->compt string surgery, are forbidden identity fabrications.
TRANSFORM_PATTERNS = (
    ("t-prefix transform", r"sub\(.*t.*\\\\d|gsub\(.*t\(\?=|t\(\?=\\d|\\\\bt\\d\+"),
    ("comp/compt rewrite", r"(comp|compt)\s*->\s*(comp|compt)|gsub?\(['\"]comp|sub?\(['\"]compt?"),
)

ALLOW_MARKERS = ("retired", "no longer", "historical", "removed",
                 "not used", "never used", "without", "legacy")


def _strip_strings_and_comments(text, ext):
    """Remove comments + string literals so only executable code remains.

    Conservative: a string containing a forbidden word is still scanned if
    it sits inside a command list/argv — we only blank out *docstring* and
    *comment* text, not all quoted strings (an `"ipmitool"` argv element is
    exactly what we are hunting).
    """
    out_lines = []
    in_doc = False
    for line in text.splitlines():
        stripped = line.strip()
        # Python/R docstrings and here-docs.
        if '"""' in stripped or "'''" in stripped:
            # toggle per triple-quote occurrence on the line
            if stripped.count('"""') % 2 == 1 or stripped.count("'''") % 2 == 1:
                in_doc = not in_doc
            out_lines.append("")
            continue
        if in_doc:
            out_lines.append("")
            continue
        # Full-line comments (R/shell/python); keep inline code before '#'.
        if stripped.startswith("#"):
            out_lines.append("")
            continue
        if ext in (".R", ".r", ".py", ".sh", ".yml", ".yaml"):
            code = line.split("#", 1)[0]
        else:
            code = line
        out_lines.append(code)
    return "\n".join(out_lines)


def _line_allows(match_line):
    """A line that explicitly marks the word as retired/absent is allowed."""
    low = match_line.lower()
    return any(m in low for m in ALLOW_MARKERS)


def _context_allows(raw_lines, line_no, window=2):
    """Check the match line ± `window` lines in the RAW file (comments
    included) — a code line whose adjacent comment declares the transport
    retired/absent/historical is legitimate."""
    lo = max(0, line_no - 1 - window)
    hi = min(len(raw_lines), line_no + window)
    return any(_line_allows(l) for l in raw_lines[lo:hi])


def _oob_context_allows(rel, raw_lines, line_no, window=2):
    """The LANplus family is legitimate only inside the explicit-action
    OOB control plane: the provider file itself, or a line/context scoped
    by an oob/out-of-band marker."""
    if rel.endswith(OOB_PROVIDER_FILE):
        return True
    lo = max(0, line_no - 1 - window)
    hi = min(len(raw_lines), line_no + window)
    return any(m in l.lower() for l in raw_lines[lo:hi]
               for m in OOB_CONTEXT_MARKERS)


def _iter_files():
    for d in SCAN_DIRS:
        root = os.path.join(REPO, d)
        if not os.path.isdir(root):
            continue
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [x for x in dirnames
                           if x not in EXCLUDE_DIR_PARTS]
            for fn in filenames:
                if any(x in fn for x in EXCLUDE_FILES):
                    continue
                ext = os.path.splitext(fn)[1]
                if ext not in SCAN_EXTS:
                    continue
                yield os.path.join(dirpath, fn), ext


def main():
    failures = []
    for path, ext in _iter_files():
        rel = os.path.relpath(path, REPO)
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                raw = f.read()
        except OSError:
            continue
        code = _strip_strings_and_comments(raw, ext)
        raw_lines = raw.splitlines()
        code_lines = code.splitlines()
        for name, pat, extra_markers in FORBIDDEN:
            for m in re.finditer(pat, code, re.IGNORECASE):
                line_no = code[:m.start()].count("\n") + 1
                line_txt = code_lines[line_no - 1]
                if (_line_allows(line_txt)
                        or _context_allows(raw_lines, line_no)
                        or (extra_markers
                            and _oob_context_allows(rel, raw_lines,
                                                    line_no))):
                    continue
                failures.append("%s:%d: %s -> %s"
                                % (rel, line_no, name, line_txt.strip()))
        for name, pat in TRANSFORM_PATTERNS:
            for m in re.finditer(pat, code):
                line_no = code[:m.start()].count("\n") + 1
                line_txt = code_lines[line_no - 1]
                if (_line_allows(line_txt)
                        or _context_allows(raw_lines, line_no)):
                    continue
                failures.append("%s:%d: %s -> %s"
                                % (rel, line_no, name, line_txt.strip()))
    if failures:
        print("RETIRED TRANSPORT SCAN — %d violation(s):" % len(failures))
        for f in failures:
            print(" ", f)
        return 1
    print("transport retirement scan: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
