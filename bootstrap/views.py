"""HTML and enrollment-package rendering for supported operating systems."""

from __future__ import annotations

import html
from urllib.parse import quote


OS_OPTIONS = {
    "windows": "Windows",
    "macos": "macOS",
    "rhel": "RHEL / Rocky / AlmaLinux",
    "ubuntu": "Ubuntu / Debian",
    "linux": "Other Linux",
}
BROWSER_OPTIONS = {
    "edge": "Microsoft Edge",
    "chrome": "Google Chrome",
    "firefox": "Mozilla Firefox",
    "safari": "Safari",
    "other": "Other browser",
}


def detect_platform(user_agent: str) -> tuple[str, str]:
    ua = (user_agent or "").lower()
    if "windows" in ua:
        selected_os = "windows"
    elif "macintosh" in ua or "mac os" in ua:
        selected_os = "macos"
    elif any(item in ua for item in ("rhel", "rocky", "almalinux", "fedora")):
        selected_os = "rhel"
    elif "ubuntu" in ua or "debian" in ua:
        selected_os = "ubuntu"
    else:
        selected_os = "linux"
    if "edg/" in ua:
        browser = "edge"
    elif "firefox/" in ua:
        browser = "firefox"
    elif "chrome/" in ua:
        browser = "chrome"
    elif "safari/" in ua:
        browser = "safari"
    else:
        browser = "other"
    return selected_os, browser


def options_html(options: dict[str, str], selected: str) -> str:
    return "".join(
        f'<option value="{html.escape(key)}"{" selected" if key == selected else ""}>{html.escape(label)}</option>'
        for key, label in options.items()
    )


def document(hostname: str, title: str, content: str) -> str:
    return f"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{html.escape(title)} · COPS</title><link rel="stylesheet" href="/enroll/assets/bootstrap.css"></head>
<body><main class="shell"><header class="brand"><span class="mark" aria-hidden="true"><i></i><i></i></span>
<span><b>COPS</b><small>Cluster Operations Platform &amp; Services</small></span></header>{content}
<footer>HTTPS device enrollment · Device keys are generated locally and never sent to COPS.</footer></main></body></html>"""


def enrollment_start(hostname: str, detected_os: str, browser: str, message: str = "") -> str:
    notice = f'<aside class="warning">{html.escape(message)}</aside>' if message else ""
    return document(hostname, "Device enrollment", f"""
<section class="card hero"><span class="eyebrow">HTTPS + mutual TLS</span><h1>Enroll this device for COPS</h1>
<p>COPS uses a unique client certificate to approve the device. This is separate from your normal username, TOTP authentication, and role authorization.</p>
<aside class="warning"><b>Security boundary:</b> never continue through a server-certificate warning. This page must already show a trusted HTTPS connection.</aside></section>
{notice}<section class="card"><span class="step">1</span><h2>Request a one-time authorization code</h2>
<p>The code is sent to the institutional email address associated with an already-approved COPS Linux account. Knowing a username is not enough to enroll.</p>
<form method="post" action="/enroll/request"><label>Linux Username<input name="username" autocomplete="username" maxlength="32" required></label>
<label>Operating system<select name="selected_os">{options_html(OS_OPTIONS, detected_os)}</select></label>
<label>Browser<select name="browser">{options_html(BROWSER_OPTIONS, browser)}</select></label>
<button class="button primary" type="submit">Send authorization code</button></form></section>""")


def code_entry(hostname: str, username: str, detected_os: str, browser: str) -> str:
    return document(hostname, "Authorize device", f"""
