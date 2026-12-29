# Logged-on user toast/Restart & Update front end for windows/pear-updater.ps1 (PowerShell 5.1 ASCII).
param(
  [string]$Action = 'check'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$PEAR_AUMID = 'Pearmium.Updater'
$PEAR_APP = Join-Path $env:ProgramFiles 'Pearmium\Application'
$PEAR_EXE = Join-Path $PEAR_APP 'chrome.exe'
$PEAR_STATE = Join-Path $env:ProgramData 'Pearmium\state.json'
$PEAR_SYSLOG = Join-Path $env:ProgramData 'Pearmium\updater.log'
$PEAR_HKCU = 'HKCU:\Software\Pearmium\Notifier'
$PEAR_TASK_PATH = '\Pearmium\'
$PEAR_TASK = 'Pearmium Updater'
$PEAR_REMIND_SECS = 86400
$PEAR_CONTACT_STALE_DAYS = 3

function Pear-Get([string]$name) {
  try { return [string](Get-ItemProperty -LiteralPath $PEAR_HKCU -Name $name -ErrorAction Stop).$name } catch { return '' }
}
function Pear-Set([string]$name, [string]$value) {
  if (-not (Test-Path -LiteralPath $PEAR_HKCU)) { New-Item -Path $PEAR_HKCU -Force | Out-Null }
  Set-ItemProperty -LiteralPath $PEAR_HKCU -Name $name -Value $value
}
function Pear-Epoch { [int64]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) }
function Pear-Age([object]$iso) {
  if (-not $iso) { return [double]::MaxValue }
  try {
    $t = [DateTime]::Parse([string]$iso, [Globalization.CultureInfo]::InvariantCulture,
                           [Globalization.DateTimeStyles]::RoundtripKind)
    return ([DateTime]::UtcNow - $t.ToUniversalTime()).TotalSeconds
  } catch { return [double]::MaxValue }
}

function Pear-ReadState {
  $s = @{}
  try {
    $o = Get-Content -LiteralPath $PEAR_STATE -Raw | ConvertFrom-Json
    foreach ($p in $o.PSObject.Properties) { $s[$p.Name] = $p.Value }
  } catch { }
  return $s
}
function Pear-S([hashtable]$s, [string]$k) { if ($s.ContainsKey($k) -and $null -ne $s[$k]) { return $s[$k] } return $null }

