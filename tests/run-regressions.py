#!/usr/bin/env python3.12
"""Run bounded COPS fixtures with read-only source and loopback-only networking.

Examples:
  python3.12 tests/run-regressions.py final --output tests/ui/results/regression
  python3.12 tests/run-regressions.py explicit current tests/test-http-api.R
  python3.12 tests/run-regressions.py explicit candidate tests/test-workload-api.R \
    --overlay R/workload_store.R=/absolute/path/to/candidate.R

Every case gets private configuration/state and a fixture guard. Browser evidence
is remapped into a fresh per-case directory; historical screenshots stay intact.
This runner never contacts infrastructure or changes services.
"""
import argparse
import concurrent.futures
import datetime
import hashlib
import json
import os
from pathlib import Path
import pathlib
import re
import shlex
import shutil
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("mode", choices=["mandatory", "broad", "final", "explicit", "frontend-js", "parse"], nargs="?", default="final")
parser.add_argument("phase_name", nargs="?", default="current")
parser.add_argument("case", nargs="?")
parser.add_argument("--case", action="append", default=[], dest="case_paths")
parser.add_argument("--source", type=Path, default=Path(__file__).resolve().parents[1])
parser.add_argument("--output", type=Path)
parser.add_argument("--phase")
parser.add_argument("--workers", type=int, choices=[1, 2], default=2)
parser.add_argument("--timeout", type=int, default=300)
parser.add_argument("--overlay", action="append", default=[], metavar="R/PATH=FILE")
parser.add_argument("--exclude", action="append", default=[], metavar="TEST")
args = parser.parse_args()
REPO = args.source.resolve()
OUT = (args.output or REPO / "tests/ui/results/regression").resolve()
# An enclosing/R/www output bind would make live source writable again.
# Keep the only persistent writable mount inside the repository evidence tree.
if not OUT.is_relative_to(REPO / "tests/ui/results"):
    parser.error("output must be under <source>/tests/ui/results to keep host and runtime source read-only")
OUT.mkdir(parents=True, exist_ok=True)
phase = args.phase or args.phase_name
if not re.fullmatch(r"[A-Za-z0-9_.-]+", phase):
    parser.error("phase must be a filename-safe label")
OVERLAYS = []
for spec in args.overlay:
    target, source = spec.split("=", 1)
    target_path, source_path = (REPO / target).resolve(), Path(source).resolve()
    if (not target_path.is_relative_to(REPO) or not source_path.is_file() or
            (not target_path.is_file() and not target_path.is_relative_to(REPO / "www"))):
        parser.error("invalid overlay: " + spec)
    OVERLAYS.append((source_path, target_path))
MANDATORY = ["tests/test-racks-workspace-ui.R", "tests/test-clusters-ui.R", "tests/test-node-drawer-ui.R", "tests/test-theme-state.R", "tests/test-notification-ui.R", "tests/test-http-api.R"]
EXCLUDED = {"tests/test-deployment-tools.R": "Copies deployment trees and can create multi-GB backups; requires a separately reviewed isolated deployment fixture."}
FRONTEND = ["tests/test-theme-appearance.js", "tests/test-mission-control-css.js", "tests/test-mission-control-url-state.js", "tests/test-admin-row-menu.js", "tests/test-mission-control-network-ready.js", "tests/test-mission-control-vm-table.js"]
ARTIFACT_DIRS = {
 "tests/test-rack-foreground-contrast.R": "tests/ui/results/mission-control-rack-contrast",
 "tests/test-mission-control-collection-process.R": "tests/ui/results/mission-control-pro-gap-closure/collection-resource-proof",
 "tests/test-mission-control-renderers.R": "tests/ui/results/mission-control-pro-theme",
 "tests/test-notification-templates.R": "tests/results/email-previews",
 "tests/test-mission-control-css.js": "tests/ui/results/mission-control-pro-theme",
 "tests/test-mission-control-url-state.js": "tests/ui/results/mission-control-pro-theme",
 "tests/test-admin-row-menu.js": "tests/ui/results/mission-control-pro-inventory",
 "tests/test-mission-control-network-ready.js": "tests/ui/results/mission-control-network-ready",
 "tests/test-mission-control-vm-table.js": "tests/ui/results/mission-control-vm-table",
}

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def test_manifest():
    return {str(p.relative_to(REPO)): digest(p) for p in sorted((REPO / "tests").glob("test*.*")) if p.is_file()}

