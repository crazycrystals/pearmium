# Pearmium Windows bootstrap installer (pure ASCII, PS 5.1).
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$PEAR_WIN_SIGNER_CERT = '@PEAR_WIN_SIGNER_CERT@'
if ($PEAR_WIN_SIGNER_CERT -notmatch '^[A-Za-z0-9+/]+={0,2}$') {
  throw 'invalid PEAR_WIN_SIGNER_CERT encoding'
}
$PEAR_BASEURL = '@PEAR_BASEURL@'
if ($PEAR_BASEURL -notmatch '^https://[A-Za-z0-9.-]+(:[0-9]+)?$') {
  throw "invalid PEAR_BASEURL '$PEAR_BASEURL'"
}
$PEAR_SELF_URL = "$PEAR_BASEURL/win/install.ps1"

function Pear-Pause { if ([Environment]::UserInteractive) { Write-Host ''; Read-Host 'Press Enter to close' | Out-Null } }

$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  Write-Host 'Pearmium installs for all users and needs administrator rights...'
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  try {
    if ($PSCommandPath -and (Test-Path -LiteralPath $PSCommandPath)) {
      $escPath = [regex]::Replace($PSCommandPath, '(\\*)"', '$1$1\"')
      $escPath = [regex]::Replace($escPath, '(\\*)$', '$1$1')
      Start-Process -FilePath $ps -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $escPath))
    } else {
      $cmd = "`$ErrorActionPreference='Stop'; `$tls=[Net.SecurityProtocolType]::Tls12; try { `$tls=`$tls -bor [Net.SecurityProtocolType]::Tls13 } catch { }; [Net.ServicePointManager]::SecurityProtocol=`$tls; `$d=Join-Path `$env:SystemRoot ('Temp\pearmium-boot-' + [guid]::NewGuid().ToString('N')); `$ds=New-Object Security.AccessControl.DirectorySecurity; `$ds.SetSecurityDescriptorSddlForm('O:BAG:BAD:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'); [void][IO.Directory]::CreateDirectory(`$d,`$ds); `$t=Join-Path `$d 'install.ps1'; try { Invoke-WebRequest -UseBasicParsing -TimeoutSec 60 -Uri '$PEAR_SELF_URL' -OutFile `$t; `$c=New-Object Security.Cryptography.X509Certificates.X509Certificate2 (,[Convert]::FromBase64String('$PEAR_WIN_SIGNER_CERT')); `$s=Get-AuthenticodeSignature -LiteralPath `$t; if (-not `$s -or -not `$s.SignerCertificate -or (`$s.Status -ne 'Valid' -and `$s.Status -ne 'UnknownError')) { throw 'bootstrap signature invalid' }; `$sha=[Security.Cryptography.SHA256]::Create(); try { if ([BitConverter]::ToString(`$sha.ComputeHash(`$s.SignerCertificate.RawData)) -ne [BitConverter]::ToString(`$sha.ComputeHash(`$c.RawData))) { throw 'bootstrap signer mismatch' } } finally { `$sha.Dispose() }; if (`$s.Status -eq 'UnknownError') { `$ch=New-Object Security.Cryptography.X509Certificates.X509Chain; `$ch.ChainPolicy.RevocationMode='NoCheck'; [void]`$ch.Build(`$s.SignerCertificate); foreach (`$st in `$ch.ChainStatus) { if (`$st.Status -ne 'NoError' -and `$st.Status -ne 'UntrustedRoot') { throw ('bootstrap cert chain: ' + `$st.Status) } } }; & `$t } finally { Remove-Item -LiteralPath `$d -Recurse -Force -ErrorAction SilentlyContinue }"
      Start-Process -FilePath $ps -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ('"{0}"' -f $cmd))
    }
  } catch { Write-Host 'Administrator rights were not granted; nothing was installed.' }
  return
}