# ------------------------------------------------------------ registration
function Pear-Register {
  # Our own AppUserModelID for unpackaged toasts, with a display name and icon.
  $k = "HKCU:\Software\Classes\AppUserModelId\$PEAR_AUMID"
  if (-not (Test-Path -LiteralPath $k)) { New-Item -Path $k -Force | Out-Null }
  Set-ItemProperty -LiteralPath $k -Name DisplayName -Value 'Pearmium Updater'
  $icon = Join-Path $env:LOCALAPPDATA 'Pearmium\updater-icon.png'
  $needIcon = -not (Test-Path -LiteralPath $icon)
  if (-not $needIcon -and (Test-Path -LiteralPath $PEAR_EXE)) {
    try {
      $needIcon = (Get-Item -LiteralPath $PEAR_EXE).LastWriteTimeUtc -gt (Get-Item -LiteralPath $icon).LastWriteTimeUtc
    } catch { }
  }
  if ($needIcon -and (Test-Path -LiteralPath $PEAR_EXE)) {
    try {
      Add-Type -AssemblyName System.Drawing
      New-Item -ItemType Directory -Path (Split-Path $icon) -Force | Out-Null
      [System.Drawing.Icon]::ExtractAssociatedIcon($PEAR_EXE).ToBitmap().Save($icon, [System.Drawing.Imaging.ImageFormat]::Png)
    } catch { }
  }
  if (Test-Path -LiteralPath $icon) { Set-ItemProperty -LiteralPath $k -Name IconUri -Value $icon }

  # pearmium-update: is registered in HKLM by install.ps1 so standard-user
  # malware cannot replace the machine protocol handler. Warn if an unexpected
  # HKCU override shadows it.
  $hkcuProto = 'HKCU:\Software\Classes\pearmium-update'
  if (Test-Path -LiteralPath $hkcuProto) {
    $launch = Join-Path $env:ProgramFiles 'Pearmium\Updater\pear-launch.exe'
    $wantCmd = '"{0}" "%1"' -f $launch
    $gotCmd = ''
    try { $gotCmd = [string](Get-ItemProperty -LiteralPath "$hkcuProto\shell\open\command" -Name '(default)' -ErrorAction Stop).'(default)' } catch { }
    if ($gotCmd -ne $wantCmd) {
      Add-Content -LiteralPath (Join-Path $env:LOCALAPPDATA 'Pearmium\notifier.log') -Encoding ASCII `
        -Value ('{0} WARN: unexpected HKCU pearmium-update override detected: {1}' -f (Get-Date -Format o), $gotCmd) -ErrorAction SilentlyContinue
    }
  }
}

function Pear-RandomHex([int]$numBytes) {
  $buf = New-Object byte[] $numBytes
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try { $rng.GetBytes($buf) } finally { $rng.Dispose() }
  return ([BitConverter]::ToString($buf) -replace '-', '').ToLowerInvariant()
}

# ------------------------------------------------------------------ toasts
function Pear-Esc([string]$s) { [Security.SecurityElement]::Escape($s) }

function Pear-Toast([string]$title, [string]$body, [string]$tag, [string]$buttonsXml = '') {
  # Escape all text before XML template interpolation (body may contain server-supplied strings).
  $xml = '<toast scenario="reminder"><visual><binding template="ToastGeneric"><text>' + (Pear-Esc $title) +
         '</text><text>' + (Pear-Esc $body) + '</text></binding></visual>'
  if ($buttonsXml) { $xml += '<actions>' + $buttonsXml + '</actions>' } else { $xml = $xml.Replace(' scenario="reminder"', '') }
  $xml += '</toast>'
  try {
    [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
    $doc = New-Object Windows.Data.Xml.Dom.XmlDocument
    $doc.LoadXml($xml)
    $t = New-Object Windows.UI.Notifications.ToastNotification $doc
    # One tag per kind: update-ready, installed and failed replace each other
    # rather than stacking.
    $t.Tag = $tag; $t.Group = 'pearmium'
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($PEAR_AUMID).Show($t)
  } catch {
    $logDir = Join-Path $env:LOCALAPPDATA 'Pearmium'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force -ErrorAction SilentlyContinue | Out-Null }
    Add-Content -LiteralPath (Join-Path $logDir 'notifier.log') -Encoding ASCII `
      -Value ('{0} toast failed: {1}' -f (Get-Date -Format o), $_.Exception.Message) -ErrorAction SilentlyContinue
  }
}

function Pear-Due([string]$marker, [string]$key, [int]$every) {
  # True when this key has not been announced, or was announced >= $every ago.
  # $every = 0 means once per key, ever.
  $m = Pear-Get $marker
  $parts = $m.Split("`t")
  $now = Pear-Epoch
  if ($parts.Count -eq 2 -and $parts[0] -eq $key) {
    if ($every -eq 0) { return $false }
    $at = 0L
    # Clamp tampered future timestamps so HKCU poisoning cannot silence toasts.
    if ([int64]::TryParse($parts[1], [ref]$at) -and $at -le $now -and ($now - $at) -lt $every) { return $false }
  }
  Pear-Set $marker ("{0}`t{1}" -f $key, $now)
  return $true
}

# ------------------------------------------------------------------- check
function Pear-Check {
  Pear-Register
  $s = Pear-ReadState
  if ($s.Count -eq 0) { return }
  $state = [string](Pear-S $s 'state')
  $staged = [string](Pear-S $s 'staged')

  if ($state -eq 'update-ready' -and $staged) {
    if (Pear-Due 'last-ready' $staged $PEAR_REMIND_SECS) {
      $nonce = Pear-RandomHex 16
      Pear-Set 'restart-nonce' $nonce
      $btn = '<action content="Restart &amp; Update" activationType="protocol" arguments="pearmium-update:restart?n=' + $nonce + '"/>' +
             '<action content="Later" activationType="system" arguments="dismiss"/>'
      Pear-Toast "Pearmium $staged is ready" 'Restart Pearmium to finish updating. Your windows and tabs come back.' 'update' $btn
    }
  } elseif ($state -eq 'installed') {
    $v = [string](Pear-S $s 'installed')
    if (Pear-Due 'last-installed' $v 0) { Pear-Toast "Pearmium updated to $v" 'You are on the latest version.' 'update' }
  } elseif ($state -eq 'failed') {
    $f = Pear-S $s 'failure'
    if ($f -and (Pear-Due 'last-failed' ("{0}|{1}" -f $f.version, $f.reason) $PEAR_REMIND_SECS)) {
      Pear-Toast 'Pearmium could not update' ([string]$f.reason) 'problem'
    }
  } elseif ($state -eq 'downgrade-refused') {
    $k = "{0}<{1}" -f (Pear-S $s 'available'), (Pear-S $s 'installed')
    if (Pear-Due 'last-downgrade' $k $PEAR_REMIND_SECS) {
      Pear-Toast 'Pearmium refused an older version' ("The update server offers {0}, older than the installed {1}. Nothing was changed." -f (Pear-S $s 'available'), (Pear-S $s 'installed')) 'problem'
    }
  }

  # The client-side twin of the box heartbeat: the updater RUNS but cannot reach
  # the server. A TLS hairpin or a dead VPN looks like "will retry" forever.
  $checked = Pear-S $s 'checked_at'; $contact = Pear-S $s 'contact_at'
  if ((Pear-Age $checked) -lt 7200 -and (Pear-Age $contact) -gt ($PEAR_CONTACT_STALE_DAYS * 86400)) {
    if (Pear-Due 'last-contact' 'stale' $PEAR_REMIND_SECS) {
      Pear-Toast 'Pearmium cannot check for updates' ("No contact with the update server for over {0} days: {1}" -f $PEAR_CONTACT_STALE_DAYS, (Pear-S $s 'last_error')) 'contact'
    }
  }

  $box = Pear-S $s 'box'
  if ($box) {
    if ($box.failed -and (Pear-Due 'last-box' ("{0}|{1}" -f $box.version, $box.reason) $PEAR_REMIND_SECS)) {
      Pear-Toast "Pearmium $($box.version) failed to build" ([string]$box.reason) 'box'
    } elseif ($box.stale -and (Pear-Due 'last-box' 'stale' $PEAR_REMIND_SECS)) {
      Pear-Toast 'Pearmium builds have stopped' 'The build server has not run in over 10 days. Security updates may be missing.' 'box'
    }
  }
}

# ---------------------------------------------------------- restart & update
function Pear-ProcessImagePath([uint32]$procId) {
  # WMI ExecutablePath and Get-Process.Path return empty for --isolated processes
  # from a non-elevated caller because their process DACL denies VM_READ;
  # PROCESS_QUERY_LIMITED_INFORMATION (0x1000) + QueryFullProcessImageNameW succeeds.
  if (-not ('PearProcPath' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class PearProcPath {
  [DllImport("kernel32.dll", SetLastError = true)]
  private static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  private static extern bool QueryFullProcessImageNameW(IntPtr h, uint flags, StringBuilder buf, ref uint size);
  [DllImport("kernel32.dll")]
  private static extern bool CloseHandle(IntPtr h);
  public static string Get(uint pid) {
    IntPtr h = OpenProcess(0x1000u, false, pid);
    if (h == IntPtr.Zero) return null;
    try {
      var sb = new StringBuilder(1024);
      uint sz = (uint)sb.Capacity;
      return QueryFullProcessImageNameW(h, 0, sb, ref sz) ? sb.ToString() : null;
    } finally { CloseHandle(h); }
  }
}
'@
  }
  return [PearProcPath]::Get($procId)
}

function Pear-Browser {
  # Match every chrome.exe under our install, including --isolated processes whose
  # WMI ExecutablePath/CommandLine are hidden from non-elevated callers.
  $prefix = $PEAR_APP + '\'
  @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" -ErrorAction SilentlyContinue | Where-Object {
      $ep = $_.ExecutablePath
      if (-not $ep) { $ep = Pear-ProcessImagePath ([uint32]$_.ProcessId) }
      $ep -and $ep.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    })
}