def source_manifest():
    paths = [REPO / "app.R"]
    for folder in ("R", "www", "agent", "bin"):
        paths.extend(p for p in (REPO / folder).rglob("*") if p.is_file() and ".git" not in p.parts and "__pycache__" not in p.parts)
    return {str(p.relative_to(REPO)): digest(p) for p in sorted(set(paths)) if p.is_file()}

def fixture_env(root):
    env={k:v for k,v in os.environ.items() if not k.startswith("COPS_")}
    dirs=["tmp","config","cache","lib","logs","collection","reports","agent-ca","mgmt-ca","sel","retired"]
    for d in dirs: (root/d).mkdir(parents=True,exist_ok=True)
    # A private copy retains existing site semantics without allowing runtime config writes.
    for p in (REPO/"config").iterdir():
        if p.is_file() and p.suffix in (".json",".yml",".yaml",".csv",".txt"):
            shutil.copy2(p,root/"config"/p.name)
    shutil.copytree(REPO/"config/snmp_profiles",root/"config/snmp_profiles",dirs_exist_ok=True)
    (root/"empty").mkdir()
    mappings={
      "COPS_AGENT_STATE_DIR":"lib/agent-state","COPS_CONFIG_DIR":"config","COPS_CACHE_DIR":"cache","COPS_LIB_DIR":"lib","COPS_LOG_DIR":"logs",
      "COPS_COLLECTION_DIR":"collection","COPS_COLLECTION_FILE":"collection/merged/all.json",
      "COPS_RACKS":"config/racks.csv","COPS_RACKS_PATH":"config/racks.csv","COPS_RACKS_FILE":"config/racks.csv",
      "COPS_AUTH_DB":"lib/auth.sqlite","COPS_AUTH_RUNTIME_DB":"lib/runtime.sqlite","COPS_AUTH_MODE_FILE":"lib/auth-mode.json",
      "COPS_AGENT_REGISTRY":"lib/agent-registry.sqlite","COPS_JOB_DB":"lib/jobs.sqlite",
      "COPS_USERS_DB":"lib/users.sqlite","COPS_WORKLOAD_DB":"lib/workloads.sqlite",
      "COPS_AUDIT_LOG":"logs/audit.log","COPS_NOTIFICATIONS_CONFIG":"config/notifications.yml",
      "COPS_WORKLOAD_POLICIES_CONFIG":"config/workload-policies.yml","COPS_CLUSTERS_CONFIG":"config/clusters.json",
      "COPS_BMC_CREDS_FILE":"config/bmc-creds.json","COPS_BMC_CREDS":"config/bmc-creds.json",
      "COPS_BMC_MAP_FILE":"config/bmc_map.txt","COPS_SNMP_CREDS_FILE":"config/snmp-creds.json",
      "COPS_NODE_HOSTS_FILE":"config/node_hosts.json","COPS_CONSOLE_TOKEN_FILE":"lib/console-tokens",
      "COPS_CONSOLE_LOG_DIR":"logs","COPS_REFRESH_LOG":"logs/refresh.log","COPS_REPORTS_DIR":"reports",
      "COPS_PUBLIC_DOCS_DIR":"public-docs","COPS_NOTIFY_SNAPSHOT":"lib/notify.json",
      "COPS_IPMI_CYCLE_FILE":"lib/cycle_min","COPS_AGENT_CA_DIR":"agent-ca","COPS_MGMT_CA_DIR":"mgmt-ca",
      "COPS_API_TOKEN_FILE":"lib/api.token","COPS_EXPORTER_TOKEN_FILE":"lib/exporter.token",
      "COPS_SERVICE_KEY_FILE":"lib/service.key","COPS_SERVICE_PRINCIPALS_FILE":"lib/service-principals.json",
      "COPS_FETCH_STATUS_FILE":"cache/fetch.json","COPS_FETCH_LOCK":"cache/fetch.lock",
      "COPS_RETIRED_ASSETS_DIR":"retired","COPS_SEL_ARCHIVE_DIR":"sel","COPS_SITE_CONFIG":"config/site.yml",
      "COPS_SETUP_STATE_FILE":"lib/setup-state.json","COPS_FREEIPMI_SDR_CACHE_DIR":"cache/freeipmi-sdr"
    }
    env.update({k:str(root/v) for k,v in mappings.items()})
    # Pair private authorization and runtime databases explicitly.
    env.update(PYTHONDONTWRITEBYTECODE="1", COPS_APP_DIR=str(REPO),COPS_BASE=str(REPO),COPS_DEV_INSTANCE="1",COPS_ENV="development",COPS_MGMT_IP="10.0.0.5",TMPDIR=str(root/"tmp"),TZ="America/New_York")
    # Private site file must not inherit absolute production writable defaults.
    yml="\n".join([f'{k}: "{str(root/v)}"' for k,v in {
      "config_dir":"config","cache_dir":"cache","lib_dir":"lib","log_dir":"logs",
      "collection_dir":"collection","collection_merged_file":"collection/merged/all.json",
      "auth_db":"lib/auth.sqlite","auth_runtime_db":"lib/runtime.sqlite","audit_log":"logs/audit.log",
      "agent_registry":"lib/agent-registry.sqlite","racks_file":"config/racks.csv","clusters_config":"config/clusters.json",
      "bmc_creds_file":"config/bmc-creds.json","snmp_creds_file":"config/snmp-creds.json","bmc_map_file":"config/bmc_map.txt"
    }.items()])+"\n"
    (root/"config/site.yml").write_text(yml)
    return env

