@echo off
:: Wrapper to run the PowerShell installer with a double-click-friendly batch file.
:: Usage: cops-cert-install.bat <cert-bundle-file>
powershell.exe -ExecutionPolicy Bypass -File "%~dp0cops-cert-install.ps1" %*
pause
