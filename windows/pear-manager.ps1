# Pearmium Manager - Windows admin configuration tool (PowerShell 5.1, pure ASCII).
# Manages all admin-controlled HKLM registry options for Pearmium, plus per-user
# override profiles stored under admin-only HKLM:\SOFTWARE\Pearmium\Users\<SID>.
#
# Usage:
#   pear-manager.ps1                      # Launch interactive numbered menu (auto-elevates via UAC)
#   pear-manager.ps1 -ReadOnly            # Launch interactive menu read-only (no UAC)
#   pear-manager.ps1 -ShowStatus          # Print machine + per-user status (no UAC)
#   pear-manager.ps1 -ShowUser <name|sid> # Print effective config for a user (no UAC)
#   pear-manager.ps1 -ApplyForUser <name|sid> [-NoPause]
#                                         # Apply user's effective config to HKLM policies
#   pear-manager.ps1 -ExportConfig <file> # Export machine + per-user config to JSON
#   pear-manager.ps1 -ImportConfig <file> [-NoPause]
#                                         # Import machine + per-user config from JSON
param(
  [switch]$ReadOnly,
  [switch]$ShowStatus,
  [string]$ShowUser = '',
  [string]$ApplyForUser = '',
  [string]$ExportConfig = '',
  [string]$ImportConfig = '',
  [switch]$NoPause
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$PEAR_INSTALL = Join-Path $env:ProgramFiles 'Pearmium'
$PEAR_APP = Join-Path $PEAR_INSTALL 'Application'
$PEAR_UPD = Join-Path $PEAR_INSTALL 'Updater'
$PEAR_REG = 'HKLM:\SOFTWARE\Pearmium'
$PEAR_USERS_REG = 'HKLM:\SOFTWARE\Pearmium\Users'
$PEAR_POLICY = 'HKLM:\SOFTWARE\Policies\Chromium'
$PEAR_TIER2_USER = 'PearmiumBrowser'
$PEAR_ELEV_SVC = 'ChromiumElevationService'
$PEAR_PS = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

$pearProgDataUrl = ($env:ProgramData -replace '\\', '/').TrimEnd('/')
$pearProgDrive = if ($pearProgDataUrl -match '^([A-Za-z]:)') { $Matches[1] } else { 'C:' }
$PEAR_LOCKED_POLICY_NOTE = @(
  'Always locked in HKLM:\SOFTWARE\Policies\Chromium:',
  '  ApplicationBoundEncryptionEnabled = 1',
  '  BlockExternalExtensions = 1',
  '  BrowserLegacyExtensionPointsBlocked = 1',
  '  DynamicCodeSettings = 1',
  '  RemoteDebuggingAllowed = 0',
  '  NativeMessagingUserLevelHosts = 0',
  "  URLBlocklist = file:///$pearProgDataUrl/Pearmium/{Profiles,BrokerState}"
) -join [Environment]::NewLine
$PEAR_URL_BLOCKLIST = @(
  "file:///$pearProgDataUrl/Pearmium/Profiles",
  "file:///$pearProgDrive/PROGRA~3/Pearmium/Profiles",
  "file:///$pearProgDataUrl/Pearmium/BrokerState",
  "file:///$pearProgDrive/PROGRA~3/Pearmium/BrokerState"
)

$PEAR_BUILTIN_EXCLUDED_USERS = @(
  'Administrator',
  'Guest',
  'DefaultAccount',
  'WDAGUtilityAccount',
  $PEAR_TIER2_USER
)

# ------------------------------------------------------------------ helpers
function Pear-TestAdmin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  $me = New-Object Security.Principal.WindowsPrincipal $id
  return (($id.User -and $id.User.Value -eq 'S-1-5-18') -or $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))
}

function Pear-GetInstallScript {
  $upd = Join-Path $PEAR_UPD 'install.ps1'
  if (Test-Path -LiteralPath $upd) { return $upd }
  $here = Join-Path $PSScriptRoot 'install.ps1'
  if (Test-Path -LiteralPath $here) { return $here }
  return ''
}

function Pear-GetRegRaw([string]$path, [string]$name) {
  try {
    $prop = Get-ItemProperty -LiteralPath $path -Name $name -ErrorAction Stop
    return $prop.$name
  } catch {
    return $null
  }
}

function Pear-GetRegStr([string]$path, [string]$name, [string]$default = '') {
  $v = Pear-GetRegRaw $path $name
  if ($null -eq $v) { return $default }
  return [string]$v
}

function Pear-TestRegValue([string]$path, [string]$name) {
  return ($null -ne (Pear-GetRegRaw $path $name))
}

function Pear-NormalizeExtensionIds([string[]]$raw) {
  $out = New-Object System.Collections.Generic.List[string]
  $seen = @{}
  foreach ($item in @($raw)) {
    if ($null -eq $item) { continue }
    foreach ($part in ($item -split '[,\s;]+')) {
      $id = $part.Trim().ToLowerInvariant()
      if (-not $id) { continue }
      if ($id -notmatch '^[a-p]{32}$') {
        throw "Invalid extension ID '$id' (expected exactly 32 characters a-p)."
      }
      if (-not $seen.ContainsKey($id)) {
        $seen[$id] = $true
        [void]$out.Add($id)
      }
    }
  }
  return @($out.ToArray())
}

function Pear-WriteStringListKey([string]$parent, [string]$name, [string[]]$values) {
  $k = Join-Path $parent $name
  if (Test-Path -LiteralPath $k) { Remove-Item -LiteralPath $k -Recurse -Force }
  New-Item -Path $k -Force | Out-Null
  $idx = 1
  foreach ($v in @($values)) {
    if ($null -ne $v -and "$v" -ne '') {
      Set-ItemProperty -LiteralPath $k -Name ([string]$idx) -Value ([string]$v)
      $idx++
    }
  }
}

function Pear-BuildExtensionSettingsJson([string]$mode, [string[]]$allowedIds) {
  $parts = New-Object System.Collections.Generic.List[string]
  if ($mode -eq 'unlocked') {
    [void]$parts.Add('"*":{"installation_mode":"allowed"}')
  } else {
    [void]$parts.Add('"*":{"installation_mode":"blocked"}')
    foreach ($id in @($allowedIds)) {
      [void]$parts.Add(('"{0}":{{"installation_mode":"allowed"}}' -f $id))
    }
  }
  return '{' + ($parts -join ',') + '}'
}

function Pear-IsValidSid([string]$sid) {
  return ($sid -match '^S-1-[0-9]+(-[0-9]+)+$')
}

function Pear-IsValidBaseUrl([string]$url) {
  if (-not $url) { return $true }
  return ($url.TrimEnd('/') -match '^https://[A-Za-z0-9.-]+(:[0-9]+)?$')
}

function Pear-ResolveSidToName([string]$sid) {
  try {
    $sidObj = New-Object System.Security.Principal.SecurityIdentifier($sid)
    $nt = $sidObj.Translate([System.Security.Principal.NTAccount])
    return [string]$nt.Value
  } catch {
    return $sid
  }
}

