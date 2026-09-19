"""systemd unit templates for the pip-installed agent stack.

Single source of truth for the service units — ``cops-agent setup``
writes them to /etc/systemd/system and ``install.sh`` depends on that
same path, so a ``pip install --upgrade`` can ship unit changes through
the normal update flow.

Both services run as root: the updater owns fixed privileged operations
and the agent needs /proc + /sys + local commands.  The updater binds
:3837 (mTLS); the agent binds :3835.
"""

import os
import sys

UNIT_DIR = "/etc/systemd/system"

AGENT_UNIT = """\
[Unit]
Description=COPS Target Agent (telemetry, identity, lifecycle API)
Documentation=https://cops/agent
After=network-online.target cops-updater.service
Wants=network-online.target
# The agent still serves telemetry without the updater — updates and host
# actions simply report unsupported while the updater is absent.
Wants=cops-updater.service

[Service]
Type=simple
Environment=COPS_AGENT_CONFIG=/etc/cops-agent/agent.yml
Environment=COPS_AGENT_STATE_DIR=/var/lib/cops-agent
ExecStart=%s/cops-agent serve
Restart=on-failure
RestartSec=5
# Owns /run/cops (replay cache) — without RuntimeDirectory the dir never
# exists and ProtectSystem/ReadWritePaths fail the whole mount namespace.
RuntimeDirectory=cops

# Hardening: the agent needs /proc + /sys + local commands, nothing else.
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
# /etc/cops-agent must stay writable: the heartbeat persists an adopted
# server edge back into agent.yml (the stale-server self-heal).
ReadWritePaths=/var/lib/cops-agent /run/cops /etc/cops-agent

[Install]
WantedBy=multi-user.target
"""

UPDATER_UNIT = """\
[Unit]
Description=COPS update controller + privileged operations broker
Documentation=https://cops/agent
After=local-fs.target
Before=cops-agent.service

[Service]
Type=simple
User=root
Group=root
Environment=COPS_AGENT_CONFIG=/etc/cops-agent/agent.yml
ExecStart=%s/cops-updater serve
Restart=on-failure
RestartSec=3

# The updater needs pip/systemctl and write access to site-packages —
# no ProtectSystem (the pip install path must stay writable).
NoNewPrivileges=false
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
"""


def _bin_dir():
    """Where console scripts land: the running interpreter's own bin dir
    (the per-host venv ``/<hostname>_cops_agent/bin``), with the legacy
    system locations as fallback."""
    own = os.path.dirname(sys.executable)
    for cand in (own, "/usr/local/bin", "/usr/bin"):
        if os.path.isfile(os.path.join(cand, "cops-agent")):
            return cand
    return own


def render_units(bindir=None):
    b = bindir or _bin_dir()
    return {"cops-agent.service": AGENT_UNIT % b,
            "cops-updater.service": UPDATER_UNIT % b}


def ensure_units(bindir=None, unit_dir=UNIT_DIR):
    """Write both unit files when missing or stale.  Returns the list of
    unit paths written."""
    written = []
    for name, text in render_units(bindir).items():
        path = os.path.join(unit_dir, name)
        try:
            with open(path, "r", encoding="utf-8") as f:
                if f.read() == text:
                    continue
        except OSError:
            pass
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(path, 0o644)
        written.append(path)
    if written:
        import subprocess
        subprocess.call(["systemctl", "daemon-reload"],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return written
