# Tests for windows/pear-updater.ps1 that need no Windows: signature, field
# shapes, tree verification, version ordering. Runs under pwsh 7 on the build
# box against a REAL envelope from 21-package-win.py:
#
#   pwsh -NoProfile -File tests/windows-updater-tests.ps1 \
#     -Envelope dist-win/Pearmium-<v>-win-x64.manifest.json \
#     -Zip dist-win/Pearmium-<v>-win-x64.zip -OtherKeyPem /path/to/throwaway-key.pem
#
# What it CANNOT test, and is therefore checked on a real Windows machine:
# icacls, scheduled tasks, toasts, the protocol handler, process paths, the
# rename-based swap and rollback.
param(
  [Parameter(Mandatory)][string]$Envelope,
  [Parameter(Mandatory)][string]$Zip,
  [string]$OtherKeyPem = ''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$here = Split-Path -Parent $PSCommandPath
$script = Join-Path $here '..\windows\pear-updater.ps1'

# Load the functions and the $PEAR_* constants, but not the main body.
$errs = $null; $tok = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $script), [ref]$tok, [ref]$errs)
foreach ($f in 'pear-updater.ps1', 'pear-notify.ps1', 'install.ps1', 'bootstrap.ps1') {
  $e2 = $null; $t2 = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path $here "..\windows\$f"), [ref]$t2, [ref]$e2)
  if ($e2.Count) { throw "$f does not parse: $($e2 | Out-String)" }
}
foreach ($fn in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
  . ([scriptblock]::Create($fn.Extent.Text))
}
foreach ($st in $ast.EndBlock.Statements) {
  if ($st -is [System.Management.Automation.Language.AssignmentStatementAst] -and $st.Left.Extent.Text -like '$PEAR_*' -and $st.Extent.Text -notmatch 'Join-Path') {
    . ([scriptblock]::Create($st.Extent.Text))
  }
}
if ($PEAR_WIN_SIGNER_CERT -eq '@PEAR_WIN_SIGNER_CERT@') {
  $crtFile = @((Join-Path $here '..\signing\win\pearmium-win.crt'), (Join-Path $here '..\signing\pearmium-win.crt')) |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
  if (-not $crtFile) { throw 'no signing certificate found under signing/' }
  $PEAR_WIN_SIGNER_CERT = ((Get-Content -LiteralPath $crtFile) | Where-Object { $_ -and $_ -notmatch '^-----' }) -join ''
}

$pass = 0; $fail = 0
function Ok([string]$name, [scriptblock]$b) {
  try { & $b; $script:pass++; Write-Host "  ok    $name" }
  catch { $script:fail++; Write-Host "  FAIL  $name : $($_.Exception.Message)" }
}
function Throws([string]$name, [string]$like, [scriptblock]$b) {
  try { & $b; $script:fail++; Write-Host "  FAIL  $name : did not throw" }
  catch {
    if ($_.Exception.Message -like $like) { $script:pass++; Write-Host "  ok    $name -> $($_.Exception.Message)" }
    else { $script:fail++; Write-Host "  FAIL  $name : threw '$($_.Exception.Message)', wanted '$like'" }
  }
}

$raw = Get-Content -LiteralPath $Envelope -Raw
$envObj = $raw | ConvertFrom-Json
$payloadText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($envObj.payload))
function New-Env([string]$payload, [string]$sig = $envObj.signature, [string]$ver = $envObj.version) {
  @{ schema = 1; version = $ver; payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payload)); signature = $sig } | ConvertTo-Json
}
function Mut([scriptblock]$edit) {
  $p = $payloadText | ConvertFrom-Json
  & $edit $p
  $p
}