def network_fixture(root):
    nodes = {}
    for index in range(1, 5):
        name = "fixture-network-%02d" % index
        nodes[name] = {"hostname": name, "node": name, "cluster": "fixture-network", "profile": "cpu" if index % 2 else "gpu", "rack": "FX01", "ru": index,
          "state": "collected", "ssh_status": "reachable", "ssh": {"state": "collected", "status": "reachable", "collected_at": "2026-10-25T00:00:00Z"},
          "bmc": {}, "bmc_ip": "198.51.100.%d" % index, "sources": {"ssh": {"state": "collected"}}, "inventory": {"nics": [
          {"name": "eno1", "state": "up", "link_type": "ether", "ipv4": ["192.168.210.%d/24" % index], "ipv6": [], "gateway": "192.168.210.254", "is_uplink": True, "speed_mbps": 10000, "mtu": 1500, "mac": "02:00:00:00:00:%02x" % index},
          {"name": "ib0", "state": "up", "link_type": "infiniband", "ipv4": ["192.0.2.%d/24" % index], "ipv6": [], "is_uplink": False, "speed_mbps": 100000, "mtu": 2044}]}}
    target = root / "collection/merged/all.json"
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps({"nodes": nodes, "generation_id": "synthetic-network-1", "generated_at": "2026-10-25T00:00:00Z"}))

def command_for(name):
    if name.startswith("tests/testthat/") and name.endswith(".R"):
        return ["Rscript", "--vanilla", "-e", "testthat::test_file(" + json.dumps(name) + ", stop_on_failure=TRUE)"]
    if name.endswith(".sh"): return ["bash", name]
    if name.endswith(".R"): return ["Rscript", "--vanilla", name]
    if name.endswith(".py"): return ["python3.12", name]
    if name.endswith(".js"): return ["node", name]
    parser.error("unsupported test: " + name)

NODE_MODULES = next((p for p in sorted(Path.home().glob(".npm/_npx/*/node_modules")) if (p / "playwright").is_dir() or (p / "playwright-core").is_dir()), None)