<section class="card"><span class="eyebrow">Device enrollment</span><span class="step">2</span><h1>Enter the one-time code</h1>
<p>If the account is eligible, COPS sent a short-lived device-enrollment code to its institutional email address.</p>
<form method="post" action="/enroll/authorize">
<label>Linux Username<input name="username" autocomplete="username" maxlength="32" value="{html.escape(username)}" required></label>
<label>Device enrollment code<input name="code" autocomplete="one-time-code" maxlength="40" required></label>
<input type="hidden" name="selected_os" value="{html.escape(detected_os)}"><input type="hidden" name="browser" value="{html.escape(browser)}">
<button class="button primary" type="submit">Authorize this device</button></form>
<p class="hint">This code authorizes one certificate issuance only and does not authenticate a COPS session.</p></section>""")


def package_ready(hostname: str, username: str, detected_os: str, browser: str,
                  server_fp: str, device_fp: str, ttl_minutes: int) -> str:
    package = "/enroll/package/windows.ps1" if detected_os == "windows" else "/enroll/package/unix.sh"
    package_label = "Download Windows enrollment package" if detected_os == "windows" else "Download macOS/Linux enrollment package"
    firefox = ""
    if browser == "firefox":
        firefox = "<aside class=\"warning\"><b>Firefox:</b> Firefox may use a separate certificate database. The package will explain the additional PKCS#12 import step when required.</aside>"
    return document(hostname, "Enrollment authorized", f"""
