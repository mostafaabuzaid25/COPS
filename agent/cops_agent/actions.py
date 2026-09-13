"""Signed action request validation for Agent Mode operations.

Privileged lifecycle operations (agent.update, host.reboot, host.shutdown)
arrive as POSTs to ``/api/v1/agent/actions/<op>`` from the COPS management
host.  Validation enforces, in order:

  1. Transport authentication — mTLS client cert when enrolled, else the
     legacy X-COPS-Token (fail closed when neither is configured).
  2. Request shape — ``request_id``, ``operation``, optional ``target``.
  3. Target binding — when ``target`` is present it must match this agent's
     identity (agent_id or hostname); wrong-target requests are refused.
  4. Expiry — ``expires_at``/``not_after`` must be in the future and no more
     than ``MAX_SKEW_S`` ahead; missing expiry defaults to a short window.
  5. Replay defense — request_ids are remembered (persisted to the runtime
     dir) for ``REPLAY_TTL_S``; repeats are refused.
  6. Optional signature — when a token is configured and the request carries
     ``signature``, it must be HMAC-SHA256(token, canonical body).

The validator never executes anything — it returns a normalized decision;
the server maps approved operations to fixed cops-updater operations.
"""

import hashlib
import hmac
import json
import os
import time

MAX_SKEW_S = 300          # requests may not be valid more than 5 min out
DEFAULT_TTL_S = 120       # requests without expiry get 2 minutes
REPLAY_TTL_S = 3600       # remember request ids for one hour
MAX_REQUEST_ID = 128


class ReplayCache(object):
    """File-backed seen-request-id store (survives agent restarts)."""

    def __init__(self, path):
        self.path = path
        self._seen = {}
        self._load()

    def _load(self):
        try:
            with open(self.path, "r", encoding="utf-8") as f:
                raw = json.load(f)
            now = time.time()
            self._seen = {k: v for k, v in raw.items()
                          if isinstance(v, (int, float)) and
                          now - v < REPLAY_TTL_S}
        except (OSError, ValueError):
            self._seen = {}

    def _save(self):
        try:
            os.makedirs(os.path.dirname(self.path), exist_ok=True)
            tmp = self.path + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(self._seen, f)
            os.replace(tmp, self.path)
        except OSError:
            pass

    def check_and_mark(self, request_id):
        """True when fresh; False when replayed."""
        now = time.time()
        # prune
        if len(self._seen) > 8192:
            self._seen = {k: v for k, v in self._seen.items()
                          if now - v < REPLAY_TTL_S}
        if request_id in self._seen and now - self._seen[request_id] < REPLAY_TTL_S:
            return False
        self._seen[request_id] = now
        self._save()
        return True


def _canonical_body(body):
    return json.dumps(body, sort_keys=True, separators=(",", ":"))


class ActionValidator(object):
    def __init__(self, cfg, replay_path=None):
        self.cfg = cfg
        path = replay_path or os.path.join(cfg.runtime_dir,
                                           "seen-requests.json")
        self.replay = ReplayCache(path)

    def _request_id_ok(self, request_id):
        return (isinstance(request_id, str) and
                0 < len(request_id) <= MAX_REQUEST_ID)

    def _expiry_ok(self, body):
        now = time.time()
        exp = body.get("expires_at", body.get("not_after"))
        if exp is None:
            return True  # validator applies DEFAULT_TTL via issued_at
        try:
            exp = float(exp)
        except (TypeError, ValueError):
            return False
        return now < exp <= now + MAX_SKEW_S + DEFAULT_TTL_S

    def _issued_ok(self, body):
        issued = body.get("issued_at")
        if issued is None:
            return body.get("expires_at") is not None or \
                body.get("not_after") is not None
        try:
            issued = float(issued)
        except (TypeError, ValueError):
            return False
        return time.time() - issued <= DEFAULT_TTL_S

    def _target_ok(self, body, identity):
        target = body.get("target") or body.get("asset_id")
        if not target:
            return True
        return str(target) in {identity.get("agent_id", ""),
                               (identity.get("os") or {}).get("hostname", ""),
                               (identity.get("os") or {}).get("fqdn", "")}

    def _signature_ok(self, body, token):
        sig = body.get("signature")
        if sig is None:
            return True
        if not token:
            return False
        check = dict(body)
        check.pop("signature", None)
        expect = hmac.new(token.encode("utf-8"),
                          _canonical_body(check).encode("utf-8"),
                          hashlib.sha256).hexdigest()
        return hmac.compare_digest(str(sig), "sha256:" + expect) or \
            hmac.compare_digest(str(sig), expect)

    def validate(self, operation, body, identity, authenticated=False):
        """Return (ok, status, message, request_id).

        ``authenticated`` indicates transport auth already succeeded (mTLS
        peer or valid X-COPS-Token) — the server decides that first.
        """
        if not authenticated:
            return False, "authorization", "unauthenticated", None
        if not isinstance(body, dict):
            return False, "invalid_request", "body must be a JSON object", None
        op = body.get("operation") or operation
        if op != operation:
            return False, "invalid_request", "operation mismatch", None
        request_id = body.get("request_id") or body.get("id")
        if not self._request_id_ok(request_id):
            return False, "invalid_request", "missing/invalid request_id", None
        if not self._target_ok(body, identity):
            return False, "invalid_request", "request target does not match this agent", request_id
        if not self._expiry_ok(body):
            return False, "invalid_request", "request expired or expiry too far ahead", request_id
        if not self._issued_ok(body):
            return False, "invalid_request", "request too old (replay window)", request_id
        if not self._signature_ok(body, self.cfg.token):
            return False, "authorization", "bad request signature", request_id
        if not self.replay.check_and_mark(request_id):
            return False, "invalid_request", "duplicate request_id (replay)", request_id
        return True, "", "", request_id
