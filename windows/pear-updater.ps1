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
$PEAR_STAGE = Join-Path $PEAR_DATA 'stage'
$PEAR_STATE = Join-Path $PEAR_DATA 'state.json'
$PEAR_LOG = Join-Path $PEAR_DATA 'updater.log'
$PEAR_REG = 'HKLM:\SOFTWARE\Pearmium'
$PEAR_CHECK_SECS = 3300      # hourly, with slack for a 15-minute task
$PEAR_STALE_DAYS = 10        # days without a pipeline run before reporting stale

# ------------------------------------------------------------------ helpers
function Pear-Log([string]$msg) {
  $line = '{0} [{1}] {2}' -f [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'), $Trigger, $msg
  try {
    if ((Test-Path -LiteralPath $PEAR_LOG) -and (Get-Item -LiteralPath $PEAR_LOG).Length -gt 1MB) {
      Move-Item -LiteralPath $PEAR_LOG -Destination ($PEAR_LOG + '.1') -Force
    }
    Add-Content -LiteralPath $PEAR_LOG -Value $line -Encoding ASCII
  } catch { }
  Write-Output $line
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
  $tmp = $PEAR_STATE + '.tmp'
  ($s | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $tmp -Encoding ASCII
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

function Pear-SecureDataDir {
  # ProgramData lets ordinary users CREATE files by default. The stage is where a
  # verified tree waits to become Program Files, so it must be SYSTEM/Admins
  # only: inheritance cut, Users read-only (the notifier reads state.json).
  if (-not (Test-Path -LiteralPath $PEAR_DATA)) { New-Item -ItemType Directory -Path $PEAR_DATA | Out-Null }
  & icacls.exe $PEAR_DATA /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' /Q | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "icacls on $PEAR_DATA failed ($LASTEXITCODE)" }
  if (-not (Test-Path -LiteralPath $PEAR_STAGE)) { New-Item -ItemType Directory -Path $PEAR_STAGE | Out-Null }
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
      if ($seg -notmatch $PEAR_SEG_RE -or $seg -eq '.' -or $seg -eq '..' -or $seg.EndsWith('.') -or $seg.EndsWith(' ')) {
        throw "file path has an unexpected shape: $rel"
      }
    }
    if (-not ($prop.Value -is [string]) -or $prop.Value -notmatch '^[0-9a-f]{64}$') { throw "bad sha256 for $rel" }
    if ($files.ContainsKey($rel)) { throw "duplicate path (case-insensitive): $rel" }
    $files[$rel] = $prop.Value
  }
  foreach ($need in 'chrome.exe', "$($p.version)/chrome.dll", 'updater/pear-updater.ps1', 'updater/pear-notify.ps1') {
    if (-not $files.ContainsKey($need)) { throw "payload lists no $need" }
  }
  return $files
}

function Pear-VerifyTree([string]$root, [hashtable]$files) {
  # The EXACT set: nothing missing, nothing extra, every hash equal. An extra
  # file is as fatal as a wrong one; a DLL nobody listed is a DLL nobody signed.
  $seen = @{}
  $prefix = $root.TrimEnd('\').Length + 1
  foreach ($f in Get-ChildItem -LiteralPath $root -Recurse -File -Force) {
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

# --------------------------------------------------------------- install
function Pear-Install([string]$tree, [hashtable]$files, [string]$version, [hashtable]$state) {
  if (@(Pear-BrowserProcesses).Count -gt 0) { return 'in-use' }
  if (Test-Path -LiteralPath $PEAR_OLD) { Remove-Item -LiteralPath $PEAR_OLD -Recurse -Force }
  $hadOld = Test-Path -LiteralPath $PEAR_APP
  if ($hadOld) {
    try { Rename-Item -LiteralPath $PEAR_APP -NewName (Split-Path $PEAR_OLD -Leaf) }
    catch { Pear-Log "Application\ is in use, deferring: $($_.Exception.Message)"; return 'in-use' }
  }
  try {
    Move-Item -LiteralPath $tree -Destination $PEAR_APP
    # Re-verify where it LANDED. Antivirus quarantining one freshly written DLL,
    # or a cross-volume move that stopped half way, both show up here and nowhere
    # else.
    Pear-VerifyTree $PEAR_APP $files
    $got = Pear-InstalledVersion
    if ($got -ne $version) { throw "installed chrome.exe reports '$got', expected $version" }
  } catch {
    $why = $_.Exception.Message
    Pear-Log "INSTALL FAILED, rolling back: $why"
    if (Test-Path -LiteralPath $PEAR_APP) { Remove-Item -LiteralPath $PEAR_APP -Recurse -Force }
    if ($hadOld) { Rename-Item -LiteralPath $PEAR_OLD -NewName (Split-Path $PEAR_APP -Leaf) }
    throw "install of $version failed and was rolled back: $why"
  }
  # The updater updates itself through the same verified path. Copied only now,
  # after the tree it came in has been verified in place.
  foreach ($f in Get-ChildItem -LiteralPath (Join-Path $PEAR_APP 'updater') -File) {
    if ($f.Name -like '*.ps1') { Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $PEAR_UPD $f.Name) -Force }
  }
  $un = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Pearmium'
  if (Test-Path -LiteralPath $un) { Set-ItemProperty -LiteralPath $un -Name DisplayVersion -Value $version }
  return 'installed'
}

# ------------------------------------------------------------------ main
$mutex = New-Object System.Threading.Mutex($false, 'Global\PearmiumUpdater')
try { $locked = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $locked = $true }
if (-not $locked) { Write-Output 'another updater run holds the lock'; exit 73 }

$state = $null
try {
  Pear-SecureDataDir
  $state = Pear-ReadState
  $cpu = [string](Pear-RegValue 'Cpu' 'x64')
  if ($cpu -notmatch '^(x64|arm64)$') { throw "HKLM Cpu '$cpu' is neither x64 nor arm64" }
  $base = ([string](Pear-RegValue 'BaseUrl' $PEAR_DEFAULT_BASEURL)).TrimEnd('/')
  if ($base -notmatch '^https://[A-Za-z0-9.-]+(:[0-9]+)?$') { throw "BaseUrl '$base' must be https://host" }
  $installed = Pear-InstalledVersion
  $state['installed'] = $installed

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

  if ($vHave -and $vWant -eq $vHave -and -not $Force) {
    if ($staged) { Pear-Log "staged $staged no longer needed; $installed is installed" }
    Get-ChildItem -LiteralPath $PEAR_STAGE -Force | Remove-Item -Recurse -Force
    $state['staged'] = $null; $state['state'] = 'current'; $state['failure'] = $null
    Pear-WriteState $state
    Pear-Log "already current: $installed"
    exit 0
  }
  if ($vHave -and $vWant -lt $vHave -and (Pear-RegValue 'AllowDowngrade' 0) -ne 1) {
    $state['state'] = 'downgrade-refused'; $state['staged'] = $null
    Pear-WriteState $state
    Pear-Log "REFUSING downgrade: offered $want, installed $installed (HKLM AllowDowngrade=1 to allow)"
    exit 0
  }

  # Reuse matching staged zip so deferred runs avoid re-downloading.
  $zip = Join-Path $PEAR_STAGE $p.filename
  if ((Test-Path -LiteralPath $zip) -and (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant() -eq $p.sha256) {
    Pear-Log "reusing staged $($p.filename)"
  } else {
    foreach ($old in Get-ChildItem -LiteralPath $PEAR_STAGE -Force) { Remove-Item -LiteralPath $old.FullName -Recurse -Force }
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
  if (Test-Path -LiteralPath $x) { Remove-Item -LiteralPath $x -Recurse -Force }
  Add-Type -AssemblyName System.IO.Compression.FileSystem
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
    $state['state'] = 'update-ready'
    Pear-WriteState $state
    Pear-Log "update $want ready; Pearmium is running, so it installs when it is closed"
    exit 0
  }
  Remove-Item -LiteralPath $x -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
  $state['previous'] = $installed
  $state['installed'] = $want
  $state['installed_at'] = Pear-Now
  $state['staged'] = $null
  $state['state'] = 'installed'
  $state['failure'] = $null
  Pear-WriteState $state
  Pear-Log "INSTALLED $want (was $installed)"
  exit 0
} catch {
  $why = $_.Exception.Message
  Pear-Log "FAILED: $why"
  if ($null -ne $state) {
    # A failure invalidates whatever was staged: nothing unverified may sit
    # there looking "ready".
    try { Get-ChildItem -LiteralPath $PEAR_STAGE -Force | Remove-Item -Recurse -Force } catch { }
    $state['staged'] = $null
    $state['state'] = 'failed'
    $state['failure'] = @{ at = (Pear-Now); reason = $why; version = $state['available'] }
    try { Pear-WriteState $state } catch { }
  }
  exit 1
} finally {
  $mutex.ReleaseMutex()
}