function Pear-ResolveUserTarget([string]$target) {
  if (-not $target) { throw 'User name or SID cannot be empty.' }
  $t = $target.Trim()
  if (Pear-IsValidSid $t) {
    return [pscustomobject]@{
      Sid = $t
      Name = Pear-ResolveSidToName $t
    }
  }
  if (Get-Command Get-LocalUser -ErrorAction SilentlyContinue) {
    $lu = Get-LocalUser -Name $t -ErrorAction SilentlyContinue
    if ($lu) {
      return [pscustomobject]@{
        Sid = [string]$lu.SID.Value
        Name = [string]$lu.Name
      }
    }
  }
  try {
    $nt = New-Object System.Security.Principal.NTAccount($t)
    $sid = $nt.Translate([System.Security.Principal.SecurityIdentifier])
    return [pscustomobject]@{
      Sid = [string]$sid.Value
      Name = $t
    }
  } catch {
    throw "Could not resolve user '$t' to a Windows SID."
  }
}

function Pear-GetKnownUsers {
  $bySid = @{}
  $result = New-Object System.Collections.Generic.List[object]

  if (Get-Command Get-LocalUser -ErrorAction SilentlyContinue) {
    foreach ($u in @(Get-LocalUser -ErrorAction SilentlyContinue | Sort-Object Name)) {
      if ($PEAR_BUILTIN_EXCLUDED_USERS -contains $u.Name) { continue }
      $sid = [string]$u.SID.Value
      if (-not $bySid.ContainsKey($sid)) {
        $entry = [pscustomobject]@{
          Sid = $sid
          Name = [string]$u.Name
          Display = ('{0} ({1})' -f $u.Name, $sid)
          Enabled = [bool]$u.Enabled
          HasOverrides = (Test-Path -LiteralPath (Join-Path $PEAR_USERS_REG $sid))
        }
        $bySid[$sid] = $entry
        [void]$result.Add($entry)
      }
    }
  }

  if (Test-Path -LiteralPath $PEAR_USERS_REG) {
    foreach ($sub in @(Get-ChildItem -LiteralPath $PEAR_USERS_REG -ErrorAction SilentlyContinue)) {
      $sid = $sub.PSChildName
      if (-not (Pear-IsValidSid $sid)) { continue }
      if (-not $bySid.ContainsKey($sid)) {
        $name = Pear-ResolveSidToName $sid
        $entry = [pscustomobject]@{
          Sid = $sid
          Name = $name
          Display = if ($name -ne $sid) { ('{0} ({1})' -f $name, $sid) } else { $sid }
          Enabled = $true
          HasOverrides = $true
        }
        $bySid[$sid] = $entry
        [void]$result.Add($entry)
      }
    }
  }

  return @($result.ToArray())
}

function Pear-GetMachineConfig {
  $rawIds = Pear-GetRegStr $PEAR_REG 'AllowedExtensions' ''
  $ids = @()
  if ($rawIds) {
    try { $ids = @(Pear-NormalizeExtensionIds @($rawIds)) } catch { $ids = @() }
  }
  $mode = Pear-GetRegStr $PEAR_REG 'ExtensionPolicyMode' 'locked'
  if ($mode -notin @('locked', 'unlocked')) { $mode = 'locked' }
  $proxy = Pear-GetRegStr $PEAR_REG 'ProxyMode' 'direct'
  if ($proxy -notin @('direct', 'system')) { $proxy = 'direct' }
  return [ordered]@{
    ExtensionPolicyMode = $mode
    AllowedExtensions = @($ids)
    AllowUnsafeFlags = if ((Pear-GetRegStr $PEAR_REG 'AllowUnsafeFlags' '0') -eq '1') { 1 } else { 0 }
    ProcessIsolationEnabled = if ((Pear-GetRegStr $PEAR_REG 'ProcessIsolationEnabled' '1') -eq '0') { 0 } else { 1 }
    DedicatedIdentityEnabled = if ((Pear-GetRegStr $PEAR_REG 'DedicatedIdentityEnabled' '0') -eq '1') { 1 } else { 0 }
    ProxyMode = $proxy
    AllowDowngrade = if ((Pear-GetRegStr $PEAR_REG 'AllowDowngrade' '0') -eq '1') { 1 } else { 0 }
    BaseUrl = Pear-GetRegStr $PEAR_REG 'BaseUrl' ''
  }
}

function Pear-GetUserOverrides([string]$sid) {
  $path = Join-Path $PEAR_USERS_REG $sid
  $ov = [ordered]@{}
  if (-not (Test-Path -LiteralPath $path)) { return $ov }

  if (Pear-TestRegValue $path 'ExtensionPolicyMode') {
    $m = Pear-GetRegStr $path 'ExtensionPolicyMode' ''
    if ($m -in @('locked', 'unlocked')) { $ov['ExtensionPolicyMode'] = $m }
  }
  if (Pear-TestRegValue $path 'AllowedExtensions') {
    $rawIds = Pear-GetRegStr $path 'AllowedExtensions' ''
    $ids = @()
    if ($rawIds) {
      try { $ids = @(Pear-NormalizeExtensionIds @($rawIds)) } catch { $ids = @() }
    }
    $ov['AllowedExtensions'] = @($ids)
  }
  foreach ($dwKey in 'AllowUnsafeFlags', 'ProcessIsolationEnabled', 'DedicatedIdentityEnabled') {
    if (Pear-TestRegValue $path $dwKey) {
      $v = Pear-GetRegStr $path $dwKey '0'
      $ov[$dwKey] = if ($v -eq '1') { 1 } else { 0 }
    }
  }
  if (Pear-TestRegValue $path 'ProxyMode') {
    $pm = Pear-GetRegStr $path 'ProxyMode' ''
    if ($pm -in @('direct', 'system')) { $ov['ProxyMode'] = $pm }
  }
  return $ov
}

function Pear-GetEffectiveConfig([string]$sid) {
  $m = Pear-GetMachineConfig
  $ov = Pear-GetUserOverrides $sid
  $eff = [ordered]@{}
  foreach ($k in $m.Keys) { $eff[$k] = $m[$k] }
  foreach ($k in $ov.Keys) { $eff[$k] = $ov[$k] }
  return $eff
}