function Pear-DrainUpdaterLog([long]$offset) {
  if (-not (Test-Path -LiteralPath $PEAR_SYSLOG)) { return $offset }
  try {
    $len = (Get-Item -LiteralPath $PEAR_SYSLOG).Length
    if ($len -lt $offset) { $offset = 0L }
    if ($len -le $offset) { return $offset }
    $fs = [IO.File]::Open($PEAR_SYSLOG, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
      [void]$fs.Seek($offset, [IO.SeekOrigin]::Begin)
      $chunkSize = [int][Math]::Min(65536L, ($len - $offset))
      $bytes = New-Object byte[] $chunkSize
      $read = $fs.Read($bytes, 0, $bytes.Length)
      if ($read -le 0) { return $offset }
      $txt = [Text.Encoding]::ASCII.GetString($bytes, 0, $read)
      $lastNl = $txt.LastIndexOf("`n")
      if ($lastNl -lt 0) { return $offset }
      $chunk = $txt.Substring(0, $lastNl + 1)
      foreach ($ln in ($chunk -split "`r?`n")) {
        if ($ln) { Write-Host ('  ' + $ln) }
      }
      return ($offset + [long]$lastNl + 1L)
    } finally {
      $fs.Dispose()
    }
  } catch { }
  return $offset
}