Write-Host '=== signature ==='
$p = $null
Ok 'genuine envelope verifies' { $script:p = Pear-VerifyEnvelope $raw }
$files = $null
Ok 'genuine payload validates' { $script:files = Pear-ValidatePayload $p 'x64'; if ($files.Count -lt 200) { throw "only $($files.Count) files" } }
Throws 'payload edited (version bumped)' '*does NOT verify*' { Pear-VerifyEnvelope (New-Env ($payloadText.Replace($envObj.version, '999.0.0.1'))) }
Throws 'payload edited (one sha256 changed)' '*does NOT verify*' {
  $m = [regex]::Match($payloadText, '"[0-9a-f]{64}"').Value
  Pear-VerifyEnvelope (New-Env ($payloadText.Replace($m, '"' + ('0' * 64) + '"')))
}
Throws 'signature truncated' '*' { Pear-VerifyEnvelope (New-Env $payloadText ($envObj.signature.Substring(0, 40))) }
Throws 'envelope version differs from payload' '*differs*' { Pear-VerifyEnvelope (New-Env $payloadText $envObj.signature '999.0.0.1') }
Throws 'not base64' '*not base64*' { Pear-VerifyEnvelope (New-Env $payloadText 'not base64!') }
Throws 'schema 2' '*schema*' { Pear-VerifyEnvelope (($raw | ConvertFrom-Json | ForEach-Object { $_.schema = 2; $_ }) | ConvertTo-Json) }
if ($OtherKeyPem) {
  Throws 'signed by a different key' '*does NOT verify*' {
    $rsa = [System.Security.Cryptography.RSA]::Create()
    $rsa.ImportFromPem((Get-Content -LiteralPath $OtherKeyPem -Raw))
    $b = [Text.Encoding]::UTF8.GetBytes($payloadText)
    $sig = $rsa.SignData($b, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    Pear-VerifyEnvelope (New-Env $payloadText ([Convert]::ToBase64String($sig)))
  }
}

Write-Host '=== field shapes ==='
Throws 'cpu arm64 offered to x64' '*cpu*' { Pear-ValidatePayload $p 'arm64' }
Throws 'platform mac' '*platform*' { Pear-ValidatePayload (Mut { param($x) $x.platform = 'mac' }) 'x64' }
Throws 'three-part version' '*not numeric*' { Pear-ValidatePayload (Mut { param($x) $x.version = '158.0.8127' }) 'x64' }
Throws 'version with a suffix' '*not numeric*' { Pear-ValidatePayload (Mut { param($x) $x.version = '158.0.8127.36-evil' }) 'x64' }
Throws 'filename traversal' '*filename*' { Pear-ValidatePayload (Mut { param($x) $x.filename = '..\..\Windows\evil.zip' }) 'x64' }
Throws 'top traversal' '*top*' { Pear-ValidatePayload (Mut { param($x) $x.top = '..' }) 'x64' }
Throws 'top with a backslash' '*top*' { Pear-ValidatePayload (Mut { param($x) $x.top = 'a\b' }) 'x64' }
Throws 'filename is not <top>.zip' '*<top>.zip*' { Pear-ValidatePayload (Mut { param($x) $x.filename = 'Other.zip' }) 'x64' }
Throws 'two-line sha256' '*64 hex*' { Pear-ValidatePayload (Mut { param($x) $x.sha256 = ('a' * 64) + "`nb" }) 'x64' }
foreach ($bad in '../evil.dll', 'a/../../evil.dll', 'C:/Windows/evil.dll', '/abs.dll', 'a\b.dll', 'a//b.dll', 'con.', 'x/ ', 'a/./b') {
  Throws "file path '$bad'" '*unexpected shape*' { Pear-ValidatePayload (Mut { param($x) $x.files | Add-Member -NotePropertyName $bad -NotePropertyValue ('a' * 64) }) 'x64' }
}
Throws 'file sha256 not hex' '*bad sha256*' { Pear-ValidatePayload (Mut { param($x) $x.files.'chrome.exe' = 'zz' }) 'x64' }
Throws 'chrome.exe missing' '*no chrome.exe*' { Pear-ValidatePayload (Mut { param($x) $x.files.PSObject.Properties.Remove('chrome.exe') }) 'x64' }
Throws 'elevation_service.exe missing' '*elevation_service.exe*' { Pear-ValidatePayload (Mut { param($x) $x.files.PSObject.Properties.Remove("$($x.version)/elevation_service.exe") }) 'x64' }
Throws 'pear-launch.exe missing' '*pear-launch.exe*' { Pear-ValidatePayload (Mut { param($x) $x.files.PSObject.Properties.Remove('updater/pear-launch.exe') }) 'x64' }
# A case-variant duplicate cannot be built as an object (PowerShell properties
# are case-insensitive), so inject it where an attacker would: the JSON text.
Throws 'case-duplicate path in the JSON' '*' {
  $j = $payloadText.Replace('"chrome.exe":', ('"CHROME.EXE": "{0}", "chrome.exe":' -f ('a' * 64)))
  if ($j -eq $payloadText) { throw 'test setup: no chrome.exe key found' }
  Pear-ValidatePayload ($j | ConvertFrom-Json) 'x64'
}

Write-Host '=== version ordering ==='
Ok '.9 < .10 numerically' { if (-not ((Pear-ParseVersion '158.0.8127.9') -lt (Pear-ParseVersion '158.0.8127.10'))) { throw 'wrong order' } }
Ok 'unparseable is $null' { foreach ($v in 'none', '', $null, '1.2.3', '1.2.3.4.5', '1.2.3.x') { if ($null -ne (Pear-ParseVersion $v)) { throw "parsed '$v'" } } }

Write-Host '=== tree verification ==='
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('pear-test-' + [guid]::NewGuid())
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::ExtractToDirectory($Zip, $tmp)
$tree = Join-Path $tmp $p.top
Ok 'zip sha256 matches the signed payload' { if ((Get-FileHash -LiteralPath $Zip -Algorithm SHA256).Hash.ToLowerInvariant() -ne $p.sha256) { throw 'mismatch' } }
Ok 'genuine tree verifies' { Pear-VerifyTree $tree $files }
Set-Content -LiteralPath (Join-Path $tree 'version.dll') -Value 'x'
Throws 'an EXTRA file (planted DLL)' '*unexpected file*' { Pear-VerifyTree $tree $files }
Remove-Item -LiteralPath (Join-Path $tree 'version.dll')
$pak = Join-Path $tree ($p.version + '/resources.pak')
$bytes = [IO.File]::ReadAllBytes($pak); $bytes[100] = $bytes[100] -bxor 1; [IO.File]::WriteAllBytes($pak, $bytes)
Throws 'one bit flipped in resources.pak (no Authenticode on it)' '*sha256 mismatch*' { Pear-VerifyTree $tree $files }
Remove-Item -LiteralPath $pak
Throws 'a file missing' '*missing from tree*' { Pear-VerifyTree $tree $files }
$PEAR_APP = Join-Path $tmp 'app'
Ok 'StrictMode 2.0: Pear-BrowserProcesses returns 0 items without throwing on .Count' {
  if (@(Pear-BrowserProcesses).Count -ne 0) { throw 'expected 0 processes' }
}
Ok 'StrictMode 2.0: Pear-Install does not throw PropertyNotFoundException on .Count' {
  $srcTree = Join-Path $tmp 'src'
  New-Item -ItemType Directory -Path (Join-Path $srcTree 'updater') -Force | Out-Null
  Set-Content -LiteralPath (Join-Path $srcTree 'chrome.exe') -Value 'stub'
  $h = (Get-FileHash -LiteralPath (Join-Path $srcTree 'chrome.exe') -Algorithm SHA256).Hash.ToLowerInvariant()
  $script:PEAR_OLD = Join-Path $tmp 'app.old'
  $script:PEAR_UPD = Join-Path $tmp 'upd'
  $script:PEAR_LOG = Join-Path $tmp 'updater.log'
  $script:Trigger = 'test'
  New-Item -ItemType Directory -Path $script:PEAR_UPD -Force | Out-Null
  try {
    [void](Pear-Install $srcTree @{ 'chrome.exe' = $h } '999.0.0.1' @{})
    throw 'expected version mismatch after move'
  } catch {
    if ($_.Exception.Message -notlike '*installed chrome.exe*') { throw }
  }
}
Ok 'StrictMode 2.0: no unwrapped (Pear-Browser*).Count calls remain in windows/*.ps1' {
  foreach ($f in 'pear-updater.ps1', 'pear-notify.ps1', 'install.ps1', 'pear-manager.ps1', 'pear-wdac-audit.ps1') {
    $txt = Get-Content -LiteralPath (Join-Path $here "..\windows\$f") -Raw
    if ($txt -match '(?<!@)\(Pear-Browser(Processes)?\)\.Count') { throw "$f has unwrapped .Count on function call" }
  }
}
Ok 'windows/*.ps1 are pure ASCII for PowerShell 5.1' {
  foreach ($f in 'pear-updater.ps1', 'pear-notify.ps1', 'install.ps1', 'bootstrap.ps1', 'pear-manager.ps1', 'pear-wdac-audit.ps1') {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $here "..\windows\$f"))
    foreach ($b in $bytes) {
      if ($b -ge 128) { throw "$f contains non-ASCII byte $b" }
    }
  }
}
Write-Host '=== install.ps1 policy helpers ==='
$instAst = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path (Join-Path $here '..\windows\install.ps1')), [ref]$tok, [ref]$errs)
foreach ($fn in $instAst.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
  if ($fn.Name -in @('Pear-NormalizeExtensionIds', 'Pear-BuildExtensionSettingsJson')) {
    . ([scriptblock]::Create($fn.Extent.Text))
  }
}
Ok 'validates, deduplicates, and lowercases extension IDs' {
  $got = @(Pear-NormalizeExtensionIds @(' CJPALHDLNBPAFIAMEJDNHCPHJBKEIAGM,nngceckbapebfimnlniiiahkandclblb ', 'cjpalhdlnbpafiamejdnhcphjbkeiagm'))
  if (@($got).Count -ne 2 -or $got[0] -ne 'cjpalhdlnbpafiamejdnhcphjbkeiagm' -or $got[1] -ne 'nngceckbapebfimnlniiiahkandclblb') {
    throw "unexpected normalized list: $($got -join ',')"
  }
}
Throws 'rejects invalid extension ID' '*invalid extension ID*' { Pear-NormalizeExtensionIds @('not-an-extension-id') }
Ok 'builds locked ExtensionSettings JSON with allowlisted IDs' {
  $j = Pear-BuildExtensionSettingsJson 'locked' @('cjpalhdlnbpafiamejdnhcphjbkeiagm')
  if ($j -ne '{"*":{"installation_mode":"blocked"},"cjpalhdlnbpafiamejdnhcphjbkeiagm":{"installation_mode":"allowed"}}') {
    throw "unexpected json: $j"
  }
}
Ok 'builds unlocked ExtensionSettings JSON' {
  $j = Pear-BuildExtensionSettingsJson 'unlocked' @()
  if ($j -ne '{"*":{"installation_mode":"allowed"}}') { throw "unexpected json: $j" }
}
Ok 'install.ps1 enforces HKLM AppBound, DynamicCode, ProcessIsolation, and extension policy keys' {
  $instRaw = Get-Content -LiteralPath (Join-Path $here '..\windows\install.ps1') -Raw
  foreach ($tok in 'ApplicationBoundEncryptionEnabled', 'DynamicCodeSettings', 'ProcessIsolationEnabled', 'DisableProcessIsolation', 'EnableProcessIsolation', 'BrowserLegacyExtensionPointsBlocked', 'ProxyMode', 'LockProxy', 'AllowSystemProxy', 'pear-launch.exe') {
    if ($instRaw -notlike "*$tok*") { throw "install.ps1 missing expected policy/launcher token: $tok" }
  }
}
Ok 'windows/*.ps1 never combine icacls /inheritance:r with /T' {
  foreach ($f in Get-ChildItem -LiteralPath (Join-Path $here '..\windows') -Filter '*.ps1') {
    $raw = Get-Content -LiteralPath $f.FullName -Raw
    if ($raw -match 'icacls\.exe[^\r\n]*/inheritance:r[^\r\n]*/T') {
      throw "$($f.Name) combines /inheritance:r with /T (strips ACEs from files)"
    }
  }
}
Ok 'pear-updater.ps1 never plain-copies over the running pear-launch.exe' {
  # The 'Pearmium Updater' task action IS pear-launch.exe and it waits on this
  # script, so Updater\pear-launch.exe is always a running image here and
  # Copy-Item -Force on it always fails. Everything that writes it must go
  # through Pear-ReplaceFile (rename aside, then copy).
  $raw = Get-Content -LiteralPath (Join-Path $here '..\windows\pear-updater.ps1') -Raw
  foreach ($ln in ($raw -split "`r?`n")) {
    if ($ln -match 'Copy-Item' -and $ln -match 'pear-launch\.exe|\$launch\b') {
      throw "pear-updater.ps1 plain-copies the running launcher: $($ln.Trim())"
    }
  }
  if ($raw -notmatch 'function Pear-ReplaceFile') { throw 'Pear-ReplaceFile is missing' }
  if ($raw -notmatch 'function Pear-SweepReplaced') { throw 'Pear-SweepReplaced is missing' }
  if ($raw -notmatch '(?m)^Pear-SweepReplaced$') { throw 'Pear-SweepReplaced is never called from the main body' }
}
Ok 'a locked updater helper cannot fail an already verified install' {
  # The browser tree is installed and re-verified before the updater refreshes
  # its own copies; a locked helper there must be a WARN, never a rollback.
  $raw = Get-Content -LiteralPath (Join-Path $here '..\windows\pear-updater.ps1') -Raw
  $i = $raw.IndexOf('updating updater files in')
  if ($i -lt 0) { throw 'post-install updater-file sync block not found' }
  $block = $raw.Substring($i, [Math]::Min(700, $raw.Length - $i))
  if ($block -notmatch 'Pear-ReplaceFile') { throw 'post-install sync does not use Pear-ReplaceFile' }
  if ($block -notmatch 'catch\s*\{\s*Pear-Log "WARN') { throw 'post-install sync does not downgrade failures to WARN' }
}
Ok 'pear-notify.ps1 resolves --isolated process paths via QueryFullProcessImageNameW' {
  # Under --isolated, WMI ExecutablePath and CommandLine are empty for non-elevated
  # callers, so Pear-Browser must fall back to PROCESS_QUERY_LIMITED_INFORMATION +
  # QueryFullProcessImageNameW and Pear-InstallUi must close top-level isolated PIDs.
  $raw = Get-Content -LiteralPath (Join-Path $here '..\windows\pear-notify.ps1') -Raw
  if ($raw -notmatch 'QueryFullProcessImageNameW') { throw 'pear-notify.ps1 missing QueryFullProcessImageNameW fallback' }
  if ($raw -notmatch 'Pear-ProcessImagePath') { throw 'pear-notify.ps1 missing Pear-ProcessImagePath helper' }
  if ($raw -notmatch 'isoPids') { throw 'pear-notify.ps1 missing top-level isolated PID selection' }
}
Ok 'pear-updater.ps1 and bootstrap.ps1 replace ProgramData DACL+Owner via SDDL' {
  foreach ($fn in 'pear-updater.ps1', 'bootstrap.ps1') {
    $raw = Get-Content -LiteralPath (Join-Path $here "..\windows\$fn") -Raw
    if ($raw -notmatch 'SetSecurityDescriptorSddlForm') { throw "$fn does not replace ACL via SDDL" }
    if ($raw -notmatch 'Set-Acl -LiteralPath') { throw "$fn does not apply SDDL via Set-Acl" }
    if ($raw -notmatch '/setowner') { throw "$fn does not reset descendant ownership" }
  }
}
Ok 'install.ps1 guards uninstall recursion against reparse points and escapes Win32 quotes' {
  $raw = Get-Content -LiteralPath (Join-Path $here '..\windows\install.ps1') -Raw
  if ($raw -notmatch 'refusing to recursively delete reparse point') { throw 'install.ps1 missing uninstall reparse-point guard' }
  if ($raw -notmatch 'CommandLineToArgvW') { throw 'install.ps1 missing Win32 backslash-before-quote escaping' }
}
Ok 'install.ps1 default browser registry spec matches Chromium ShellUtil' {
  $instPath = Join-Path $here '..\windows\install.ps1'
  $ie = $null; $it = $null
  $iast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $instPath), [ref]$it, [ref]$ie)
  if ($ie.Count) { throw "install.ps1 parse errors: $($ie | Out-String)" }
  foreach ($fn in $iast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($fn.Extent.Text))
  }
  foreach ($st in $iast.EndBlock.Statements) {
    if ($st -is [System.Management.Automation.Language.AssignmentStatementAst] -and $st.Left.Extent.Text -like '$PEAR_*' -and $st.Extent.Text -notmatch 'Join-Path') {
      . ([scriptblock]::Create($st.Extent.Text))
    }
  }
  $exe = 'C:\Program Files\Pearmium\Application\chrome.exe'
  $spec = Pear-GetDefaultBrowserSpec $exe
  $map = @{}
  foreach ($k in $spec.Keys) {
    if ($k.Subkey -like 'SOFTWARE\Software\*') { throw "double SOFTWARE prefix: $($k.Subkey)" }
    $map[$k.Subkey] = $k.Values
  }
  if ($map['SOFTWARE\RegisteredApplications']['Chromium'] -ne 'Software\Clients\StartMenuInternet\Chromium\Capabilities') {
    throw 'RegisteredApplications mismatch'
  }
  if (-not $map.Contains('SOFTWARE\Clients\StartMenuInternet\Chromium\Capabilities')) {
    throw 'Capabilities subkey missing'
  }
  if ($map['SOFTWARE\Clients\StartMenuInternet\Chromium\Capabilities']['ApplicationName'] -ne 'Pearmium') {
    throw 'Capabilities ApplicationName mismatch'
  }
  if ($map['SOFTWARE\Clients\StartMenuInternet\Chromium\Capabilities\FileAssociations']['.html'] -ne 'ChromiumHTM') {
    throw '.html FileAssociation mismatch'
  }
  if ($map['SOFTWARE\Clients\StartMenuInternet\Chromium\Capabilities\FileAssociations']['.pdf'] -ne 'ChromiumPDF') {
    throw '.pdf FileAssociation mismatch'
  }
  if ($map['SOFTWARE\Clients\StartMenuInternet\Chromium\Capabilities\URLAssociations']['https'] -ne 'ChromiumHTM') {
    throw 'https URLAssociation mismatch'
  }
  if ($map['SOFTWARE\Classes\ChromiumHTM\shell\open\command']['(default)'] -ne "`"$exe`" --single-argument %1") {
    throw 'ChromiumHTM open command mismatch'
  }
  if ($map['SOFTWARE\Classes\ChromiumHTM\DefaultIcon']['(default)'] -ne "$exe,3") {
    throw 'ChromiumHTM icon index mismatch'
  }
  if ($map['SOFTWARE\Classes\ChromiumPDF\DefaultIcon']['(default)'] -ne "$exe,4") {
    throw 'ChromiumPDF icon index mismatch'
  }
  if ($map['SOFTWARE\Classes\ChromiumHTM\Application']['ApplicationName'] -ne 'Pearmium') {
    throw 'ChromiumHTM ApplicationName mismatch'
  }
  if (-not $map['SOFTWARE\Classes\.html\OpenWithProgids'].Contains('ChromiumHTM')) {
    throw '.html OpenWithProgids missing'
  }
  if (-not $map['SOFTWARE\Classes\.pdf\OpenWithProgids'].Contains('ChromiumPDF')) {
    throw '.pdf OpenWithProgids missing'
  }
  if ($map['SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe']['(default)'] -ne $exe) {
    throw 'App Paths default mismatch'
  }
  if ($map['SOFTWARE\Classes\chromium']['URL Protocol'] -ne '') {
    throw 'direct launch URL Protocol mismatch'
  }
}
Remove-Item -LiteralPath $tmp -Recurse -Force

Write-Host ''
Write-Host "passed $pass, failed $fail"
if ($fail) { exit 1 }
