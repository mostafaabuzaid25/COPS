#!/usr/bin/env python3
"""HTTPS-only COPS mTLS device enrollment service."""

from __future__ import annotations

import asyncio
import hmac
import html
import ipaddress
import logging
import re
import subprocess
import time
from pathlib import Path
from urllib.parse import parse_qs

from fastapi import FastAPI, Request
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, PlainTextResponse, Response

from .pki import certificate_fingerprint, sign_device_csr
from .settings import Settings
from .storage import DeviceStore
from .views import (
    BROWSER_OPTIONS,
    OS_OPTIONS,
    code_entry,
    detect_platform,
    document,
    enrollment_start,
    package_ready,
    powershell_installer,
    unix_installer,
)


LOG = logging.getLogger("cops-device-enrollment")
USERNAME_RE = re.compile(r"^[a-z_][a-z0-9_.-]{0,30}[a-z0-9_$]$|^[a-z_]$")
EMAIL_CODE_RE = re.compile(r"^[0-9A-F]{8}(?:-[0-9A-F]{8}){3}$")
TOKEN_RE = re.compile(r"^[A-Za-z0-9_-]{40,64}$")


def validate_username(value: str) -> str | None:
    username = (value or "").strip().lower()
    return username if len(username) <= 32 and USERNAME_RE.fullmatch(username) else None


def read_secret(path: Path) -> str:
    try:
        value = path.read_text(encoding="utf-8").strip()
    except OSError:
        return ""
    return value if len(value) >= 32 else ""


def proxy_is_trusted(request: Request, settings: Settings, require_https: bool = True) -> bool:
    peer = request.client.host if request.client else ""
    expected = read_secret(settings.proxy_secret_file)
    supplied = request.headers.get("x-cops-proxy-secret", "")
    forwarded_host = request.headers.get("x-forwarded-host", request.headers.get("host", "")).split(":", 1)[0].lower()
    proto = request.headers.get("x-forwarded-proto", "").lower()
    return (
        peer in {"127.0.0.1", "::1"}
        and bool(expected)
        and hmac.compare_digest(expected, supplied)
        and forwarded_host in {settings.hostname, settings.enrollment_hostname}
        and (not require_https or proto == "https")
    )


def source_ip(request: Request, settings: Settings) -> str:
    peer = request.client.host if request.client else ""
    if not proxy_is_trusted(request, settings, require_https=False):
        return peer[:64]
    candidate = request.headers.get("x-forwarded-for", "").split(",", 1)[0].strip()
    try:
        return str(ipaddress.ip_address(candidate)) if candidate else peer
    except ValueError:
        return peer[:64]


def bearer_token(request: Request) -> str:
    value = request.headers.get("authorization", "")
    if not value.startswith("Bearer "):
        return ""
    token = value[7:].strip()
    return token if TOKEN_RE.fullmatch(token) else ""


def client_serial(request: Request) -> str:
    value = request.headers.get("x-cops-client-serial", "")
    return "".join(ch for ch in value.upper() if ch in "0123456789ABCDEF")


def client_verified(request: Request) -> bool:
    return request.headers.get("x-cops-client-verify", "") == "SUCCESS" and bool(client_serial(request))