function Pear-ApplyMachineConfig([System.Collections.IDictionary]$cfg, [switch]$InvokeTier2Helper) {
  $mode = [string]$cfg['ExtensionPolicyMode']
  if ($mode -notin @('locked', 'unlocked')) { throw "Invalid ExtensionPolicyMode: $mode" }
  $ids = @(Pear-NormalizeExtensionIds @($cfg['AllowedExtensions']))
  $unsafe = if ([int]$cfg['AllowUnsafeFlags'] -eq 1) { 1 } else { 0 }
  $iso = if ([int]$cfg['ProcessIsolationEnabled'] -eq 1) { 1 } else { 0 }
  $t2 = if ([int]$cfg['DedicatedIdentityEnabled'] -eq 1) { 1 } else { 0 }
  $proxy = [string]$cfg['ProxyMode']
  if ($proxy -notin @('direct', 'system')) { throw "Invalid ProxyMode: $proxy" }
  $downgrade = if ([int]$cfg['AllowDowngrade'] -eq 1) { 1 } else { 0 }
  $baseUrl = ([string]$cfg['BaseUrl']).Trim().TrimEnd('/')
  if (-not (Pear-IsValidBaseUrl $baseUrl)) { throw "Invalid BaseUrl '$baseUrl' (must be https://host[:port])." }

  $prevT2 = if ((Pear-GetRegStr $PEAR_REG 'DedicatedIdentityEnabled' '0') -eq '1') { 1 } else { 0 }
  $prevT2Sid = Pear-GetRegStr $PEAR_REG 'DedicatedIdentitySid' ''

  if (-not (Test-Path -LiteralPath $PEAR_REG)) { New-Item -Path $PEAR_REG -Force | Out-Null }
  if (-not (Test-Path -LiteralPath $PEAR_POLICY)) { New-Item -Path $PEAR_POLICY -Force | Out-Null }

  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'ExtensionPolicyMode' -Value $mode
  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'AllowedExtensions' -Value ($ids -join ',')
  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'AllowUnsafeFlags' -Value $unsafe -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'ProcessIsolationEnabled' -Value $iso -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'ProxyMode' -Value $proxy
  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'AllowDowngrade' -Value $downgrade -Type DWord
  if ($baseUrl) {
    Set-ItemProperty -LiteralPath $PEAR_REG -Name 'BaseUrl' -Value $baseUrl
  } else {
    Remove-ItemProperty -LiteralPath $PEAR_REG -Name 'BaseUrl' -ErrorAction SilentlyContinue
  }

  foreach ($emptyList in 'ExtensionInstallForcelist', 'ExtensionInstallSources',
                         'PolicyListMultipleSourceMergeList', 'PolicyDictionaryMultipleSourceMergeList') {
    Pear-WriteStringListKey $PEAR_POLICY $emptyList @()
  }
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'ApplicationBoundEncryptionEnabled' -Value 1 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'BlockExternalExtensions' -Value 1 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'BrowserLegacyExtensionPointsBlocked' -Value 1 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'DynamicCodeSettings' -Value 1 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'ProcessIsolationEnabled' -Value $iso -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'RemoteDebuggingAllowed' -Value 0 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'NativeMessagingUserLevelHosts' -Value 0 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'ProxyMode' -Value $proxy
  $proxySettingsJson = (@{ ProxyMode = $proxy } | ConvertTo-Json -Compress)
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'ProxySettings' -Value $proxySettingsJson

  if ($mode -eq 'unlocked') {
    Pear-WriteStringListKey $PEAR_POLICY 'ExtensionInstallBlocklist' @()
  } else {
    Pear-WriteStringListKey $PEAR_POLICY 'ExtensionInstallBlocklist' @('*')
  }
  Pear-WriteStringListKey $PEAR_POLICY 'ExtensionInstallAllowlist' $ids
  Pear-WriteStringListKey $PEAR_POLICY 'URLBlocklist' $PEAR_URL_BLOCKLIST
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'ExtensionSettings' -Value (Pear-BuildExtensionSettingsJson $mode $ids)

  if ($t2 -ne $prevT2 -or ($t2 -eq 1 -and -not $prevT2Sid)) {
    $inst = Pear-GetInstallScript
    if ($InvokeTier2Helper -and $inst -and (Test-Path -LiteralPath (Join-Path $PEAR_ROOT 'Application'))) {
      $flag = if ($t2 -eq 1) { '-EnableDedicatedIdentity' } else { '-DisableDedicatedIdentity' }
      & $PEAR_PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inst $flag -NoPause | Out-Null
      if ($LASTEXITCODE -ne 0) {
        throw "install.ps1 $flag failed (exit $LASTEXITCODE)."
      }
    } else {
      Set-ItemProperty -LiteralPath $PEAR_REG -Name 'DedicatedIdentityEnabled' -Value $t2 -Type DWord
    }
  }
}

function Pear-SaveUserOverrides([string]$sid, [System.Collections.IDictionary]$ov) {
  if (-not (Pear-IsValidSid $sid)) { throw "Invalid SID: $sid" }
  $path = Join-Path $PEAR_USERS_REG $sid
  if ($ov.Count -eq 0) {
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
    return
  }
  if (-not (Test-Path -LiteralPath $PEAR_USERS_REG)) { New-Item -Path $PEAR_USERS_REG -Force | Out-Null }
  if (-not (Test-Path -LiteralPath $path)) { New-Item -Path $path -Force | Out-Null }

  if ($ov.Contains('ExtensionPolicyMode')) {
    $m = [string]$ov['ExtensionPolicyMode']
    if ($m -notin @('locked', 'unlocked')) { throw "Invalid ExtensionPolicyMode: $m" }
    Set-ItemProperty -LiteralPath $path -Name 'ExtensionPolicyMode' -Value $m
  } else {
    Remove-ItemProperty -LiteralPath $path -Name 'ExtensionPolicyMode' -ErrorAction SilentlyContinue
  }

  if ($ov.Contains('AllowedExtensions')) {
    $ids = @(Pear-NormalizeExtensionIds @($ov['AllowedExtensions']))
    Set-ItemProperty -LiteralPath $path -Name 'AllowedExtensions' -Value ($ids -join ',')
  } else {
    Remove-ItemProperty -LiteralPath $path -Name 'AllowedExtensions' -ErrorAction SilentlyContinue
  }

  foreach ($dwKey in 'AllowUnsafeFlags', 'ProcessIsolationEnabled', 'DedicatedIdentityEnabled') {
    if ($ov.Contains($dwKey)) {
      $val = if ([int]$ov[$dwKey] -eq 1) { 1 } else { 0 }
      Set-ItemProperty -LiteralPath $path -Name $dwKey -Value $val -Type DWord
    } else {
      Remove-ItemProperty -LiteralPath $path -Name $dwKey -ErrorAction SilentlyContinue
    }
  }

  if ($ov.Contains('ProxyMode')) {
    $pm = [string]$ov['ProxyMode']
    if ($pm -notin @('direct', 'system')) { throw "Invalid ProxyMode: $pm" }
    Set-ItemProperty -LiteralPath $path -Name 'ProxyMode' -Value $pm
  } else {
    Remove-ItemProperty -LiteralPath $path -Name 'ProxyMode' -ErrorAction SilentlyContinue
  }
}

function Pear-GetSystemDiagnostics {
  $chromeExe = Join-Path $PEAR_APP 'chrome.exe'
  $ver = '(not installed)'
  if (Test-Path -LiteralPath $chromeExe) {
    try { $ver = [string](Get-Item -LiteralPath $chromeExe).VersionInfo.FileVersion } catch { }
  }
  $svcState = 'not installed'
  if (Get-Command Get-Service -ErrorAction SilentlyContinue) {
    $svc = Get-Service -Name $PEAR_ELEV_SVC -ErrorAction SilentlyContinue
    if ($svc) { $svcState = [string]$svc.Status }
  }
  return [ordered]@{
    Version = $ver
    Cpu = Pear-GetRegStr $PEAR_REG 'Cpu' '(unset)'
    ShellRegVersion = Pear-GetRegStr $PEAR_REG 'ShellRegVersion' '(unset)'
    DedicatedIdentitySid = Pear-GetRegStr $PEAR_REG 'DedicatedIdentitySid' '(unprovisioned)'
    ElevationService = $svcState
  }
}