def run_one(name, argv):
    started = time.monotonic()
    safe_name = re.sub(r"[^a-zA-Z0-9_.-]", "_", name)
    directory = OUT / phase / args.mode
    directory.mkdir(parents=True, exist_ok=True)
    logfile = directory / (safe_name + ".log")
    artifact = directory / (safe_name + ".artifacts")
    case_source = REPO / name
    effective_case_source = next((source for source, target in OVERLAYS if target == case_source), case_source)
    source_hash = digest(effective_case_source) if effective_case_source.is_file() else None
    host_source_hash = digest(case_source) if case_source.is_file() else None
    with tempfile.TemporaryDirectory(prefix="cops-regression-") as temporary:
        root = Path(temporary)
        env = fixture_env(root)
        if NODE_MODULES: env["NODE_PATH"] = str(NODE_MODULES)
        env["COPS_UI_BROWSER"] = os.environ.get("COPS_UI_BROWSER", "/usr/bin/chromium-browser")
        for alias in ("COPS_RACKS_FILE", "COPS_RACKS_PATH", "COPS_BMC_CREDS"): env.pop(alias, None)
        for case, key in (("tests/test-admin-draft.R", "COPS_SNMP_CREDS_FILE"), ("tests/test-site-config.R", "COPS_CONFIG_DIR"), ("tests/test-snapshot-history.R", "COPS_COLLECTION_FILE")):
            if name == case: env.pop(key, None)
        if name in ("tests/test-network-tree.R", "tests/test-network-flow.R"): network_fixture(root)
        command = ["bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "--bind", str(root), str(root), "--ro-bind", str(REPO), str(REPO), "--bind", str(OUT), str(OUT)]
        for target in ("/etc/cops-hpc-ops", "/etc/cops-hpc", "/etc/cops", "/var/lib/cops", "/var/lib/cops-auth", "/var/cache/cops-hpc-ops", "/var/log/cops-hpc-ops"):
            command.extend(["--ro-bind", str(root / "empty"), target])
        # A new static asset has no mount point in the read-only checkout.
        # Mirror only the small www tree in the private fixture, retain every
        # existing byte, apply reviewed overlays, and mount it read-only.
        private_www = None
        if any(target.is_relative_to(REPO / "www") and not target.exists()
               for source, target in OVERLAYS):
            private_www = root / "runtime-www"
            shutil.copytree(REPO / "www", private_www)
            for original in (REPO / "www").rglob("*"):
                if original.is_file() and digest(original) != digest(private_www / original.relative_to(REPO / "www")):
                    raise RuntimeError("Private static-asset mirror differs from source")
            for source, target in OVERLAYS:
                if target.is_relative_to(REPO / "www"):
                    copied = private_www / target.relative_to(REPO / "www")
                    copied.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(source, copied)
        for source, target in OVERLAYS:
            if private_www is not None and target.is_relative_to(REPO / "www"):
                continue
            command.extend(["--ro-bind", str(source), str(target)])
        if private_www is not None:
            command.extend(["--ro-bind", str(private_www), str(REPO / "www")])
        if name in ARTIFACT_DIRS:
            (REPO / ARTIFACT_DIRS[name]).mkdir(parents=True, exist_ok=True)
            artifact.mkdir(parents=True, exist_ok=True)
            command.extend(["--bind", str(artifact), str(REPO / ARTIFACT_DIRS[name])])
        guard = 'ip link set lo up && Rscript --vanilla -e \'source("R/utils.R"); source("R/startup_guard.R"); cops_fixture_guard(); cat("fixture guard: PASS\\n")\' && exec "$@"'
        command.extend(["--unshare-net", "--unshare-pid", "--die-with-parent", "--cap-add", "CAP_NET_ADMIN", "--chdir", str(REPO), "/bin/bash", "-c", guard, "regression"] + argv)
        timeout = 30 if name == "tests/test-sel-live.R" else args.timeout
        try:
            process = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env, timeout=timeout, start_new_session=True)
            output, code = process.stdout, process.returncode
        except subprocess.TimeoutExpired as error:
            output = error.stdout or b""
            if isinstance(output, bytes): output = output.decode(errors="replace")
            code = 124
        elapsed = round(time.monotonic() - started, 2)
        status = "PASS" if code == 0 else "SKIP" if code == 77 else "FAIL"
        if code == 0 and re.search(r"(^|\n)SKIP[ :]", output) and not re.search(r"(^|\n).*(tests: OK|[1-9][0-9]* tests)", output): status = "SKIP"
        logfile.write_text("$ " + shlex.join(command) + "\n" + output + "\nexit=" + str(code) + " elapsed_s=" + str(elapsed) + "\n")
        return {"name": name, "source_sha256": source_hash, "host_source_sha256": host_source_hash, "effective_source": str(effective_case_source), "command": argv, "status": status, "exit_code": code, "elapsed_s": elapsed, "log": str(logfile), "artifacts": str(artifact) if artifact.exists() else None, "last_lines": output.splitlines()[-12:]}

