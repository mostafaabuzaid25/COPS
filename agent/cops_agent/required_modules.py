"""Startup-module contract — read by the UPDATER's wheel verifier, never
imported by the agent itself.

When a future release removes a module it also removes it here, and
verifiers that understand this file honour the payload's declared list
over their own frozen REQUIRED_MODULES — avoiding the
critical_modules_missing loop that blocked 1.2.x -> 1.3.0 self-update
(old stager demanded profile_detect.py from a payload that legitimately
dropped it).  Keep in sync with
cops_updater/pkg_integrity.REQUIRED_MODULES: entries must be modules the
agent cannot START without, not merely modules that ship.
"""

STARTUP_MODULES = (
    "cops_agent/__init__.py",
    "cops_agent/cli.py",
    "cops_agent/config.py",
    "cops_agent/server.py",
    "cops_agent/scheduler.py",
    "cops_agent/netselect.py",
    "cops_agent/heartbeat.py",
    # heartbeat imports ssh_access at module level — the cert-exchange
    # lane is startup-required transitively even though its own paths
    # degrade to no-ops without it.
    "cops_agent/ssh_access.py",
)