function Pear-Restart([string]$nonce) {
  $want = Pear-Get 'restart-nonce'
  if (-not $want -or $nonce -ne $want) { return }   # not from our notification
  Pear-Set 'restart-nonce' ''
  $s = Pear-ReadState
  $staged = [string](Pear-S $s 'staged')
  if ((Pear-S $s 'state') -ne 'update-ready' -or -not $staged) { return }

  # Hand off to a visible console window so the user sees live updater progress and logs.
  $uiToken = Pear-RandomHex 16
  Pear-Set 'ui-token' $uiToken
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $quoteArg = {
    param([string]$v)
    if ($v -match '[\r\n\0]') { throw 'invalid control character in argument' }
    $esc = [regex]::Replace($v, '(\\+)"', '$1$1\"')
    $esc = [regex]::Replace($esc, '(?<!\\)"', '\"')
    $esc = [regex]::Replace($esc, '(\\+)$', '$1$1')
    return ('"{0}"' -f $esc)
  }
  Start-Process -FilePath $ps -WindowStyle Normal -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (& $quoteArg $PSCommandPath), '-Action', ('install-ui:' + $uiToken)
  ) | Out-Null
}

function Pear-InstallUi([string]$uiToken) {
  $want = Pear-Get 'ui-token'
  if (-not $want -or $uiToken -ne $want) { return }
  Pear-Set 'ui-token' ''
  Pear-RunInstallUi
}