function Pear-ExportAllConfig([string]$filePath) {
  $usersObj = [ordered]@{}
  if (Test-Path -LiteralPath $PEAR_USERS_REG) {
    foreach ($sub in @(Get-ChildItem -LiteralPath $PEAR_USERS_REG -ErrorAction SilentlyContinue)) {
      $sid = $sub.PSChildName
      if (-not (Pear-IsValidSid $sid)) { continue }
      $ov = Pear-GetUserOverrides $sid
      if ($ov.Count -gt 0) {
        $usersObj[$sid] = $ov
      }
    }
  }
  $doc = [ordered]@{
    schema = 1
    exported_at = [DateTime]::UtcNow.ToString('o')
    machine = (Pear-GetMachineConfig)
    users = $usersObj
  }
  ($doc | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $filePath -Encoding ASCII
}

function Pear-ImportAllConfig([string]$filePath) {
  if (-not (Test-Path -LiteralPath $filePath)) { throw "File not found: $filePath" }
  $doc = Get-Content -LiteralPath $filePath -Raw | ConvertFrom-Json
  if ($doc.schema -ne 1) { throw "Unsupported config schema '$($doc.schema)'." }
  if (-not $doc.machine) { throw "Config file is missing 'machine' section." }

  $getField = { param($obj, $name, $def) if ($obj.PSObject.Properties[$name] -and $null -ne $obj.$name) { $obj.$name } else { $def } }
  $m = [ordered]@{}
  $m['ExtensionPolicyMode'] = [string](& $getField $doc.machine 'ExtensionPolicyMode' 'locked')
  $m['AllowedExtensions'] = @(& $getField $doc.machine 'AllowedExtensions' @())
  $m['AllowUnsafeFlags'] = [int](& $getField $doc.machine 'AllowUnsafeFlags' 0)
  $m['ProcessIsolationEnabled'] = [int](& $getField $doc.machine 'ProcessIsolationEnabled' 1)
  $m['DedicatedIdentityEnabled'] = [int](& $getField $doc.machine 'DedicatedIdentityEnabled' 0)
  $m['ProxyMode'] = [string](& $getField $doc.machine 'ProxyMode' 'direct')
  $m['AllowDowngrade'] = [int](& $getField $doc.machine 'AllowDowngrade' 0)
  $m['BaseUrl'] = [string](& $getField $doc.machine 'BaseUrl' '')
  Pear-ApplyMachineConfig $m -InvokeTier2Helper

  if ($doc.PSObject.Properties['users'] -and $doc.users) {
    foreach ($p in $doc.users.PSObject.Properties) {
      $sid = $p.Name
      if (-not (Pear-IsValidSid $sid)) { throw "Invalid user SID in import file: $sid" }
      $ov = [ordered]@{}
      foreach ($op in $p.Value.PSObject.Properties) {
        if ($op.Name -eq 'AllowedExtensions') {
          $ov[$op.Name] = @($op.Value)
        } else {
          $ov[$op.Name] = $op.Value
        }
      }
      Pear-SaveUserOverrides $sid $ov
    }
  }
}

function Pear-PrintStatus {
  $m = Pear-GetMachineConfig
  $d = Pear-GetSystemDiagnostics
  Write-Host '=== Pearmium Manager Status ==='
  Write-Host "Installed version     : $($d['Version']) ($($d['Cpu']))"
  Write-Host "Elevation service     : $($d['ElevationService'])"
  Write-Host "ShellRegVersion       : $($d['ShellRegVersion'])"
  Write-Host "DedicatedIdentitySid  : $($d['DedicatedIdentitySid'])"
  Write-Host ''
  Write-Host '[Machine Default]'
  Write-Host "  ExtensionPolicyMode      : $($m['ExtensionPolicyMode'])"
  Write-Host ("  AllowedExtensions        : " + $(if (@($m['AllowedExtensions']).Count -gt 0) { $m['AllowedExtensions'] -join ', ' } else { '(none)' }))
  Write-Host "  ProcessIsolationEnabled  : $($m['ProcessIsolationEnabled'])"
  Write-Host "  DedicatedIdentityEnabled : $($m['DedicatedIdentityEnabled'])"
  Write-Host "  AllowUnsafeFlags         : $($m['AllowUnsafeFlags'])"
  Write-Host "  ProxyMode                : $($m['ProxyMode'])"
  Write-Host "  AllowDowngrade           : $($m['AllowDowngrade'])"
  Write-Host ("  BaseUrl                  : " + $(if ($m['BaseUrl']) { $m['BaseUrl'] } else { '(default)' }))
  Write-Host ''
  $users = @(Pear-GetKnownUsers)
  Write-Host "[Per-User Profiles ($($users.Count))]"
  foreach ($u in $users) {
    $ov = Pear-GetUserOverrides $u.Sid
    $eff = Pear-GetEffectiveConfig $u.Sid
    $tag = if ($ov.Count -gt 0) { "$($ov.Count) override(s)" } else { 'inherits all' }
    Write-Host ("  {0} [{1}] -> ext={2}({3}), iso={4}, t2={5}, unsafe={6}, proxy={7}" -f `
      $u.Display, $tag, $eff['ExtensionPolicyMode'], @($eff['AllowedExtensions']).Count, `
      $eff['ProcessIsolationEnabled'], $eff['DedicatedIdentityEnabled'], `
      $eff['AllowUnsafeFlags'], $eff['ProxyMode'])
  }
}

function Pear-PrintUser([string]$target) {
  $u = Pear-ResolveUserTarget $target
  $ov = Pear-GetUserOverrides $u.Sid
  $eff = Pear-GetEffectiveConfig $u.Sid
  Write-Host "=== Effective Config for $($u.Name) ($($u.Sid)) ==="
  foreach ($k in 'ExtensionPolicyMode', 'AllowedExtensions', 'ProcessIsolationEnabled', 'DedicatedIdentityEnabled', 'AllowUnsafeFlags', 'ProxyMode') {
    $src = if ($ov.Contains($k)) { 'override' } else { 'inherit' }
    $val = if ($k -eq 'AllowedExtensions') {
      if (@($eff[$k]).Count -gt 0) { $eff[$k] -join ', ' } else { '(none)' }
    } else { [string]$eff[$k] }
    Write-Host ("  {0,-25}: {1}  [{2}]" -f $k, $val, $src)
  }
}

# ----------------------------------------------------------------- CLI mode
if ($ShowStatus) {
  Pear-PrintStatus
  exit 0
}
if ($ShowUser) {
  Pear-PrintUser $ShowUser
  exit 0
}
if ($ExportConfig) {
  Pear-ExportAllConfig $ExportConfig
  Write-Host "Exported Pearmium configuration to $ExportConfig"
  exit 0
}

$needsAdmin = (-not $ReadOnly)
if ($needsAdmin -and -not (Pear-TestAdmin)) {
  $quoteArg = {
    param([string]$v)
    if ($v -match '[\r\n\0]') { throw 'Invalid control character in argument.' }
    $esc = [regex]::Replace($v, '(\\*)"', '$1$1\"')
    $esc = [regex]::Replace($esc, '(\\*)$', '$1$1')
    return '"' + $esc + '"'
  }
  $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (& $quoteArg $PSCommandPath))
  if ($ApplyForUser) { $a += @('-ApplyForUser', (& $quoteArg $ApplyForUser)) }
  if ($ImportConfig) { $a += @('-ImportConfig', (& $quoteArg $ImportConfig)) }
  if ($NoPause) { $a += '-NoPause' }
  try {
    Start-Process -FilePath $PEAR_PS -Verb RunAs -ArgumentList $a
  } catch {
    Write-Host 'Pearmium Manager needs administrator rights to edit HKLM policies.'
    if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }
    exit 1
  }
  exit 0
}

if ($ApplyForUser) {
  $u = Pear-ResolveUserTarget $ApplyForUser
  $eff = Pear-GetEffectiveConfig $u.Sid
  Pear-ApplyMachineConfig $eff -InvokeTier2Helper
  Write-Host "Applied effective config for $($u.Name) ($($u.Sid)) to HKLM policies."
  Write-Host 'Restart Pearmium (or reload chrome://policy) for changes to take effect.'
  if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }
  exit 0
}
if ($ImportConfig) {
  Pear-ImportAllConfig $ImportConfig
  Write-Host "Imported Pearmium configuration from $ImportConfig"
  if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }
  exit 0
}

# ----------------------------------------------------------------- Menu UI
function Pear-Pause {
  Write-Host ''
  Read-Host 'Press Enter to continue' | Out-Null
}

function Pear-Header([string]$subtitle, [bool]$isWritable) {
  try { Clear-Host } catch { }
  $d = Pear-GetSystemDiagnostics
  $modeTag = if ($isWritable) { 'ADMIN' } else { 'READ-ONLY' }
  Write-Host '============================================================'
  Write-Host ("  Pearmium Manager  |  {0} ({1})  |  {2}" -f $d['Version'], $d['Cpu'], $modeTag)
  Write-Host ("  Service: {0}  |  Tier 2 SID: {1}" -f $d['ElevationService'], $d['DedicatedIdentitySid'])
  Write-Host '============================================================'
  if ($subtitle) {
    Write-Host "  $subtitle"
    Write-Host '------------------------------------------------------------'
  }
}

function Pear-ReadMenuChoice([string]$prompt = 'Select an option') {
  return (Read-Host $prompt).Trim()
}

function Pear-FormatBoolLabel([int]$v, [string]$onText, [string]$offText) {
  if ($v -eq 1) { return "1 ($onText)" }
  return "0 ($offText)"
}

function Pear-FormatIds([string[]]$ids) {
  if (@($ids).Count -eq 0) { return '(none)' }
  if (@($ids).Count -le 2) { return ($ids -join ', ') }
  return ("{0} IDs ({1}, ...)" -f @($ids).Count, $ids[0])
}

function Pear-EditExtensionIdList([string[]]$currentIds, [string]$label) {
  $list = New-Object System.Collections.Generic.List[string]
  foreach ($id in @($currentIds)) { [void]$list.Add($id) }
  while ($true) {
    Pear-Header "Allowed Extension IDs - $label" $true
    if ($list.Count -eq 0) {
      Write-Host '  (none)'
    } else {
      for ($i = 0; $i -lt $list.Count; $i++) {
        Write-Host ("  {0}. {1}" -f ($i + 1), $list[$i])
      }
    }
    Write-Host ''
    Write-Host '  A. Add extension ID(s) (32 chars a-p, comma/space separated)'
    Write-Host '  R. Remove by number'
    Write-Host '  C. Clear all IDs'
    Write-Host '  S. Save and go back'
    Write-Host '  0. Cancel (discard changes)'
    Write-Host ''
    $choice = (Pear-ReadMenuChoice).ToUpperInvariant()
    switch ($choice) {
      'A' {
        $raw = Read-Host 'Enter extension ID(s)'
        if ($raw) {
          try {
            $newIds = @(Pear-NormalizeExtensionIds @($raw))
            foreach ($nid in $newIds) {
              if (-not $list.Contains($nid)) { [void]$list.Add($nid) }
            }
          } catch {
            Write-Host "ERROR: $($_.Exception.Message)"
            Pear-Pause
          }
        }
      }
      'R' {
        if ($list.Count -eq 0) { continue }
        $idxRaw = Read-Host 'Enter number to remove'
        $idx = 0
        if ([int]::TryParse($idxRaw, [ref]$idx) -and $idx -ge 1 -and $idx -le $list.Count) {
          $list.RemoveAt($idx - 1)
        } else {
          Write-Host 'Invalid number.'
          Pear-Pause
        }
      }
      'C' {
        $confirm = (Read-Host 'Clear all allowed extension IDs? (y/N)').Trim().ToLowerInvariant()
        if ($confirm -eq 'y' -or $confirm -eq 'yes') { $list.Clear() }
      }
      'S' {
        return [pscustomobject]@{ Changed = $true; Ids = @($list.ToArray()) }
      }
      '0' {
        return [pscustomobject]@{ Changed = $false; Ids = @($currentIds) }
      }
    }
  }
}

function Pear-MenuMachineDefault([bool]$isWritable) {
  while ($true) {
    $m = Pear-GetMachineConfig
    Pear-Header 'Machine Default (HKLM:\SOFTWARE\Pearmium + Policies\Chromium)' $isWritable
    Write-Host ("  1. Extension Policy Mode       : {0}" -f $m['ExtensionPolicyMode'])
    Write-Host ("  2. Allowed Extension IDs       : {0}" -f (Pear-FormatIds @($m['AllowedExtensions'])))
    Write-Host ("  3. Process Isolation (Tier 1)  : {0}" -f (Pear-FormatBoolLabel $m['ProcessIsolationEnabled'] 'On' 'Off'))
    Write-Host ("  4. Dedicated Identity (Tier 2) : {0}" -f (Pear-FormatBoolLabel $m['DedicatedIdentityEnabled'] 'On' 'Off'))
    Write-Host ("  5. Allow Unsafe CLI Flags      : {0}" -f (Pear-FormatBoolLabel $m['AllowUnsafeFlags'] 'Allowed' 'Denied'))
    Write-Host ("  6. Proxy Mode                  : {0}" -f $m['ProxyMode'])
    Write-Host ("  7. Allow Downgrade             : {0}" -f (Pear-FormatBoolLabel $m['AllowDowngrade'] 'Allow' 'Refuse'))
    Write-Host ("  8. Update BaseUrl              : {0}" -f $(if ($m['BaseUrl']) { $m['BaseUrl'] } else { '(default)' }))
    Write-Host '  0. Back'
    Write-Host ''
    $c = Pear-ReadMenuChoice
    if ($c -eq '0' -or $c -eq '') { return }
    if (-not $isWritable) {
      Write-Host 'Read-only mode: run Pearmium Manager as Administrator to edit settings.'
      Pear-Pause
      continue
    }
    try {
      switch ($c) {
        '1' {
          $m['ExtensionPolicyMode'] = if ($m['ExtensionPolicyMode'] -eq 'locked') { 'unlocked' } else { 'locked' }
          Pear-ApplyMachineConfig $m -InvokeTier2Helper
          Write-Host "Extension Policy Mode set to: $($m['ExtensionPolicyMode'])"
          Pear-Pause
        }
        '2' {
          $res = Pear-EditExtensionIdList @($m['AllowedExtensions']) 'Machine Default'
          if ($res.Changed) {
            $m['AllowedExtensions'] = @($res.Ids)
            Pear-ApplyMachineConfig $m -InvokeTier2Helper
            Write-Host "Saved $($res.Ids.Count) allowed extension ID(s)."
            Pear-Pause
          }
        }
        '3' {
          $m['ProcessIsolationEnabled'] = if ($m['ProcessIsolationEnabled'] -eq 1) { 0 } else { 1 }
          Pear-ApplyMachineConfig $m -InvokeTier2Helper
          Write-Host "Process Isolation (Tier 1) set to: $($m['ProcessIsolationEnabled'])"
          Pear-Pause
        }
        '4' {
          $nextT2 = if ($m['DedicatedIdentityEnabled'] -eq 1) { 0 } else { 1 }
          $label = if ($nextT2 -eq 1) { 'ENABLE Tier 2 Dedicated Identity (provisions PearmiumBrowser)?' } else { 'DISABLE Tier 2 Dedicated Identity?' }
          $ans = (Read-Host "$label (y/N)").Trim().ToLowerInvariant()
          if ($ans -eq 'y' -or $ans -eq 'yes') {
            $m['DedicatedIdentityEnabled'] = $nextT2
            Pear-ApplyMachineConfig $m -InvokeTier2Helper
            Write-Host "Dedicated Identity (Tier 2) set to: $nextT2"
            Pear-Pause
          }
        }
        '5' {
          $m['AllowUnsafeFlags'] = if ($m['AllowUnsafeFlags'] -eq 1) { 0 } else { 1 }
          Pear-ApplyMachineConfig $m -InvokeTier2Helper
          Write-Host "Allow Unsafe CLI Flags set to: $($m['AllowUnsafeFlags'])"
          Pear-Pause
        }
        '6' {
          $m['ProxyMode'] = if ($m['ProxyMode'] -eq 'direct') { 'system' } else { 'direct' }
          Pear-ApplyMachineConfig $m -InvokeTier2Helper
          Write-Host "Proxy Mode set to: $($m['ProxyMode'])"
          Pear-Pause
        }
        '7' {
          $m['AllowDowngrade'] = if ($m['AllowDowngrade'] -eq 1) { 0 } else { 1 }
          Pear-ApplyMachineConfig $m -InvokeTier2Helper
          Write-Host "Allow Downgrade set to: $($m['AllowDowngrade'])"
          Pear-Pause
        }
        '8' {
          $val = (Read-Host 'Enter BaseUrl (https://host[:port]), or blank for default').Trim()
          if (-not (Pear-IsValidBaseUrl $val)) {
            Write-Host 'Invalid BaseUrl. Must match https://host[:port].'
          } else {
            $m['BaseUrl'] = $val
            Pear-ApplyMachineConfig $m -InvokeTier2Helper
            Write-Host "BaseUrl set to: $(if ($val) { $val } else { '(default)' })"
          }
          Pear-Pause
        }
        default {
          Write-Host 'Invalid choice.'
          Pear-Pause
        }
      }
    } catch {
      Write-Host "ERROR: $($_.Exception.Message)"
      Pear-Pause
    }
  }
}

function Pear-PromptUserOverrideChoice([string]$title, [string]$opt1Text, $opt1Val, [string]$opt2Text, $opt2Val) {
  Write-Host ''
  Write-Host "  $title"
  Write-Host '    1. Inherit Machine Default'
  Write-Host "    2. $opt1Text"
  Write-Host "    3. $opt2Text"
  Write-Host '    0. Cancel'
  $sel = Pear-ReadMenuChoice
  switch ($sel) {
    '1' { return [pscustomobject]@{ Action = 'inherit'; Value = $null } }
    '2' { return [pscustomobject]@{ Action = 'set'; Value = $opt1Val } }
    '3' { return [pscustomobject]@{ Action = 'set'; Value = $opt2Val } }
    default { return [pscustomobject]@{ Action = 'cancel'; Value = $null } }
  }
}

function Pear-MenuEditUser([string]$sid, [string]$name, [bool]$isWritable) {
  while ($true) {
    $ov = Pear-GetUserOverrides $sid
    $eff = Pear-GetEffectiveConfig $sid
    $src = { param($k) if ($ov.Contains($k)) { '[override]' } else { '[inherit]' } }
    Pear-Header "User Profile: $name ($sid)" $isWritable
    Write-Host ("  1. Extension Policy Mode       : {0,-10} {1}" -f $eff['ExtensionPolicyMode'], (& $src 'ExtensionPolicyMode'))
    Write-Host ("  2. Allowed Extension IDs       : {0,-10} {1}" -f (Pear-FormatIds @($eff['AllowedExtensions'])), (& $src 'AllowedExtensions'))
    Write-Host ("  3. Process Isolation (Tier 1)  : {0,-10} {1}" -f (Pear-FormatBoolLabel $eff['ProcessIsolationEnabled'] 'On' 'Off'), (& $src 'ProcessIsolationEnabled'))
    Write-Host ("  4. Dedicated Identity (Tier 2) : {0,-10} {1}" -f (Pear-FormatBoolLabel $eff['DedicatedIdentityEnabled'] 'On' 'Off'), (& $src 'DedicatedIdentityEnabled'))
    Write-Host ("  5. Allow Unsafe CLI Flags      : {0,-10} {1}" -f (Pear-FormatBoolLabel $eff['AllowUnsafeFlags'] 'Allow' 'Deny'), (& $src 'AllowUnsafeFlags'))
    Write-Host ("  6. Proxy Mode                  : {0,-10} {1}" -f $eff['ProxyMode'], (& $src 'ProxyMode'))
    Write-Host '  --------------------------------------------------------'
    Write-Host '  7. Activate this user config now (apply to HKLM policies)'
    Write-Host '  8. Copy Machine Default or another user into this user'
    Write-Host '  9. Reset all overrides (inherit all from Machine Default)'
    Write-Host '  0. Back'
    Write-Host ''
    $c = Pear-ReadMenuChoice
    if ($c -eq '0' -or $c -eq '') { return }
    if (-not $isWritable) {
      Write-Host 'Read-only mode: run Pearmium Manager as Administrator to edit user settings.'
      Pear-Pause
      continue
    }
    try {
      switch ($c) {
        '1' {
          $r = Pear-PromptUserOverrideChoice 'Extension Policy Mode' 'Locked (Allowlist only)' 'locked' 'Unlocked (Allow all extensions)' 'unlocked'
          if ($r.Action -eq 'inherit') { $ov.Remove('ExtensionPolicyMode') }
          elseif ($r.Action -eq 'set') { $ov['ExtensionPolicyMode'] = [string]$r.Value }
          if ($r.Action -ne 'cancel') { Pear-SaveUserOverrides $sid $ov }
        }
        '2' {
          Write-Host ''
          Write-Host '  1. Inherit Allowed Extension IDs from Machine Default'
          Write-Host '  2. Override Allowed Extension IDs for this user'
          Write-Host '  0. Cancel'
          $sel = Pear-ReadMenuChoice
          if ($sel -eq '1') {
            $ov.Remove('AllowedExtensions')
            Pear-SaveUserOverrides $sid $ov
          } elseif ($sel -eq '2') {
            $startIds = if ($ov.Contains('AllowedExtensions')) { @($ov['AllowedExtensions']) } else { @($eff['AllowedExtensions']) }
            $res = Pear-EditExtensionIdList $startIds $name
            if ($res.Changed) {
              $ov['AllowedExtensions'] = @($res.Ids)
              Pear-SaveUserOverrides $sid $ov
            }
          }
        }
        '3' {
          $r = Pear-PromptUserOverrideChoice 'Process Isolation (Tier 1)' 'On (1 - Enabled)' 1 'Off (0 - Disabled)' 0
          if ($r.Action -eq 'inherit') { $ov.Remove('ProcessIsolationEnabled') }
          elseif ($r.Action -eq 'set') { $ov['ProcessIsolationEnabled'] = [int]$r.Value }
          if ($r.Action -ne 'cancel') { Pear-SaveUserOverrides $sid $ov }
        }
        '4' {
          $r = Pear-PromptUserOverrideChoice 'Dedicated Identity (Tier 2)' 'On (1 - Enabled)' 1 'Off (0 - Disabled)' 0
          if ($r.Action -eq 'inherit') { $ov.Remove('DedicatedIdentityEnabled') }
          elseif ($r.Action -eq 'set') { $ov['DedicatedIdentityEnabled'] = [int]$r.Value }
          if ($r.Action -ne 'cancel') { Pear-SaveUserOverrides $sid $ov }
        }
        '5' {
          $r = Pear-PromptUserOverrideChoice 'Allow Unsafe CLI Flags' 'Denied (0 - Hardened)' 0 'Allowed (1 - Permitted)' 1
          if ($r.Action -eq 'inherit') { $ov.Remove('AllowUnsafeFlags') }
          elseif ($r.Action -eq 'set') { $ov['AllowUnsafeFlags'] = [int]$r.Value }
          if ($r.Action -ne 'cancel') { Pear-SaveUserOverrides $sid $ov }
        }
        '6' {
          $r = Pear-PromptUserOverrideChoice 'Proxy Mode' 'Direct (locked)' 'direct' 'System' 'system'
          if ($r.Action -eq 'inherit') { $ov.Remove('ProxyMode') }
          elseif ($r.Action -eq 'set') { $ov['ProxyMode'] = [string]$r.Value }
          if ($r.Action -ne 'cancel') { Pear-SaveUserOverrides $sid $ov }
        }
        '7' {
          Pear-ApplyMachineConfig $eff -InvokeTier2Helper
          Write-Host "Activated effective config for $name ($sid) into HKLM policies."
          Write-Host 'Restart Pearmium (or reload chrome://policy) for changes to take effect.'
          Pear-Pause
        }
        '8' {
          $srcName = (Read-Host 'Enter source username, SID, or "machine"').Trim()
          if ($srcName) {
            if ($srcName.ToLowerInvariant() -eq 'machine') {
              $m = Pear-GetMachineConfig
              $copyOv = [ordered]@{
                ExtensionPolicyMode = $m['ExtensionPolicyMode']
                AllowedExtensions = @($m['AllowedExtensions'])
                ProcessIsolationEnabled = $m['ProcessIsolationEnabled']
                DedicatedIdentityEnabled = $m['DedicatedIdentityEnabled']
                AllowUnsafeFlags = $m['AllowUnsafeFlags']
                ProxyMode = $m['ProxyMode']
              }
              Pear-SaveUserOverrides $sid $copyOv
              Write-Host "Copied Machine Default overrides into $name."
            } else {
              $srcUser = Pear-ResolveUserTarget $srcName
              Pear-SaveUserOverrides $sid (Pear-GetUserOverrides $srcUser.Sid)
              Write-Host "Copied overrides from $($srcUser.Name) into $name."
            }
            Pear-Pause
          }
        }
        '9' {
          $ans = (Read-Host "Reset all overrides for $name? (y/N)").Trim().ToLowerInvariant()
          if ($ans -eq 'y' -or $ans -eq 'yes') {
            Pear-SaveUserOverrides $sid ([ordered]@{})
            Write-Host "Reset $name to inherit all Machine Default settings."
            Pear-Pause
          }
        }
        default {
          Write-Host 'Invalid choice.'
          Pear-Pause
        }
      }
    } catch {
      Write-Host "ERROR: $($_.Exception.Message)"
      Pear-Pause
    }
  }
}

function Pear-MenuUsers([bool]$isWritable, [switch]$ActivateOnly) {
  while ($true) {
    $users = @(Pear-GetKnownUsers)
    $title = if ($ActivateOnly) { 'Activate a User Profile Now (writes to HKLM policies)' } else { 'Per-User Profiles (stored in HKLM:\SOFTWARE\Pearmium\Users\<SID>)' }
    Pear-Header $title $isWritable
    if ($users.Count -eq 0) {
      Write-Host '  (no local user accounts found)'
    } else {
      for ($i = 0; $i -lt $users.Count; $i++) {
        $u = $users[$i]
        $ov = Pear-GetUserOverrides $u.Sid
        $eff = Pear-GetEffectiveConfig $u.Sid
        $tag = if ($ov.Count -gt 0) { "$($ov.Count) override(s)" } else { 'inherits all' }
        Write-Host ("  {0}. {1} [{2}]  ext={3}, iso={4}, t2={5}, flags={6}, proxy={7}" -f `
          ($i + 1), $u.Name, $tag, $eff['ExtensionPolicyMode'], $eff['ProcessIsolationEnabled'], `
          $eff['DedicatedIdentityEnabled'], $eff['AllowUnsafeFlags'], $eff['ProxyMode'])
      }
    }
    Write-Host ''
    Write-Host '  A. Add / look up user by name or SID'
    Write-Host '  0. Back'
    Write-Host ''
    $c = Pear-ReadMenuChoice
    if ($c -eq '0' -or $c -eq '') { return }
    if ($c.ToUpperInvariant() -eq 'A') {
      $inp = (Read-Host 'Enter Windows username (e.g. bob) or SID (S-1-5-21-...)').Trim()
      if (-not $inp) { continue }
      try {
        $resolved = Pear-ResolveUserTarget $inp
        if ($ActivateOnly) {
          if (-not $isWritable) { throw 'Read-only mode: Administrator rights required.' }
          Pear-ApplyMachineConfig (Pear-GetEffectiveConfig $resolved.Sid) -InvokeTier2Helper
          Write-Host "Activated effective config for $($resolved.Name) ($($resolved.Sid))."
          Pear-Pause
        } else {
          if ($isWritable -and -not (Test-Path -LiteralPath (Join-Path $PEAR_USERS_REG $resolved.Sid))) {
            New-Item -Path (Join-Path $PEAR_USERS_REG $resolved.Sid) -Force | Out-Null
          }
          Pear-MenuEditUser $resolved.Sid $resolved.Name $isWritable
        }
      } catch {
        Write-Host "ERROR: $($_.Exception.Message)"
        Pear-Pause
      }
      continue
    }
    $idx = 0
    if ([int]::TryParse($c, [ref]$idx) -and $idx -ge 1 -and $idx -le $users.Count) {
      $picked = $users[$idx - 1]
      if ($ActivateOnly) {
        if (-not $isWritable) {
          Write-Host 'Read-only mode: Administrator rights required.'
          Pear-Pause
          continue
        }
        try {
          Pear-ApplyMachineConfig (Pear-GetEffectiveConfig $picked.Sid) -InvokeTier2Helper
          Write-Host "Activated effective config for $($picked.Name) ($($picked.Sid))."
          Write-Host 'Restart Pearmium (or reload chrome://policy) for changes to take effect.'
        } catch {
          Write-Host "ERROR: $($_.Exception.Message)"
        }
        Pear-Pause
      } else {
        Pear-MenuEditUser $picked.Sid $picked.Name $isWritable
      }
    } else {
      Write-Host 'Invalid choice.'
      Pear-Pause
    }
  }
}

function Pear-MenuMaintenance([bool]$isWritable) {
  while ($true) {
    Pear-Header 'Updater & System Maintenance' $isWritable
    Write-Host '  1. Register Default Browser (HKLM shell integration)'
    Write-Host '  2. Repair HKLM Hardening Policies (EnsurePolicies)'
    Write-Host '  3. Open chrome://policy in Pearmium'
    Write-Host '  4. Show fixed hardening policies (read-only)'
    Write-Host '  0. Back'
    Write-Host ''
    $c = Pear-ReadMenuChoice
    switch ($c) {
      '1' {
        if (-not $isWritable) { Write-Host 'Read-only mode.'; Pear-Pause; continue }
        $inst = Pear-GetInstallScript
        if (-not $inst) { Write-Host 'install.ps1 not found.'; Pear-Pause; continue }
        & $PEAR_PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inst -RegisterBrowser -NoPause
        Pear-Pause
      }
      '2' {
        if (-not $isWritable) { Write-Host 'Read-only mode.'; Pear-Pause; continue }
        $inst = Pear-GetInstallScript
        if (-not $inst) { Write-Host 'install.ps1 not found.'; Pear-Pause; continue }
        & $PEAR_PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inst -EnsurePolicies -NoPause
        Pear-Pause
      }
      '3' {
        $exe = Join-Path $PEAR_APP 'chrome.exe'
        if (Test-Path -LiteralPath $exe) {
          if (Pear-TestAdmin) {
            # Pearmium refuses to run elevated; drop to standard user token via runas /trustlevel.
            Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\runas.exe') `
              -ArgumentList ('/trustlevel:0x20000 "\"{0}\" chrome://policy"' -f $exe) -WindowStyle Hidden
          } else {
            Start-Process -FilePath $exe -ArgumentList 'chrome://policy'
          }
          Write-Host 'Opened chrome://policy (non-elevated).'
        } else {
          Write-Host "chrome.exe not found at $exe."
        }
        Pear-Pause
      }
      '4' {
        Write-Host ''
        Write-Host $PEAR_LOCKED_POLICY_NOTE
        Pear-Pause
      }
      '0' { return }
      ''  { return }
      default {
        Write-Host 'Invalid choice.'
        Pear-Pause
      }
    }
  }
}

