# Pearmium Manager - Windows admin configuration tool (PowerShell 5.1, pure ASCII).
# Manages all admin-controlled HKLM registry options for Pearmium, plus per-user
# override profiles stored under admin-only HKLM:\SOFTWARE\Pearmium\Users\<SID>.
#
# Usage:
#   pear-manager.ps1                      # Launch GUI (auto-elevates via UAC)
#   pear-manager.ps1 -ReadOnly            # Launch GUI read-only (no UAC)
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

$PEAR_LOCKED_POLICY_NOTE = @(
  'Always locked in HKLM:\SOFTWARE\Policies\Chromium:',
  '  ApplicationBoundEncryptionEnabled = 1',
  '  BlockExternalExtensions = 1',
  '  BrowserLegacyExtensionPointsBlocked = 1',
  '  DynamicCodeSettings = 1',
  '  RemoteDebuggingAllowed = 0',
  '  NativeMessagingUserLevelHosts = 0'
) -join [Environment]::NewLine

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
  $here = Join-Path $PSScriptRoot 'install.ps1'
  if (Test-Path -LiteralPath $here) { return $here }
  $upd = Join-Path $PEAR_UPD 'install.ps1'
  if (Test-Path -LiteralPath $upd) { return $upd }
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
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'ExtensionSettings' -Value (Pear-BuildExtensionSettingsJson $mode $ids)

  if ($t2 -ne $prevT2 -or ($t2 -eq 1 -and -not $prevT2Sid)) {
    $inst = Pear-GetInstallScript
    if ($InvokeTier2Helper -and $inst) {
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

  $m = [ordered]@{}
  $m['ExtensionPolicyMode'] = [string]$doc.machine.ExtensionPolicyMode
  $m['AllowedExtensions'] = @($doc.machine.AllowedExtensions)
  $m['AllowUnsafeFlags'] = [int]$doc.machine.AllowUnsafeFlags
  $m['ProcessIsolationEnabled'] = [int]$doc.machine.ProcessIsolationEnabled
  $m['DedicatedIdentityEnabled'] = [int]$doc.machine.DedicatedIdentityEnabled
  $m['ProxyMode'] = [string]$doc.machine.ProxyMode
  $m['AllowDowngrade'] = [int]$doc.machine.AllowDowngrade
  $m['BaseUrl'] = if ($null -ne $doc.machine.BaseUrl) { [string]$doc.machine.BaseUrl } else { '' }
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
  $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
  if ($ApplyForUser) { $a += @('-ApplyForUser', ('"{0}"' -f $ApplyForUser)) }
  if ($ImportConfig) { $a += @('-ImportConfig', ('"{0}"' -f $ImportConfig)) }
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

# ----------------------------------------------------------------- GUI mode
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$isWritable = (Pear-TestAdmin -and -not $ReadOnly)
$script:currentTarget = '__MACHINE__'
$script:loadingUi = $false
$script:userEntries = @()

$form = New-Object System.Windows.Forms.Form
$form.Text = if ($isWritable) { 'Pearmium Manager' } else { 'Pearmium Manager (Read-Only)' }
$form.Size = New-Object System.Drawing.Size(780, 620)
$form.MinimumSize = New-Object System.Drawing.Size(740, 580)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

$chromeExeForIcon = Join-Path $PEAR_APP 'chrome.exe'
if (Test-Path -LiteralPath $chromeExeForIcon) {
  try { $form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($chromeExeForIcon) } catch { }
}

# --- Header ---
$headerPanel = New-Object System.Windows.Forms.Panel
$headerPanel.Dock = 'Top'
$headerPanel.Height = 96
$headerPanel.Padding = New-Object System.Windows.Forms.Padding(12, 10, 12, 6)

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = 'Pearmium Manager'
$lblTitle.Font = New-Object System.Drawing.Font('Segoe UI', 14, [System.Drawing.FontStyle]::Bold)
$lblTitle.AutoSize = $true
$lblTitle.Location = New-Object System.Drawing.Point(12, 8)
$headerPanel.Controls.Add($lblTitle)

$lblBadge = New-Object System.Windows.Forms.Label
$lblBadge.AutoSize = $true
$lblBadge.Location = New-Object System.Drawing.Point(210, 15)
$lblBadge.ForeColor = if ($isWritable) { [System.Drawing.Color]::DarkGreen } else { [System.Drawing.Color]::DarkOrange }
$headerPanel.Controls.Add($lblBadge)

$lblProfile = New-Object System.Windows.Forms.Label
$lblProfile.Text = 'Editing Profile:'
$lblProfile.AutoSize = $true
$lblProfile.Location = New-Object System.Drawing.Point(14, 46)
$headerPanel.Controls.Add($lblProfile)

$cmbProfile = New-Object System.Windows.Forms.ComboBox
$cmbProfile.DropDownStyle = 'DropDownList'
$cmbProfile.Location = New-Object System.Drawing.Point(110, 42)
$cmbProfile.Size = New-Object System.Drawing.Size(390, 25)
$headerPanel.Controls.Add($cmbProfile)

$btnAddSid = New-Object System.Windows.Forms.Button
$btnAddSid.Text = 'Add SID...'
$btnAddSid.Location = New-Object System.Drawing.Point(510, 41)
$btnAddSid.Size = New-Object System.Drawing.Size(90, 26)
$btnAddSid.Enabled = $isWritable
$headerPanel.Controls.Add($btnAddSid)

$btnApplyThisUser = New-Object System.Windows.Forms.Button
$btnApplyThisUser.Text = 'Activate Now'
$btnApplyThisUser.Location = New-Object System.Drawing.Point(610, 41)
$btnApplyThisUser.Size = New-Object System.Drawing.Size(128, 26)
$btnApplyThisUser.Enabled = $false
$headerPanel.Controls.Add($btnApplyThisUser)

$lblContext = New-Object System.Windows.Forms.Label
$lblContext.Location = New-Object System.Drawing.Point(14, 72)
$lblContext.Size = New-Object System.Drawing.Size(724, 18)
$lblContext.ForeColor = [System.Drawing.Color]::DimGray
$headerPanel.Controls.Add($lblContext)

# --- Status strip & bottom buttons ---
$statusStrip = New-Object System.Windows.Forms.StatusStrip
$statusLabel = New-Object System.Windows.Forms.ToolStripStatusLabel
$statusLabel.Text = 'Ready.'
$statusLabel.Spring = $true
$statusLabel.TextAlign = 'MiddleLeft'
[void]$statusStrip.Items.Add($statusLabel)

$bottomPanel = New-Object System.Windows.Forms.Panel
$bottomPanel.Dock = 'Bottom'
$bottomPanel.Height = 46

$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Text = 'Save && Apply'
$btnSave.Location = New-Object System.Drawing.Point(12, 9)
$btnSave.Size = New-Object System.Drawing.Size(120, 28)
$btnSave.Enabled = $isWritable
$bottomPanel.Controls.Add($btnSave)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = 'Refresh'
$btnRefresh.Location = New-Object System.Drawing.Point(142, 9)
$btnRefresh.Size = New-Object System.Drawing.Size(90, 28)
$bottomPanel.Controls.Add($btnRefresh)

$btnExport = New-Object System.Windows.Forms.Button
$btnExport.Text = 'Export JSON...'
$btnExport.Location = New-Object System.Drawing.Point(242, 9)
$btnExport.Size = New-Object System.Drawing.Size(105, 28)
$bottomPanel.Controls.Add($btnExport)

$btnImport = New-Object System.Windows.Forms.Button
$btnImport.Text = 'Import JSON...'
$btnImport.Location = New-Object System.Drawing.Point(357, 9)
$btnImport.Size = New-Object System.Drawing.Size(105, 28)
$btnImport.Enabled = $isWritable
$bottomPanel.Controls.Add($btnImport)

$btnClose = New-Object System.Windows.Forms.Button
$btnClose.Text = 'Close'
$btnClose.Location = New-Object System.Drawing.Point(650, 9)
$btnClose.Size = New-Object System.Drawing.Size(90, 28)
$btnClose.Anchor = 'Top,Right'
$bottomPanel.Controls.Add($btnClose)

# --- Tabs ---
$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Dock = 'Fill'

# Tab 1: Extensions
$tabExt = New-Object System.Windows.Forms.TabPage
$tabExt.Text = 'Extensions'
$tabExt.Padding = New-Object System.Windows.Forms.Padding(12)

$lblExtMode = New-Object System.Windows.Forms.Label
$lblExtMode.Text = 'Extension Policy Mode:'
$lblExtMode.AutoSize = $true
$lblExtMode.Location = New-Object System.Drawing.Point(16, 18)
$tabExt.Controls.Add($lblExtMode)

$cmbExtMode = New-Object System.Windows.Forms.ComboBox
$cmbExtMode.DropDownStyle = 'DropDownList'
$cmbExtMode.Location = New-Object System.Drawing.Point(175, 14)
$cmbExtMode.Size = New-Object System.Drawing.Size(310, 25)
$cmbExtMode.Enabled = $isWritable
$tabExt.Controls.Add($cmbExtMode)

$lblExtModeEff = New-Object System.Windows.Forms.Label
$lblExtModeEff.Location = New-Object System.Drawing.Point(495, 18)
$lblExtModeEff.Size = New-Object System.Drawing.Size(230, 20)
$lblExtModeEff.ForeColor = [System.Drawing.Color]::DimGray
$tabExt.Controls.Add($lblExtModeEff)

$chkOverrideExtList = New-Object System.Windows.Forms.CheckBox
$chkOverrideExtList.Text = 'Override Allowed Extension IDs for this user'
$chkOverrideExtList.AutoSize = $true
$chkOverrideExtList.Location = New-Object System.Drawing.Point(16, 52)
$chkOverrideExtList.Enabled = $isWritable
$tabExt.Controls.Add($chkOverrideExtList)

$lblExtIds = New-Object System.Windows.Forms.Label
$lblExtIds.Text = 'Allowed Extension IDs (32 chars a-p, used when mode is Locked):'
$lblExtIds.AutoSize = $true
$lblExtIds.Location = New-Object System.Drawing.Point(16, 80)
$tabExt.Controls.Add($lblExtIds)

$lstExtIds = New-Object System.Windows.Forms.ListBox
$lstExtIds.Location = New-Object System.Drawing.Point(16, 102)
$lstExtIds.Size = New-Object System.Drawing.Size(490, 210)
$lstExtIds.SelectionMode = 'MultiExtended'
$lstExtIds.Font = New-Object System.Drawing.Font('Consolas', 9.5)
$tabExt.Controls.Add($lstExtIds)

$txtAddExt = New-Object System.Windows.Forms.TextBox
$txtAddExt.Location = New-Object System.Drawing.Point(16, 322)
$txtAddExt.Size = New-Object System.Drawing.Size(390, 24)
$txtAddExt.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtAddExt.Enabled = $isWritable
$tabExt.Controls.Add($txtAddExt)

$btnAddExt = New-Object System.Windows.Forms.Button
$btnAddExt.Text = 'Add ID(s)'
$btnAddExt.Location = New-Object System.Drawing.Point(416, 320)
$btnAddExt.Size = New-Object System.Drawing.Size(90, 26)
$btnAddExt.Enabled = $isWritable
$tabExt.Controls.Add($btnAddExt)

$btnRemoveExt = New-Object System.Windows.Forms.Button
$btnRemoveExt.Text = 'Remove Selected'
$btnRemoveExt.Location = New-Object System.Drawing.Point(522, 102)
$btnRemoveExt.Size = New-Object System.Drawing.Size(140, 28)
$btnRemoveExt.Enabled = $isWritable
$tabExt.Controls.Add($btnRemoveExt)

$btnClearExt = New-Object System.Windows.Forms.Button
$btnClearExt.Text = 'Clear All'
$btnClearExt.Location = New-Object System.Drawing.Point(522, 138)
$btnClearExt.Size = New-Object System.Drawing.Size(140, 28)
$btnClearExt.Enabled = $isWritable
$tabExt.Controls.Add($btnClearExt)

$lblExtHint = New-Object System.Windows.Forms.Label
$lblExtHint.Text = 'Tip: Find an extension ID on chrome://extensions (Developer mode). You can paste multiple IDs separated by commas or spaces.'
$lblExtHint.Location = New-Object System.Drawing.Point(16, 358)
$lblExtHint.Size = New-Object System.Drawing.Size(700, 34)
$lblExtHint.ForeColor = [System.Drawing.Color]::DimGray
$tabExt.Controls.Add($lblExtHint)

# Tab 2: Security & Network
$tabSec = New-Object System.Windows.Forms.TabPage
$tabSec.Text = 'Security && Network'
$tabSec.Padding = New-Object System.Windows.Forms.Padding(12)

$secRows = @(
  @{ Y = 22;  Label = 'Process Isolation (Tier 1):'; Key = 'iso'; Desc = 'Runs isolated browser process with hardened mitigations (ProcessIsolationEnabled).' },
  @{ Y = 78;  Label = 'Dedicated Identity (Tier 2):'; Key = 't2'; Desc = 'Runs browser as hidden non-admin PearmiumBrowser with locked Profiles\ ACLs.' },
  @{ Y = 134; Label = 'Allow Unsafe CLI Flags:'; Key = 'unsafe'; Desc = 'Overrides pearmium-startup-hardening flag restrictions (AllowUnsafeFlags).' },
  @{ Y = 190; Label = 'Proxy Mode:'; Key = 'proxy'; Desc = 'Locks direct networking or permits system proxy (HKLM ProxyMode & ProxySettings).' }
)
$secCombos = @{}
$secEffLabels = @{}
foreach ($row in $secRows) {
  $lbl = New-Object System.Windows.Forms.Label
  $lbl.Text = $row.Label
  $lbl.AutoSize = $true
  $lbl.Location = New-Object System.Drawing.Point(16, $row.Y)
  $tabSec.Controls.Add($lbl)

  $cmb = New-Object System.Windows.Forms.ComboBox
  $cmb.DropDownStyle = 'DropDownList'
  $cmb.Location = New-Object System.Drawing.Point(210, ($row.Y - 4))
  $cmb.Size = New-Object System.Drawing.Size(260, 25)
  $cmb.Enabled = $isWritable
  $tabSec.Controls.Add($cmb)
  $secCombos[$row.Key] = $cmb

  $eff = New-Object System.Windows.Forms.Label
  $eff.Location = New-Object System.Drawing.Point(482, $row.Y)
  $eff.Size = New-Object System.Drawing.Size(240, 20)
  $eff.ForeColor = [System.Drawing.Color]::DimGray
  $tabSec.Controls.Add($eff)
  $secEffLabels[$row.Key] = $eff

  $desc = New-Object System.Windows.Forms.Label
  $desc.Text = $row.Desc
  $desc.Location = New-Object System.Drawing.Point(16, ($row.Y + 24))
  $desc.Size = New-Object System.Drawing.Size(700, 18)
  $desc.ForeColor = [System.Drawing.Color]::DimGray
  $tabSec.Controls.Add($desc)
}

$grpLocked = New-Object System.Windows.Forms.GroupBox
$grpLocked.Text = 'Fixed Hardening Policies (read-only)'
$grpLocked.Location = New-Object System.Drawing.Point(16, 254)
$grpLocked.Size = New-Object System.Drawing.Size(710, 134)

$lblLocked = New-Object System.Windows.Forms.Label
$lblLocked.Text = $PEAR_LOCKED_POLICY_NOTE
$lblLocked.Location = New-Object System.Drawing.Point(14, 24)
$lblLocked.Size = New-Object System.Drawing.Size(680, 102)
$lblLocked.Font = New-Object System.Drawing.Font('Consolas', 8.75)
$grpLocked.Controls.Add($lblLocked)
$tabSec.Controls.Add($grpLocked)

# Tab 3: Updater & System
$tabUpd = New-Object System.Windows.Forms.TabPage
$tabUpd.Text = 'Updater && System'
$tabUpd.Padding = New-Object System.Windows.Forms.Padding(12)

$lblBaseUrl = New-Object System.Windows.Forms.Label
$lblBaseUrl.Text = 'Update BaseUrl (optional):'
$lblBaseUrl.AutoSize = $true
$lblBaseUrl.Location = New-Object System.Drawing.Point(16, 22)
$tabUpd.Controls.Add($lblBaseUrl)

$txtBaseUrl = New-Object System.Windows.Forms.TextBox
$txtBaseUrl.Location = New-Object System.Drawing.Point(200, 18)
$txtBaseUrl.Size = New-Object System.Drawing.Size(360, 24)
$txtBaseUrl.Enabled = $isWritable
$tabUpd.Controls.Add($txtBaseUrl)

$lblBaseUrlHint = New-Object System.Windows.Forms.Label
$lblBaseUrlHint.Text = 'Leave blank to use default built into pear-updater.ps1. Must match https://host[:port].'
$lblBaseUrlHint.Location = New-Object System.Drawing.Point(16, 48)
$lblBaseUrlHint.Size = New-Object System.Drawing.Size(680, 18)
$lblBaseUrlHint.ForeColor = [System.Drawing.Color]::DimGray
$tabUpd.Controls.Add($lblBaseUrlHint)

$lblDowngrade = New-Object System.Windows.Forms.Label
$lblDowngrade.Text = 'Allow Downgrade:'
$lblDowngrade.AutoSize = $true
$lblDowngrade.Location = New-Object System.Drawing.Point(16, 84)
$tabUpd.Controls.Add($lblDowngrade)

$cmbDowngrade = New-Object System.Windows.Forms.ComboBox
$cmbDowngrade.DropDownStyle = 'DropDownList'
[void]$cmbDowngrade.Items.Add('0 - Refuse downgrades (recommended)')
[void]$cmbDowngrade.Items.Add('1 - Allow downgrades')
$cmbDowngrade.Location = New-Object System.Drawing.Point(200, 80)
$cmbDowngrade.Size = New-Object System.Drawing.Size(280, 25)
$cmbDowngrade.Enabled = $isWritable
$tabUpd.Controls.Add($cmbDowngrade)

$grpDiag = New-Object System.Windows.Forms.GroupBox
$grpDiag.Text = 'System Diagnostics'
$grpDiag.Location = New-Object System.Drawing.Point(16, 126)
$grpDiag.Size = New-Object System.Drawing.Size(710, 150)

$txtDiag = New-Object System.Windows.Forms.TextBox
$txtDiag.Multiline = $true
$txtDiag.ReadOnly = $true
$txtDiag.Location = New-Object System.Drawing.Point(14, 24)
$txtDiag.Size = New-Object System.Drawing.Size(682, 112)
$txtDiag.Font = New-Object System.Drawing.Font('Consolas', 9)
$grpDiag.Controls.Add($txtDiag)
$tabUpd.Controls.Add($grpDiag)

$btnRegBrowser = New-Object System.Windows.Forms.Button
$btnRegBrowser.Text = 'Register Default Browser'
$btnRegBrowser.Location = New-Object System.Drawing.Point(16, 294)
$btnRegBrowser.Size = New-Object System.Drawing.Size(175, 30)
$btnRegBrowser.Enabled = $isWritable
$tabUpd.Controls.Add($btnRegBrowser)

$btnRepairPol = New-Object System.Windows.Forms.Button
$btnRepairPol.Text = 'Repair HKLM Policies'
$btnRepairPol.Location = New-Object System.Drawing.Point(204, 294)
$btnRepairPol.Size = New-Object System.Drawing.Size(165, 30)
$btnRepairPol.Enabled = $isWritable
$tabUpd.Controls.Add($btnRepairPol)

$btnOpenPolicy = New-Object System.Windows.Forms.Button
$btnOpenPolicy.Text = 'Open chrome://policy'
$btnOpenPolicy.Location = New-Object System.Drawing.Point(382, 294)
$btnOpenPolicy.Size = New-Object System.Drawing.Size(165, 30)
$tabUpd.Controls.Add($btnOpenPolicy)

$lblUpdScope = New-Object System.Windows.Forms.Label
$lblUpdScope.Text = 'Note: Updater settings are always machine-wide.'
$lblUpdScope.Location = New-Object System.Drawing.Point(16, 338)
$lblUpdScope.Size = New-Object System.Drawing.Size(600, 20)
$lblUpdScope.ForeColor = [System.Drawing.Color]::DimGray
$tabUpd.Controls.Add($lblUpdScope)

# Tab 4: Per-User Overview
$tabUsers = New-Object System.Windows.Forms.TabPage
$tabUsers.Text = 'Per-User Overview'
$tabUsers.Padding = New-Object System.Windows.Forms.Padding(12)

$lvUsers = New-Object System.Windows.Forms.ListView
$lvUsers.View = 'Details'
$lvUsers.FullRowSelect = $true
$lvUsers.GridLines = $true
$lvUsers.MultiSelect = $false
$lvUsers.Location = New-Object System.Drawing.Point(16, 16)
$lvUsers.Size = New-Object System.Drawing.Size(710, 310)
[void]$lvUsers.Columns.Add('Profile / User', 210)
[void]$lvUsers.Columns.Add('Extensions', 110)
[void]$lvUsers.Columns.Add('IDs', 45)
[void]$lvUsers.Columns.Add('Iso (T1)', 65)
[void]$lvUsers.Columns.Add('Tier 2', 65)
[void]$lvUsers.Columns.Add('Flags', 60)
[void]$lvUsers.Columns.Add('Proxy', 65)
[void]$lvUsers.Columns.Add('Overrides', 75)
$tabUsers.Controls.Add($lvUsers)

$btnEditSelected = New-Object System.Windows.Forms.Button
$btnEditSelected.Text = 'Edit Selected'
$btnEditSelected.Location = New-Object System.Drawing.Point(16, 338)
$btnEditSelected.Size = New-Object System.Drawing.Size(115, 28)
$tabUsers.Controls.Add($btnEditSelected)

$btnActivateSelected = New-Object System.Windows.Forms.Button
$btnActivateSelected.Text = 'Activate Selected Now'
$btnActivateSelected.Location = New-Object System.Drawing.Point(142, 338)
$btnActivateSelected.Size = New-Object System.Drawing.Size(165, 28)
$btnActivateSelected.Enabled = $isWritable
$tabUsers.Controls.Add($btnActivateSelected)

$btnCopyToUser = New-Object System.Windows.Forms.Button
$btnCopyToUser.Text = 'Copy To User...'
$btnCopyToUser.Location = New-Object System.Drawing.Point(318, 338)
$btnCopyToUser.Size = New-Object System.Drawing.Size(125, 28)
$btnCopyToUser.Enabled = $isWritable
$tabUsers.Controls.Add($btnCopyToUser)

$btnResetUser = New-Object System.Windows.Forms.Button
$btnResetUser.Text = 'Reset User Overrides'
$btnResetUser.Location = New-Object System.Drawing.Point(454, 338)
$btnResetUser.Size = New-Object System.Drawing.Size(150, 28)
$btnResetUser.Enabled = $isWritable
$tabUsers.Controls.Add($btnResetUser)

[void]$tabs.TabPages.Add($tabExt)
[void]$tabs.TabPages.Add($tabSec)
[void]$tabs.TabPages.Add($tabUpd)
[void]$tabs.TabPages.Add($tabUsers)

$form.Controls.Add($tabs)
$form.Controls.Add($bottomPanel)
$form.Controls.Add($headerPanel)
$form.Controls.Add($statusStrip)

# --- UI data helpers ---
function Populate-ComboChoices([bool]$includeInherit) {
  $cmbExtMode.Items.Clear()
  if ($includeInherit) { [void]$cmbExtMode.Items.Add('Inherit Machine Default') }
  [void]$cmbExtMode.Items.Add('Locked (Allowlist only)')
  [void]$cmbExtMode.Items.Add('Unlocked (Allow all extensions)')

  foreach ($def in @(
      @{ K = 'iso';    A = 'On (1 - Enabled)'; B = 'Off (0 - Disabled)' },
      @{ K = 't2';     A = 'On (1 - Enabled)'; B = 'Off (0 - Disabled)' },
      @{ K = 'unsafe'; A = 'Denied (0 - Hardened)'; B = 'Allowed (1 - Unsafe flags permitted)' },
      @{ K = 'proxy';  A = 'Direct (locked)'; B = 'System' })) {
    $c = $secCombos[$def.K]
    $c.Items.Clear()
    if ($includeInherit) { [void]$c.Items.Add('Inherit Machine Default') }
    [void]$c.Items.Add($def.A)
    [void]$c.Items.Add($def.B)
  }
}

function Refresh-ExtListEnabled {
  $isMachine = ($script:currentTarget -eq '__MACHINE__')
  $canEdit = $isWritable -and ($isMachine -or $chkOverrideExtList.Checked)
  $lstExtIds.Enabled = $true
  $txtAddExt.Enabled = $canEdit
  $btnAddExt.Enabled = $canEdit
  $btnRemoveExt.Enabled = $canEdit
  $btnClearExt.Enabled = $canEdit
}

function Refresh-ProfileDropdown([string]$selectKey) {
  $script:loadingUi = $true
  try {
    $script:userEntries = @(Pear-GetKnownUsers)
    $cmbProfile.Items.Clear()
    [void]$cmbProfile.Items.Add('[Machine Default]')
    $selIdx = 0
    $i = 1
    foreach ($u in $script:userEntries) {
      $suffix = if ($u.HasOverrides) { ' *' } else { '' }
      [void]$cmbProfile.Items.Add($u.Display + $suffix)
      if ($selectKey -eq $u.Sid) { $selIdx = $i }
      $i++
    }
    $cmbProfile.SelectedIndex = $selIdx
  } finally {
    $script:loadingUi = $false
  }
}

function Refresh-OverviewAndDiag {
  $m = Pear-GetMachineConfig
  $d = Pear-GetSystemDiagnostics
  $lblBadge.Text = if ($isWritable) {
    "Admin  |  Pearmium $($d['Version'])  |  Service: $($d['ElevationService'])"
  } else {
    "Read-Only  |  Pearmium $($d['Version'])  |  Service: $($d['ElevationService'])"
  }
  $txtDiag.Text = @(
    "Installed version     : $($d['Version'])",
    "Architecture (Cpu)    : $($d['Cpu'])",
    "ShellRegVersion       : $($d['ShellRegVersion'])",
    "Elevation service     : $($d['ElevationService'])",
    "DedicatedIdentitySid  : $($d['DedicatedIdentitySid'])",
    "Policy registry path  : $PEAR_POLICY",
    "Per-user store path   : $PEAR_USERS_REG"
  ) -join [Environment]::NewLine

  $lvUsers.Items.Clear()
  $mi = New-Object System.Windows.Forms.ListViewItem('[Machine Default]')
  $mi.Tag = '__MACHINE__'
  [void]$mi.SubItems.Add($m['ExtensionPolicyMode'])
  [void]$mi.SubItems.Add([string]@($m['AllowedExtensions']).Count)
  [void]$mi.SubItems.Add($(if ($m['ProcessIsolationEnabled'] -eq 1) { 'On' } else { 'Off' }))
  [void]$mi.SubItems.Add($(if ($m['DedicatedIdentityEnabled'] -eq 1) { 'On' } else { 'Off' }))
  [void]$mi.SubItems.Add($(if ($m['AllowUnsafeFlags'] -eq 1) { 'Allow' } else { 'Deny' }))
  [void]$mi.SubItems.Add($m['ProxyMode'])
  [void]$mi.SubItems.Add('default')
  [void]$lvUsers.Items.Add($mi)

  foreach ($u in $script:userEntries) {
    $ov = Pear-GetUserOverrides $u.Sid
    $eff = Pear-GetEffectiveConfig $u.Sid
    $li = New-Object System.Windows.Forms.ListViewItem($u.Display)
    $li.Tag = $u.Sid
    [void]$li.SubItems.Add($eff['ExtensionPolicyMode'])
    [void]$li.SubItems.Add([string]@($eff['AllowedExtensions']).Count)
    [void]$li.SubItems.Add($(if ($eff['ProcessIsolationEnabled'] -eq 1) { 'On' } else { 'Off' }))
    [void]$li.SubItems.Add($(if ($eff['DedicatedIdentityEnabled'] -eq 1) { 'On' } else { 'Off' }))
    [void]$li.SubItems.Add($(if ($eff['AllowUnsafeFlags'] -eq 1) { 'Allow' } else { 'Deny' }))
    [void]$li.SubItems.Add($eff['ProxyMode'])
    [void]$li.SubItems.Add([string]$ov.Count)
    [void]$lvUsers.Items.Add($li)
  }
}

function Load-TargetIntoUi([string]$targetKey) {
  $script:loadingUi = $true
  try {
    $script:currentTarget = $targetKey
    $m = Pear-GetMachineConfig
    $isMachine = ($targetKey -eq '__MACHINE__')
    Populate-ComboChoices (-not $isMachine)

    $txtBaseUrl.Text = $m['BaseUrl']
    $txtBaseUrl.Enabled = ($isWritable -and $isMachine)
    $cmbDowngrade.SelectedIndex = if ($m['AllowDowngrade'] -eq 1) { 1 } else { 0 }
    $cmbDowngrade.Enabled = ($isWritable -and $isMachine)
    $btnApplyThisUser.Enabled = ($isWritable -and -not $isMachine)

    if ($isMachine) {
      $lblContext.Text = 'Editing Machine Default (writes directly to HKLM:\SOFTWARE\Pearmium and HKLM:\SOFTWARE\Policies\Chromium).'
      $chkOverrideExtList.Visible = $false
      $cmbExtMode.SelectedIndex = if ($m['ExtensionPolicyMode'] -eq 'unlocked') { 1 } else { 0 }
      $lblExtModeEff.Text = ''
      $lstExtIds.Items.Clear()
      foreach ($id in @($m['AllowedExtensions'])) { [void]$lstExtIds.Items.Add($id) }

      $secCombos['iso'].SelectedIndex = if ($m['ProcessIsolationEnabled'] -eq 1) { 0 } else { 1 }
      $secCombos['t2'].SelectedIndex = if ($m['DedicatedIdentityEnabled'] -eq 1) { 0 } else { 1 }
      $secCombos['unsafe'].SelectedIndex = if ($m['AllowUnsafeFlags'] -eq 1) { 1 } else { 0 }
      $secCombos['proxy'].SelectedIndex = if ($m['ProxyMode'] -eq 'system') { 1 } else { 0 }
      foreach ($k in $secEffLabels.Keys) { $secEffLabels[$k].Text = '' }
    } else {
      $ov = Pear-GetUserOverrides $targetKey
      $lblContext.Text = "Stored in admin-only HKLM:\SOFTWARE\Pearmium\Users\$targetKey. Click 'Activate Now' to apply to HKLM policies."
      $chkOverrideExtList.Visible = $true
      $chkOverrideExtList.Enabled = $isWritable
      $chkOverrideExtList.Checked = $ov.Contains('AllowedExtensions')

      if ($ov.Contains('ExtensionPolicyMode')) {
        $cmbExtMode.SelectedIndex = if ($ov['ExtensionPolicyMode'] -eq 'unlocked') { 2 } else { 1 }
      } else {
        $cmbExtMode.SelectedIndex = 0
      }
      $lblExtModeEff.Text = "(Effective: $($m['ExtensionPolicyMode']))"
      if ($ov.Contains('ExtensionPolicyMode')) { $lblExtModeEff.Text = "(Override: $($ov['ExtensionPolicyMode']))" }

      $lstExtIds.Items.Clear()
      $listToShow = if ($ov.Contains('AllowedExtensions')) { @($ov['AllowedExtensions']) } else { @($m['AllowedExtensions']) }
      foreach ($id in $listToShow) { [void]$lstExtIds.Items.Add($id) }

      $secCombos['iso'].SelectedIndex = if (-not $ov.Contains('ProcessIsolationEnabled')) { 0 } elseif ($ov['ProcessIsolationEnabled'] -eq 1) { 1 } else { 2 }
      $secCombos['t2'].SelectedIndex = if (-not $ov.Contains('DedicatedIdentityEnabled')) { 0 } elseif ($ov['DedicatedIdentityEnabled'] -eq 1) { 1 } else { 2 }
      $secCombos['unsafe'].SelectedIndex = if (-not $ov.Contains('AllowUnsafeFlags')) { 0 } elseif ($ov['AllowUnsafeFlags'] -eq 1) { 2 } else { 1 }
      $secCombos['proxy'].SelectedIndex = if (-not $ov.Contains('ProxyMode')) { 0 } elseif ($ov['ProxyMode'] -eq 'system') { 2 } else { 1 }

      $secEffLabels['iso'].Text = if ($ov.Contains('ProcessIsolationEnabled')) { '(Override)' } else { "(Machine: $($m['ProcessIsolationEnabled']))" }
      $secEffLabels['t2'].Text = if ($ov.Contains('DedicatedIdentityEnabled')) { '(Override)' } else { "(Machine: $($m['DedicatedIdentityEnabled']))" }
      $secEffLabels['unsafe'].Text = if ($ov.Contains('AllowUnsafeFlags')) { '(Override)' } else { "(Machine: $($m['AllowUnsafeFlags']))" }
      $secEffLabels['proxy'].Text = if ($ov.Contains('ProxyMode')) { '(Override)' } else { "(Machine: $($m['ProxyMode']))" }
    }
    Refresh-ExtListEnabled
    Refresh-OverviewAndDiag
  } finally {
    $script:loadingUi = $false
  }
}

function Prompt-InputBox([string]$title, [string]$prompt, [string]$default = '') {
  $dlg = New-Object System.Windows.Forms.Form
  $dlg.Text = $title
  $dlg.Size = New-Object System.Drawing.Size(440, 155)
  $dlg.StartPosition = 'CenterParent'
  $dlg.FormBorderStyle = 'FixedDialog'
  $dlg.MaximizeBox = $false
  $dlg.MinimizeBox = $false

  $lbl = New-Object System.Windows.Forms.Label
  $lbl.Text = $prompt
  $lbl.Location = New-Object System.Drawing.Point(14, 14)
  $lbl.Size = New-Object System.Drawing.Size(396, 22)
  $dlg.Controls.Add($lbl)

  $tb = New-Object System.Windows.Forms.TextBox
  $tb.Text = $default
  $tb.Location = New-Object System.Drawing.Point(14, 42)
  $tb.Size = New-Object System.Drawing.Size(396, 24)
  $dlg.Controls.Add($tb)

  $ok = New-Object System.Windows.Forms.Button
  $ok.Text = 'OK'
  $ok.DialogResult = 'OK'
  $ok.Location = New-Object System.Drawing.Point(248, 78)
  $ok.Size = New-Object System.Drawing.Size(76, 26)
  $dlg.Controls.Add($ok)
  $dlg.AcceptButton = $ok

  $cancel = New-Object System.Windows.Forms.Button
  $cancel.Text = 'Cancel'
  $cancel.DialogResult = 'Cancel'
  $cancel.Location = New-Object System.Drawing.Point(334, 78)
  $cancel.Size = New-Object System.Drawing.Size(76, 26)
  $dlg.Controls.Add($cancel)
  $dlg.CancelButton = $cancel

  if ($dlg.ShowDialog($form) -eq 'OK') { return $tb.Text.Trim() }
  return $null
}

# --- Events ---
$cmbProfile.Add_SelectedIndexChanged({
  if ($script:loadingUi) { return }
  if ($cmbProfile.SelectedIndex -le 0) {
    Load-TargetIntoUi '__MACHINE__'
  } else {
    $u = $script:userEntries[$cmbProfile.SelectedIndex - 1]
    Load-TargetIntoUi $u.Sid
  }
})

$chkOverrideExtList.Add_CheckedChanged({
  if ($script:loadingUi) { return }
  Refresh-ExtListEnabled
})

$btnAddExt.Add_Click({
  try {
    $raw = $txtAddExt.Text.Trim()
    if (-not $raw) { return }
    $ids = @(Pear-NormalizeExtensionIds @($raw))
    $added = 0
    foreach ($id in $ids) {
      if (-not $lstExtIds.Items.Contains($id)) {
        [void]$lstExtIds.Items.Add($id)
        $added++
      }
    }
    $txtAddExt.Text = ''
    $statusLabel.Text = "Added $added extension ID(s). Click Save & Apply to commit."
  } catch {
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Invalid Extension ID', 'OK', 'Warning') | Out-Null
  }
})

$btnRemoveExt.Add_Click({
  $sel = @($lstExtIds.SelectedItems)
  foreach ($item in $sel) { $lstExtIds.Items.Remove($item) }
  $statusLabel.Text = "Removed $($sel.Count) extension ID(s). Click Save & Apply to commit."
})

$btnClearExt.Add_Click({
  $lstExtIds.Items.Clear()
  $statusLabel.Text = 'Cleared extension ID list. Click Save & Apply to commit.'
})

$btnAddSid.Add_Click({
  $inp = Prompt-InputBox 'Add User or SID' 'Enter a Windows username (e.g. bob) or SID (S-1-5-21-...):'
  if (-not $inp) { return }
  try {
    $resolved = Pear-ResolveUserTarget $inp
    Pear-SaveUserOverrides $resolved.Sid (Pear-GetUserOverrides $resolved.Sid)
    if (-not (Test-Path -LiteralPath (Join-Path $PEAR_USERS_REG $resolved.Sid))) {
      New-Item -Path (Join-Path $PEAR_USERS_REG $resolved.Sid) -Force | Out-Null
    }
    Refresh-ProfileDropdown $resolved.Sid
    Load-TargetIntoUi $resolved.Sid
    $statusLabel.Text = "Selected user $($resolved.Name) ($($resolved.Sid))."
  } catch {
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'User Lookup Failed', 'OK', 'Error') | Out-Null
  }
})

$btnSave.Add_Click({
  try {
    $ids = @()
    foreach ($item in $lstExtIds.Items) { $ids += [string]$item }
    $ids = @(Pear-NormalizeExtensionIds $ids)

    if ($script:currentTarget -eq '__MACHINE__') {
      $cfg = [ordered]@{
        ExtensionPolicyMode = if ($cmbExtMode.SelectedIndex -eq 1) { 'unlocked' } else { 'locked' }
        AllowedExtensions = $ids
        ProcessIsolationEnabled = if ($secCombos['iso'].SelectedIndex -eq 0) { 1 } else { 0 }
        DedicatedIdentityEnabled = if ($secCombos['t2'].SelectedIndex -eq 0) { 1 } else { 0 }
        AllowUnsafeFlags = if ($secCombos['unsafe'].SelectedIndex -eq 1) { 1 } else { 0 }
        ProxyMode = if ($secCombos['proxy'].SelectedIndex -eq 1) { 'system' } else { 'direct' }
        AllowDowngrade = if ($cmbDowngrade.SelectedIndex -eq 1) { 1 } else { 0 }
        BaseUrl = $txtBaseUrl.Text.Trim()
      }
      Pear-ApplyMachineConfig $cfg -InvokeTier2Helper
      $statusLabel.Text = 'Saved Machine Default and updated HKLM:\SOFTWARE\Policies\Chromium. Restart Pearmium or reload chrome://policy.'
    } else {
      $ov = [ordered]@{}
      if ($cmbExtMode.SelectedIndex -eq 1) { $ov['ExtensionPolicyMode'] = 'locked' }
      elseif ($cmbExtMode.SelectedIndex -eq 2) { $ov['ExtensionPolicyMode'] = 'unlocked' }

      if ($chkOverrideExtList.Checked) { $ov['AllowedExtensions'] = $ids }

      if ($secCombos['iso'].SelectedIndex -eq 1) { $ov['ProcessIsolationEnabled'] = 1 }
      elseif ($secCombos['iso'].SelectedIndex -eq 2) { $ov['ProcessIsolationEnabled'] = 0 }

      if ($secCombos['t2'].SelectedIndex -eq 1) { $ov['DedicatedIdentityEnabled'] = 1 }
      elseif ($secCombos['t2'].SelectedIndex -eq 2) { $ov['DedicatedIdentityEnabled'] = 0 }

      if ($secCombos['unsafe'].SelectedIndex -eq 1) { $ov['AllowUnsafeFlags'] = 0 }
      elseif ($secCombos['unsafe'].SelectedIndex -eq 2) { $ov['AllowUnsafeFlags'] = 1 }

      if ($secCombos['proxy'].SelectedIndex -eq 1) { $ov['ProxyMode'] = 'direct' }
      elseif ($secCombos['proxy'].SelectedIndex -eq 2) { $ov['ProxyMode'] = 'system' }

      Pear-SaveUserOverrides $script:currentTarget $ov
      $statusLabel.Text = "Saved $($ov.Count) override(s) for $script:currentTarget."
    }
    Refresh-ProfileDropdown $script:currentTarget
    Load-TargetIntoUi $script:currentTarget
  } catch {
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Save Failed', 'OK', 'Error') | Out-Null
  }
})

$btnApplyThisUser.Add_Click({
  if ($script:currentTarget -eq '__MACHINE__') { return }
  try {
    $eff = Pear-GetEffectiveConfig $script:currentTarget
    Pear-ApplyMachineConfig $eff -InvokeTier2Helper
    Refresh-OverviewAndDiag
    $statusLabel.Text = "Activated effective config for $script:currentTarget into HKLM policies."
  } catch {
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Activation Failed', 'OK', 'Error') | Out-Null
  }
})

$btnRefresh.Add_Click({
  Refresh-ProfileDropdown $script:currentTarget
  Load-TargetIntoUi $script:currentTarget
  $statusLabel.Text = 'Refreshed from registry.'
})

$btnExport.Add_Click({
  $sfd = New-Object System.Windows.Forms.SaveFileDialog
  $sfd.Filter = 'JSON files (*.json)|*.json|All files (*.*)|*.*'
  $sfd.FileName = 'pearmium-config.json'
  if ($sfd.ShowDialog($form) -eq 'OK') {
    try {
      Pear-ExportAllConfig $sfd.FileName
      $statusLabel.Text = "Exported configuration to $($sfd.FileName)."
    } catch {
      [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Export Failed', 'OK', 'Error') | Out-Null
    }
  }
})

$btnImport.Add_Click({
  $ofd = New-Object System.Windows.Forms.OpenFileDialog
  $ofd.Filter = 'JSON files (*.json)|*.json|All files (*.*)|*.*'
  if ($ofd.ShowDialog($form) -eq 'OK') {
    try {
      Pear-ImportAllConfig $ofd.FileName
      Refresh-ProfileDropdown '__MACHINE__'
      Load-TargetIntoUi '__MACHINE__'
      $statusLabel.Text = "Imported configuration from $($ofd.FileName)."
    } catch {
      [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Import Failed', 'OK', 'Error') | Out-Null
    }
  }
})

$btnRegBrowser.Add_Click({
  try {
    $inst = Pear-GetInstallScript
    if (-not $inst) { throw 'install.ps1 not found.' }
    & $PEAR_PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inst -RegisterBrowser -NoPause | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "install.ps1 -RegisterBrowser exited $LASTEXITCODE." }
    Refresh-OverviewAndDiag
    $statusLabel.Text = 'Registered Pearmium with Windows Default Apps.'
  } catch {
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Register Failed', 'OK', 'Error') | Out-Null
  }
})

$btnRepairPol.Add_Click({
  try {
    $inst = Pear-GetInstallScript
    if (-not $inst) { throw 'install.ps1 not found.' }
    & $PEAR_PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $inst -EnsurePolicies -NoPause | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "install.ps1 -EnsurePolicies exited $LASTEXITCODE." }
    Refresh-OverviewAndDiag
    $statusLabel.Text = 'Repaired HKLM hardening policies.'
  } catch {
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Repair Failed', 'OK', 'Error') | Out-Null
  }
})

$btnOpenPolicy.Add_Click({
  $exe = Join-Path $PEAR_APP 'chrome.exe'
  if (Test-Path -LiteralPath $exe) {
    Start-Process -FilePath $exe -ArgumentList 'chrome://policy'
  } else {
    [System.Windows.Forms.MessageBox]::Show("chrome.exe not found at $exe.", 'Not Installed', 'OK', 'Warning') | Out-Null
  }
})

$btnEditSelected.Add_Click({
  if ($lvUsers.SelectedItems.Count -eq 0) { return }
  $key = [string]$lvUsers.SelectedItems[0].Tag
  Refresh-ProfileDropdown $key
  Load-TargetIntoUi $key
  $tabs.SelectedTab = $tabExt
})

$btnActivateSelected.Add_Click({
  if ($lvUsers.SelectedItems.Count -eq 0) { return }
  $key = [string]$lvUsers.SelectedItems[0].Tag
  if ($key -eq '__MACHINE__') {
    $statusLabel.Text = 'Machine Default is already the base configuration.'
    return
  }
  try {
    $eff = Pear-GetEffectiveConfig $key
    Pear-ApplyMachineConfig $eff -InvokeTier2Helper
    Refresh-OverviewAndDiag
    $statusLabel.Text = "Activated effective config for $key into HKLM policies."
  } catch {
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Activation Failed', 'OK', 'Error') | Out-Null
  }
})

$btnCopyToUser.Add_Click({
  if ($lvUsers.SelectedItems.Count -eq 0) { return }
  $srcKey = [string]$lvUsers.SelectedItems[0].Tag
  $inp = Prompt-InputBox 'Copy Config To User' 'Enter destination username or SID:'
  if (-not $inp) { return }
  try {
    $dst = Pear-ResolveUserTarget $inp
    if ($srcKey -eq '__MACHINE__') {
      $m = Pear-GetMachineConfig
      $ov = [ordered]@{
        ExtensionPolicyMode = $m['ExtensionPolicyMode']
        AllowedExtensions = @($m['AllowedExtensions'])
        ProcessIsolationEnabled = $m['ProcessIsolationEnabled']
        DedicatedIdentityEnabled = $m['DedicatedIdentityEnabled']
        AllowUnsafeFlags = $m['AllowUnsafeFlags']
        ProxyMode = $m['ProxyMode']
      }
    } else {
      $ov = Pear-GetUserOverrides $srcKey
    }
    Pear-SaveUserOverrides $dst.Sid $ov
    Refresh-ProfileDropdown $dst.Sid
    Load-TargetIntoUi $dst.Sid
    $statusLabel.Text = "Copied configuration to $($dst.Name) ($($dst.Sid))."
  } catch {
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Copy Failed', 'OK', 'Error') | Out-Null
  }
})

$btnResetUser.Add_Click({
  if ($lvUsers.SelectedItems.Count -eq 0) { return }
  $key = [string]$lvUsers.SelectedItems[0].Tag
  if ($key -eq '__MACHINE__') { return }
  $ans = [System.Windows.Forms.MessageBox]::Show("Remove all overrides for $key so it inherits Machine Default?", 'Reset User Overrides', 'YesNo', 'Question')
  if ($ans -ne 'Yes') { return }
  try {
    Pear-SaveUserOverrides $key ([ordered]@{})
    Refresh-ProfileDropdown $key
    Load-TargetIntoUi $key
    $statusLabel.Text = "Reset $key to inherit all Machine Default settings."
  } catch {
    [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Reset Failed', 'OK', 'Error') | Out-Null
  }
})

$btnClose.Add_Click({ $form.Close() })

Refresh-ProfileDropdown '__MACHINE__'
Load-TargetIntoUi '__MACHINE__'
[void]$form.ShowDialog()