def run_authorization_helper(settings: Settings, action: str, username: str, code: str = "") -> bool:
    if action not in {"request", "verify"} or validate_username(username) != username:
        return False
    if not settings.authorization_helper.is_file() or not settings.authorization_helper.stat().st_mode & 0o100:
        return False
    try:
        result = subprocess.run(
            [str(settings.authorization_helper), action, username],
            input=(code + "\n") if action == "verify" else "",
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=12,
            check=False,
            shell=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    expected = "SENT" if action == "request" else "AUTHORIZED"
    return result.returncode == 0 and result.stdout.strip() == expected


def html_response(settings: Settings, title: str, content: str, status: int = 200) -> HTMLResponse:
    return HTMLResponse(document(settings.hostname, title, content), status_code=status)


def unavailable(settings: Settings, status: int = 503) -> HTMLResponse:
    return html_response(settings, "Enrollment unavailable", """
<section class="card"><span class="eyebrow">Device enrollment</span><h1>Enrollment is unavailable</h1>
<p>Contact a COPS administrator. No credential or private key was accepted.</p></section>""", status)


def create_app(settings: Settings | None = None) -> FastAPI:
    settings = settings or Settings.from_env()
    store = DeviceStore(settings.database, settings.token_ttl_seconds)
    app = FastAPI(title="COPS mTLS Device Enrollment", docs_url=None, redoc_url=None, openapi_url=None)
    app.state.settings = settings
    app.state.store = store

    @app.middleware("http")
    async def security_boundary(request: Request, call_next):
        if request.url.path != "/healthz" and not proxy_is_trusted(request, settings):
            store.event("mtls_failed", source_ip=source_ip(request, settings), detail="untrusted_proxy_or_non_https")
            return Response(status_code=404)
        response = await call_next(request)
        response.headers["Cache-Control"] = "no-store, max-age=0"
        response.headers["Pragma"] = "no-cache"
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Referrer-Policy"] = "no-referrer"
        response.headers["Permissions-Policy"] = "camera=(), microphone=(), geolocation=(), payment=()"
        response.headers["Content-Security-Policy"] = (
            "default-src 'none'; style-src 'self'; img-src 'self'; "
            "form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
        )
        return response

    @app.get("/healthz")
    async def healthz(request: Request):
        if not request.client or request.client.host not in {"127.0.0.1", "::1"}:
            return Response(status_code=404)
        return PlainTextResponse("ok\n")

    @app.get("/enroll/assets/bootstrap.css")
    async def stylesheet():
        return FileResponse(Path(__file__).with_name("static") / "bootstrap.css",
                            media_type="text/css; charset=utf-8")

    @app.get("/enroll")
    async def enroll(request: Request):
        if settings.mtls_mode == "disabled":
            return unavailable(settings, 404)
        selected_os, browser = detect_platform(request.headers.get("user-agent", ""))
        return HTMLResponse(enrollment_start(settings.hostname, selected_os, browser))

    @app.post("/enroll/request")
    async def enrollment_request(request: Request):
        if settings.mtls_mode == "disabled":
            return unavailable(settings, 404)
        ip = source_ip(request, settings)
        started = time.monotonic()
        fields = parse_qs((await request.body()).decode("utf-8", "replace"), keep_blank_values=True)
        username = validate_username(fields.get("username", [""])[0])
        selected_os = fields.get("selected_os", [""])[0]
        browser = fields.get("browser", [""])[0]
        if selected_os not in OS_OPTIONS:
            selected_os, detected_browser = detect_platform(request.headers.get("user-agent", ""))
            browser = browser if browser in BROWSER_OPTIONS else detected_browser
        if browser not in BROWSER_OPTIONS:
            browser = "other"
        allowed = store.rate_allowed("enrollment_request_ip", ip, 6, 600)
        user_allowed = store.rate_allowed("enrollment_request_user", username or "invalid", 3, 600)
        sent = bool(username and allowed and user_allowed and
                    run_authorization_helper(settings, "request", username))
        store.event("enrollment_requested", username=username, source_ip=ip,
                    detail="accepted_for_delivery" if sent else "generic_response")
        await asyncio.sleep(max(0.0, 0.4 - (time.monotonic() - started)))
        # Always render the same next step to avoid account and access-state enumeration.
        return HTMLResponse(code_entry(settings.hostname, username or "", selected_os, browser))

    @app.post("/enroll/authorize")
    async def enrollment_authorize(request: Request):
        ip = source_ip(request, settings)
        started = time.monotonic()
        fields = parse_qs((await request.body()).decode("utf-8", "replace"), keep_blank_values=True)
        username = validate_username(fields.get("username", [""])[0])
        code = fields.get("code", [""])[0].strip().upper()
        selected_os = fields.get("selected_os", ["linux"])[0]
        browser = fields.get("browser", ["other"])[0]
        if selected_os not in OS_OPTIONS:
            selected_os = "linux"
        if browser not in BROWSER_OPTIONS:
            browser = "other"
        rate_ok = store.rate_allowed("enrollment_code_ip", ip, 8, 600)
        valid = bool(username and EMAIL_CODE_RE.fullmatch(code) and rate_ok and
                     run_authorization_helper(settings, "verify", username, code))
        await asyncio.sleep(max(0.0, 0.4 - (time.monotonic() - started)))
        if not valid:
            store.event("enrollment_authorization_failed", username=username, source_ip=ip,
                        detail="generic_rejection")
            return HTMLResponse(enrollment_start(
                settings.hostname, selected_os, browser,
                "Unable to authorize this device. Check the code or request a new one."
            ), status_code=400 if rate_ok else 429)
        try:
            token, row = store.create_authorization(username, ip, selected_os, browser)
            server_raw, server_formatted = certificate_fingerprint(settings.server_ca_certificate)
            device_raw, device_formatted = certificate_fingerprint(settings.device_ca_certificate)
        except (OSError, ValueError, RuntimeError):
            LOG.exception("Device authorization could not load public CA metadata")
            return unavailable(settings)
        response = HTMLResponse(package_ready(
            settings.hostname, username, selected_os, browser,
            server_formatted, device_formatted, settings.token_ttl_seconds // 60,
        ))
        response.set_cookie(
            "cops_device_enrollment", token, max_age=settings.token_ttl_seconds,
            secure=True, httponly=True, samesite="strict", path="/enroll",
        )
        return response

    def package_context(request: Request):
        token = request.cookies.get("cops_device_enrollment", "")
        row = store.get_authorization(token)
        if row is None or row["status"] != "AUTHORIZED":
            return None
        try:
            server_raw, _ = certificate_fingerprint(settings.server_ca_certificate)
            device_raw, _ = certificate_fingerprint(settings.device_ca_certificate)
        except (OSError, ValueError):
            return None
        return token, row, server_raw, device_raw

    @app.get("/enroll/package/windows.ps1")
    async def windows_package(request: Request):
        context = package_context(request)
        if context is None:
            return unavailable(settings, 403)
        token, row, server_fp, device_fp = context
        response = PlainTextResponse(
            powershell_installer(token, settings.hostname, server_fp, device_fp),
            media_type="text/plain; charset=utf-8",
        )
        response.headers["Content-Disposition"] = 'attachment; filename="Enroll-COPS-Device.ps1"'
        return response

    @app.get("/enroll/package/unix.sh")
    async def unix_package(request: Request):
        context = package_context(request)
        if context is None:
            return unavailable(settings, 403)
        token, row, server_fp, device_fp = context
        response = PlainTextResponse(
            unix_installer(token, settings.hostname, server_fp, device_fp),
            media_type="text/plain; charset=utf-8",
        )
        response.headers["Content-Disposition"] = 'attachment; filename="enroll-cops-device.sh"'
        return response

    @app.post("/enroll/api/issue")
    async def issue_certificate(request: Request):
        ip = source_ip(request, settings)
        if not store.rate_allowed("certificate_issue_ip", ip, 8, 600):
            return JSONResponse({"error": "certificate issuance unavailable"}, status_code=429)
        token = bearer_token(request)
        enrollment = store.reserve_authorization(token)
        if enrollment is None:
            store.event("certificate_issue_failed", source_ip=ip, detail="invalid_expired_or_reused_authorization")
            return JSONResponse({"error": "certificate issuance unavailable"}, status_code=403)
        try:
            issued = sign_device_csr(settings, await request.body())
            store.complete_issuance(enrollment, issued)
        except (OSError, ValueError, RuntimeError):
            store.issuance_failed(enrollment["enrollment_id"], "csr_or_ca_failure")
            store.event("certificate_issue_failed", enrollment_id=enrollment["enrollment_id"],
                        username=enrollment["username"], source_ip=ip, detail="csr_or_ca_failure")
            return JSONResponse({"error": "certificate issuance unavailable"}, status_code=400)
        return JSONResponse({
            "device_id": issued["device_id"],
            "certificate_serial": issued["serial"],
            "certificate_fingerprint": issued["fingerprint"],
            "issued_at": issued["issued_at"],
            "expires_at": issued["expires_at"],
            "certificate_pem": issued["certificate_pem"],
            "device_ca_pem": issued["device_ca_pem"],
        })

    @app.post("/enroll/api/verify")
    async def verify_certificate(request: Request):
        ip = source_ip(request, settings)
        if not client_verified(request):
            store.event("mtls_failed", source_ip=ip, detail="client_not_verified")
            return JSONResponse({"verified": False}, status_code=403)
        row = store.mark_seen(client_serial(request), ip)
        if row is None or row["status"] != "ACTIVE":
            store.event("mtls_failed", source_ip=ip, serial=client_serial(request),
                        detail="unknown_or_inactive_device")
            return JSONResponse({"verified": False}, status_code=403)
        return JSONResponse({"verified": True, "device_id": row["device_id"],
                             "expires_at": row["expires_at"]})

    @app.get("/ca/server-root-ca.crt")
    async def server_ca():
        if not settings.server_ca_certificate.is_file():
            return Response(status_code=503)
        return FileResponse(settings.server_ca_certificate, media_type="application/x-x509-ca-cert",
                            filename="cops-server-root-ca.crt")

    @app.get("/ca/device-ca.crt")
    async def device_ca():
        if not settings.device_ca_certificate.is_file():
            return Response(status_code=503)
        return FileResponse(settings.device_ca_certificate, media_type="application/x-x509-ca-cert",
                            filename="cops-device-ca.crt")

    @app.get("/internal/status")
    async def internal_status(request: Request):
        expected = read_secret(settings.proxy_secret_file)
        supplied = request.headers.get("x-cops-internal-secret", "")
        if not expected or not hmac.compare_digest(expected, supplied):
            return Response(status_code=404)
        server_raw, server_formatted = certificate_fingerprint(settings.server_ca_certificate)
        device_raw, device_formatted = certificate_fingerprint(settings.device_ca_certificate)
        return JSONResponse({"hostname": settings.hostname, "mtls_mode": settings.mtls_mode,
                             "server_ca_sha256": server_formatted,
                             "device_ca_sha256": device_formatted,
                             "devices": store.summary()})

    return app


app = create_app()