<section class="card hero"><span class="eyebrow">Authorization confirmed</span><h1>Generate this device's certificate locally</h1>
<p>The enrollment package creates a non-shared private key on this device, submits only a signed CSR, installs the returned client certificate, and verifies mTLS.</p>
<div class="status"><span class="dot"></span><span><b>Single-use authorization ready</b><small>Expires in approximately {ttl_minutes} minutes and is invalidated after one certificate is issued.</small></span></div></section>
<section class="grid two"><article class="card"><span class="step">3</span><h2>Expected public CA fingerprints</h2>
<p class="label">COPS Server Root CA · SHA-256</p><code class="fingerprint">{html.escape(server_fp)}</code>
<p class="label">COPS Device CA · SHA-256</p><code class="fingerprint">{html.escape(device_fp)}</code></article>
<article class="card"><span class="step">4</span><h2>Run the enrollment package</h2>
<p>Review the downloaded script before running it. It requests explicit approval and never disables TLS verification.</p>
<a class="button success" href="{package}">{package_label}</a></article></section>{firefox}
<section class="card"><h2>What happens next</h2><ol class="steps">
<li>The package verifies the public CA fingerprints.</li><li>A unique private key and CSR are generated locally.</li>
<li>COPS signs the CSR with the dedicated Device CA; the private key never leaves this device.</li>
<li>The client certificate is installed and tested through mutual TLS.</li><li>The normal COPS username and TOTP login becomes available.</li></ol></section>""")


def powershell_installer(token: str, hostname: str, server_fp_raw: str, device_fp_raw: str) -> str:
    return f'''# COPS per-device mTLS enrollment. Review this script before running it.
$ErrorActionPreference = "Stop"
$HostName = "{hostname}"
$Authorization = "{token}"
$ExpectedServerCA = "{server_fp_raw}"
$ExpectedDeviceCA = "{device_fp_raw}"
$Base = "https://$HostName"
$Work = Join-Path $env:TEMP ("cops-device-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $Work -ErrorAction Stop | Out-Null
try {{
  $ServerCA = Join-Path $Work "cops-server-root-ca.crt"
  $DeviceCA = Join-Path $Work "cops-device-ca.crt"
  Invoke-WebRequest -UseBasicParsing -Uri "$Base/ca/server-root-ca.crt" -OutFile $ServerCA
  Invoke-WebRequest -UseBasicParsing -Uri "$Base/ca/device-ca.crt" -OutFile $DeviceCA
  function Get-CertSha256([string]$Path) {{
    $Cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($Path)
    $Sha = [System.Security.Cryptography.SHA256]::Create()
    return (($Sha.ComputeHash($Cert.RawData) | ForEach-Object {{ $_.ToString("X2") }}) -join "")
  }}
  if ((Get-CertSha256 $ServerCA) -ne $ExpectedServerCA) {{ throw "COPS Server Root CA fingerprint mismatch." }}
  if ((Get-CertSha256 $DeviceCA) -ne $ExpectedDeviceCA) {{ throw "COPS Device CA fingerprint mismatch." }}
  Write-Host "Verified both COPS public CA fingerprints."
  $Approval = Read-Host "Generate a non-exportable device key and enroll this Windows profile? Type ENROLL"
  if ($Approval -cne "ENROLL") {{ throw "Cancelled. No device certificate was requested." }}
  $Inf = Join-Path $Work "device.inf"; $Csr = Join-Path $Work "device.req"; $CertFile = Join-Path $Work "device.cer"
  @'
[Version]
Signature="$Windows NT$"
[NewRequest]
Subject="CN=COPS Device"
KeyLength=3072
KeySpec=1
KeyUsage=0xa0
MachineKeySet=FALSE
Exportable=FALSE
RequestType=PKCS10
ProviderName="Microsoft Enhanced RSA and AES Cryptographic Provider"
HashAlgorithm=sha256
'@ | Set-Content -LiteralPath $Inf -Encoding Ascii
  & certreq.exe -new -q $Inf $Csr | Out-Null
  if ($LASTEXITCODE -ne 0) {{ throw "Windows failed to generate the device CSR." }}
  $Headers = @{{ Authorization = "Bearer $Authorization" }}
  $CsrBody = Get-Content -LiteralPath $Csr -Raw
  $Issued = Invoke-RestMethod -Method Post -Uri "$Base/enroll/api/issue" -Headers $Headers -ContentType "application/pkcs10" -Body $CsrBody
  [IO.File]::WriteAllText($CertFile, $Issued.certificate_pem, [Text.Encoding]::ASCII)
  Import-Certificate -FilePath $DeviceCA -CertStoreLocation Cert:\\CurrentUser\\CA | Out-Null
  & certreq.exe -accept -q -user $CertFile | Out-Null
  if ($LASTEXITCODE -ne 0) {{ throw "Windows failed to bind the certificate to the local private key." }}
  $Serial = ($Issued.certificate_serial -replace '[^0-9A-Fa-f]','').ToUpperInvariant()
  $Installed = Get-ChildItem Cert:\\CurrentUser\\My | Where-Object {{ ($_.SerialNumber -replace '[^0-9A-Fa-f]','').ToUpperInvariant() -eq $Serial }} | Select-Object -First 1
  if (-not $Installed) {{ throw "Issued certificate was not found in Current User Personal certificates." }}
  $Verified = Invoke-RestMethod -Method Post -Uri "$Base/enroll/api/verify" -Certificate $Installed
  if (-not $Verified.verified) {{ throw "mTLS verification failed." }}
  Write-Host "Device certificate installed and verified."
  Write-Host "Close every browser window, reopen it, and visit https://$HostName/"
}} finally {{
  if (Test-Path -LiteralPath $Work) {{ Remove-Item -LiteralPath $Work -Recurse -Force }}
}}
'''


def unix_installer(token: str, hostname: str, server_fp_raw: str, device_fp_raw: str) -> str:
    return f'''#!/bin/sh
# COPS per-device mTLS enrollment. Review this script before running it.
set -eu
umask 077
host="{hostname}"
authorization="{token}"
expected_server_ca="{server_fp_raw}"
expected_device_ca="{device_fp_raw}"
base="https://$host"
work=$(mktemp -d "${{TMPDIR:-/tmp}}/cops-device.XXXXXX")
cleanup() {{ rm -rf "$work"; }}
trap cleanup EXIT HUP INT TERM
command -v openssl >/dev/null 2>&1 || {{ echo "openssl is required" >&2; exit 1; }}
command -v curl >/dev/null 2>&1 || {{ echo "curl is required" >&2; exit 1; }}
command -v python3 >/dev/null 2>&1 || {{ echo "python3 is required" >&2; exit 1; }}
curl --fail --silent --show-error "$base/ca/server-root-ca.crt" -o "$work/server-ca.crt"
curl --fail --silent --show-error "$base/ca/device-ca.crt" -o "$work/device-ca.crt"
fingerprint() {{ openssl x509 -in "$1" -noout -fingerprint -sha256 | sed 's/^.*=//;s/://g' | tr '[:lower:]' '[:upper:]'; }}
[ "$(fingerprint "$work/server-ca.crt")" = "$expected_server_ca" ] || {{ echo "Server Root CA fingerprint mismatch" >&2; exit 1; }}
[ "$(fingerprint "$work/device-ca.crt")" = "$expected_device_ca" ] || {{ echo "Device CA fingerprint mismatch" >&2; exit 1; }}
echo "Verified both COPS public CA fingerprints."
printf 'Generate a unique private key and enroll this device? Type ENROLL: '
read approval
[ "$approval" = "ENROLL" ] || {{ echo "Cancelled"; exit 1; }}
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$work/device.key"
openssl req -new -key "$work/device.key" -subj "/CN=COPS Device" -sha256 -out "$work/device.csr"
curl_config="$work/issue.curl"
printf 'header = "Authorization: Bearer %s"\\n' "$authorization" > "$curl_config"
curl --config "$curl_config" --fail --silent --show-error --request POST \\
  --header 'Content-Type: application/pkcs10' --data-binary @"$work/device.csr" \\
  "$base/enroll/api/issue" -o "$work/issued.json"
python3 - "$work/issued.json" "$work/device.crt" "$work/issued-device-ca.crt" "$work/metadata" <<'PY'
import json, pathlib, sys
data=json.loads(pathlib.Path(sys.argv[1]).read_text())
pathlib.Path(sys.argv[2]).write_text(data['certificate_pem'])
pathlib.Path(sys.argv[3]).write_text(data['device_ca_pem'])
pathlib.Path(sys.argv[4]).write_text(data['certificate_fingerprint']+'\\n'+data['certificate_serial']+'\\n')
PY
issued_fp=$(sed -n '1p' "$work/metadata")
[ "$(fingerprint "$work/device.crt")" = "$issued_fp" ] || {{ echo "Issued certificate fingerprint mismatch" >&2; exit 1; }}
curl --fail --silent --show-error --cert "$work/device.crt" --key "$work/device.key" \\
  --request POST "$base/enroll/api/verify" >/dev/null
echo "The issued certificate completed mutual-TLS verification."
printf 'Choose a temporary PKCS#12 password for browser/keychain import: '
stty -echo; read p12_password; stty echo; printf '\\n'
[ -n "$p12_password" ] || {{ echo "A non-empty temporary password is required" >&2; exit 1; }}
openssl pkcs12 -export -inkey "$work/device.key" -in "$work/device.crt" \\
  -certfile "$work/issued-device-ca.crt" -name "COPS Device" -passout "pass:$p12_password" -out "$work/cops-device.p12"
case "$(uname -s)" in
  Darwin)
    security import "$work/cops-device.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$p12_password"
    echo "Imported into the macOS login keychain for Safari/Chrome." ;;
  Linux)
    if command -v pk12util >/dev/null 2>&1 && [ -d "$HOME/.pki/nssdb" ]; then
      pk12util -i "$work/cops-device.p12" -d "sql:$HOME/.pki/nssdb" -W "$p12_password"
      echo "Imported into the Chromium NSS database."
    else
      destination="$HOME/cops-device.p12"
      cp "$work/cops-device.p12" "$destination"; chmod 600 "$destination"
      echo "Automatic browser import is unavailable. Import $destination into the browser certificate settings, then securely delete it."
    fi
    echo "Firefox normally requires importing the PKCS#12 file into each Firefox profile." ;;
  *) echo "Unsupported operating system" >&2; exit 1 ;;
esac
echo "Device enrollment is active. Close every browser window, reopen it, and visit https://$host/"
'''