try {
  $tls = [Net.SecurityProtocolType]::Tls12
  try { $tls = $tls -bor [Net.SecurityProtocolType]::Tls13 } catch { }
  [Net.ServicePointManager]::SecurityProtocol = $tls
  $cpu = 'x64'
  if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') {
    try { [void](Invoke-WebRequest -UseBasicParsing -Method Head -Uri "$PEAR_BASEURL/win/arm64/manifest.json"); $cpu = 'arm64' } catch { }
  }
  Write-Host "Pearmium installer ($cpu)"

  $raw = (Invoke-WebRequest -UseBasicParsing -TimeoutSec 60 -Uri "$PEAR_BASEURL/win/$cpu/manifest.json" -Headers @{ 'Cache-Control' = 'no-cache' }).Content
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
  if ($envelope.version -ne $p.version) { throw 'manifest envelope version disagrees with signed payload' }
  if (-not $p.PSObject.Properties['expires_at'] -or -not $p.expires_at) { throw 'manifest missing required expires_at field' }
  $utcStyle = ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
  $exp = [datetimeoffset]::Parse([string]$p.expires_at, [System.Globalization.CultureInfo]::InvariantCulture, $utcStyle)
  if ($exp -lt [datetimeoffset]::UtcNow) { throw "manifest expired at $($p.expires_at)" }
  if (-not $p.PSObject.Properties['built_at'] -or -not $p.built_at) { throw 'manifest missing required built_at field' }
  [void][datetimeoffset]::Parse([string]$p.built_at, [System.Globalization.CultureInfo]::InvariantCulture, $utcStyle)
  if ($p.top -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,120}$' -or $p.top -match '\.\.' -or $p.filename -ne ($p.top + '.zip')) { throw 'manifest names have an unexpected shape' }
  if ($p.sha256 -notmatch '^[0-9a-f]{64}$') { throw 'manifest sha256 has an unexpected shape' }
  Write-Host "Pearmium $($p.version): signature verified"

  $data = Join-Path $env:ProgramData 'Pearmium'
  $sysWork = Join-Path $env:SystemRoot 'Temp\Pearmium'
  $stage = Join-Path $sysWork 'stage'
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
  $dataOwnerSid = (Get-Acl -LiteralPath $data).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
  if ($dataOwnerSid -ne 'S-1-5-18' -and $dataOwnerSid -ne 'S-1-5-32-544') {
    throw "refusing pre-existing data directory not owned by SYSTEM/Administrators: $data (owner=$dataOwnerSid)"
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
    $ownerSid = (Get-Acl -LiteralPath $child.FullName).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($ownerSid -ne 'S-1-5-18' -and $ownerSid -ne 'S-1-5-32-544') {
      throw "refusing pre-existing $($child.Name) not owned by SYSTEM/Administrators (owner=$ownerSid)"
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
    $fsutil = Join-Path $env:SystemRoot 'System32\fsutil.exe'
    $checkItems = @($child)
    if ($child.PSIsContainer) {
      $checkItems += @(Get-ChildItem -LiteralPath $child.FullName -Force -Recurse -ErrorAction SilentlyContinue)
    }
    foreach ($it in $checkItems) {
      if (($it.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "refusing reparse point inside data dir: $($it.FullName)"
      }
      $itOwner = (Get-Acl -LiteralPath $it.FullName).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
      if ($itOwner -ne 'S-1-5-18' -and $itOwner -ne 'S-1-5-32-544') {
        throw "refusing nested item not owned by SYSTEM/Administrators: $($it.FullName) (owner=$itOwner)"
      }
      if (-not $it.PSIsContainer) {
        $links = @(& $fsutil hardlink list $it.FullName 2>$null | Where-Object { $_.Trim() -ne '' })
        if ($links.Count -gt 1) {
          throw "refusing hardlinked file inside data dir: $($it.FullName) (links=$($links.Count))"
        }
      }
    }
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    & $icacls $child.FullName /setowner $ownerArg /T /C /Q /L | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls /setowner failed on $($child.FullName) (exit $LASTEXITCODE)" }
    & $icacls $child.FullName /reset /T /C /Q /L | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls /reset failed on $($child.FullName) (exit $LASTEXITCODE)" }
  }
  $stageSddl = "${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
  $sysSddl = "${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
  if (-not (Test-Path -LiteralPath $sysWork)) {
    $sysSec = New-Object System.Security.AccessControl.DirectorySecurity
    $sysSec.SetSecurityDescriptorSddlForm($sysSddl)
    [void][System.IO.Directory]::CreateDirectory($sysWork, $sysSec)
  }
  if (((Get-Item -LiteralPath $sysWork -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "refusing to use reparse point/junction: $sysWork"
  }
  $sysOwnerSid = (Get-Acl -LiteralPath $sysWork).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
  if ($sysOwnerSid -ne 'S-1-5-18' -and $sysOwnerSid -ne 'S-1-5-32-544') {
    throw "refusing pre-existing work directory not owned by SYSTEM/Administrators: $sysWork (owner=$sysOwnerSid)"
  }
  $sysAcl = New-Object System.Security.AccessControl.DirectorySecurity
  $sysAcl.SetSecurityDescriptorSddlForm($sysSddl)
  Set-Acl -LiteralPath $sysWork -AclObject $sysAcl
  if (-not (Test-Path -LiteralPath $stage)) {
    $stageSec = New-Object System.Security.AccessControl.DirectorySecurity
    $stageSec.SetSecurityDescriptorSddlForm($stageSddl)
    [void][System.IO.Directory]::CreateDirectory($stage, $stageSec)
  }
  if (((Get-Item -LiteralPath $stage -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "refusing reparse point: $stage"
  }
  $stageAcl = New-Object System.Security.AccessControl.DirectorySecurity
  $stageAcl.SetSecurityDescriptorSddlForm($stageSddl)
  Set-Acl -LiteralPath $stage -AclObject $stageAcl

  # Anti-rollback check against existing state.json (unless PEAR_ALLOW_DOWNGRADE=1).
  $stateFile = Join-Path $data 'state.json'
  if ($env:PEAR_ALLOW_DOWNGRADE -ne '1' -and (Test-Path -LiteralPath $stateFile) -and $p.built_at) {
    if (((Get-Item -LiteralPath $stateFile -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
      try {
        $prevState = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
        if ($prevState.last_built_at) {
          $curBuilt = [DateTimeOffset]::Parse([string]$p.built_at, [Globalization.CultureInfo]::InvariantCulture, $utcStyle)
          $prevBuilt = [DateTimeOffset]::Parse([string]$prevState.last_built_at, [Globalization.CultureInfo]::InvariantCulture, $utcStyle)
          if ($curBuilt -lt $prevBuilt) {
            throw "REFUSING ROLLBACK: manifest built_at ($($p.built_at)) is older than installed ($($prevState.last_built_at))"
          }
        }
      } catch {
        if ($_.Exception.Message -like 'REFUSING ROLLBACK:*') { throw }
        Write-Warning "Could not parse $stateFile for anti-rollback check: $($_.Exception.Message)"
      }
    }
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
    foreach ($f in 'install.ps1', 'pear-updater.ps1', 'pear-notify.ps1', 'pear-manager.ps1', 'pear-launch.exe') {
      $rel = "updater/$f"
      $want = $p.files.$rel
      if (-not ($want -is [string]) -or $want -notmatch '^[0-9a-f]{64}$') { throw "the signed list has no $rel" }
      $e = $z.GetEntry("$($p.top)/$rel")
      if (-not $e) { throw "the zip has no $rel" }
      $dst = Join-Path $boot $rel.Replace('/', '\')
      [System.IO.Compression.ZipFileExtensions]::ExtractToFile($e, $dst, $true)
      if ((Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash.ToLowerInvariant() -ne $want) { throw "$rel does not match the signed list" }
      if ($f -eq 'pear-launch.exe') {
        $sig = Get-AuthenticodeSignature -LiteralPath $dst
        if ($null -eq $sig -or $null -eq $sig.SignerCertificate -or
            ($sig.Status -ne [System.Management.Automation.SignatureStatus]::Valid -and
             $sig.Status -ne [System.Management.Automation.SignatureStatus]::UnknownError)) {
          throw "$rel Authenticode signature is missing or invalid ($($sig.Status))"
        }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
          $gotFp = [BitConverter]::ToString($sha.ComputeHash($sig.SignerCertificate.RawData))
          $wantFp = [BitConverter]::ToString($sha.ComputeHash($cert.RawData))
        } finally { $sha.Dispose() }
        if ($gotFp -ne $wantFp) {
          throw "$rel Authenticode signer certificate SHA-256 does not match pinned cert"
        }
        if ($sig.Status -eq [System.Management.Automation.SignatureStatus]::UnknownError) {
          $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
          $chain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
          [void]$chain.Build($sig.SignerCertificate)
          foreach ($st in $chain.ChainStatus) {
            if ($st.Status -ne [System.Security.Cryptography.X509Certificates.X509ChainStatusFlags]::NoError -and
                $st.Status -ne [System.Security.Cryptography.X509Certificates.X509ChainStatusFlags]::UntrustedRoot) {
              throw "$rel Authenticode certificate chain rejected: $($st.Status)"
            }
          }
        }
      }
    }
  } finally { $z.Dispose() }

  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  try {
    & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $boot 'updater\install.ps1') -Cpu $cpu -NoPause
    $instRc = $LASTEXITCODE
    if ($instRc -ne 0) { throw "installer exited with code $instRc" }
  } finally {
    Remove-Item -LiteralPath $boot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
  }
} catch {
  Write-Host "INSTALL FAILED: $($_.Exception.Message)"
}
Pear-Pause
