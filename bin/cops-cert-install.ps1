<#
.SYNOPSIS
    Install a COPS device certificate bundle and print the certificate verify code.

.PARAMETER PathOrCode
    Path to the downloaded .cert bundle, or a COPS certificate download code.
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$PathOrCode
)

$CertDir = if ($env:COPS_CERT_DIR) { $env:COPS_CERT_DIR } else { "$env:USERPROFILE\.cops" }
$null = New-Item -ItemType Directory -Force -Path $CertDir
$CertFile = Join-Path $CertDir "cops-client.cert"

if (Test-Path -Path $PathOrCode -PathType Leaf) {
    Copy-Item -Path $PathOrCode -Destination $CertFile -Force
    Write-Output "Certificate bundle installed to $CertFile"
} else {
    $HostName = if ($env:COPS_HOST) { $env:COPS_HOST } else { "cops.case.edu" }
    $Url = "https://$HostName/cert-downloads/$PathOrCode.cert"
    Write-Output "Downloading certificate from $Url ..."

    # Allow download from a self-signed/development COPS server.
    $oldCallback = [System.Net.ServicePointManager]::ServerCertificateValidationCallback
    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    try {
        $wc = New-Object System.Net.WebClient
        $wc.DownloadFile($Url, $CertFile)
    } finally {
        [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $oldCallback
    }
    Write-Output "Certificate saved to $CertFile"
}

$Content = Get-Content -Path $CertFile -Raw
if ($Content -match "(?ms)^-----BEGIN CERTIFICATE-----\r?\n(.+?)\r?\n-----END CERTIFICATE-----") {
    $PemBase64 = $Matches[1].Trim() -replace "\s+", ""
    $Bytes = [Convert]::FromBase64String($PemBase64)
    $Cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (,$Bytes)
    $Subject = $Cert.Subject
    if ($Subject -match "CN=([A-F0-9]{8})") {
        Write-Output "Certificate verify code: $($Matches[1])"
    } else {
        Write-Output "Could not extract verify code from certificate subject: $Subject"
    }
} else {
    Write-Output "Could not find a certificate in the bundle."
}
