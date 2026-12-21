# Live Windows test for Pear-ReplaceFile / Pear-SweepReplaced in
# windows/pear-updater.ps1. Needs a real Windows host: the whole point is that
# the destination is a RUNNING image, which no mock reproduces (a running image
# is opened deny-write but share-delete, so it can be renamed, never overwritten).
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\windows-live-replacefile-tests.ps1
#
# Mirrors production: the 'Pearmium Updater' task action IS pear-launch.exe and
# it waits on the updater script, so Updater\pear-launch.exe is always locked
# while the updater runs.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$here = Split-Path -Parent $PSCommandPath
$script = Join-Path $here '..\windows\pear-updater.ps1'
$errs = $null; $tok = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $script), [ref]$tok, [ref]$errs)
if ($errs.Count) { throw "pear-updater.ps1 does not parse: $($errs | Out-String)" }
foreach ($fn in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
  . ([scriptblock]::Create($fn.Extent.Text))
}

$passed = 0; $failed = 0
function Ok([string]$name, [bool]$cond) {
  if ($cond) { $script:passed++; Write-Host "  ok   $name" }
  else { $script:failed++; Write-Host "  FAIL $name" -ForegroundColor Red }
}

# Pear-Log writes to $PEAR_LOG; keep the test out of the real ProgramData log.
$PEAR_DATA = Join-Path $env:TEMP ('pear-rf-' + [Guid]::NewGuid().ToString('N'))
$PEAR_UPD = Join-Path $PEAR_DATA 'Updater'
$PEAR_LOG = Join-Path $PEAR_DATA 'updater.log'
New-Item -ItemType Directory -Path $PEAR_UPD -Force | Out-Null

$sys = Join-Path $env:SystemRoot 'System32'
$dst = Join-Path $PEAR_UPD 'locked-target.exe'
$src = Join-Path $PEAR_DATA 'replacement.bin'
Copy-Item -LiteralPath (Join-Path $sys 'ping.exe') -Destination $dst -Force
Copy-Item -LiteralPath (Join-Path $sys 'where.exe') -Destination $src -Force
$srcHash = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash
$proc = $null
try {
  # Run the destination so Windows maps its image and denies writes to it.
  $proc = Start-Process -FilePath $dst -ArgumentList '-t', '127.0.0.1' -PassThru -WindowStyle Hidden
  Start-Sleep -Milliseconds 700
  Ok 'target process is running' (-not $proc.HasExited)

  $overwriteFailed = $false
  try { Copy-Item -LiteralPath $src -Destination $dst -Force } catch { $overwriteFailed = $true }
  Ok 'plain Copy-Item -Force cannot overwrite a running image' $overwriteFailed

  Pear-ReplaceFile $src $dst
  Ok 'Pear-ReplaceFile replaced the running image' ((Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash -eq $srcHash)
  Ok 'replaced process is still alive' (-not $proc.HasExited)

  $aside = @(Get-ChildItem -LiteralPath $PEAR_UPD -Filter '*.pear-old-*' -File)
  Ok 'old image was kept aside while still mapped' ($aside.Count -eq 1)

  # Sweep is a no-op while the old image is still mapped, and cleans up after exit.
  Pear-SweepReplaced
  Ok 'sweep leaves a still-mapped sidecar alone' (@(Get-ChildItem -LiteralPath $PEAR_UPD -Filter '*.pear-old-*' -File).Count -eq 1)

  $proc.Kill(); [void]$proc.WaitForExit(10000); $proc = $null
  Start-Sleep -Milliseconds 300
  Pear-SweepReplaced
  Ok 'sweep removes the sidecar once nothing maps it' (@(Get-ChildItem -LiteralPath $PEAR_UPD -Filter '*.pear-old-*' -File).Count -eq 0)

  # Unlocked destination must take the plain fast path (no sidecar at all).
  Pear-ReplaceFile (Join-Path $sys 'ping.exe') $dst
  Ok 'unlocked replace leaves no sidecar' (@(Get-ChildItem -LiteralPath $PEAR_UPD -Filter '*.pear-old-*' -File).Count -eq 0)
  Ok 'unlocked replace wrote the new content' ((Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath (Join-Path $sys 'ping.exe') -Algorithm SHA256).Hash)

  # A missing source must throw and leave the destination untouched.
  $before = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash
  $threw = $false
  try { Pear-ReplaceFile (Join-Path $PEAR_DATA 'does-not-exist.bin') $dst } catch { $threw = $true }
  Ok 'missing source throws' $threw
  Ok 'missing source leaves the destination intact' ((Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash -eq $before)
} finally {
  if ($proc -and -not $proc.HasExited) { try { $proc.Kill() } catch { } }
  Remove-Item -LiteralPath $PEAR_DATA -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "passed $passed, failed $failed"
if ($failed) { exit 1 }
