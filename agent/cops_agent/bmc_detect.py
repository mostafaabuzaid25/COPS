"""BMC identity field contract for the target agent — in-band retired.

The canonical Agent<->inventory reconciliation key historically was the
BMC address read through the node's own local IPMI channel.  In-band
IPMI is now fully retired AND purged: the agent never opens the local
IPMI channel, never shells out to BMC tooling, and never probes the
network for a management controller.  All BMC execution is
management-side FreeIPMI OOB exclusively (R/services/oob_service.R).

``detect_bmc_ip`` is retained only as the stable report shim: it returns
an honest empty identity so heartbeat and enrollment payloads keep the
``bmc_ip`` / ``bmc_ip_source`` / ``bmc_ip_detected_at`` field shape
while reporting nothing the agent cannot verify.  Pre-retirement
agents already deployed continue to report their legacy values;
identity binding for new agents comes from operator assignment and
registry records — never a node-local probe.

Reported fields: ``bmc_ip``, ``bmc_ip_source``, ``bmc_ip_detected_at``.
"""


def detect_bmc_ip(state_dir=None):
    """Return ``(None, "", "")`` — the agent reports no BMC identity.

    ``state_dir`` is accepted for call-site compatibility and is
    intentionally unused: no probe runs and no cache is read or
    written.  An empty report is the honest value — fabricating or
    recycling an unverified address would poison the registry's
    Agent<->inventory reconciliation key.
    """
    return None, "", ""
