#Requires -RunAsAdministrator
# install-signed.ps1 - self-sign the rebranded vm3d driver catalog and install it, so the
# package imports into the Driver Store on a normal (non-test-signing) Windows 10 x64. The
# kernel load of the unsigned-by-Microsoft .sys still relies on DSE being off (realpc-dse):
# this script only satisfies the INSTALL-time signature check, not the LOAD-time one.
# Run it from inside the extracted driver folder, as Administrator.

$SCRIPT_VERSION = "1.0.0"

# ===================== config =====================
$CERT_SUBJECT     = "CN=AMD Display Driver"   # self-signed code-signing cert subject
$CAT_NAME         = "vm3d.cat"                # must match CatalogFile= in vm3d.inf
$INF_NAME         = "vm3d.inf"
$CERT_VALID_YEARS = 10
# ==================================================

$ErrorActionPreference = "Stop"
Write-Host "=== install-signed.ps1  version $SCRIPT_VERSION ==="

$DriverDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$infPath   = Join-Path $DriverDir $INF_NAME
$catPath   = Join-Path $DriverDir $CAT_NAME
if (-not (Test-Path $infPath)) { throw "INF not found: $infPath  (run this from inside the extracted driver folder)" }
Write-Host "Driver folder: $DriverDir"

Write-Host "[1/5] Creating self-signed code-signing certificate..."
$cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject $CERT_SUBJECT `
          -CertStoreLocation Cert:\LocalMachine\My `
          -KeyUsage DigitalSignature -KeyExportPolicy Exportable `
          -NotAfter (Get-Date).AddYears($CERT_VALID_YEARS)
Write-Host ("   thumbprint: " + $cert.Thumbprint)

Write-Host "[2/5] Trusting the certificate (LocalMachine Root + TrustedPublisher)..."
$cerFile = Join-Path $env:TEMP "realpc-drvsign.cer"
Export-Certificate -Cert $cert -FilePath $cerFile | Out-Null
Import-Certificate -FilePath $cerFile -CertStoreLocation Cert:\LocalMachine\Root          | Out-Null
Import-Certificate -FilePath $cerFile -CertStoreLocation Cert:\LocalMachine\TrustedPublisher | Out-Null
Remove-Item $cerFile -ErrorAction SilentlyContinue

Write-Host "[3/5] Generating catalog $CAT_NAME (SHA256)..."
if (Test-Path $catPath) { Remove-Item $catPath -Force }
New-FileCatalog -Path $DriverDir -CatalogFilePath $catPath -CatalogVersion 2 | Out-Null

Write-Host "[4/5] Signing the catalog..."
$sig = Set-AuthenticodeSignature -FilePath $catPath -Certificate $cert
Write-Host ("   signature status: " + $sig.Status)
if ($sig.Status -ne "Valid") { throw "Catalog signing failed: $($sig.StatusMessage)" }

Write-Host "[5/5] Installing the driver package (pnputil /add-driver /install)..."
pnputil /add-driver $infPath /install

Write-Host ""
Write-Host "Done. Verify with:"
Write-Host "  wmic path win32_VideoController get Name,PNPDeviceID,ConfigManagerErrorCode"
Write-Host "  sc query vm3dmp"
Write-Host "If the device is still on 'Basic Display', force-select our driver via Device Manager"
Write-Host "(Update driver -> Browse -> Let me pick -> Have Disk -> this folder)."