function Pear-MenuExportImport([bool]$isWritable) {
  while ($true) {
    Pear-Header 'Export / Import Configuration (JSON)' $isWritable
    Write-Host '  1. Export configuration to JSON file'
    Write-Host '  2. Import configuration from JSON file'
    Write-Host '  0. Back'
    Write-Host ''
    $c = Pear-ReadMenuChoice
    switch ($c) {
      '1' {
        $path = (Read-Host 'Enter destination JSON path (e.g. C:\pearmium-config.json)').Trim()
        if ($path) {
          try {
            Pear-ExportAllConfig $path
            Write-Host "Exported configuration to $path"
          } catch {
            Write-Host "ERROR: $($_.Exception.Message)"
          }
          Pear-Pause
        }
      }
      '2' {
        if (-not $isWritable) { Write-Host 'Read-only mode.'; Pear-Pause; continue }
        $path = (Read-Host 'Enter source JSON path').Trim()
        if ($path) {
          try {
            Pear-ImportAllConfig $path
            Write-Host "Imported configuration from $path"
          } catch {
            Write-Host "ERROR: $($_.Exception.Message)"
          }
          Pear-Pause
        }
      }
      '0' { return }
      ''  { return }
      default {
        Write-Host 'Invalid choice.'
        Pear-Pause
      }
    }
  }
}

