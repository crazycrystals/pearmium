# Pearmium for Windows one-step installer (irm <PEAR_BASEURL>/win/install.ps1 | iex).
# Also embedded in PearmiumSetup.exe. Keep pure ASCII for Windows PowerShell 5.1.
# Verifies manifest RSA signature + zip/installer sha256 against the embedded cert before running install.ps1.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Injected by 21-package-win.py from signing/win/pearmium-win.crt and PEAR_BASEURL at package time.
$PEAR_WIN_SIGNER_CERT = '@PEAR_WIN_SIGNER_CERT@'
$PEAR_BASEURL = '@PEAR_BASEURL@'
$PEAR_SELF_URL = "$PEAR_BASEURL/win/install.ps1"

function Pear-Pause { if ([Environment]::UserInteractive) { Write-Host ''; Read-Host 'Press Enter to close' | Out-Null } }

$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  # Under `irm | iex` there is no script file to re-run, so the elevated copy
  # fetches this script again over the same channel.
  Write-Host 'Pearmium installs for all users and needs administrator rights...'
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $cmd = "[Net.ServicePointManager]::SecurityProtocol = 'Tls12'; irm '$PEAR_SELF_URL' | iex"
  try {
    Start-Process -FilePath $ps -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ('"{0}"' -f $cmd))
  } catch { Write-Host 'Administrator rights were not granted; nothing was installed.' }
  return
}

try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  # x64 builds run on ARM64 Windows under emulation; prefer the native arm64
  # build when published, and fall back to x64.
  $cpu = 'x64'
  if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') {
    try { [void](Invoke-WebRequest -UseBasicParsing -Method Head -Uri "$PEAR_BASEURL/win/arm64/manifest.json"); $cpu = 'arm64' } catch { }
  }
  Write-Host "Pearmium installer ($cpu)"

  $raw = (Invoke-WebRequest -UseBasicParsing -Uri "$PEAR_BASEURL/win/$cpu/manifest.json" -Headers @{ 'Cache-Control' = 'no-cache' }).Content
  $envelope = $raw | ConvertFrom-Json
  $payload = [Convert]::FromBase64String($envelope.payload)
  $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 (, [Convert]::FromBase64String($PEAR_WIN_SIGNER_CERT))
  $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($cert)
  if (-not $rsa.VerifyData($payload, [Convert]::FromBase64String($envelope.signature),
        [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)) {
    throw 'the manifest signature does NOT verify against the Pearmium certificate'
  }
  $p = [Text.Encoding]::UTF8.GetString($payload) | ConvertFrom-Json
  if ($p.platform -ne 'win' -or $p.cpu -ne $cpu) { throw "manifest is for $($p.platform)/$($p.cpu)" }
  if ($p.version -notmatch '^[0-9]{1,9}(\.[0-9]{1,9}){3}$') { throw 'manifest version has an unexpected shape' }
  if ($p.top -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,120}$' -or $p.top -match '\.\.' -or $p.filename -ne ($p.top + '.zip')) { throw 'manifest names have an unexpected shape' }
  if ($p.sha256 -notmatch '^[0-9a-f]{64}$') { throw 'manifest sha256 has an unexpected shape' }
  Write-Host "Pearmium $($p.version): signature verified"

  # Download straight into the updater's stage, locked down first, so the
  # updater reuses this zip instead of fetching it again.
  $data = Join-Path $env:ProgramData 'Pearmium'
  $stage = Join-Path $data 'stage'
  if (-not (Test-Path -LiteralPath $data)) { New-Item -ItemType Directory -Path $data -Force | Out-Null }
  if (((Get-Item -LiteralPath $data -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "refusing to use reparse point/junction: $data"
  }
  if (Test-Path -LiteralPath $stage) {
    if (((Get-Item -LiteralPath $stage -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "refusing to use reparse point/junction: $stage"
    }
    foreach ($sub in @(Get-ChildItem -LiteralPath $stage -Force -Recurse -ErrorAction SilentlyContinue)) {
      if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "refusing reparse point inside stage: $($sub.FullName)"
      }
    }
  }
  & icacls.exe $data /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' /Q | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "icacls on $data failed" }
  # Reset descendants instead of passing (OI)(CI) with /T (which clears file ACEs).
  foreach ($child in @(Get-ChildItem -LiteralPath $data -Force -ErrorAction SilentlyContinue)) {
    & icacls.exe $child.FullName /reset /T /C /Q | Out-Null
  }
  if (-not (Test-Path -LiteralPath $stage)) { New-Item -ItemType Directory -Path $stage -Force | Out-Null }
  $zip = Join-Path $stage $p.filename
  if (-not ((Test-Path -LiteralPath $zip) -and (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant() -eq $p.sha256)) {
    Write-Host "Downloading $($p.filename) ($([int]($p.size_bytes / 1MB)) MB)..."
    Invoke-WebRequest -UseBasicParsing -Uri "$PEAR_BASEURL/win/$cpu/$($p.filename)" -OutFile ($zip + '.part') -TimeoutSec 1800
    $h = (Get-FileHash -LiteralPath ($zip + '.part') -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($h -ne $p.sha256) { Remove-Item -LiteralPath ($zip + '.part') -Force; throw 'the download does not match the signed sha256' }
    Move-Item -LiteralPath ($zip + '.part') -Destination $zip -Force
  }
  Write-Host 'Download verified'

  # Take ONLY the installer files out of the zip, and check each against the
  # signed list before running anything.
  $boot = Join-Path $stage 'bootstrap'
  if (Test-Path -LiteralPath $boot) { Remove-Item -LiteralPath $boot -Recurse -Force }
  New-Item -ItemType Directory -Path (Join-Path $boot 'updater') -Force | Out-Null
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $z = [System.IO.Compression.ZipFile]::OpenRead($zip)
  try {
    foreach ($f in 'install.ps1', 'pear-updater.ps1', 'pear-notify.ps1', 'pear-launch.exe') {
      $rel = "updater/$f"
      $want = $p.files.$rel
      if (-not ($want -is [string]) -or $want -notmatch '^[0-9a-f]{64}$') { throw "the signed list has no $rel" }
      $e = $z.GetEntry("$($p.top)/$rel")
      if (-not $e) { throw "the zip has no $rel" }
      $dst = Join-Path $boot $rel.Replace('/', '\')
      [System.IO.Compression.ZipFileExtensions]::ExtractToFile($e, $dst, $true)
      if ((Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash.ToLowerInvariant() -ne $want) { throw "$rel does not match the signed list" }
    }
  } finally { $z.Dispose() }

  & (Join-Path $boot 'updater\install.ps1') -Cpu $cpu -NoPause
  Remove-Item -LiteralPath $boot -Recurse -Force -ErrorAction SilentlyContinue
} catch {
  Write-Host "INSTALL FAILED: $($_.Exception.Message)"
}
Pear-Pause
