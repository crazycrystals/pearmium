# SYSTEM updater task for Pearmium on Windows (keep pure ASCII for PowerShell 5.1).
# Verifies manifest RSA signature against embedded cert, validates all paths/hashes, stages under
# SYSTEM-only ProgramData, and atomically renames Application\ (with automatic rollback on failure).
# Exit codes: 0 = ok / deferred / retry, 1 = error, 73 = lock held.
param(
  [switch]$Force,
  [string]$Trigger = 'scheduled'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
# Without this Invoke-WebRequest repaints a progress bar per chunk and a 200 MB
# download takes many times longer.
$ProgressPreference = 'SilentlyContinue'

# Signing cert and base URL are injected by 21-package-win.py at package time.
$PEAR_WIN_SIGNER_CERT = '@PEAR_WIN_SIGNER_CERT@'

$PEAR_DEFAULT_BASEURL = '@PEAR_BASEURL@'
$PEAR_INSTALL = Join-Path $env:ProgramFiles 'Pearmium'
$PEAR_APP = Join-Path $PEAR_INSTALL 'Application'
$PEAR_OLD = Join-Path $PEAR_INSTALL 'Application.pear-old'
$PEAR_UPD = Join-Path $PEAR_INSTALL 'Updater'
$PEAR_DATA = Join-Path $env:ProgramData 'Pearmium'
$PEAR_SYS_WORK = Join-Path $env:SystemRoot 'Temp\Pearmium'
$PEAR_STAGE = Join-Path $PEAR_SYS_WORK 'stage'
$PEAR_STATE = Join-Path $PEAR_DATA 'state.json'
$PEAR_LOG = Join-Path $PEAR_DATA 'updater.log'
$PEAR_LAUNCH = Join-Path $PEAR_UPD 'pear-launch.exe'
$script:PearDataHelperOk = $null
$PEAR_REG = 'HKLM:\SOFTWARE\Pearmium'
$PEAR_ELEV_SVC = 'ChromiumElevationService'
$PEAR_ELEV_DISP = 'Chromium Elevation Service'
$PEAR_ELEV_CLSID = '{D133B120-6DB4-4D6B-8BFE-83BF8CA1B1B0}'
$PEAR_ELEV_IID = '{BB19A0E5-00C6-4966-94B2-5AFEC6FED93A}'
$PEAR_CHECK_SECS = 3300      # hourly, with slack for a 15-minute task
$PEAR_STALE_DAYS = 10        # days without a pipeline run before reporting stale

# ------------------------------------------------------------------ helpers
function Pear-InvokeLaunch([string]$subcmd, [string]$stdinText) {
  if (-not (Test-Path -LiteralPath $PEAR_LAUNCH)) { return 127 }
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $PEAR_LAUNCH
  $psi.Arguments = $subcmd
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardInput = ($null -ne $stdinText)
  $p = [System.Diagnostics.Process]::Start($psi)
  try {
    if ($null -ne $stdinText) {
      $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($stdinText)
      $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
      $p.StandardInput.BaseStream.Flush()
      $p.StandardInput.Close()
    }
    $p.WaitForExit()
    return $p.ExitCode
  } finally {
    if ($null -ne $p) { $p.Dispose() }
  }
}

function Pear-HasDataHelper {
  if ($null -eq $script:PearDataHelperOk) {
    $rc = Pear-InvokeLaunch 'data-probe' $null
    $script:PearDataHelperOk = ($rc -eq 0)
  }
  return [bool]$script:PearDataHelperOk
}

function Pear-Log([string]$msg) {
  $line = '{0} [{1}] {2}' -f [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'), $Trigger, $msg
  try {
    if (Pear-HasDataHelper) {
      [void](Pear-InvokeLaunch 'data-log' ($line + "`r`n"))
    } else {
      if ((Test-Path -LiteralPath $PEAR_LOG) -and (Get-Item -LiteralPath $PEAR_LOG).Length -gt 1MB) {
        Move-Item -LiteralPath $PEAR_LOG -Destination ($PEAR_LOG + '.1') -Force
      }
      Add-Content -LiteralPath $PEAR_LOG -Value $line -Encoding ASCII
    }
  } catch { }
  Write-Host $line
}

function Pear-Now { [DateTime]::UtcNow.ToString('o') }

function Pear-Age([object]$iso) {
  # Seconds since an ISO timestamp. An unparseable or missing one is "very old",
  # so a corrupt state file can only cause an extra check, never skip one.
  if (-not $iso) { return [double]::MaxValue }
  try {
    $t = [DateTime]::Parse([string]$iso, [Globalization.CultureInfo]::InvariantCulture,
                           [Globalization.DateTimeStyles]::RoundtripKind)
    return ([DateTime]::UtcNow - $t.ToUniversalTime()).TotalSeconds
  } catch { return [double]::MaxValue }
}

function Pear-ReadState {
  $s = @{}
  if (Test-Path -LiteralPath $PEAR_STATE) {
    try {
      $o = Get-Content -LiteralPath $PEAR_STATE -Raw | ConvertFrom-Json
      foreach ($p in $o.PSObject.Properties) { $s[$p.Name] = $p.Value }
    } catch { Pear-Log "state.json unreadable, starting fresh: $($_.Exception.Message)" }
  }
  return $s
}

function Pear-WriteState([hashtable]$s) {
  $s['updated_at'] = Pear-Now
  $json = ($s | ConvertTo-Json -Depth 5) + "`r`n"
  if (Pear-HasDataHelper) {
    $rc = Pear-InvokeLaunch 'data-write-state' $json
    if ($rc -ne 0) { throw "pear-launch data-write-state failed (exit $rc)" }
    return
  }
  $tmp = $PEAR_STATE + '.tmp'
  Set-Content -LiteralPath $tmp -Value $json -Encoding ASCII
  Move-Item -LiteralPath $tmp -Destination $PEAR_STATE -Force
}

function Pear-RegValue([string]$name, $default) {
  try {
    $v = (Get-ItemProperty -LiteralPath $PEAR_REG -Name $name -ErrorAction Stop).$name
    if ($null -ne $v -and "$v" -ne '') { return $v }
  } catch { }
  return $default
}

function Pear-ParseVersion([object]$v) {
  # Strictly four dot-separated numeric parts; invalid/missing returns $null so fresh installs proceed.
  if ($v -is [string] -and $v -match '^[0-9]{1,9}(\.[0-9]{1,9}){3}$') { return [version]$v }
  return $null
}

function Pear-InstalledVersion {
  $exe = Join-Path $PEAR_APP 'chrome.exe'
  if (-not (Test-Path -LiteralPath $exe)) { return $null }
  try { return [string](Get-Item -LiteralPath $exe).VersionInfo.FileVersion } catch { return $null }
}

function Pear-BrowserProcesses {
  $prefix = $PEAR_APP + '\'
  @(Get-Process -Name chrome -ErrorAction SilentlyContinue | Where-Object {
      $pp = $null; try { $pp = $_.Path } catch { }
      $pp -and $pp.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    })
}

function Pear-AssertNoReparsePoint([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) { return }
  $item = Get-Item -LiteralPath $path -Force
  if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "refusing to use reparse point/junction: $path"
  }
}

function Pear-AssertAdminOwned([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) { return }
  $ownerSid = (Get-Acl -LiteralPath $path).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
  if ($ownerSid -ne 'S-1-5-18' -and $ownerSid -ne 'S-1-5-32-544') {
    throw "refusing pre-existing path not owned by SYSTEM/Administrators: $path (owner=$ownerSid)"
  }
}

function Pear-EnsureLockedDir([string]$path, [string]$sddl) {
  if (-not (Test-Path -LiteralPath $path)) {
    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    $sec.SetSecurityDescriptorSddlForm($sddl)
    [void][System.IO.Directory]::CreateDirectory($path, $sec)
  }
  Pear-AssertNoReparsePoint $path
  Pear-AssertAdminOwned $path
  $acl = New-Object System.Security.AccessControl.DirectorySecurity
  $acl.SetSecurityDescriptorSddlForm($sddl)
  Set-Acl -LiteralPath $path -AclObject $acl
}

function Pear-SecureDataDir {
  # Both %ProgramData%\Pearmium and %SystemRoot%\Temp\Pearmium allow ordinary
  # users to CREATE subdirectories by default. Lock down %SystemRoot%\Temp\Pearmium
  # and stage atomically with SY+BA-only protected DACLs (zero BU access) and
  # verify admin ownership + no reparse points before touching anything inside.
  $curId = [Security.Principal.WindowsIdentity]::GetCurrent()
  $isSystem = ($null -ne $curId.User -and $curId.User.Value -eq 'S-1-5-18')
  $ownerTag = if ($isSystem) { 'O:SYG:SY' } else { 'O:BAG:BA' }
  $ownerArg = if ($isSystem) { '*S-1-5-18' } else { '*S-1-5-32-544' }
  $sysWorkSddl = "${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
  Pear-EnsureLockedDir $PEAR_SYS_WORK $sysWorkSddl
  Pear-EnsureLockedDir $PEAR_STAGE $sysWorkSddl
  if (Pear-HasDataHelper) {
    $rc = Pear-InvokeLaunch 'data-secure' $null
    if ($rc -ne 0) { throw "pear-launch data-secure failed (exit $rc)" }
    return
  }
  $sddl = "${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)"
  Pear-EnsureLockedDir $PEAR_DATA $sddl
  foreach ($sub in @(Get-ChildItem -LiteralPath $PEAR_DATA -Force -Recurse -ErrorAction SilentlyContinue)) {
    if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "refusing reparse point inside data dir: $($sub.FullName)"
    }
  }
  # Reset descendants so inherited protected ACL from $PEAR_DATA replaces any
  # pre-existing explicit ACEs or non-admin owners without breaking file ACEs.
  # CRITICAL (Tier 2): never /reset Profiles\ or Dropbox\, which carry strict
  # protected DACLs denying BU access to browser profiles.
  foreach ($child in @(Get-ChildItem -LiteralPath $PEAR_DATA -Force -ErrorAction SilentlyContinue)) {
    Pear-AssertNoReparsePoint $child.FullName
    if ($child.Name -in @('Profiles', 'Dropbox', 'BrokerState')) {
      $ownerSid = (Get-Acl -LiteralPath $child.FullName).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
      if ($ownerSid -ne 'S-1-5-18' -and $ownerSid -ne 'S-1-5-32-544') {
        throw "refusing pre-existing $($child.Name) directory not owned by SYSTEM/Administrators (owner=$ownerSid)"
      }
    }
    if ($child.Name -eq 'Profiles') {
      $t2Sid = Pear-RegValue 'DedicatedIdentitySid' ''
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
    $childOwnerSid = (Get-Acl -LiteralPath $child.FullName).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($childOwnerSid -ne 'S-1-5-18' -and $childOwnerSid -ne 'S-1-5-32-544') {
      throw "refusing pre-existing $($child.Name) not owned by SYSTEM/Administrators (owner=$childOwnerSid)"
    }
    if (-not $child.PSIsContainer) {
      $fsutil = Join-Path $env:SystemRoot 'System32\fsutil.exe'
      $links = @(& $fsutil hardlink list $child.FullName 2>$null | Where-Object { $_.Trim() -ne '' })
      if ($LASTEXITCODE -ne 0 -or $links.Count -gt 1) {
        throw "refusing multi-link file inside data dir: $($child.FullName)"
      }
    }
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    & $icacls $child.FullName /setowner $ownerArg /T /C /Q /L | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls /setowner failed on $($child.FullName) (exit $LASTEXITCODE)" }
    & $icacls $child.FullName /reset /T /C /Q /L | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls /reset failed on $($child.FullName) (exit $LASTEXITCODE)" }
  }
  if (-not (Test-Path -LiteralPath $PEAR_STAGE)) { New-Item -ItemType Directory -Path $PEAR_STAGE | Out-Null }
  Pear-AssertNoReparsePoint $PEAR_STAGE
}

# ------------------------------------------------------- manifest validation
function Pear-VerifyEnvelope([string]$raw) {
  $envelope = $raw | ConvertFrom-Json
  if ($envelope.schema -ne 1) { throw "unsupported manifest schema '$($envelope.schema)'" }
  foreach ($f in 'payload', 'signature') {
    if (-not ($envelope.$f -is [string]) -or $envelope.$f -notmatch '^[A-Za-z0-9+/]+={0,2}$') { throw "manifest.$f is not base64" }
  }
  $payload = [Convert]::FromBase64String($envelope.payload)
  $sig = [Convert]::FromBase64String($envelope.signature)
  $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 (, [Convert]::FromBase64String($PEAR_WIN_SIGNER_CERT))
  $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($cert)
  $ok = $rsa.VerifyData($payload, $sig, [System.Security.Cryptography.HashAlgorithmName]::SHA256,
                        [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
  if (-not $ok) { throw 'manifest signature does NOT verify against the pinned certificate' }
  $p = [Text.Encoding]::UTF8.GetString($payload) | ConvertFrom-Json
  if ($envelope.version -ne $p.version) { throw 'envelope version differs from the signed payload' }
  return $p
}

$PEAR_NAME_RE = '^[A-Za-z0-9][A-Za-z0-9._-]{0,120}$'
$PEAR_SEG_RE = '^[A-Za-z0-9 _.()+,@-]{1,120}$'

function Pear-ValidatePayload($p, [string]$cpu) {
  # Strict allowlists on every path/filename/hash before use on the filesystem.
  if ($p.schema -ne 1) { throw "payload schema '$($p.schema)'" }
  if ($p.platform -ne 'win') { throw "payload is for platform '$($p.platform)'" }
  if ($p.cpu -ne $cpu) { throw "payload is for cpu '$($p.cpu)', we are '$cpu'" }
  if (-not (Pear-ParseVersion $p.version)) { throw "payload version '$($p.version)' is not numeric" }
  foreach ($f in 'filename', 'top') {
    if (-not ($p.$f -is [string]) -or $p.$f -notmatch $PEAR_NAME_RE -or $p.$f -match '\.\.') { throw "payload.$f has an unexpected shape" }
  }
  if ($p.filename -ne ($p.top + '.zip')) { throw 'payload.filename is not <top>.zip' }
  if (-not ($p.sha256 -is [string]) -or $p.sha256 -notmatch '^[0-9a-f]{64}$') { throw 'payload.sha256 is not 64 hex' }
  $files = @{}
  foreach ($prop in $p.files.PSObject.Properties) {
    $rel = $prop.Name
    if ($rel.Length -gt 200) { throw "file path too long: $rel" }
    foreach ($seg in $rel.Split('/')) {
      if ($seg -notmatch $PEAR_SEG_RE -or $seg -eq '.' -or $seg -eq '..' -or $seg.EndsWith('.') -or $seg.EndsWith(' ') -or $seg -match '^(?i)(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$') {
        throw "file path has an unexpected shape: $rel"
      }
    }
    if (-not ($prop.Value -is [string]) -or $prop.Value -notmatch '^[0-9a-f]{64}$') { throw "bad sha256 for $rel" }
    if ($files.ContainsKey($rel)) { throw "duplicate path (case-insensitive): $rel" }
    $files[$rel] = $prop.Value
  }
  foreach ($need in 'chrome.exe', "$($p.version)/chrome.dll", "$($p.version)/elevation_service.exe", 'updater/pear-updater.ps1', 'updater/pear-notify.ps1', 'updater/pear-launch.exe') {
    if (-not $files.ContainsKey($need)) { throw "payload lists no $need" }
  }
  return $files
}

function Pear-VerifyTree([string]$root, [hashtable]$files) {
  # The EXACT set: nothing missing, nothing extra, every hash equal. An extra
  # file is as fatal as a wrong one; a DLL nobody listed is a DLL nobody signed.
  Pear-AssertNoReparsePoint $root
  foreach ($d in Get-ChildItem -LiteralPath $root -Recurse -Directory -Force) {
    if (($d.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "refusing reparse point directory in tree: $($d.FullName)"
    }
  }
  $seen = @{}
  $prefix = $root.TrimEnd('\').Length + 1
  foreach ($f in Get-ChildItem -LiteralPath $root -Recurse -File -Force) {
    if (($f.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "refusing reparse point file in tree: $($f.FullName)"
    }
    $rel = $f.FullName.Substring($prefix).Replace('\', '/')
    if (-not $files.ContainsKey($rel)) { throw "unexpected file in tree: $rel" }
    $h = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($h -ne $files[$rel]) { throw "sha256 mismatch: $rel" }
    $seen[$rel] = $true
  }
  foreach ($rel in $files.Keys) {
    if (-not $seen.ContainsKey($rel)) { throw "missing from tree: $rel" }
  }
}

function Pear-Explain($err) {
  $e = $err.Exception
  while ($e.InnerException) { $e = $e.InnerException }
  $we = $err.Exception -as [System.Net.WebException]
  if ($we) {
    switch ($we.Status) {
      'NameResolutionFailure' { return "DNS: cannot resolve the update host ($($e.Message))" }
      'ConnectFailure'        { return "connection refused or unreachable ($($e.Message))" }
      'Timeout'               { return 'timed out' }
      'TrustFailure'          { return "TLS: the certificate presented is not trusted - a network path problem, not the build box ($($e.Message))" }
      'SecureChannelFailure'  { return "TLS handshake failed ($($e.Message))" }
      'ProtocolError'         { return "HTTP $([int]$we.Response.StatusCode)" }
    }
  }
  return $e.Message
}

function Pear-Fetch([string]$url) {
  (Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 60 -Headers @{ 'Cache-Control' = 'no-cache' }).Content
}

function Pear-SetDefaultRegValue([string]$path, [string]$value) {
  if (-not (Test-Path -LiteralPath $path)) { New-Item -Path $path -Force | Out-Null }
  Set-ItemProperty -LiteralPath $path -Name '(default)' -Value $value
}

function Pear-StopElevationService {
  if (-not (Get-Command Get-Service -ErrorAction SilentlyContinue)) { return $true }
  $svc = Get-Service -Name $PEAR_ELEV_SVC -ErrorAction SilentlyContinue
  if (-not $svc -or $svc.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Stopped) { return $true }
  try {
    $svc.Stop()
    $svc.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(15))
    return $true
  } catch {
    Pear-Log "could not stop $($PEAR_ELEV_SVC): $($_.Exception.Message)"
    return $false
  }
}

function Pear-SyncElevationService([string]$version) {
  if (-not $version) { return }
  $exe = Join-Path (Join-Path $PEAR_APP $version) 'elevation_service.exe'
  if (-not (Test-Path -LiteralPath $exe)) { return }
  $quoted = '"{0}"' -f $exe

  $svc = Get-CimInstance Win32_Service -Filter ("Name='{0}'" -f $PEAR_ELEV_SVC) -ErrorAction SilentlyContinue
  if ($svc) {
    if ($svc.PathName -ne $quoted -or $svc.StartMode -ne 'Manual' -or $svc.StartName -ne 'LocalSystem') {
      $r = Invoke-CimMethod -InputObject $svc -MethodName Change -Arguments @{
        PathName = $quoted
        StartMode = 'Manual'
        DisplayName = $PEAR_ELEV_DISP
        StartName = 'LocalSystem'
        ServiceDependencies = [string[]]@('RPCSS')
      }
      if ($r.ReturnValue -ne 0) { throw "Win32_Service.Change on $PEAR_ELEV_SVC returned $($r.ReturnValue)" }
    }
  } else {
    New-Service -Name $PEAR_ELEV_SVC -BinaryPathName $quoted -DisplayName $PEAR_ELEV_DISP -StartupType Manual `
      -Description 'Protects Pearmium encryption keys bound to this installation.' | Out-Null
    Set-ItemProperty -LiteralPath ("HKLM:\SYSTEM\CurrentControlSet\Services\{0}" -f $PEAR_ELEV_SVC) `
      -Name DependOnService -Value ([string[]]@('RPCSS')) -Type MultiString
  }

  $clsidKey = "HKLM:\SOFTWARE\Classes\CLSID\$PEAR_ELEV_CLSID"
  if (-not (Test-Path -LiteralPath $clsidKey)) { New-Item -Path $clsidKey -Force | Out-Null }
  Set-ItemProperty -LiteralPath $clsidKey -Name 'AppID' -Value $PEAR_ELEV_CLSID
  $appidKey = "HKLM:\SOFTWARE\Classes\AppID\$PEAR_ELEV_CLSID"
  if (-not (Test-Path -LiteralPath $appidKey)) { New-Item -Path $appidKey -Force | Out-Null }
  Set-ItemProperty -LiteralPath $appidKey -Name 'LocalService' -Value $PEAR_ELEV_SVC
  Remove-ItemProperty -LiteralPath $appidKey -Name 'ServiceParameters' -ErrorAction SilentlyContinue
  # Tier 2: PearmiumBrowser logs on with LOGON32_LOGON_BATCH (lacks S-1-5-4 IU),
  # so DCOM DefaultLaunchPermission denies local activation with 0x80070005.
  # Grant local Launch/Activation and Access only to BA, IU, SY, and the
  # configured DedicatedIdentitySid.
  $t2Enabled = Pear-RegValue 'DedicatedIdentityEnabled' '0'
  $t2Sid = Pear-RegValue 'DedicatedIdentitySid' ''
  if ("$t2Enabled" -eq '1' -and $t2Sid -match '^S-1-5-21-[0-9-]+$') {
    $launchSd = New-Object System.Security.AccessControl.RawSecurityDescriptor("O:BAG:BAD:(A;;CCDCLCSWRP;;;BA)(A;;CCDCLCSWRP;;;IU)(A;;CCDCLCSWRP;;;SY)(A;;CCDCLCSWRP;;;$t2Sid)")
    $launchBytes = New-Object byte[] $launchSd.BinaryLength
    $launchSd.GetBinaryForm($launchBytes, 0)
    Set-ItemProperty -LiteralPath $appidKey -Name 'LaunchPermission' -Value $launchBytes -Type Binary
    $accessSd = New-Object System.Security.AccessControl.RawSecurityDescriptor("O:BAG:BAD:(A;;CCDCLC;;;BA)(A;;CCDCLC;;;IU)(A;;CCDCLC;;;SY)(A;;CCDCLC;;;$t2Sid)")
    $accessBytes = New-Object byte[] $accessSd.BinaryLength
    $accessSd.GetBinaryForm($accessBytes, 0)
    Set-ItemProperty -LiteralPath $appidKey -Name 'AccessPermission' -Value $accessBytes -Type Binary
  } else {
    Remove-ItemProperty -LiteralPath $appidKey -Name 'LaunchPermission' -ErrorAction SilentlyContinue
    Remove-ItemProperty -LiteralPath $appidKey -Name 'AccessPermission' -ErrorAction SilentlyContinue
  }

  foreach ($root in 'HKLM:\SOFTWARE\Classes\Interface', 'HKLM:\SOFTWARE\Classes\WOW6432Node\Interface') {
    $ifaceKey = Join-Path $root $PEAR_ELEV_IID
    Pear-SetDefaultRegValue $ifaceKey "Interface $PEAR_ELEV_IID"
    Pear-SetDefaultRegValue (Join-Path $ifaceKey 'ProxyStubClsid32') '{00020424-0000-0000-C000-000000000046}'
    $tlRef = Join-Path $ifaceKey 'TypeLib'
    Pear-SetDefaultRegValue $tlRef $PEAR_ELEV_IID
    Set-ItemProperty -LiteralPath $tlRef -Name 'Version' -Value '1.0'
  }

  $tlKey = "HKLM:\SOFTWARE\Classes\TypeLib\$PEAR_ELEV_IID\1.0"
  Pear-SetDefaultRegValue $tlKey "TypeLib for Interface $PEAR_ELEV_IID"
  Pear-SetDefaultRegValue (Join-Path $tlKey '0\win32') $exe
  Pear-SetDefaultRegValue (Join-Path $tlKey '0\win64') $exe
}

function Pear-EnsureElevationService([string]$version) {
  if (-not $version) { return }
  $exe = Join-Path (Join-Path $PEAR_APP $version) 'elevation_service.exe'
  if (-not (Test-Path -LiteralPath $exe)) { return }
  try {
    $quoted = '"{0}"' -f $exe
    $svc = Get-CimInstance Win32_Service -Filter ("Name='{0}'" -f $PEAR_ELEV_SVC) -ErrorAction SilentlyContinue
    $tlWin32 = $null
    $tlWin64 = $null
    $localSvc = $null
    try { $tlWin32 = (Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Classes\TypeLib\$PEAR_ELEV_IID\1.0\0\win32" -Name '(default)' -ErrorAction Stop).'(default)' } catch { }
    try { $tlWin64 = (Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Classes\TypeLib\$PEAR_ELEV_IID\1.0\0\win64" -Name '(default)' -ErrorAction Stop).'(default)' } catch { }
    try { $localSvc = (Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Classes\AppID\$PEAR_ELEV_CLSID" -Name 'LocalService' -ErrorAction Stop).'LocalService' } catch { }
    $t2Enabled = ((Pear-RegValue 'DedicatedIdentityEnabled' 0) -eq 1)
    $t2Sid = [string](Pear-RegValue 'DedicatedIdentitySid' '')
    $curLaunch = $null
    $curAccess = $null
    try {
      $appIdProps = Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Classes\AppID\$PEAR_ELEV_CLSID" -ErrorAction Stop
      if ($null -ne $appIdProps.PSObject.Properties['LaunchPermission']) { $curLaunch = [byte[]]$appIdProps.LaunchPermission }
      if ($null -ne $appIdProps.PSObject.Properties['AccessPermission']) { $curAccess = [byte[]]$appIdProps.AccessPermission }
    } catch { }
    $dcomDrift = $false
    if ($t2Enabled) {
      if ($t2Sid -notmatch '^S-1-5-21-[0-9-]+$' -or $null -eq $curLaunch -or $null -eq $curAccess) {
        $dcomDrift = $true
      } else {
        $expLaunchSd = New-Object System.Security.AccessControl.RawSecurityDescriptor("O:BAG:BAD:(A;;CCDCLCSWRP;;;BA)(A;;CCDCLCSWRP;;;IU)(A;;CCDCLCSWRP;;;SY)(A;;CCDCLCSWRP;;;$t2Sid)")
        $expLaunch = New-Object byte[] $expLaunchSd.BinaryLength
        $expLaunchSd.GetBinaryForm($expLaunch, 0)
        $expAccessSd = New-Object System.Security.AccessControl.RawSecurityDescriptor("O:BAG:BAD:(A;;CCDCLC;;;BA)(A;;CCDCLC;;;IU)(A;;CCDCLC;;;SY)(A;;CCDCLC;;;$t2Sid)")
        $expAccess = New-Object byte[] $expAccessSd.BinaryLength
        $expAccessSd.GetBinaryForm($expAccess, 0)
        if ([BitConverter]::ToString($curLaunch) -ne [BitConverter]::ToString($expLaunch) -or [BitConverter]::ToString($curAccess) -ne [BitConverter]::ToString($expAccess)) {
          $dcomDrift = $true
        }
      }
    } else {
      $dcomDrift = ($null -ne $curLaunch -or $null -ne $curAccess)
    }
    if (-not $svc -or $svc.PathName -ne $quoted -or $svc.StartMode -ne 'Manual' -or $svc.StartName -ne 'LocalSystem' -or $localSvc -ne $PEAR_ELEV_SVC -or $tlWin32 -ne $exe -or $tlWin64 -ne $exe -or $dcomDrift) {
      Pear-SyncElevationService $version
      Pear-Log "registered $($PEAR_ELEV_SVC) for $version"
    }
  } catch {
    Pear-Log "WARN: could not sync $($PEAR_ELEV_SVC): $($_.Exception.Message)"
  }
}

function Pear-SweepReplaced {
  # Sweep .pear-old-* sidecars left by Pear-ReplaceFile once nothing maps them.
  if (-not (Test-Path -LiteralPath $PEAR_UPD)) { return }
  foreach ($f in @(Get-ChildItem -LiteralPath $PEAR_UPD -Filter '*.pear-old-*' -File -ErrorAction SilentlyContinue)) {
    try { Remove-Item -LiteralPath $f.FullName -Force } catch { }
  }
}

function Pear-ReplaceFile([string]$src, [string]$dst) {
  # Windows refuses to overwrite a running image but does allow renaming one.
  # pear-launch.exe is this script's own parent (the task action waits on us), so
  # its image is ALWAYS locked here: move it aside first, then copy in the new one.
  # The sidecar is deleted on the next run once the old process has exited.
  if (-not (Test-Path -LiteralPath $src)) { throw "missing source file: $src" }
  try {
    Copy-Item -LiteralPath $src -Destination $dst -Force
    return
  } catch {
    if (-not (Test-Path -LiteralPath $dst)) { throw }
  }
  $aside = '{0}.pear-old-{1}-{2}' -f $dst, [DateTime]::UtcNow.ToString('yyyyMMddHHmmssfff'), ([guid]::NewGuid().ToString('N').Substring(0, 8))
  Move-Item -LiteralPath $dst -Destination $aside -Force
  try {
    Copy-Item -LiteralPath $src -Destination $dst -Force
  } catch {
    Move-Item -LiteralPath $aside -Destination $dst -Force
    throw
  }
  try { Remove-Item -LiteralPath $aside -Force } catch { }
}

function Pear-ClearStageDir {
  if (-not (Test-Path -LiteralPath $PEAR_STAGE)) { return }
  Pear-AssertNoReparsePoint $PEAR_STAGE
  foreach ($old in @(Get-ChildItem -LiteralPath $PEAR_STAGE -Force -ErrorAction SilentlyContinue)) {
    if (($old.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "refusing reparse point inside stage dir: $($old.FullName)"
    }
    if ($old.PSIsContainer) {
      foreach ($sub in @(Get-ChildItem -LiteralPath $old.FullName -Force -Recurse -ErrorAction SilentlyContinue)) {
        if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
          throw "refusing reparse point inside stage dir: $($sub.FullName)"
        }
      }
    }
    Remove-Item -LiteralPath $old.FullName -Recurse -Force
  }
}

function Pear-VerifyPinnedAuthenticode([string]$path) {
  $sig = Get-AuthenticodeSignature -LiteralPath $path
  if (-not $sig -or -not $sig.SignerCertificate) {
    throw "refusing unsigned binary: $path"
  }
  if ($sig.Status -notin @('Valid', 'UnknownError')) {
    throw "refusing binary with invalid Authenticode status ($($sig.Status)): $path"
  }
  if ($sig.Status -eq 'UnknownError') {
    $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
    $chain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
    [void]$chain.Build($sig.SignerCertificate)
    foreach ($st in @($chain.ChainStatus)) {
      if ($st.Status -ne [System.Security.Cryptography.X509Certificates.X509ChainStatusFlags]::NoError -and
          $st.Status -ne [System.Security.Cryptography.X509Certificates.X509ChainStatusFlags]::UntrustedRoot) {
        throw "refusing binary with unexpected chain status ($($st.Status)): $path"
      }
    }
  }
  $pinnedBytes = [Convert]::FromBase64String($PEAR_WIN_SIGNER_CERT)
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {
    $wantHash = [BitConverter]::ToString($sha.ComputeHash($pinnedBytes))
    $gotHash = [BitConverter]::ToString($sha.ComputeHash($sig.SignerCertificate.RawData))
  } finally {
    $sha.Dispose()
  }
  if ($gotHash -ne $wantHash) {
    throw "refusing binary signed by unexpected certificate: $path"
  }
}

function Pear-SyncScheduledTasks {
  $srcUpdDir = Join-Path $PEAR_APP 'updater'
  $srcLaunch = Join-Path $srcUpdDir 'pear-launch.exe'
  $launch = Join-Path $PEAR_UPD 'pear-launch.exe'
  if (Test-Path -LiteralPath $srcLaunch) {
    try {
      Pear-AssertNoReparsePoint $PEAR_APP
      Pear-AssertNoReparsePoint $srcUpdDir
      Pear-AssertNoReparsePoint $srcLaunch
      Pear-VerifyPinnedAuthenticode $srcLaunch
      $needCopy = -not (Test-Path -LiteralPath $launch)
      if (-not $needCopy) {
        $needCopy = (Get-FileHash -LiteralPath $srcLaunch -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $launch -Algorithm SHA256).Hash
      }
      if ($needCopy) {
        Pear-ReplaceFile $srcLaunch $launch
        Pear-Log 'copied pear-launch.exe into Updater\'
      }
    } catch {
      Pear-Log "WARN: could not copy pear-launch.exe: $($_.Exception.Message)"
    }
  }
  if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) { return }
  if (-not (Test-Path -LiteralPath $launch)) { return }
  foreach ($pair in @(
      @('Pearmium Updater', 'updater'),
      @('Pearmium Notifier', 'check'))) {
    try {
      $task = Get-ScheduledTask -TaskPath '\Pearmium\' -TaskName $pair[0] -ErrorAction SilentlyContinue
      if (-not $task) { continue }
      $acts = @($task.Actions)
      $act = if ($acts.Count -ge 1) { $acts[0] } else { $null }
      $wantPrincipal = if ($pair[0] -eq 'Pearmium Updater') {
        ($task.Principal.UserId -in @('S-1-5-18', 'SYSTEM', 'NT AUTHORITY\SYSTEM'))
      } else {
        ($task.Principal.GroupId -in @('S-1-5-32-545', 'Users', 'BUILTIN\Users'))
      }
      if ($acts.Count -ne 1 -or -not $act -or $act.Execute -ne $launch -or $act.Arguments -ne $pair[1] -or -not $wantPrincipal -or -not $task.Settings.Enabled) {
        $newAct = New-ScheduledTaskAction -Execute $launch -Argument $pair[1]
        $newPrin = if ($pair[0] -eq 'Pearmium Updater') {
          New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
        } else {
          New-ScheduledTaskPrincipal -GroupId 'S-1-5-32-545' -RunLevel Limited
        }
        $task.Settings.Enabled = $true
        Set-ScheduledTask -TaskPath '\Pearmium\' -TaskName $pair[0] -Action $newAct -Principal $newPrin -Settings $task.Settings | Out-Null
        $sched = New-Object -ComObject Schedule.Service
        $sched.Connect()
        $folder = $sched.GetFolder('\Pearmium')
        try { $folder.SetSecurityDescriptor('D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;AU)', 0) } catch { }
        $folder.GetTask($pair[0]).SetSecurityDescriptor('D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;AU)', 0)
        Pear-Log "migrated scheduled task '$($pair[0])' to quiet launcher"
      }
    } catch {
      Pear-Log "WARN: could not sync scheduled task '$($pair[0])': $($_.Exception.Message)"
    }
  }
}

function Pear-EnsureBrowserRegistration {
  $chromeExe = Join-Path $PEAR_APP 'chrome.exe'
  if (-not (Test-Path -LiteralPath $chromeExe)) { return }
  $inst = Join-Path $PEAR_UPD 'install.ps1'
  if (-not (Test-Path -LiteralPath $inst)) { return }
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  try {
    $expectedOpen = '"{0}" --single-argument %1' -f $chromeExe
    $expectedQuoted = '"{0}"' -f $chromeExe
    $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    $ok = $false
    try {
      $getVal = {
        param([string]$sub, [string]$name)
        $k = $hklm.OpenSubKey($sub, $false)
        if (-not $k) { return $null }
        try { return $k.GetValue($name) } finally { $k.Close() }
      }
      $regVer = & $getVal 'SOFTWARE\Pearmium' 'ShellRegVersion'
      $regApp = [string](& $getVal 'SOFTWARE\RegisteredApplications' 'Chromium')
      $capApp = [string](& $getVal 'SOFTWARE\Clients\StartMenuInternet\Chromium\Capabilities' 'ApplicationName')
      $clientCmd = [string](& $getVal 'SOFTWARE\Clients\StartMenuInternet\Chromium\shell\open\command' '')
      $htmCmd = [string](& $getVal 'SOFTWARE\Classes\ChromiumHTM\shell\open\command' '')
      $pdfCmd = [string](& $getVal 'SOFTWARE\Classes\ChromiumPDF\shell\open\command' '')
      $directCmd = [string](& $getVal 'SOFTWARE\Classes\chromium\shell\open\command' '')
      $appPath = [string](& $getVal 'SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe' '')
      $ok = ($regVer -eq 1) -and
            ($regApp -ieq 'Software\Clients\StartMenuInternet\Chromium\Capabilities') -and
            ($capApp -eq 'Pearmium') -and
            ($clientCmd -ieq $expectedQuoted) -and
            ($htmCmd -ieq $expectedOpen) -and
            ($pdfCmd -ieq $expectedOpen) -and
            ($directCmd -ieq $expectedOpen) -and
            ($appPath -ieq $chromeExe)
    } finally {
      $hklm.Close()
    }
    if (-not $ok) {
      $out = & $ps -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inst -RegisterBrowser -NoPause 2>&1
      if ($LASTEXITCODE -ne 0) {
        Pear-Log "WARN: browser registration exited $($LASTEXITCODE): $($out -join ' ')"
      } else {
        Pear-Log 'registered Pearmium with Windows Default Apps'
      }
    }
  } catch {
    Pear-Log "WARN: could not verify Windows Default Apps registration: $($_.Exception.Message)"
  }
}

function Pear-KickNotifier {
  # Wake the user's notifier immediately instead of waiting for the hourly trigger.
  try { Start-ScheduledTask -TaskPath '\Pearmium\' -TaskName 'Pearmium Notifier' -ErrorAction SilentlyContinue } catch { }
}

function Pear-EnsurePolicies {
  $inst = Join-Path $PEAR_UPD 'install.ps1'
  if (-not (Test-Path -LiteralPath $inst)) { return }
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  try {
    $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    $ok = $false
    try {
      $getVal = {
        param([string]$sub, [string]$name)
        $k = $hklm.OpenSubKey($sub, $false)
        if (-not $k) { return $null }
        try { return $k.GetValue($name) } finally { $k.Close() }
      }
      $wantIso = & $getVal 'SOFTWARE\Pearmium' 'ProcessIsolationEnabled'
      if ($null -eq $wantIso) { $wantIso = 1 }
      $wantProxy = & $getVal 'SOFTWARE\Pearmium' 'ProxyMode'
      if (-not $wantProxy) { $wantProxy = 'direct' }
      $ok = ($null -ne (& $getVal 'SOFTWARE\Pearmium' 'ExtensionPolicyMode')) -and
            ((& $getVal 'SOFTWARE\Policies\Chromium' 'ApplicationBoundEncryptionEnabled') -eq 1) -and
            ((& $getVal 'SOFTWARE\Policies\Chromium' 'DynamicCodeSettings') -eq 1) -and
            ((& $getVal 'SOFTWARE\Policies\Chromium' 'ProcessIsolationEnabled') -eq [int]$wantIso) -and
            ((& $getVal 'SOFTWARE\Policies\Chromium' 'BlockExternalExtensions') -eq 1) -and
            ((& $getVal 'SOFTWARE\Policies\Chromium' 'BrowserLegacyExtensionPointsBlocked') -eq 1) -and
            ((& $getVal 'SOFTWARE\Policies\Chromium' 'RemoteDebuggingAllowed') -eq 0) -and
            ((& $getVal 'SOFTWARE\Policies\Chromium' 'NativeMessagingUserLevelHosts') -eq 0) -and
            ($null -ne (& $getVal 'SOFTWARE\Policies\Chromium' 'ExtensionSettings')) -and
            ((& $getVal 'SOFTWARE\Policies\Chromium' 'ProxyMode') -eq [string]$wantProxy) -and
            ($null -ne (& $getVal 'SOFTWARE\Policies\Chromium' 'ProxySettings')) -and
            ($null -ne (& $getVal 'SOFTWARE\Policies\Chromium\URLBlocklist' '1')) -and
            ($null -ne (& $getVal 'SOFTWARE\Policies\Chromium\URLBlocklist' '2')) -and
            ($null -ne (& $getVal 'SOFTWARE\Policies\Chromium\URLBlocklist' '3')) -and
            ($null -ne (& $getVal 'SOFTWARE\Policies\Chromium\URLBlocklist' '4')) -and
            ($null -eq (& $getVal 'SOFTWARE\Policies\Chromium\PolicyListMultipleSourceMergeList' '1')) -and
            ($null -eq (& $getVal 'SOFTWARE\Policies\Chromium\PolicyDictionaryMultipleSourceMergeList' '1'))
    } finally {
      $hklm.Close()
    }
    if (-not $ok) {
      $out = & $ps -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inst -EnsurePolicies -NoPause 2>&1
      if ($LASTEXITCODE -ne 0) {
        Pear-Log "WARN: policy init exited $($LASTEXITCODE): $($out -join ' ')"
      } else {
        Pear-Log 'applied missing HKLM hardening policies'
      }
    }
  } catch {
    Pear-Log "WARN: could not verify HKLM policies: $($_.Exception.Message)"
  }
}

# --------------------------------------------------------------- install
function Pear-Install([string]$tree, [hashtable]$files, [string]$version, [hashtable]$state) {
  if (@(Pear-BrowserProcesses).Count -gt 0) { return 'in-use' }
  Pear-Log "installing Pearmium $version into $PEAR_APP..."
  Pear-Log "stopping $PEAR_ELEV_SVC (if running)..."
  if (-not (Pear-StopElevationService)) { return 'in-use' }
  $prevVer = Pear-InstalledVersion
  if (Test-Path -LiteralPath $PEAR_OLD) { Pear-AssertNoReparsePoint $PEAR_OLD; Remove-Item -LiteralPath $PEAR_OLD -Recurse -Force }
  $hadOld = Test-Path -LiteralPath $PEAR_APP
  if ($hadOld) {
    Pear-Log "backing up previous Application\\..."
    try { Rename-Item -LiteralPath $PEAR_APP -NewName (Split-Path $PEAR_OLD -Leaf) }
    catch { Pear-Log "Application\ is in use, deferring: $($_.Exception.Message)"; return 'in-use' }
  }
  try {
    Pear-Log "moving staged $version into $PEAR_APP..."
    if ([IO.Path]::GetPathRoot($tree) -ieq [IO.Path]::GetPathRoot($PEAR_APP)) {
      Move-Item -LiteralPath $tree -Destination $PEAR_APP
    } else {
      Copy-Item -LiteralPath $tree -Destination $PEAR_APP -Recurse -Force
      Remove-Item -LiteralPath $tree -Recurse -Force -ErrorAction SilentlyContinue
    }
    # Same-volume moves preserve the source DACL; reset so Application\ inherits
    # Program Files ACLs (including ALL APPLICATION PACKAGES for AppContainer).
    & (Join-Path $env:SystemRoot 'System32\icacls.exe') $PEAR_APP /reset /T /Q /L | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls /reset on $PEAR_APP failed ($LASTEXITCODE)" }
    # Re-verify where it LANDED. Antivirus quarantining one freshly written DLL,
    # or a cross-volume move that stopped half way, both show up here and nowhere
    # else.
    Pear-Log "re-verifying installed file hashes ($($files.Count) files)..."
    Pear-VerifyTree $PEAR_APP $files
    $got = Pear-InstalledVersion
    if ($got -ne $version) { throw "installed chrome.exe reports '$got', expected $version" }
    Pear-Log "registering $PEAR_ELEV_SVC ($version)..."
    Pear-SyncElevationService $version
  } catch {
    $why = $_.Exception.Message
    Pear-Log "INSTALL FAILED, rolling back: $why"
    if (Test-Path -LiteralPath $PEAR_APP) { Remove-Item -LiteralPath $PEAR_APP -Recurse -Force }
    if ($hadOld) {
      Rename-Item -LiteralPath $PEAR_OLD -NewName (Split-Path $PEAR_APP -Leaf)
      if ($prevVer) { try { Pear-SyncElevationService $prevVer } catch { } }
    }
    throw "install of $version failed and was rolled back: $why"
  }
  # The updater updates itself through the same verified path. Copied only now,
  # after the tree it came in has been verified in place.
  # Never fail a verified install over the updater's own housekeeping: the
  # browser is already in place, so a locked helper is a WARN, not a rollback.
  Pear-Log "updating updater files in $PEAR_UPD..."
  foreach ($f in Get-ChildItem -LiteralPath (Join-Path $PEAR_APP 'updater') -File) {
    if ($f.Name -like '*.ps1' -or $f.Name -eq 'pear-launch.exe') {
      try {
        Pear-VerifyPinnedAuthenticode $f.FullName
        Pear-ReplaceFile $f.FullName (Join-Path $PEAR_UPD $f.Name)
      }
      catch { Pear-Log "WARN: could not update $($f.Name): $($_.Exception.Message)" }
    }
  }
  Pear-SyncScheduledTasks
  Pear-EnsureBrowserRegistration
  Pear-EnsurePolicies
  try {
    $launch = Join-Path $PEAR_UPD 'pear-launch.exe'
    if (Test-Path -LiteralPath $launch) {
      $protoKey = 'HKLM:\SOFTWARE\Classes\pearmium-update'
      if (-not (Test-Path -LiteralPath "$protoKey\shell\open\command")) {
        New-Item -Path "$protoKey\shell\open\command" -Force | Out-Null
      }
      Set-ItemProperty -LiteralPath $protoKey -Name '(default)' -Value 'URL:Pearmium Updater'
      Set-ItemProperty -LiteralPath $protoKey -Name 'URL Protocol' -Value ''
      Set-ItemProperty -LiteralPath "$protoKey\shell\open\command" -Name '(default)' -Value ('"{0}" "%1"' -f $launch)
    }
  } catch { Pear-Log "WARN: could not register pearmium-update in HKLM: $($_.Exception.Message)" }
  $un = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Pearmium'
  if (Test-Path -LiteralPath $un) { Set-ItemProperty -LiteralPath $un -Name DisplayVersion -Value $version }
  return 'installed'
}

# ------------------------------------------------------------------ main
function Pear-EnsureDefenderCfa([string]$version) {
  if ((Pear-RegValue 'DisableDefenderCfa' 0) -eq 1) { return }
  if (-not (Get-Command -Name 'Get-MpPreference' -ErrorAction SilentlyContinue)) { return }
  try {
    $mp = Get-MpPreference -ErrorAction Stop
    $folders = @()
    if ($mp.ControlledFolderAccessProtectedFolders) {
      $folders = @($mp.ControlledFolderAccessProtectedFolders)
    }
    # Protect C:\ProgramData\Pearmium directly by default once pear-launch.exe
    # supports native data-* helpers (so powershell.exe is never whitelisted in CFA).
    $rootNorm = $PEAR_DATA.TrimEnd('\')
    $rootPrefix = $rootNorm + '\'
    if (Pear-HasDataHelper) {
      foreach ($f in $folders) {
        $fn = ([string]$f).TrimEnd('\')
        if ($fn.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
          try { Remove-MpPreference -ControlledFolderAccessProtectedFolders $f -ErrorAction Stop } catch { }
        }
      }
      if (-not ($folders | Where-Object { ([string]$_).TrimEnd('\') -ieq $rootNorm })) {
        Add-MpPreference -ControlledFolderAccessProtectedFolders $rootNorm -ErrorAction Stop
        Pear-Log "Defender CFA: protected $rootNorm"
      }
    } else {
      foreach ($f in $folders) {
        $fn = ([string]$f).TrimEnd('\')
        if ($fn -ieq $rootNorm -or $fn.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
          try { Remove-MpPreference -ControlledFolderAccessProtectedFolders $f -ErrorAction Stop } catch { }
        }
      }
    }

    $wantApps = New-Object 'System.Collections.Generic.List[string]'
    foreach ($cand in @(
      (Join-Path $PEAR_APP 'chrome.exe'),
      (Join-Path $PEAR_APP 'chrome_proxy.exe'),
      (Join-Path $PEAR_UPD 'pear-launch.exe')
    )) {
      if (Test-Path -LiteralPath $cand) { $wantApps.Add($cand) }
    }
    if ($version) {
      $verDir = Join-Path $PEAR_APP $version
      foreach ($name in @('elevation_service.exe', 'chrome_pwa_launcher.exe', 'notification_helper.exe')) {
        $cand = Join-Path $verDir $name
        if (Test-Path -LiteralPath $cand) { $wantApps.Add($cand) }
      }
    }

    $existing = @()
    if ($mp.ControlledFolderAccessAllowedApplications) {
      $existing = @($mp.ControlledFolderAccessAllowedApplications)
    }
    $appPrefix = $PEAR_APP.TrimEnd('\') + '\'
    foreach ($entry in $existing) {
      $e = [string]$entry
      if ($e.StartsWith($appPrefix, [System.StringComparison]::OrdinalIgnoreCase) -and -not ($wantApps | Where-Object { $_ -ieq $e })) {
        try { Remove-MpPreference -ControlledFolderAccessAllowedApplications $e -ErrorAction Stop } catch { }
      }
    }
    foreach ($w in $wantApps) {
      if (-not ($existing | Where-Object { ([string]$_) -ieq $w })) {
        Add-MpPreference -ControlledFolderAccessAllowedApplications $w -ErrorAction Stop
      }
    }
  } catch {
    Pear-Log "Defender CFA skipped: $(Pear-Explain $_)"
  }
}

# Lock down ProgramData first, then use an exclusive lock file inside it
# (avoids unprivileged Global\ mutex squatting DoS).
Pear-SecureDataDir
$lockPath = Join-Path $PEAR_SYS_WORK 'updater.lock'
Pear-AssertNoReparsePoint $lockPath
Pear-AssertAdminOwned $lockPath
$lockFile = $null
try {
  $lockFile = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
} catch [IO.IOException] {
  Write-Output 'another updater run holds the lock'; exit 73
}
Pear-SweepReplaced

$state = $null
try {
  $state = Pear-ReadState
  $cpu = [string](Pear-RegValue 'Cpu' 'x64')
  if ($cpu -notmatch '^(x64|arm64)$') { throw "HKLM Cpu '$cpu' is neither x64 nor arm64" }
  $base = ([string](Pear-RegValue 'BaseUrl' $PEAR_DEFAULT_BASEURL)).TrimEnd('/')
  if ($base -notmatch '^https://[A-Za-z0-9.-]+(:[0-9]+)?$') { throw "BaseUrl '$base' must be https://host" }
  $installed = Pear-InstalledVersion
  $state['installed'] = $installed
  if ($installed) {
    Pear-EnsureElevationService $installed
    Pear-SyncScheduledTasks
    Pear-EnsureBrowserRegistration
    Pear-EnsurePolicies
    Pear-EnsureDefenderCfa $installed
  }

  $staged = $null
  if ($state.ContainsKey('staged')) { $staged = $state['staged'] }
  if (-not $Force -and -not $staged -and (Pear-Age $state['checked_at']) -lt $PEAR_CHECK_SECS) {
    exit 0
  }
  $state['checked_at'] = Pear-Now

  # .NET Framework on older builds still defaults to TLS 1.0.
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]'Tls13' } catch { }

  try {
    $raw = Pear-Fetch "$base/win/$cpu/manifest.json"
  } catch {
    $why = Pear-Explain $_
    Pear-Log "cannot fetch manifest: $why - will retry"
    $state['last_error'] = "manifest: $why"
    Pear-WriteState $state
    exit 0
  }
  $state['contact_at'] = Pear-Now
  $state['last_error'] = $null

  # The box's own health. A failed build leaves the old manifest in place, so
  # without this a dead pipeline reads as "already current" forever (4.4d).
  try {
    $st = (Pear-Fetch "$base/status.json") | ConvertFrom-Json
    $box = @{ failed = $false; stale = $false; held = $false }
    if ($st.hold) { $box.held = $true }
    # Two records: the shared pipeline (fetch, patches, the mac build), which
    # stops Windows builds too, and the Windows build for our cpu. Windows wins
    # when both exist, because it is the one closer to us.
    $win = $null
    if ($st.PSObject.Properties['win'] -and $st.win -and $st.win.PSObject.Properties[$cpu]) { $win = $st.win.$cpu }
    $fail = $null
    if ($win -and $win.last_failure) { $fail = $win.last_failure }
    elseif ($st.last_failure) { $fail = $st.last_failure }
    if ($fail) {
      $box.failed = $true
      $box.version = [string]$fail.version
      $box.reason = [string]$fail.reason
      $box.at = [string]$fail.failed_at
    }
    # Measure pipeline liveness via last_run, not build age.
    if ($st.last_run -and (Pear-Age $st.last_run.ran_at) -gt ($PEAR_STALE_DAYS * 86400)) { $box.stale = $true }
    $state['box'] = $box
  } catch { Pear-Log "status.json unavailable: $(Pear-Explain $_)" }

  $p = Pear-VerifyEnvelope $raw
  $files = Pear-ValidatePayload $p $cpu
  $want = [string]$p.version
  $state['available'] = $want
  $vWant = Pear-ParseVersion $want
  $vHave = Pear-ParseVersion $installed

  # Freshness & freeze-attack protection (WIN-04): require expires_at and built_at.
  if (-not $p.PSObject.Properties['expires_at'] -or -not $p.expires_at) {
    if ((Pear-RegValue 'AllowExpiredManifest' 0) -ne 1) {
      throw 'manifest missing required expires_at field'
    }
  } else {
    $exp = [datetimeoffset]::Parse([string]$p.expires_at, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
    if ($exp -lt [datetimeoffset]::UtcNow -and (Pear-RegValue 'AllowExpiredManifest' 0) -ne 1) {
      throw "manifest expired at $($p.expires_at)"
    }
  }
  $candidateBuiltAt = $null
  if (-not $p.PSObject.Properties['built_at'] -or -not $p.built_at) {
    if ((Pear-RegValue 'AllowDowngrade' 0) -ne 1) {
      throw 'manifest missing required built_at field'
    }
  } else {
    $offeredBuilt = [datetimeoffset]::Parse([string]$p.built_at, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
    if ($state.ContainsKey('last_built_at') -and $state['last_built_at']) {
      $prevBuilt = [datetimeoffset]::Parse([string]$state['last_built_at'], [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
      if ($offeredBuilt -lt $prevBuilt -and (Pear-RegValue 'AllowDowngrade' 0) -ne 1) {
        throw "manifest built_at ($($p.built_at)) is older than previously accepted ($($state['last_built_at']))"
      }
      if ($offeredBuilt -gt $prevBuilt) {
        $candidateBuiltAt = $offeredBuilt.ToUniversalTime().ToString('o')
      }
    } else {
      $candidateBuiltAt = $offeredBuilt.ToUniversalTime().ToString('o')
    }
  }

  $forced = ($state.ContainsKey('forced') -and [bool]$state['forced'])
  if ($vHave -and $vWant -eq $vHave -and -not $Force -and -not $forced) {
    if ($staged) { Pear-Log "staged $staged no longer needed; $installed is installed" }
    Pear-ClearStageDir
    $state['staged'] = $null; $state['forced'] = $false; $state['state'] = 'current'; $state['failure'] = $null
    Pear-WriteState $state
    Pear-Log "already current: $installed"
    exit 0
  }
  if ($vHave -and $vWant -lt $vHave -and (Pear-RegValue 'AllowDowngrade' 0) -ne 1) {
    $state['state'] = 'downgrade-refused'; $state['staged'] = $null; $state['forced'] = $false
    Pear-WriteState $state
    Pear-KickNotifier
    Pear-Log "REFUSING downgrade: offered $want, installed $installed (HKLM AllowDowngrade=1 to allow)"
    exit 0
  }

  # Reuse matching staged zip so deferred runs avoid re-downloading.
  $zip = Join-Path $PEAR_STAGE $p.filename
  if ((Test-Path -LiteralPath $zip) -and (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant() -eq $p.sha256) {
    Pear-Log "reusing staged $($p.filename)"
  } else {
    Pear-ClearStageDir
    Pear-Log "downloading $($p.filename) ($([int]($p.size_bytes / 1MB)) MB)"
    try {
      Invoke-WebRequest -Uri "$base/win/$cpu/$($p.filename)" -UseBasicParsing -TimeoutSec 1800 -OutFile ($zip + '.part')
    } catch {
      $why = Pear-Explain $_
      Pear-Log "download failed: $why - will retry"
      $state['last_error'] = "download: $why"
      Pear-WriteState $state
      exit 0
    }
    $h = (Get-FileHash -LiteralPath ($zip + '.part') -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($h -ne $p.sha256) { Remove-Item -LiteralPath ($zip + '.part') -Force; throw "downloaded zip sha256 $h does not match the signed manifest" }
    Move-Item -LiteralPath ($zip + '.part') -Destination $zip -Force
  }

  $x = Join-Path $PEAR_STAGE ('x-' + $want)
  if (Test-Path -LiteralPath $x) {
    Pear-AssertNoReparsePoint $x
    Remove-Item -LiteralPath $x -Recurse -Force
  }
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $xFull = [System.IO.Path]::GetFullPath($x).TrimEnd('\') + '\'
  $archive = [System.IO.Compression.ZipFile]::OpenRead($zip)
  try {
    foreach ($entry in $archive.Entries) {
      $dest = [System.IO.Path]::GetFullPath((Join-Path $x $entry.FullName))
      if (-not $dest.StartsWith($xFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "refusing zip entry outside extraction root: $($entry.FullName)"
      }
    }
  } finally {
    $archive.Dispose()
  }
  [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $x)
  $top = @(Get-ChildItem -LiteralPath $x -Force)
  if ($top.Count -ne 1 -or $top[0].Name -ne $p.top -or -not $top[0].PSIsContainer) { throw "zip does not contain exactly $($p.top)\" }
  $tree = $top[0].FullName
  Pear-VerifyTree $tree $files
  Pear-Log "verified $want ($($files.Count) files)"
  $state['staged'] = $want

  $r = Pear-Install $tree $files $want $state
  if ($r -eq 'in-use') {
    Remove-Item -LiteralPath $x -Recurse -Force
    if ($candidateBuiltAt) { $state['last_built_at'] = $candidateBuiltAt }
    $state['state'] = 'update-ready'
    if ($Force -or $forced) { $state['forced'] = $true }
    Pear-WriteState $state
    Pear-Log "update $want ready; Pearmium is running, so it installs when it is closed"
    Pear-KickNotifier
    exit 0
  }
  Remove-Item -LiteralPath $x -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
  $state['previous'] = $installed
  $state['installed'] = $want
  $state['installed_at'] = Pear-Now
  $state['staged'] = $null
  $state['forced'] = $false
  if ($candidateBuiltAt) { $state['last_built_at'] = $candidateBuiltAt }
  $state['state'] = 'installed'
  $state['failure'] = $null
  Pear-WriteState $state
  $script:PearDataHelperOk = $null
  Pear-EnsureDefenderCfa $want
  Pear-KickNotifier
  Pear-Log "INSTALLED $want (was $installed)"
  exit 0
} catch {
  $why = $_.Exception.Message
  Pear-Log "FAILED: $why"
  if ($null -ne $state) {
    # A failure invalidates whatever was staged: nothing unverified may sit
    # there looking "ready".
    try { Pear-ClearStageDir } catch { }
    $state['staged'] = $null
    $state['forced'] = $false
    $state['state'] = 'failed'
    $state['failure'] = @{ at = (Pear-Now); reason = $why; version = $state['available'] }
    try { Pear-WriteState $state; Pear-KickNotifier } catch { }
  }
  exit 1
} finally {
  if ($null -ne $lockFile) { $lockFile.Dispose() }
}
