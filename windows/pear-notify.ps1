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
  if (-not (Test-Path -LiteralPath $icon) -and (Test-Path -LiteralPath $PEAR_EXE)) {
    try {
      Add-Type -AssemblyName System.Drawing
      New-Item -ItemType Directory -Path (Split-Path $icon) -Force | Out-Null
      [System.Drawing.Icon]::ExtractAssociatedIcon($PEAR_EXE).ToBitmap().Save($icon, [System.Drawing.Imaging.ImageFormat]::Png)
    } catch { }
  }
  if (Test-Path -LiteralPath $icon) { Set-ItemProperty -LiteralPath $k -Name IconUri -Value $icon }

  # pearmium-update: is what a notification button activates. Any web page can
  # open a protocol URL too, so the restart action demands a one-time nonce that
  # only a notification we posted carries.
  $c = 'HKCU:\Software\Classes\pearmium-update'
  if (-not (Test-Path -LiteralPath "$c\shell\open\command")) { New-Item -Path "$c\shell\open\command" -Force | Out-Null }
  Set-ItemProperty -LiteralPath $c -Name '(default)' -Value 'URL:Pearmium Updater'
  Set-ItemProperty -LiteralPath $c -Name 'URL Protocol' -Value ''
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $me = Join-Path $env:ProgramFiles 'Pearmium\Updater\pear-notify.ps1'
  Set-ItemProperty -LiteralPath "$c\shell\open\command" -Name '(default)' `
    -Value ('"{0}" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{1}" -Action "%1"' -f $ps, $me)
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
    Add-Content -LiteralPath (Join-Path $env:LOCALAPPDATA 'Pearmium\notifier.log') -Encoding ASCII `
      -Value ('{0} toast failed: {1}' -f (Get-Date -Format o), $_.Exception.Message) -ErrorAction SilentlyContinue
  }
}

function Pear-Due([string]$marker, [string]$key, [int]$every) {
  # True when this key has not been announced, or was announced >= $every ago.
  # $every = 0 means once per key, ever.
  $m = Pear-Get $marker
  $parts = $m.Split("`t")
  if ($parts.Count -eq 2 -and $parts[0] -eq $key) {
    if ($every -eq 0) { return $false }
    $at = 0L
    if ([int64]::TryParse($parts[1], [ref]$at) -and (Pear-Epoch) - $at -lt $every) { return $false }
  }
  Pear-Set $marker ("{0}`t{1}" -f $key, (Pear-Epoch))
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
      $nonce = -join ((1..16) | ForEach-Object { '{0:x2}' -f (Get-Random -Maximum 256) })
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
function Pear-Browser {
  # The browser process is the chrome.exe under our install with no --type=.
  $prefix = $PEAR_APP + '\'
  @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" -ErrorAction SilentlyContinue | Where-Object {
      $_.ExecutablePath -and $_.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    })
}

function Pear-Restart([string]$nonce) {
  $want = Pear-Get 'restart-nonce'
  if (-not $want -or $nonce -ne $want) { return }   # not from our notification
  Pear-Set 'restart-nonce' ''
  $s = Pear-ReadState
  $staged = [string](Pear-S $s 'staged')
  if ((Pear-S $s 'state') -ne 'update-ready' -or -not $staged) { return }

  # 1. Close politely via WM_CLOSE (never /F) so profile/downloads flush cleanly.
  $main = @(Pear-Browser | Where-Object { $_.CommandLine -notmatch '--type=' })
  foreach ($m in $main) { & taskkill.exe /PID $m.ProcessId | Out-Null }
  $deadline = (Get-Date).AddSeconds(90)
  while (@(Pear-Browser).Count -gt 0 -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 1 }
  if (@(Pear-Browser).Count -gt 0) {
    Pear-Toast 'Quit Pearmium to finish updating' 'Pearmium did not close (an open dialog, or it keeps running in the background). The update installs as soon as it is closed.' 'update'
    $deadline = (Get-Date).AddMinutes(10)
    while (@(Pear-Browser).Count -gt 0 -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
    if (@(Pear-Browser).Count -gt 0) { return }
  }

  # 2. Ask the SYSTEM task to install. The task grants Authenticated Users
  #    read+execute, so a user can START it; what it runs is fixed.
  $before = Pear-S (Pear-ReadState) 'updated_at'
  try { Start-ScheduledTask -TaskPath $PEAR_TASK_PATH -TaskName $PEAR_TASK } catch {
    Pear-Toast 'Pearmium could not start its updater' $_.Exception.Message 'problem'
  }
  $deadline = (Get-Date).AddMinutes(15)
  $s = Pear-ReadState
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 2
    $s = Pear-ReadState
    if ((Pear-S $s 'updated_at') -ne $before -and (Pear-S $s 'state') -ne 'update-ready') { break }
  }

  # 3. Always reopen Pearmium after shutdown even if the update failed.
  if (Test-Path -LiteralPath $PEAR_EXE) { Start-Process -FilePath $PEAR_EXE -ArgumentList '--restore-last-session' }
  if ((Pear-S $s 'state') -eq 'installed') {
    Pear-Set 'last-installed' ("{0}`t{1}" -f (Pear-S $s 'installed'), (Pear-Epoch))
    Pear-Toast "Pearmium updated to $(Pear-S $s 'installed')" 'You are on the latest version.' 'update'
  } else {
    $f = Pear-S $s 'failure'
    $why = if ($f) { [string]$f.reason } elseif (Pear-S $s 'last_error') { [string](Pear-S $s 'last_error') } else { 'the updater did not finish in time' }
    Pear-Toast 'Pearmium restarted without updating' ("The update did not install: {0}" -f $why) 'update'
  }
}

if ($Action -match '^pearmium-update:restart\?n=([0-9a-f]{32})/?$') {
  Pear-Restart $Matches[1]
} elseif ($Action -eq 'check') {
  Pear-Check
}
exit 0
