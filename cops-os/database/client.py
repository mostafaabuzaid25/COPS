"""Typed lifecycle client. Never accepts SQL or arbitrary API paths."""
import json
import re
import ssl
from urllib.parse import urlsplit
from urllib.error import HTTPError
from urllib.request import (Request, build_opener, HTTPRedirectHandler,
                            HTTPSHandler, ProxyHandler)


MAX_RESPONSE_BYTES = 1024 * 1024


class RejectRedirects(HTTPRedirectHandler):
    def redirect_request(self, request, response, code, message, headers, new_url):
        raise HTTPError(request.full_url, code, "database redirects are prohibited",
                        headers, response)


class Client:
    def __init__(self, endpoint, token, ca_file=None):
        if not isinstance(endpoint, str) or any(c.isspace() or ord(c) < 32 for c in endpoint):
            raise ValueError("invalid database endpoint")
        parsed = urlsplit(endpoint)
        if not parsed.hostname or parsed.port == 0:
            raise ValueError("database endpoint requires a host and valid port")
        if parsed.scheme not in ("http", "https") or parsed.username or parsed.password or parsed.query or parsed.fragment:
            raise ValueError("invalid database endpoint")
        if parsed.scheme == "http" and parsed.hostname != "127.0.0.1":
            raise ValueError("HTTP is limited to loopback fixtures")
        self.endpoint = endpoint.rstrip("/")
        self.token = token
        self.context = ssl.create_default_context(cafile=ca_file)
        # Credentials are scoped to this endpoint; neither redirects nor
        # environment-configured HTTP proxies may forward them elsewhere.
        self.opener = build_opener(ProxyHandler({}), HTTPSHandler(context=self.context),
                                   RejectRedirects())

    def _request(self, method, path):
        request = Request(self.endpoint + path, method=method,
                          headers={"Authorization": "Bearer " + self.token})
        with self.opener.open(request, timeout=20) as response:
            declared = response.headers.get("Content-Length")
            if declared is not None:
                try:
                    size = int(declared)
                except ValueError as exc:
                    raise ValueError("invalid database response length") from exc
                if size < 0 or size > MAX_RESPONSE_BYTES:
                    raise ValueError("database response exceeds size limit")
            body = response.read(MAX_RESPONSE_BYTES + 1)
            if len(body) > MAX_RESPONSE_BYTES:
                raise ValueError("database response exceeds size limit")
            return json.loads(body)

    @staticmethod
    def _name(name):
        if not re.fullmatch(r"[a-z][a-z0-9-]{0,62}", name):
            raise ValueError("invalid database name")
        return name

    def health(self):
        return self._request("GET", "/v1/health")

    def integrity(self, name):
        return self._request("GET", "/v1/databases/" + self._name(name) + "/integrity")

    def backup(self, name):
        return self._request("POST", "/v1/databases/" + self._name(name) + "/backups")