if args.mode == "explicit":
    names = ([args.case] if args.case else []) + args.case_paths
    if not names: parser.error("explicit requires a test path or --case")
    cases = [(name, command_for(name)) for name in names]
elif args.mode == "parse":
    expr = 'files <- c("app.R", list.files("R", pattern="[.]R$", recursive=TRUE, full.names=TRUE)); for (f in files) parse(f); cat(length(files), "R files parse OK\\n")'
    cases = [("R-parse", ["Rscript", "--vanilla", "-e", expr])]
    cases.extend((str(p.relative_to(REPO)), ["node", "--check", str(p.relative_to(REPO))]) for p in sorted((REPO / "www").glob("*.js")))
elif args.mode == "frontend-js": cases = [(name, command_for(name)) for name in FRONTEND]
else:
    names = MANDATORY.copy() if args.mode == "mandatory" else sorted(str(p.relative_to(REPO)) for pattern in ("test*.R", "test*.py") for p in (REPO / "tests").glob(pattern))
    if args.mode == "broad": names = [name for name in names if name not in MANDATORY]
    if args.mode == "final": names = MANDATORY + [name for name in names if name not in MANDATORY]
    cases = [(name, command_for(name)) for name in names]
excluded = dict(EXCLUDED) if args.mode in ("broad", "final") else {}
excluded.update({name: "Explicitly deferred by caller; must be accounted for by a later run." for name in args.exclude})
cases = [(name, command) for name, command in cases if name not in excluded]
results = []
started_at = datetime.datetime.now(datetime.timezone.utc).isoformat()
initial_manifest = source_manifest()
payload = {"phase": phase, "mode": args.mode, "started_at_utc": started_at, "max_workers": args.workers,
  "isolation": "read-only host/source; private fixture and output; PID/network namespaces, loopback only; fixture guard before modules",
  "overlays": [{"source": str(a), "target": str(b), "sha256": digest(a)} for a, b in OVERLAYS],
  "source_before": initial_manifest, "test_set_before": test_manifest(), "excluded": excluded, "results": results}
summary = OUT / (phase + "-" + args.mode + ".json")
with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
    futures = {pool.submit(run_one, name, argv): name for name, argv in cases}
    for future in concurrent.futures.as_completed(futures):
        result = future.result()
        results.append(result)
        payload["results"] = sorted(results, key=lambda row: row["name"])
        summary.write_text(json.dumps(payload, indent=2) + "\n")
        print(json.dumps(result), flush=True)
        print(Path(result["log"]).read_text(), flush=True)
payload["test_set_after"] = test_manifest()
payload["source_after"] = source_manifest()
payload["source_unchanged"] = payload["source_after"] == initial_manifest
payload["overlays_after"] = [{"source": str(a), "target": str(b), "sha256": digest(a)} for a, b in OVERLAYS]
payload["overlays_unchanged"] = payload["overlays_after"] == payload["overlays"]
payload["finished_at_utc"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
payload["counts"] = {state: sum(row["status"] == state for row in results) for state in ("PASS", "FAIL", "SKIP")}
summary.write_text(json.dumps(payload, indent=2) + "\n")
print(json.dumps({"summary": str(summary), "counts": payload["counts"], "excluded": excluded, "source_unchanged": payload["source_unchanged"]}), flush=True)
raise SystemExit(1 if (not payload["source_unchanged"] or not payload["overlays_unchanged"] or any(row["status"] == "FAIL" for row in results)) else 0)