try { $Host.UI.RawUI.WindowTitle = 'Pearmium Manager' } catch { }
$isWritable = ((Pear-TestAdmin) -and (-not $ReadOnly))

while ($true) {
  Pear-Header 'Main Menu - Type a number and press Enter' $isWritable
  Write-Host '  1. View current status (machine + all users)'
  Write-Host '  2. Edit Machine Default settings'
  Write-Host '  3. Manage per-user settings (Bob, Alice, etc.)'
  Write-Host '  4. Activate a user profile now (apply to HKLM)'
  Write-Host '  5. Updater & system maintenance'
  Write-Host '  6. Export / Import configuration (JSON)'
  Write-Host '  0. Exit'
  Write-Host ''
  $choice = Pear-ReadMenuChoice
  switch ($choice) {
    '1' {
      Pear-Header 'Current Status' $isWritable
      Pear-PrintStatus
      Pear-Pause
    }
    '2' { Pear-MenuMachineDefault $isWritable }
    '3' { Pear-MenuUsers $isWritable }
    '4' { Pear-MenuUsers $isWritable -ActivateOnly }
    '5' { Pear-MenuMaintenance $isWritable }
    '6' { Pear-MenuExportImport $isWritable }
    '0' { exit 0 }
    default {
      Write-Host 'Invalid choice. Enter 0-6.'
      Pear-Pause
    }
  }
}
