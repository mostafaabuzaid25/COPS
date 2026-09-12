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
    privd       client for the cops-privd privileged Unix-socket broker
    privd_server the cops-privd broker itself (runs as root)
    heartbeat   management heartbeat loop
    enroll      ``cops-agent setup`` enrollment/bootstrap flow
    cli         argparse entry point for bin/cops-agent
"""

import os

API_VERSION = "v1"
SCHEMA_VERSION = "1"


def agent_version():
    """Return the agent version string.

    Resolution order: COPS_AGENT_VERSION env, legacy COPS_EXPORTER_VERSION env,
    the packaged VERSION file, then the repository VERSION file.
    """
    for env in ("COPS_AGENT_VERSION", "COPS_EXPORTER_VERSION"):
        v = os.environ.get(env, "").strip()
        if v:
            return v
    base = os.path.dirname(os.path.dirname(os.path.dirname(
        os.path.abspath(__file__))))
    # The RPM-stamped VERSION is authoritative for an installed agent; the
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
