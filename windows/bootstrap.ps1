# Pearmium for Windows one-step installer (irm <PEAR_BASEURL>/win/install.ps1 | iex).
# Also embedded in PearmiumSetup.exe. Keep pure ASCII for Windows PowerShell 5.1.
# Verifies manifest RSA signature + zip/installer sha256 against the embedded cert before running install.ps1.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Injected by 21-package-win.py from signing/win/pearmium-win.crt and PEAR_BASEURL at package time.
$PEAR_WIN_SIGNER_CERT = '@PEAR_WIN_SIGNER_CERT@'
$PEAR_BASEURL = '@PEAR_BASEURL@'
if ($PEAR_BASEURL -notmatch '^https://[A-Za-z0-9.-]+(:[0-9]+)?$') {
  throw "invalid PEAR_BASEURL '$PEAR_BASEURL'"
}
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
  $tls = [Net.SecurityProtocolType]::Tls12
  try { $tls = $tls -bor [Net.SecurityProtocolType]::Tls13 } catch { }
  [Net.ServicePointManager]::SecurityProtocol = $tls
  # x64 builds run on ARM64 Windows under emulation; prefer the native arm64
  # build when published, and fall back to x64.
  $cpu = 'x64'
  if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') {
    try { [void](Invoke-WebRequest -UseBasicParsing -Method Head -Uri "$PEAR_BASEURL/win/arm64/manifest.json"); $cpu = 'arm64' } catch { }
  }
  Write-Host "Pearmium installer ($cpu)"

  $raw = (Invoke-WebRequest -UseBasicParsing -Uri "$PEAR_BASEURL/win/$cpu/manifest.json" -Headers @{ 'Cache-Control' = 'no-cache' }).Content
  $envelope = $raw | ConvertFrom-Json
  if ($envelope.schema -ne 1) { throw "unsupported manifest schema '$($envelope.schema)'" }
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
  if ($envelope.version -and $envelope.version -ne $p.version) { throw 'manifest envelope version disagrees with signed payload' }
  if ($p.top -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,120}$' -or $p.top -match '\.\.' -or $p.filename -ne ($p.top + '.zip')) { throw 'manifest names have an unexpected shape' }
  if ($p.sha256 -notmatch '^[0-9a-f]{64}$') { throw 'manifest sha256 has an unexpected shape' }
  Write-Host "Pearmium $($p.version): signature verified"

  # Download straight into the updater's stage, locked down first, so the
  # updater reuses this zip instead of fetching it again.
  $data = Join-Path $env:ProgramData 'Pearmium'
  $stage = Join-Path $data 'stage'
  # Assigning O:SY (SYSTEM) from an elevated Administrator token fails with
  # ERROR_INVALID_OWNER (1307) unless SeRestorePrivilege is enabled. Use O:BA
  # when not running as SYSTEM; both S-1-5-18 and S-1-5-32-544 are accepted
  # everywhere and the SYSTEM updater normalizes ownership later.
  $curId = [Security.Principal.WindowsIdentity]::GetCurrent()
  $isSystem = ($null -ne $curId.User -and $curId.User.Value -eq 'S-1-5-18')
  $ownerTag = if ($isSystem) { 'O:SYG:SY' } else { 'O:BAG:BA' }
  $ownerArg = if ($isSystem) { '*S-1-5-18' } else { '*S-1-5-32-544' }
  $sddl = "${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)"
  if (-not (Test-Path -LiteralPath $data)) {
    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    $sec.SetSecurityDescriptorSddlForm($sddl)
    [void][System.IO.Directory]::CreateDirectory($data, $sec)
  }
  if (((Get-Item -LiteralPath $data -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "refusing to use reparse point/junction: $data"
  }
  $acl = New-Object System.Security.AccessControl.DirectorySecurity
  $acl.SetSecurityDescriptorSddlForm($sddl)
  Set-Acl -LiteralPath $data -AclObject $acl
  foreach ($sub in @(Get-ChildItem -LiteralPath $data -Force -Recurse -ErrorAction SilentlyContinue)) {
    if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "refusing reparse point inside data dir: $($sub.FullName)"
    }
  }
  foreach ($child in @(Get-ChildItem -LiteralPath $data -Force -ErrorAction SilentlyContinue)) {
    if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "refusing reparse point inside data dir: $($child.FullName)"
    }
    # CRITICAL (Tier 2): never /reset Profiles\ or Dropbox\, which carry strict
    # protected DACLs denying BU access to isolated browser profiles.
    if ($child.Name -in @('Profiles', 'Dropbox', 'BrokerState')) {
      $ownerSid = (Get-Acl -LiteralPath $child.FullName).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
      if ($ownerSid -ne 'S-1-5-18' -and $ownerSid -ne 'S-1-5-32-544') {
        throw "refusing pre-existing $($child.Name) directory not owned by SYSTEM/Administrators (owner=$ownerSid)"
      }
    }
    if ($child.Name -eq 'Profiles') {
      $t2Sid = ''
      try {
        $v = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Pearmium' -Name 'DedicatedIdentitySid' -ErrorAction Stop).DedicatedIdentitySid
        if ($null -ne $v) { $t2Sid = [string]$v }
      } catch { }
      $profSddl = if ($t2Sid -match '^S-1-5-21-[0-9-]+$') {
        "${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;;0x1200a9;;;$t2Sid)"
      } else {
        "${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
      }
      $profAcl = New-Object System.Security.AccessControl.DirectorySecurity
      $profAcl.SetSecurityDescriptorSddlForm($profSddl)
      Set-Acl -LiteralPath $child.FullName -AclObject $profAcl
      continue
    }
    if ($child.Name -eq 'Dropbox') {
      $boxAcl = New-Object System.Security.AccessControl.DirectorySecurity
      $boxAcl.SetSecurityDescriptorSddlForm("${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;;0x1200a9;;;BU)")
      Set-Acl -LiteralPath $child.FullName -AclObject $boxAcl
      continue
    }
    if ($child.Name -eq 'BrokerState') {
      $bsAcl = New-Object System.Security.AccessControl.DirectorySecurity
      $bsAcl.SetSecurityDescriptorSddlForm("${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)")
      Set-Acl -LiteralPath $child.FullName -AclObject $bsAcl
      continue
    }
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    & $icacls $child.FullName /setowner $ownerArg /T /C /Q /L | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls /setowner failed on $($child.FullName) (exit $LASTEXITCODE)" }
    & $icacls $child.FullName /reset /T /C /Q /L | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls /reset failed on $($child.FullName) (exit $LASTEXITCODE)" }
  }
  if (-not (Test-Path -LiteralPath $stage)) { New-Item -ItemType Directory -Path $stage -Force | Out-Null }
  if (((Get-Item -LiteralPath $stage -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "refusing reparse point: $stage"
  }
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
  if (Test-Path -LiteralPath $boot) {
    if (((Get-Item -LiteralPath $boot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "refusing reparse point: $boot"
    }
    Remove-Item -LiteralPath $boot -Recurse -Force
  }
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

  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $boot 'updater\install.ps1') -Cpu $cpu -NoPause
  $instRc = $LASTEXITCODE
  Remove-Item -LiteralPath $boot -Recurse -Force -ErrorAction SilentlyContinue
  if ($instRc -ne 0) { throw "installer exited with code $instRc" }
} catch {
  Write-Host "INSTALL FAILED: $($_.Exception.Message)"
}
Pear-Pause
