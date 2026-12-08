# Install or -Uninstall Pearmium for Windows (admin required; keep pure ASCII for PowerShell 5.1).
# Installs updater + scheduled tasks (\Pearmium\Pearmium Updater & Notifier), then runs the updater
# so initial install and subsequent updates share the same RSA-verified path. User profiles stay untouched.
param(
  [switch]$Uninstall,
  [ValidateSet('', 'x64', 'arm64')][string]$Cpu = '',
  [string]$BaseUrl = '',
  [switch]$NoPause
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$PEAR_INSTALL = Join-Path $env:ProgramFiles 'Pearmium'
$PEAR_APP = Join-Path $PEAR_INSTALL 'Application'
$PEAR_UPD = Join-Path $PEAR_INSTALL 'Updater'
$PEAR_DATA = Join-Path $env:ProgramData 'Pearmium'
$PEAR_REG = 'HKLM:\SOFTWARE\Pearmium'
$PEAR_UNINST = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Pearmium'
$PEAR_PS = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$PEAR_LNK = @((Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Pearmium.lnk'),
              (Join-Path $env:PUBLIC 'Desktop\Pearmium.lnk'))
# SYSTEM and Administrators full; Authenticated Users read + execute, which lets
# the notifier START the updater for Restart & Update. What it runs is fixed.
$PEAR_TASK_SDDL = 'D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;AU)'

function Pear-Done([int]$rc) {
  if (-not $NoPause) { Write-Host ''; Read-Host 'Press Enter to close' | Out-Null }
  exit $rc
}

# ------------------------------------------------------------- elevation
$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
  if ($Uninstall) { $a += '-Uninstall' }
  if ($Cpu) { $a += @('-Cpu', $Cpu) }
  if ($BaseUrl) { $a += @('-BaseUrl', ('"{0}"' -f $BaseUrl)) }
  try { Start-Process -FilePath $PEAR_PS -Verb RunAs -ArgumentList $a } catch {
    Write-Host 'Pearmium needs administrator rights to install, and they were not granted.'
    Pear-Done 1
  }
  exit 0
}

function Pear-BrowserRunning {
  $prefix = $PEAR_APP + '\'
  @(Get-Process -Name chrome -ErrorAction SilentlyContinue | Where-Object {
      $pp = $null; try { $pp = $_.Path } catch { }
      $pp -and $pp.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    }).Count -gt 0
}

function Pear-X([string]$s) { [Security.SecurityElement]::Escape($s) }

function Pear-TaskXml([string]$desc, [string]$principal, [string]$triggers, [string]$arguments, [string]$limit) {
@"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Author>Pearmium</Author>
    <Description>$(Pear-X $desc)</Description>
    <SecurityDescriptor>$PEAR_TASK_SDDL</SecurityDescriptor>
  </RegistrationInfo>
  <Triggers>$triggers</Triggers>
  <Principals><Principal id="Author">$principal</Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <ExecutionTimeLimit>$limit</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$(Pear-X $PEAR_PS)</Command>
      <Arguments>$(Pear-X $arguments)</Arguments>
    </Exec>
  </Actions>
</Task>
"@
}

function Pear-RemoveTasks {
  foreach ($t in 'Pearmium Updater', 'Pearmium Notifier') {
    Unregister-ScheduledTask -TaskPath '\Pearmium\' -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue
  }
}

# -------------------------------------------------------------- uninstall
if ($Uninstall) {
  if (Pear-BrowserRunning) { Write-Host 'Close Pearmium first, then run this again.'; Pear-Done 1 }
  Set-Location $env:SystemRoot
  Pear-RemoveTasks
  foreach ($l in $PEAR_LNK) { Remove-Item -LiteralPath $l -Force -ErrorAction SilentlyContinue }
  foreach ($k in $PEAR_UNINST, $PEAR_REG) { Remove-Item -LiteralPath $k -Recurse -Force -ErrorAction SilentlyContinue }
  foreach ($d in $PEAR_INSTALL, $PEAR_DATA) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
  Write-Host 'Pearmium is uninstalled. Profiles in %LOCALAPPDATA%\Chromium\User Data were left alone.'
  Pear-Done 0
}

# ---------------------------------------------------------------- install
try {
  if (-not $Cpu) {
    $top = Split-Path -Leaf (Split-Path -Parent $PSScriptRoot)
    if ($top -match '-win-(x64|arm64)$') { $Cpu = $Matches[1] } else { $Cpu = 'x64' }
  }
  Write-Host "Installing the Pearmium updater ($Cpu)..."

  New-Item -ItemType Directory -Path $PEAR_UPD -Force | Out-Null
  foreach ($f in 'pear-updater.ps1', 'pear-notify.ps1', 'install.ps1') {
    $src = Join-Path $PSScriptRoot $f
    $dst = Join-Path $PEAR_UPD $f
    if ($src -ne $dst) { Copy-Item -LiteralPath $src -Destination $dst -Force }
    Unblock-File -LiteralPath $dst
  }

  if (-not (Test-Path -LiteralPath $PEAR_REG)) { New-Item -Path $PEAR_REG -Force | Out-Null }
  Set-ItemProperty -LiteralPath $PEAR_REG -Name Cpu -Value $Cpu
  if ($BaseUrl) { Set-ItemProperty -LiteralPath $PEAR_REG -Name BaseUrl -Value $BaseUrl }

  $upd = Join-Path $PEAR_UPD 'pear-updater.ps1'
  $ntf = Join-Path $PEAR_UPD 'pear-notify.ps1'
  # No <Duration> under <Repetition>: repeat indefinitely.
  $xu = Pear-TaskXml 'Keeps Pearmium up to date. Every update is verified against the Pearmium signing key before it is installed.' `
    '<UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel>' `
    ('<BootTrigger><Delay>PT2M</Delay><Enabled>true</Enabled></BootTrigger>' +
     '<TimeTrigger><StartBoundary>2026-01-01T00:00:00</StartBoundary><Repetition><Interval>PT15M</Interval>' +
     '<StopAtDurationEnd>false</StopAtDurationEnd></Repetition><Enabled>true</Enabled></TimeTrigger>') `
    ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $upd) 'PT2H'
  $xn = Pear-TaskXml 'Tells you when a Pearmium update is ready, and restarts Pearmium to install it when you ask.' `
    '<GroupId>S-1-5-32-545</GroupId><RunLevel>LeastPrivilege</RunLevel>' `
    ('<LogonTrigger><Enabled>true</Enabled></LogonTrigger>' +
     '<TimeTrigger><StartBoundary>2026-01-01T00:00:00</StartBoundary><Repetition><Interval>PT1H</Interval>' +
     '<StopAtDurationEnd>false</StopAtDurationEnd></Repetition><Enabled>true</Enabled></TimeTrigger>') `
    ('-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Action check' -f $ntf) 'PT30M'
  Pear-RemoveTasks
  Register-ScheduledTask -TaskPath '\Pearmium\' -TaskName 'Pearmium Updater' -Xml $xu | Out-Null
  Register-ScheduledTask -TaskPath '\Pearmium\' -TaskName 'Pearmium Notifier' -Xml $xn | Out-Null
  # Applied again explicitly: whether RegisterTask honours the XML element is not
  # something to depend on.
  $svc = New-Object -ComObject Schedule.Service
  $svc.Connect()
  $svc.GetFolder('\Pearmium').GetTask('Pearmium Updater').SetSecurityDescriptor($PEAR_TASK_SDDL, 0)

  Write-Host 'Downloading and verifying Pearmium (about 200 MB)...'
  & $PEAR_PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $upd -Force -Trigger install | Out-Host
  $rc = $LASTEXITCODE
  $state = $null
  try { $state = Get-Content -LiteralPath (Join-Path $PEAR_DATA 'state.json') -Raw | ConvertFrom-Json } catch { }

  if (Test-Path -LiteralPath (Join-Path $PEAR_APP 'chrome.exe')) {
    $sh = New-Object -ComObject WScript.Shell
    foreach ($l in $PEAR_LNK) {
      $s = $sh.CreateShortcut($l)
      $s.TargetPath = Join-Path $PEAR_APP 'chrome.exe'
      $s.WorkingDirectory = $PEAR_APP
      $s.Description = 'Pearmium'
      $s.Save()
    }
    if (-not (Test-Path -LiteralPath $PEAR_UNINST)) { New-Item -Path $PEAR_UNINST -Force | Out-Null }
    $v = (Get-Item -LiteralPath (Join-Path $PEAR_APP 'chrome.exe')).VersionInfo.FileVersion
    $props = @{
      DisplayName = 'Pearmium'; DisplayVersion = $v; Publisher = 'Pearmium'
      DisplayIcon = (Join-Path $PEAR_APP 'chrome.exe'); InstallLocation = $PEAR_INSTALL
      UninstallString = ('"{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}" -Uninstall' -f $PEAR_PS, (Join-Path $PEAR_UPD 'install.ps1'))
    }
    foreach ($k in $props.Keys) { Set-ItemProperty -LiteralPath $PEAR_UNINST -Name $k -Value $props[$k] }
    foreach ($k in 'NoModify', 'NoRepair') { Set-ItemProperty -LiteralPath $PEAR_UNINST -Name $k -Value 1 -Type DWord }
  }
  Start-ScheduledTask -TaskPath '\Pearmium\' -TaskName 'Pearmium Notifier' -ErrorAction SilentlyContinue

  Write-Host ''
  $stName = if ($state -and $state.PSObject.Properties['state']) { $state.state } else { $null }
  if ($stName -in @('installed', 'current')) {
    Write-Host "Pearmium $($state.installed) is installed, and keeps itself up to date."
    Pear-Done 0
  } elseif ($stName -eq 'update-ready') {
    Write-Host "Pearmium $($state.staged) is downloaded and verified. Close Pearmium and it installs within 15 minutes."
    Pear-Done 0
  }
  $why = 'see C:\ProgramData\Pearmium\updater.log'
  if ($state -and $state.PSObject.Properties['failure'] -and $state.failure) { $why = $state.failure.reason }
  elseif ($state -and $state.PSObject.Properties['last_error'] -and $state.last_error) { $why = "$($state.last_error) - it retries every hour" }
  Write-Host "The updater is installed, but Pearmium itself is not yet: $why (exit $rc)"
  Pear-Done 1
} catch {
  Write-Host "INSTALL FAILED: $($_.Exception.Message)"
  Pear-Done 1
}
