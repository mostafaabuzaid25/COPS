"""COPS Target Agent.

Evolves the former ``bin/cops-exporter`` single-file exporter into a modular,
profile-driven managed agent.  The agent is the only supported collection
endpoint on a managed node: it reads local OS evidence (``/proc``, ``/sys``,
bounded read-only commands, Slurm commands on scheduler profiles) and serves
normalized JSON to the COPS management host over HTTP/mTLS.

Package layout:
    config      environment + agent.yml configuration and profiles
    util        subprocess/file helpers shared by collectors
    legacy      verbatim compatibility probes and payload builders
    collectors  per-domain collectors (system, slurm, identity, ...)
    scheduler   cadence-tiered local collection cache
    server      HTTP request handler and route table
    actions     signed/expiring action request validation + replay defense
    updater     client for the cops-updater privileged broker
    units       systemd unit templates written by ``cops-agent setup``
    heartbeat   management heartbeat loop
    enroll      ``cops-agent setup`` enrollment/bootstrap flow
    cli         argparse entry point for bin/cops-agent
"""

import os

API_VERSION = "v1"
SCHEMA_VERSION = "1"


def _dist_version(name):
    """Version recorded by pip at install time (dist-info METADATA).

    Python 3.6-safe: importlib.metadata is 3.8+, pkg_resources needs
    setuptools, so the last resort parses the dist-info directory name /
    METADATA header directly.
    """
    try:
        import importlib.metadata as md
        v = md.version(name)
        if v:
            return v
    except Exception:
        pass
    try:
        import pkg_resources
        v = pkg_resources.get_distribution(name).version
        if v:
            return v
    except Exception:
        pass
    import glob
    import sys
    norm = name.replace("-", "_").lower()
    for base in sys.path:
        for di in glob.glob(os.path.join(base, norm + "-*.dist-info")):
            try:
                with open(os.path.join(di, "METADATA"),
                          "r", encoding="utf-8") as f:
                    for line in f:
                        if line.startswith("Version:"):
                            return line.split(":", 1)[1].strip()
            except OSError:
                continue
            # No readable METADATA — the dist-info dir name carries it.
            tail = os.path.basename(di)[len(norm) + 1:-len(".dist-info")]
            if tail:
                return tail
    return ""


def agent_version():
    """Return the agent version string.

    Resolution order: COPS_AGENT_VERSION env, legacy COPS_EXPORTER_VERSION
    env, the pip-installed dist metadata, the packaged VERSION file, then
    the repository VERSION file.
    """
    for env in ("COPS_AGENT_VERSION", "COPS_EXPORTER_VERSION"):
        v = os.environ.get(env, "").strip()
        if v:
            return v
    v = _dist_version("cops-agent")
    if v:
        return v
    base = os.path.dirname(os.path.dirname(os.path.dirname(
        os.path.abspath(__file__))))
    # The packaged VERSION is authoritative for an installed agent; the
    # repository VERSION (the COPS *app* version) is only a dev fallback and
    # must not shadow the package version on co-located hosts.
    for cand in ("/usr/share/cops-agent/VERSION",
                 os.path.join(base, "VERSION"),
                 "/opt/COPS/VERSION"):
        try:
            with open(cand, "r", encoding="utf-8") as f:
                v = f.readline().strip()
            if v:
                return v
        except OSError:
            pass
    return "1.0.0"


__version__ = agent_version()