function Pear-RunInstallUi {
  $s = Pear-ReadState
  $staged = [string](Pear-S $s 'staged')
  if ((Pear-S $s 'state') -ne 'update-ready' -or -not $staged) { return }

  try { $Host.UI.RawUI.WindowTitle = "Pearmium Updater - Installing $staged" } catch { }
  Write-Host "============================================================"
  Write-Host "Pearmium Updater: installing version $staged"
  Write-Host "============================================================"

  # 1. Close politely via WM_CLOSE (never /F) so profile/downloads flush cleanly.
  Write-Host '[1/3] Closing Pearmium cleanly...'
  $all = @(Pear-Browser)
  $isoPids = @{}
  foreach ($p in $all) { if (-not $p.CommandLine) { $isoPids[[int]$p.ProcessId] = $true } }
  $main = @($all | Where-Object {
      if ($_.CommandLine) { $_.CommandLine -notmatch '--type=' }
      else { -not $isoPids.ContainsKey([int]$_.ParentProcessId) }
    })
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
    foreach ($m in $main) { & $taskkill /PID $m.ProcessId 2>&1 | Out-Null }
  } finally {
    $ErrorActionPreference = $prevEap
  }
  $deadline = (Get-Date).AddSeconds(90)
  $announcedSlow = $false
  while (@(Pear-Browser).Count -gt 0 -and (Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 1
    if (-not $announcedSlow -and $deadline.AddSeconds(-82) -lt (Get-Date)) {
      Write-Host '  Waiting for Pearmium windows/background processes to exit...'
      $announcedSlow = $true
    }
  }
  if (@(Pear-Browser).Count -gt 0) {
    Write-Host '  Pearmium is still open (open dialog or background app). Close it to proceed...'
    Pear-Toast 'Quit Pearmium to finish updating' 'Pearmium did not close (an open dialog, or it keeps running in the background). The update installs as soon as it is closed.' 'update'
    $deadline = (Get-Date).AddMinutes(10)
    while (@(Pear-Browser).Count -gt 0 -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
    if (@(Pear-Browser).Count -gt 0) {
      Write-Host '[FAILED] Timed out waiting for Pearmium to close.'
      if ([Environment]::UserInteractive) { Write-Host ''; Read-Host 'Press Enter to close' | Out-Null }
      return
    }
  }

  # 2. Ask the SYSTEM task to install and stream updater.log in real time.
  $logOffset = 0L
  if (Test-Path -LiteralPath $PEAR_SYSLOG) { $logOffset = (Get-Item -LiteralPath $PEAR_SYSLOG).Length }
  $before = Pear-S (Pear-ReadState) 'updated_at'
  Write-Host '[2/3] Starting SYSTEM updater task and streaming updater.log...'
  try { Start-ScheduledTask -TaskPath $PEAR_TASK_PATH -TaskName $PEAR_TASK } catch {
    Write-Host "[FAILED] Could not start updater task: $($_.Exception.Message)"
    Pear-Toast 'Pearmium could not start its updater' $_.Exception.Message 'problem'
    if ([Environment]::UserInteractive) { Write-Host ''; Read-Host 'Press Enter to close' | Out-Null }
    return
  }
  $deadline = (Get-Date).AddMinutes(15)
  $lastPoke = Get-Date
  $s = Pear-ReadState
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 300
    $logOffset = Pear-DrainUpdaterLog $logOffset
    $s = Pear-ReadState
    if ((Pear-S $s 'updated_at') -ne $before -and (Pear-S $s 'state') -ne 'update-ready') { break }
    if (((Get-Date) - $lastPoke).TotalSeconds -ge 5 -and (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) {
      $lastPoke = Get-Date
      try {
        $t = Get-ScheduledTask -TaskPath $PEAR_TASK_PATH -TaskName $PEAR_TASK -ErrorAction SilentlyContinue
        if ($t -and $t.State -ne 'Running' -and (Pear-S $s 'state') -eq 'update-ready') {
          Write-Host '  Starting Pearmium Updater task...'
          Start-ScheduledTask -TaskPath $PEAR_TASK_PATH -TaskName $PEAR_TASK
        }
      } catch { }
    }
  }
  $logOffset = Pear-DrainUpdaterLog $logOffset

  # 3. Always reopen Pearmium after shutdown even if the update failed.
  Write-Host '[3/3] Relaunching Pearmium...'
  if (Test-Path -LiteralPath $PEAR_EXE) { Start-Process -FilePath $PEAR_EXE -ArgumentList '--restore-last-session' }
  if ((Pear-S $s 'state') -eq 'installed') {
    $v = Pear-S $s 'installed'
    Write-Host "[OK] Pearmium updated to $v."
    Pear-Set 'last-installed' ("{0}`t{1}" -f $v, (Pear-Epoch))
    Pear-Toast "Pearmium updated to $v" 'You are on the latest version.' 'update'
    Start-Sleep -Seconds 2
  } else {
    $f = Pear-S $s 'failure'
    $why = if ($f) { [string]$f.reason } elseif (Pear-S $s 'last_error') { [string](Pear-S $s 'last_error') } else { 'the updater did not finish in time' }
    Write-Host "[FAILED] Restarted without updating: $why"
    Write-Host "Log file: $PEAR_SYSLOG"
    Pear-Toast 'Pearmium restarted without updating' ("The update did not install: {0}" -f $why) 'update'
    if ([Environment]::UserInteractive) { Write-Host ''; Read-Host 'Press Enter to close' | Out-Null }
  }
}

if ($Action -match '^pearmium-update:restart\?n=([0-9a-f]{32})/?$') {
  Pear-Restart $Matches[1]
} elseif ($Action -match '^install-ui:([0-9a-f]{32})$') {
  Pear-InstallUi $Matches[1]
} elseif ($Action -eq 'relaunch') {
  Pear-RunInstallUi
} elseif ($Action -eq 'check') {
  Pear-Check
}
exit 0
