"""COPS Updater — update controller and privileged operations broker.

Replaces cops-privd.  Runs as root on every managed node and owns the
fixed privileged operation set:

    agent.update    pip install --upgrade cops-agent  + restart agent
    updater.update  pip install --upgrade cops-updater + restart itself
    host.reboot     systemctl reboot
    host.shutdown   systemctl poweroff
    agent.set_profile  cops-agent setup <profile> + restart agent

Unlike privd it listens on TCP (default :3837) with the node's mTLS
certificate so the COPS backend can drive updates directly — the agent
no longer proxies privileged operations.  Every operation runs detached
as a transient systemd unit so the service restart the operation
performs can never kill the job before it records its outcome.

Job records live in /var/lib/cops-updater/jobs (persistent across
restarts and reboots).
"""

import os

UPDATER_PORT = int(os.environ.get("COPS_UPDATER_PORT", "3837") or 3837)
JOBS_DIR = "/var/lib/cops-updater/jobs"


def updater_version():
    """Resolution order: COPS_UPDATER_VERSION env, pip dist metadata,
    stamped VERSION file, repo/dev fallbacks."""
    v = os.environ.get("COPS_UPDATER_VERSION", "").strip()
    if v:
        return v
    try:
        from cops_agent import _dist_version
        v = _dist_version("cops-updater")
        if v:
            return v
    except Exception:
        pass
    for cand in ("/usr/share/cops-agent/VERSION", "/opt/COPS/VERSION"):
        try:
            with open(cand, "r", encoding="utf-8") as f:
                v = f.readline().strip()
            if v:
                return v
        except OSError:
            pass
    return "1.0.0"


__version__ = updater_version()
