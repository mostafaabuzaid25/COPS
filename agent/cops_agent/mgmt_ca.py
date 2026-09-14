"""Management CA distribution + peer-role classification.

The management CA is a SEPARATE trust root from the agent CA:

    agent CA      -> signs node certificates (proof of node identity)
    management CA -> signs the COPS backend client certificate
                     (proof of operator authority)

cops-agent and cops-updater both verify TLS peers against the agent CA;
loading the management CA alongside it lets them distinguish
"an enrolled node" from "the management backend" by issuer CN.

Distribution: the CA cert is a public anchor served from the edge at
GET /api/v1/agents/mgmt-ca and delivered in the enrollment reply.  Nodes
fetch it over the agent-CA-verified channel, so the anchor is not
bootstrap-trusted.
"""

import hashlib
import os
import ssl
import sys
import urllib.request

MGMT_CA_FILE = os.environ.get("COPS_MGMT_CA_FILE",
                              "/etc/cops-agent/mgmt-ca.crt")
MGMT_ISSUER_CN = "COPS Management CA"
MGMT_CA_PATH = "/api/v1/agents/mgmt-ca"


def issuer_cn(cert):
    """Issuer commonName from a getpeercert() dict."""
    try:
        for rdn in cert.get("issuer") or ():
            for k, v in rdn:
                if k == "commonName":
                    return v
    except Exception:
        pass
    return ""


def cert_fingerprint(der):
    """'sha256:<hex>' for a DER certificate."""
    if not der:
        return ""
    return "sha256:" + hashlib.sha256(der).hexdigest()


def peer_role(cert, der, local_cert_fp="", legacy_peer_ca=False):
    """Classify a TLS peer: 'management', 'self', or '' (denied).

      * issuer CN "COPS Management CA" -> management
      * peer fingerprint == the local enrolled cert -> self
      * anything else -> denied (other nodes' agent certs are not
        operator credentials), unless legacy_peer_ca is set — the
        deprecated migration mode that accepts any agent-CA peer.
    """
    if not cert or not der:
        return ""
    if issuer_cn(cert) == MGMT_ISSUER_CN:
        return "management"
    fp = cert_fingerprint(der)
    if local_cert_fp and fp == local_cert_fp:
        return "self"
    return "management" if legacy_peer_ca else ""


def local_cert_fingerprint(cfg):
    """sha256 fingerprint of this node's enrolled certificate."""
    try:
        der = ssl.PEM_cert_to_DER_cert(open(cfg.cert_file).read())
    except Exception:
        return ""
    return cert_fingerprint(der)


def ensure_mgmt_ca(cfg, quiet=False):
    """Return the management CA path, fetching it from the enrolled edge
    over the agent-CA-verified channel when absent.

    Self-healing distribution: the edge's own cert chains to the agent
    CA, so the fetched anchor inherits existing trust — no TOFU prompt.
    Returns None when the CA is unavailable (management-role peers then
    cannot verify; fail closed)."""
    if os.path.isfile(MGMT_CA_FILE):
        return MGMT_CA_FILE
    url = (getattr(cfg, "server", "") or "").rstrip("/")
    if not url.startswith("https://") or not cfg.has_mtls():
        return None
    try:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.load_verify_locations(cfg.ca_file)
        ctx.check_hostname = True
        req = urllib.request.Request(url + MGMT_CA_PATH)
        opener = urllib.request.build_opener(
            urllib.request.HTTPSHandler(context=ctx))
        with opener.open(req, timeout=15) as resp:
            pem = resp.read()
        if b"BEGIN CERTIFICATE" not in pem:
            return None
        d = os.path.dirname(MGMT_CA_FILE)
        if d:
            os.makedirs(d, exist_ok=True)
        tmp = MGMT_CA_FILE + ".tmp"
        with open(tmp, "wb") as f:
            f.write(pem)
        os.chmod(tmp, 0o644)
        os.replace(tmp, MGMT_CA_FILE)
        if not quiet:
            sys.stderr.write("cops: fetched management CA from %s\n"
                             % url)
        return MGMT_CA_FILE
    except Exception as e:
        if not quiet:
            sys.stderr.write("cops: management CA fetch from %s "
                             "failed: %s\n" % (url, e))
        return None
